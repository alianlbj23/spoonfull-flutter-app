import 'dart:async';

import 'package:flutter/foundation.dart';

import '../config/app_constants.dart';
import '../core/utils/time_utils.dart';
import '../data/models/bed_data.dart';
import '../data/models/image_quality.dart';
import '../data/models/local_meal_record.dart';
import '../data/models/meal_data.dart';
import '../data/models/missing_after_mark.dart';
import '../data/models/room_data.dart';
import '../data/models/weight_reading.dart';
import '../services/app_services.dart';
import '../core/utils/logger.dart';
import '../services/hardware/camera_service.dart';
import '../services/hardware/hardware_service.dart';
import '../services/local_storage_service.dart';
import '../services/record_service.dart';

/// 病房/床位/膳食資料與紀錄上傳狀態。
class RecordState extends ChangeNotifier {
  RecordState(this._services) {
    _sub = _services.storage.changes.listen(_onStorageChanged);
  }

  final AppServices _services;
  StreamSubscription<String>? _sub;
  bool _reloadScheduled = false;
  bool _disposed = false;

  /// 紀錄 (meal_records) 每變動一次加一;顯示紀錄的畫面 watch 這個值來重新讀取。
  int recordsVersion = 0;

  /// 照片確認畫面開著 (照片已拍、還沒上傳)。這時不安裝更新,否則照片會丟掉。
  bool confirmingCapture = false;

  /// 本機資料一變動 (同步完成、清除快取、紀錄上傳成功) 就更新畫面。
  /// 一次同步會連續寫入病房 / 床位 / 膳食,合併成一次重新讀取。
  void _onStorageChanged(String dataset) {
    if (dataset == LocalStorageService.datasetRecords) {
      recordsVersion++;
      notifyListeners();
      return;
    }
    if (_reloadScheduled) return;
    _reloadScheduled = true;
    scheduleMicrotask(() {
      _reloadScheduled = false;
      if (_disposed) return;
      unawaited(
        loadAll().catchError((Object e) => Log.e('cache reload failed', e)),
      );
    });
  }

  List<RoomData> rooms = const [];
  final Map<String, List<BedData>> _beds = {};
  List<MealData> meals = const [];
  List<TimeSlot> timeSlots = const [];

  /// server 在 meals 回應附的 `current_slot` 與收到時間 (機台 unix 秒)。
  String? _serverSlot;
  int? _serverSlotAt;
  bool loading = false;
  bool uploading = false;
  bool capturing = false;

  String get _placeId => _services.storage.serverSettings.placeId;

  /// 是否有設定秤 (確認畫面決定要不要顯示重量面板)。
  bool get scaleEnabled => _services.hardware.scale.enabled;

  /// 秤讀數的來源:真的秤 → `scale`;模擬秤 (秤到貨前的假值) → `dummy`。
  WeightSource get scaleWeightSource => _services.records.scaleWeightSource;

  /// 設定的相機能拍照 (否則只提供「選擇檔案」)。
  bool get cameraAvailable => _services.hardware.cameraAvailable;

  /// 品質檢查是否會提示重拍。
  bool get qualityCheckEnabled => _services.hardware.config.qualityCheckEnabled;

  List<BedData> bedsFor(String roomId) => _beds[roomId] ?? const [];

  Future<void> loadAll() async {
    loading = true;
    notifyListeners();
    try {
      final place = _placeId;
      rooms = await _services.storage.getRooms(place);
      final beds = await _services.storage.getBeds(place);
      _beds
        ..clear()
        ..addAll(_groupBy(beds));
      meals = await _services.storage.getMeals(place);
      timeSlots = await _services.storage.getTimeSlots(place);
      final (slot, slotAt) = _services.storage.currentSlotHint;
      _serverSlot = slot;
      _serverSlotAt = slotAt;
    } finally {
      loading = false;
      notifyListeners();
    }
  }

  static Map<String, List<BedData>> _groupBy(List<BedData> beds) {
    final map = <String, List<BedData>>{};
    for (final b in beds) {
      (map[b.roomId] ??= []).add(b);
    }
    return map;
  }

  /// 預設時段:最近一次同步時 server 給的 `current_slot` 優先 (不受機台時鐘誤差
  /// 影響);沒有或已超過 [AppConstants.periodicSyncInterval] 沒更新時,依機台時間
  /// 推估,找不到則取已開始的最後一個。
  TimeSlot? currentTimeSlot([DateTime? now]) {
    if (timeSlots.isEmpty) return null;
    final t = now ?? DateTime.now();
    final hint = _serverSlot;
    final hintAt = _serverSlotAt;
    if (hint != null &&
        hintAt != null &&
        (toUnix(t) - hintAt).abs() <=
            AppConstants.periodicSyncInterval.inSeconds) {
      for (final s in timeSlots) {
        if (s.timeSlotId == hint) return s;
      }
    }
    for (final s in timeSlots) {
      if (s.contains(t)) return s;
    }
    final m = t.hour * 60 + t.minute;
    TimeSlot best = timeSlots.first;
    for (final s in timeSlots) {
      if (s.startMinutes <= m) best = s;
    }
    return best;
  }

  /// server 有標示每份膳食的時段 (`meal_time_slot`);舊版 server 沒有。
  bool get _mealsHaveSlots => meals.any((m) => m.mealTimeSlot != null);

  /// 列出該時段的專屬與通用菜單，指派給 [patientId] 的排前面。
  /// 舊版 server 沒有時段欄位時，依該時段的餐別選擇。
  List<MealData> mealsFor(TimeSlot? slot, {String? patientId}) {
    final hasSlots = _mealsHaveSlots;
    final list = meals.where(
      (m) =>
          m.mealId.isNotEmpty &&
          (slot == null ||
              (hasSlots
                  ? m.mealTimeSlot == slot.timeSlotId
                  : m.mealType == slot.inferredMealType)),
    );
    if (patientId == null) return list.toList();
    final assigned = list.where((m) => m.isAssignedTo(patientId));
    final general = list.where((m) => m.assignedPatientIds.isEmpty);
    return [...assigned, ...general];
  }

  /// 沒有可用菜單時交由 server 判定。
  MealData? defaultMealFor(TimeSlot? slot, {String? patientId}) =>
      mealsFor(slot, patientId: patientId).firstOrNull;

  /// 相機能即時預覽:拍照畫面先顯示畫面,按快門才拍。
  bool get previewSupported => _services.records.previewSupported;

  /// 開預覽串流 (拍照畫面用;用完要 [CameraPreview.close])。
  CameraPreview openPreview() => _services.records.openPreview();

  /// 拍照 + 秤重 (ARCHITECTURE.md §5.1)。使用者取消時回傳 null。
  /// [via] 為拍照畫面的預覽串流時從它拍。
  Future<CaptureResult?> capture({
    CaptureMethod method = CaptureMethod.camera,
    CaptureSource? via,
  }) async {
    capturing = true;
    notifyListeners();
    try {
      final result = await _services.records.capture(method: method, via: via);
      // 每拍一張都看秤盤平面有沒有動 (動過 → 病房列表提醒重做空秤校正)。
      if (result != null) await _services.calibration.noteMealCapture(result);
      return result;
    } finally {
      capturing = false;
      notifyListeners();
    }
  }

  Future<WeightReading?> readWeight() => _services.records.readWeight();

  Future<void> discardImage(String path) =>
      _services.records.discardImage(path);

  Future<UploadOutcome> upload({
    required BedData bed,
    required MealData? meal,
    required TimeSlot slot,
    required MealPhase phase,
    required String imagePath,
    String? depthPath,
    String? depthMetaPath,
    DateTime? captureTime,
    double? weightG,
    WeightSource weightSource = WeightSource.none,
    WeightReading? weightReading,
    ImageQualityReport? quality,
    List<String> noteTags = const [],
    String? note,
    List<LocalMealRecord> voidAfter = const [],
  }) async {
    uploading = true;
    notifyListeners();
    try {
      final outcome = await _services.records.createAndUpload(
        bed: bed,
        roomBeds: bedsFor(bed.roomId),
        meal: meal,
        meals: mealsFor(slot, patientId: bed.patientId),
        timeSlot: slot,
        phase: phase,
        imagePath: imagePath,
        depthPath: depthPath,
        depthMetaPath: depthMetaPath,
        deviceId: _services.storage.deviceConfig.deviceId,
        captureTime: captureTime,
        weightG: weightG,
        weightSource: weightSource,
        weightReading: weightReading,
        quality: quality,
        noteTags: noteTags,
        note: note,
      );
      // 重拍的餐前收下了 (已上傳或進佇列) 才把同一餐的餐後作廢;本機驗證沒過就不動。
      if (phase == MealPhase.before && voidAfter.isNotEmpty) {
        await _services.records.voidAfterRecords(voidAfter);
      }
      // 佇列在背景處理:裡面若有其他待傳項目,不該讓使用者等它們全部傳完。
      if (outcome.status == UploadOutcomeStatus.queued) {
        unawaited(_services.sync.processQueue());
      }
      await _services.sync.refreshStatus();
      return outcome;
    } finally {
      uploading = false;
      notifyListeners();
    }
  }

  Future<List<LocalMealRecord>> recordsFor(String bedId, DateTime day) =>
      _services.records.recordsForBed(bedId, day);

  /// 重拍規則 (2026-12-07 使用者指定,取代實驗流程 6-4.6 的「拍過餐後就不能重拍餐前」):
  /// * 重拍餐後 → 直接取代舊的那張 (新的一筆,server 以最新的為準);
  /// * 已經有餐後還重拍餐前 → 餐前換了,那張餐後跟著作廢,要重新拍餐後。
  ///
  /// [records] 裡同一位住民、同一份膳食、同一個時段、[day] 當天 (機台時間) 的餐後紀錄,
  /// 也就是重拍餐前會作廢的那幾張。不論上傳成功了沒都算。
  static List<LocalMealRecord> afterRecordsOfMeal(
    Iterable<LocalMealRecord> records, {
    required String patientId,
    required String mealId,
    required String timeSlotId,
    required DateTime day,
  }) => [
    for (final r in records)
      if (r.beforeAfter == MealPhase.after &&
          r.patientId == patientId &&
          LocalMealRecord.mealIdsMatch(r.mealId, mealId) &&
          r.mealTimeSlot == timeSlotId &&
          _sameDay(fromUnix(r.captureTime), day))
        r,
  ];

  static bool _sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  /// 這一餐已經有餐後紀錄 (重拍餐前會讓它作廢,見 [afterRecordsOfMeal])。
  static bool beforeBlockedByAfter(
    Iterable<LocalMealRecord> records, {
    required String patientId,
    required String mealId,
    required String timeSlotId,
    required DateTime day,
  }) => afterRecordsOfMeal(
    records,
    patientId: patientId,
    mealId: mealId,
    timeSlotId: timeSlotId,
    day: day,
  ).isNotEmpty;

  /// [bed] 的住民在 [day] (預設今天) 這一餐已經拍過的餐後:重拍餐前會作廢它們。
  Future<List<LocalMealRecord>> afterRecordsToVoid({
    required BedData bed,
    required MealData? meal,
    required TimeSlot slot,
    DateTime? day,
  }) async {
    final patientId = bed.patientId;
    if (patientId == null) return const [];
    final d = day ?? DateTime.now();
    return afterRecordsOfMeal(
      await recordsFor(bed.bedId, d),
      patientId: patientId,
      mealId: meal?.mealId ?? '',
      timeSlotId: slot.timeSlotId,
      day: d,
    );
  }

  /// 「缺餐後」(實驗流程 照服員每餐步驟 8):可以標記的餐 — [records] 裡這位住民
  /// [day] 當天 (機台時間) 有餐前、還沒有餐後的每一餐,各回傳最新的一筆餐前紀錄
  /// (每個時段最多一筆)。
  static List<LocalMealRecord> missingAfterCandidates(
    Iterable<LocalMealRecord> records, {
    required String patientId,
    required DateTime day,
  }) {
    bool sameDay(LocalMealRecord r) {
      final t = fromUnix(r.captureTime);
      return t.year == day.year && t.month == day.month && t.day == day.day;
    }

    final today = records
        .where((r) => r.patientId == patientId && sameDay(r))
        .toList();
    final latest = <String, LocalMealRecord>{};
    for (final r in today) {
      if (r.beforeAfter != MealPhase.before) continue;
      final hasAfter = today.any(
        (a) =>
            a.beforeAfter == MealPhase.after &&
            LocalMealRecord.mealIdsMatch(a.mealId, r.mealId) &&
            a.mealTimeSlot == r.mealTimeSlot,
      );
      if (hasAfter) continue;
      final seen = latest[r.mealTimeSlot];
      if (seen == null || r.captureTime > seen.captureTime) {
        latest[r.mealTimeSlot] = r;
      }
    }
    return latest.values.toList();
  }

  /// [marks] 裡有這一餐的「缺餐後」標記 → 不能拍餐後 (要先取消標記)。
  static bool afterBlockedByMissingMark(
    Iterable<MissingAfterMark> marks, {
    required String patientId,
    required String mealId,
    required String timeSlotId,
    required DateTime day,
  }) => marks.any(
    (m) => m.matches(
      patientId: patientId,
      mealId: mealId,
      timeSlotId: timeSlotId,
      day: day,
    ),
  );

  Future<List<MissingAfterMark>> missingAfterMarksFor(
    String bedId,
    DateTime day,
  ) => _services.records.missingAfterMarksForBed(bedId, day);

  /// [bed] 的住民在 [day] (預設今天) 這一餐是不是標記了缺餐後 → 不能拍餐後。
  Future<bool> afterBlockedByMark({
    required BedData bed,
    required MealData? meal,
    required TimeSlot slot,
    DateTime? day,
  }) async {
    final patientId = bed.patientId;
    if (patientId == null) return false;
    final d = day ?? DateTime.now();
    return afterBlockedByMissingMark(
      await missingAfterMarksFor(bed.bedId, d),
      patientId: patientId,
      mealId: meal?.mealId ?? '',
      timeSlotId: slot.timeSlotId,
      day: d,
    );
  }

  /// 把 [before] 那一餐標記成缺餐後;沒有餐前或已有餐後時丟出錯誤。
  Future<MissingAfterMark> markMissingAfter(LocalMealRecord before) =>
      _services.records.markMissingAfter(before);

  Future<void> unmarkMissingAfter(MissingAfterMark mark) =>
      _services.records.unmarkMissingAfter(mark);

  Future<void> retry(LocalMealRecord record) async {
    await _services.records.retry(
      record,
      _services.storage.deviceConfig.deviceId,
    );
    await _services.sync.refreshStatus();
    unawaited(_services.sync.processQueue());
  }

  String errorMessage(Object e) => _services.errors.userMessage(e);

  @override
  void dispose() {
    _disposed = true;
    _sub?.cancel();
    super.dispose();
  }
}
