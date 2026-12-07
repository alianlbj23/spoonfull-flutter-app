import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../config/app_constants.dart';
import '../core/errors/app_exception.dart';
import '../core/utils/logger.dart';
import '../core/utils/time_utils.dart';
import '../core/utils/validators.dart';
import '../data/api/api_repository.dart';
import '../data/models/api_models.dart';
import '../data/models/bed_data.dart';
import '../data/models/image_quality.dart';
import '../data/models/local_meal_record.dart';
import '../data/models/meal_data.dart';
import '../data/models/missing_after_mark.dart';
import '../data/models/offline_queue_item.dart';
import '../data/models/weight_reading.dart';
import '../l10n/l10n.dart';
import 'connectivity_service.dart';
import 'error_handling_service.dart';
import 'hardware/camera_service.dart';
import 'hardware/capture_meta.dart';
import 'hardware/hardware_service.dart';
import 'local_storage_service.dart';
import 'offline_queue_service.dart';

enum UploadOutcomeStatus { synced, queued, failed }

class UploadOutcome {
  const UploadOutcome(this.record, this.status, this.message);
  final LocalMealRecord record;
  final UploadOutcomeStatus status;
  final String message;
}

/// 膳食紀錄:拍照 + 秤重、驗證、本機保存、上傳 (規格 4.3、5.2、9.3;ARCHITECTURE.md §5.1、§6.4)。
class RecordService {
  RecordService({
    required this._api,
    required this._storage,
    required this._queue,
    required this._connectivity,
    required this._errors,
    required this._hardware,
  });

  final ApiRepository _api;
  final LocalStorageService _storage;
  final OfflineQueueService _queue;
  final ConnectivityService _connectivity;
  final ErrorHandlingService _errors;
  final HardwareService _hardware;

  /// 拍照 (擷取 → 壓縮 → 品質檢查) 並同時讀秤。使用者取消時回傳 null。
  /// [via] 為拍照畫面已開著的預覽串流時,從它拍。
  Future<CaptureResult?> capture({
    CaptureMethod method = CaptureMethod.camera,
    CaptureSource? via,
  }) => _hardware.capture(method: method, via: via);

  /// 相機能即時預覽 (拍照畫面)。
  bool get previewSupported => _hardware.previewSupported;

  /// 開預覽串流 (用完要 [CameraPreview.close])。
  CameraPreview openPreview() => _hardware.openPreview();

  /// 重新秤重 (不重拍)。
  Future<WeightReading?> readWeight() => _hardware.readWeight();

  /// 秤讀數的來源:真的秤 → `scale`;模擬秤 → `dummy`。
  WeightSource get scaleWeightSource => _hardware.scaleWeightSource;

  /// 重拍餐前時把同一餐的餐後作廢 (餐前換了,那張餐後就對不上,要重拍):
  /// 還在佇列裡沒送出去的不再上傳,本機紀錄與照片刪掉。
  ///
  /// 已經上傳的那張 server 上還在:機台沒有刪除 API,由 server 依
  /// 「餐後的 capture_time 早於同一餐最新的餐前 → 作廢」處理 (docs/API.md §4.6)。
  Future<void> voidAfterRecords(Iterable<LocalMealRecord> records) async {
    final ids = {
      for (final r in records)
        if (r.beforeAfter == MealPhase.after) r.localId,
    };
    if (ids.isEmpty) return;
    for (final item in await _storage.getQueueItems()) {
      if (ids.contains(item.requestData['local_id'])) {
        await _storage.deleteQueueItem(item.queueId);
      }
    }
    for (final r in records) {
      if (!ids.contains(r.localId)) continue;
      Log.i(
        'after record ${r.localId} voided by a retaken before '
        '(server id ${r.recordId}, ${r.syncStatus.name})',
      );
      await _storage.deleteRecord(r.localId);
      await discardImage(r.imagePath);
    }
  }

  /// 刪掉沒要用的照片 (取消、重拍) 連同它的深度圖與 meta。
  Future<void> discardImage(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
    await HardwareService.discardDepthFor(path);
  }

  /// 建立紀錄並嘗試上傳。在線 → 立即上傳;離線或暫時性錯誤 → 加入離線佇列。
  Future<UploadOutcome> createAndUpload({
    required BedData bed,
    required List<BedData> roomBeds,
    required MealData? meal,
    required List<MealData> meals,
    required TimeSlot timeSlot,
    required MealPhase phase,
    required String imagePath,
    required String deviceId,
    String? depthPath,
    String? depthMetaPath,
    DateTime? captureTime,
    double? weightG,
    WeightSource weightSource = WeightSource.none,
    WeightReading? weightReading,
    ImageQualityReport? quality,
    List<String> noteTags = const [],
    String? note,
  }) async {
    // 1. 本機驗證 — 失敗直接丟出,不加入佇列
    await Validators.image(imagePath);
    // 這張照片拍的時候有深度,深度圖或 capture_meta 卻不能用了:不送沒有深度的照片,請重拍。
    if (depthPath != null && !await _depthUsable(depthPath, depthMetaPath)) {
      Log.e('depth unusable, upload refused', depthPath);
      throw AppException(
        AppErrorType.localValidation,
        tr('這張照片的深度資料遺失,請重拍'),
        code: 'DEPTH_MISSING',
      );
    }
    Validators.bedAndPatient(bed: bed, roomBeds: roomBeds);
    if (meal != null) Validators.meal(meal.mealId, meals);
    Validators.weight(weightG);
    // capture_meta.scale 跟著最後採用的重量走:確認頁可能重新秤重或改成手動輸入。
    if (depthMetaPath != null) {
      await HardwareService.rewriteScaleInfo(
        depthMetaPath,
        CaptureMeta.scaleInfo(
          weightG == null ? null : weightReading,
          weightSource,
        ),
      );
    }

    // 2. 記錄到本機 (sync_status = pending);localId 同時是 server 的去重鍵
    final now = nowUnix();
    var record = LocalMealRecord(
      localId: const Uuid().v4(),
      bedId: bed.bedId,
      patientId: bed.patientId!,
      mealId: meal?.mealId ?? '',
      mealTimeSlot: timeSlot.timeSlotId,
      beforeAfter: phase,
      imagePath: imagePath,
      depthPath: depthPath,
      depthMetaPath: depthMetaPath,
      captureTime: captureTime == null ? now : toUnix(captureTime),
      weightG: weightG,
      weightSource: weightG == null ? WeightSource.none : weightSource,
      quality: quality,
      noteTags: List.unmodifiable(noteTags),
      note: note == null || note.trim().isEmpty ? null : note.trim(),
      createdAt: now,
      updatedAt: now,
    );
    final upload = uploadFor(record, deviceId);

    // 3. 離線 → 加入佇列 (紀錄與佇列項目同一個 transaction)
    if (!await _connectivity.isOnline()) {
      await _queue.enqueueMealRecord(
        localId: record.localId,
        upload: upload,
        immediate: true,
        record: record,
      );
      return UploadOutcome(
        record,
        UploadOutcomeStatus.queued,
        tr('離線狀態,資料將在連線恢復時同步'),
      );
    }

    // 4. 餐後照:同一住民、同一餐、同一天的餐前照還在佇列 → 先排隊,讓餐前照先到。
    final blocker = await _queue.pendingBeforeFor({
      ...upload.toJson(),
      'local_id': record.localId,
    });
    if (blocker != null) {
      await _queue.enqueueMealRecord(
        localId: record.localId,
        upload: upload,
        record: record,
        nextAttemptAt: OfflineQueueService.deferredAttemptAt(blocker),
      );
      return UploadOutcome(
        record,
        UploadOutcomeStatus.queued,
        tr('餐前照片尚未上傳,餐後照片將在其後自動上傳'),
      );
    }

    // 5. 在線 → 立即上傳。佇列項目先以 processing 寫入:上傳到一半斷電或當機,
    //    下次啟動會把它放回佇列補傳 (server 以 client_record_id 去重)。
    final item = await _queue.enqueueMealRecord(
      localId: record.localId,
      upload: upload,
      record: record,
      status: QueueStatus.processing,
    );
    final MealRecordResult result;
    try {
      result = await _api.uploadMealRecord(upload);
    } on Object catch (error) {
      final e = _errors.normalize(error);
      final queued = await _queue.markFailed(item, e);
      if (queued.status == QueueStatus.pending) {
        record = record.copyWith(
          syncAttempts: 1,
          updatedAt: nowUnix(),
          errorMessage: _errors.userMessage(e),
        );
        await _storage.saveRecord(record);
        return UploadOutcome(
          record,
          UploadOutcomeStatus.queued,
          tr('上傳失敗,將在連線恢復時上傳'),
        );
      }
      record = await markFailed(record, e);
      return UploadOutcome(
        record,
        UploadOutcomeStatus.failed,
        _errors.userMessage(e),
      );
    }
    // server 已收下。之後的本機寫入若失敗,佇列項目仍在,下次啟動會補做。
    record = await applyResult(record, result);
    await _queue.markCompleted(item);
    return UploadOutcome(record, UploadOutcomeStatus.synced, tr('上傳成功'));
  }

  static Future<bool> _depthUsable(String depthPath, String? metaPath) async {
    if (metaPath == null || !await File(depthPath).exists()) return false;
    try {
      return CaptureMeta.isUploadable(await File(metaPath).readAsString());
    } on FileSystemException {
      return false;
    }
  }

  MealRecordUpload uploadFor(LocalMealRecord r, String deviceId) =>
      MealRecordUpload(
        imagePath: r.imagePath,
        bedId: r.bedId,
        patientId: r.patientId,
        mealId: r.mealId.isEmpty ? null : r.mealId,
        mealTimeSlot: r.mealTimeSlot,
        beforeAfter: r.beforeAfter.name,
        captureTime: r.captureTime,
        deviceId: deviceId,
        clientRecordId: r.localId,
        weightG: r.weightG,
        depthPath: r.depthPath,
        depthMetaPath: r.depthMetaPath,
        edgeResult: {
          if (r.quality != null) 'quality_check': r.quality!.toJson(),
          // scale = 秤的真實讀數、manual = 人工輸入、dummy = 秤到貨前的假值、none = 沒有重量。
          'weight_source': r.weightSource.name,
          // 有深度時 multipart 多帶 depth (檔案) 與 capture_meta (JSON 文字)。
          'depth_attached': r.depthPath != null,
          // 照服員備註 (實驗流程 6-4.7);沒有就不帶這兩個鍵。
          if (r.noteTags.isNotEmpty) 'note_tags': r.noteTags,
          if (r.note != null && r.note!.isNotEmpty) 'note': r.note,
        },
      );

  /// 上傳成功:保存 server 回傳的 record_id 與 AI 結果。
  Future<LocalMealRecord> applyResult(
    LocalMealRecord record,
    MealRecordResult result,
  ) async {
    final updated = record.copyWith(
      recordId: result.recordId,
      aiStatus: AiStatus.parse(result.aiStatus),
      aiResult: result.aiResult,
      syncStatus: SyncStatus.synced,
      updatedAt: nowUnix(),
      clearError: true,
      serverFlags: [
        if (result.bedMismatch) LocalMealRecord.flagBedMismatch,
        if (result.assignmentMismatch) LocalMealRecord.flagAssignmentMismatch,
      ],
    );
    await _storage.saveRecord(updated);
    Log.i(
      'record ${record.localId} synced as ${result.recordId}'
      '${result.duplicate ? ' (duplicate)' : ''}'
      '${result.bedMismatch ? ' [bed_mismatch]' : ''}'
      '${result.assignmentMismatch ? ' [assignment_mismatch]' : ''}',
    );
    return updated;
  }

  Future<LocalMealRecord> markFailed(
    LocalMealRecord record,
    AppException error,
  ) async {
    final updated = record.copyWith(
      syncStatus: SyncStatus.failed,
      syncAttempts: record.syncAttempts + 1,
      updatedAt: nowUnix(),
      errorMessage: _errors.userMessage(error),
    );
    await _storage.saveRecord(updated);
    return updated;
  }

  /// 取得某床位某日的紀錄。
  Future<List<LocalMealRecord>> recordsForBed(String bedId, DateTime day) {
    final start = DateTime(day.year, day.month, day.day);
    final end = start.add(const Duration(days: 1));
    return _storage.getRecordsForBed(
      bedId,
      from: toUnix(start),
      to: toUnix(end),
    );
  }

  /// 某床位某日的「缺餐後」標記。
  Future<List<MissingAfterMark>> missingAfterMarksForBed(
    String bedId,
    DateTime day,
  ) => _storage.getMissingAfterMarks(bedId, MissingAfterMark.dateOf(day));

  /// 把 [before] (一筆餐前紀錄) 那一餐標記成「缺餐後」:來不及拍餐後,這一餐不納入
  /// 分析,也不補估計值。只有已經有餐前、還沒有餐後的一餐可以標記。
  Future<MissingAfterMark> markMissingAfter(LocalMealRecord before) async {
    final day = fromUnix(before.captureTime);
    bool sameMeal(LocalMealRecord r) =>
        r.patientId == before.patientId &&
        LocalMealRecord.mealIdsMatch(r.mealId, before.mealId) &&
        r.mealTimeSlot == before.mealTimeSlot;
    final meal = (await recordsForBed(before.bedId, day)).where(sameMeal);
    if (before.beforeAfter != MealPhase.before ||
        !meal.any((r) => r.beforeAfter == MealPhase.before)) {
      throw AppException(
        AppErrorType.localValidation,
        tr('這一餐還沒有餐前紀錄,不能標記缺餐後'),
      );
    }
    if (meal.any((r) => r.beforeAfter == MealPhase.after)) {
      throw AppException(AppErrorType.localValidation, tr('這一餐已經拍過餐後,不能標記缺餐後'));
    }
    final mark = MissingAfterMark(
      bedId: before.bedId,
      patientId: before.patientId,
      mealId: before.mealId,
      mealTimeSlot: before.mealTimeSlot,
      localDate: MissingAfterMark.dateOf(day),
      createdAt: nowUnix(),
    );
    await _storage.saveMissingAfterMark(mark);
    // TODO(server): 缺餐後目前只存在本機 — server 還沒有對應的端點或欄位。
    // 合約定下來後,從這裡把 mark 送出去 (取消標記在 unmarkMissingAfter)。
    Log.i(
      'missing-after marked: ${mark.patientId} ${mark.mealTimeSlot} '
      '${mark.localDate}',
    );
    return mark;
  }

  /// 取消「缺餐後」標記 (之後可以再拍餐後)。
  Future<void> unmarkMissingAfter(MissingAfterMark mark) async {
    await _storage.deleteMissingAfterMark(mark);
    Log.i(
      'missing-after unmarked: ${mark.patientId} ${mark.mealTimeSlot} '
      '${mark.localDate}',
    );
  }

  /// 使用者手動重試失敗紀錄:重新放回佇列 (必要時重建佇列項目)。
  Future<void> retry(LocalMealRecord record, String deviceId) async {
    final reset = await _queue.retry(record.localId);
    if (reset == null) {
      await _queue.enqueueMealRecord(
        localId: record.localId,
        upload: uploadFor(record, deviceId),
        immediate: true,
      );
    }
    await _storage.saveRecord(
      record.copyWith(
        syncStatus: SyncStatus.pending,
        updatedAt: nowUnix(),
        clearError: true,
      ),
    );
  }

  /// 啟動時的對帳:pending 的紀錄一定要有佇列項目,否則永遠不會上傳
  /// (舊版在線直傳到一半被關掉會留下這種紀錄)。[revived] 是佇列裡被放回
  /// pending 的項目,對應的紀錄也改回 pending。
  Future<void> reconcileQueue(
    String deviceId, {
    List<String> revived = const [],
  }) async {
    for (final localId in revived) {
      final record = await _storage.getRecord(localId);
      if (record == null || record.syncStatus != SyncStatus.failed) continue;
      await _storage.saveRecord(
        record.copyWith(syncStatus: SyncStatus.pending, updatedAt: nowUnix()),
      );
    }
    for (final record in await _storage.getRecordsByStatus(
      SyncStatus.pending,
    )) {
      if (await _storage.findQueueItemForRecord(record.localId) != null) {
        continue;
      }
      Log.i('record ${record.localId} had no queue item, re-queued');
      await _queue.enqueueMealRecord(
        localId: record.localId,
        upload: uploadFor(record, deviceId),
        immediate: true,
      );
    }
  }

  /// 清掉過期的本機資料,避免照片把機台的儲存空間寫滿:
  /// 已上傳超過 [AppConstants.syncedImageRetention] 的照片檔、
  /// 已上傳超過 [AppConstants.syncedRecordRetention] 的紀錄,
  /// 同樣久以前的「缺餐後」標記,
  /// 以及照片資料夾裡沒有紀錄指向的舊檔。還沒上傳的紀錄與照片不會動。
  /// 回傳刪除的檔案數。
  Future<int> purgeExpired({DateTime? now}) async {
    final t = toUnix(now ?? DateTime.now());
    var deleted = 0;
    Future<void> remove(File f) async {
      try {
        if (await f.exists()) {
          await f.delete();
          deleted++;
        }
      } on FileSystemException catch (e) {
        Log.i('purge: cannot delete ${f.path}: $e');
      }
    }

    final imageCutoff = t - AppConstants.syncedImageRetention.inSeconds;
    final recordCutoff = t - AppConstants.syncedRecordRetention.inSeconds;
    final expired = await _storage.getRecordsByStatus(
      SyncStatus.synced,
      updatedBefore: imageCutoff,
    );
    for (final r in expired) {
      await remove(File(r.imagePath));
      for (final path in [r.depthPath, r.depthMetaPath]) {
        if (path != null) await remove(File(path));
      }
      if (r.updatedAt < recordCutoff) await _storage.deleteRecord(r.localId);
    }
    // 缺餐後標記跟紀錄留一樣久。
    await _storage.deleteMissingAfterMarksBefore(recordCutoff);

    final dir = await _hardware.imagesDirectory();
    final referenced = {
      for (final path in await _storage.recordImagePaths()) p.normalize(path),
    };
    final orphanCutoff = (now ?? DateTime.now()).subtract(
      AppConstants.orphanImageRetention,
    );
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      if (referenced.contains(p.normalize(entity.path))) continue;
      if ((await entity.lastModified()).isAfter(orphanCutoff)) continue;
      await remove(entity);
    }
    if (deleted > 0) Log.i('purge: removed $deleted old image file(s)');
    return deleted;
  }
}
