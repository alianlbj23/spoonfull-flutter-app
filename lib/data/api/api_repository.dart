import 'dart:io';

import 'package:path/path.dart' as p;

import '../../config/app_constants.dart';
import '../../core/errors/app_exception.dart';
import '../../core/utils/logger.dart';
import '../../core/utils/time_utils.dart';
import '../../l10n/l10n.dart';
import '../../services/hardware/capture_meta.dart';
import '../models/api_models.dart';
import '../models/bed_data.dart';
import '../models/meal_data.dart';
import '../models/room_data.dart';
import 'api_client.dart';

/// 後端 API 介面 (規格 4)。
abstract class ApiRepository {
  /// 配對第一步:取得配對碼 (不帶 token)。
  Future<PairingStart> startPairing({
    required String hardwareId,
    required String appVersion,
  });

  /// 配對第二步:每 `interval` 秒問一次管理員核准了沒 (不帶 token)。
  Future<PairingPoll> pollPairing(String deviceCode);

  /// 已配對機台的身分;token 失效時與其他 API 一樣回 401。
  Future<DeviceIdentity> fetchMe();

  Future<RoomsResponse> fetchRooms({String? placeId, int? lastUpdated});

  Future<BedsResponse> fetchBeds({
    String? placeId,
    String? roomId,
    int? lastUpdated,
  });

  Future<MealsResponse> fetchMeals({String? placeId});

  Future<MealRecordResult> uploadMealRecord(MealRecordUpload upload);

  /// 空秤校正 / 每日檢查:server 當場算完回 `ok` / `failed` 與原因。
  Future<CalibrationResult> uploadCalibration(CalibrationUpload upload);

  /// 伺服器是否可連線 (`api/machine/health/`,舊版 server 退回舊做法)。
  Future<bool> ping();

  /// 健康檢查,另外帶回 server 時間供時鐘誤差檢查。
  Future<ServerHealth> checkHealth();
}

class HttpApiRepository implements ApiRepository {
  HttpApiRepository(this._client);

  final ApiClient _client;

  @override
  Future<PairingStart> startPairing({
    required String hardwareId,
    required String appVersion,
  }) async {
    final data = await _client.postJson(AppConstants.pairStartPath, {
      'hardware_id': hardwareId,
      'app_version': appVersion,
    }, authenticated: false);
    return PairingStart.fromJson(data);
  }

  @override
  Future<PairingPoll> pollPairing(String deviceCode) async {
    final data = await _client.postJson(AppConstants.pairPollPath, {
      'device_code': deviceCode,
    }, authenticated: false);
    return PairingPoll.fromJson(data);
  }

  @override
  Future<DeviceIdentity> fetchMe() async =>
      DeviceIdentity.fromJson(await _client.get(AppConstants.mePath));

  @override
  Future<RoomsResponse> fetchRooms({String? placeId, int? lastUpdated}) async {
    final data = await _client.get(
      AppConstants.roomDataPath,
      query: {
        'place_id': ?placeId,
        if (lastUpdated != null) 'last_updated': '$lastUpdated',
      },
    );
    final rooms = _list(data['rooms']).map(RoomData.fromApi).toList();
    return RoomsResponse(rooms, asInt(data['timestamp']) ?? nowUnix());
  }

  @override
  Future<BedsResponse> fetchBeds({
    String? placeId,
    String? roomId,
    int? lastUpdated,
  }) async {
    final data = await _client.get(
      AppConstants.bedDataPath,
      query: {
        'place_id': ?placeId,
        'room_id': ?roomId,
        if (lastUpdated != null) 'last_updated': '$lastUpdated',
      },
    );
    final beds = _list(data['beds']).map(BedData.fromApi).toList();
    return BedsResponse(beds, asInt(data['timestamp']) ?? nowUnix());
  }

  @override
  Future<MealsResponse> fetchMeals({String? placeId}) async {
    final data = await _client.get(
      AppConstants.mealDataPath,
      query: {'place_id': ?placeId},
    );
    final meals = _list(data['meals']).map(MealData.fromApi).toList();
    final slots = _list(data['time_slots']);
    final current = asString(data['current_slot']);
    return MealsResponse(
      meals,
      [for (var i = 0; i < slots.length; i++) TimeSlot.fromApi(slots[i], i)],
      asInt(data['timestamp']) ?? nowUnix(),
      currentSlot: (current == null || current.isEmpty) ? null : current,
    );
  }

  @override
  Future<MealRecordResult> uploadMealRecord(MealRecordUpload upload) async {
    final file = File(upload.imagePath);
    // 照片不見了重試也沒用;其他 I/O 錯誤 (暫時讀不到) 會照常重試。
    if (!await file.exists()) {
      throw AppException(
        AppErrorType.localValidation,
        tr('照片檔案不存在,無法上傳'),
        code: 'IMAGE_MISSING',
      );
    }
    final bytes = await file.readAsBytes();
    final ext = p.extension(upload.imagePath).toLowerCase();
    final fields = Map<String, String>.of(upload.fields);
    final files = [
      UploadPart(
        field: 'image',
        bytes: bytes,
        fileName: p.basename(upload.imagePath),
        mimeType: ext == '.png' ? 'image/png' : 'image/jpeg',
      ),
    ];
    // RealSense:`depth` (原始深度 16-bit PNG 檔) 與 `capture_meta` (JSON 文字),一起送才有用。
    // 有深度的紀錄不送沒有深度的照片:深度檔或 meta 不見 / 壞掉 / 是舊版格式 → 不上傳,
    // 這筆標成失敗、請使用者重拍 (重試也沒用,所以不是可重試的錯誤)。
    final depth = await _depthParts(upload.depthPath, upload.depthMetaPath);
    if (depth != null) {
      files.add(depth.$1);
      fields['capture_meta'] = depth.$2;
    } else if (upload.depthPath != null) {
      Log.e('record ${upload.clientRecordId}: depth unusable, not uploaded');
      throw AppException(
        AppErrorType.localValidation,
        tr('這張照片的深度資料遺失,請重拍'),
        code: 'DEPTH_MISSING',
      );
    }
    final data = await _client.postMultipart(
      AppConstants.mealRecordPath,
      fields: fields,
      files: files,
    );
    final result = MealRecordResult.fromJson(data);
    if (result.duplicate || result.assignmentMismatch || result.bedMismatch) {
      Log.i(
        'record ${upload.clientRecordId} → ${result.recordId}: '
        'duplicate=${result.duplicate} '
        'assignment_mismatch=${result.assignmentMismatch} '
        'bed_mismatch=${result.bedMismatch}',
      );
    }
    return result;
  }

  /// 讀深度檔與 `capture_meta`。meta 必須是 schema 1.x 的 capture_meta
  /// (舊版 App 留在佇列裡的是「對齊到彩色、單位 mm」的舊格式,不能當成原始深度送出)。
  static Future<(UploadPart, String)?> _depthParts(
    String? depthPath,
    String? metaPath,
  ) async {
    if (depthPath == null || metaPath == null) return null;
    final depthFile = File(depthPath), metaFile = File(metaPath);
    if (!await depthFile.exists() || !await metaFile.exists()) return null;
    final meta = await metaFile.readAsString();
    if (!CaptureMeta.isUploadable(meta)) return null;
    return (
      UploadPart(
        field: 'depth',
        bytes: await depthFile.readAsBytes(),
        fileName: p.basename(depthPath),
        mimeType: 'image/png',
      ),
      meta,
    );
  }

  @override
  Future<CalibrationResult> uploadCalibration(CalibrationUpload upload) async {
    final image = File(upload.imagePath);
    final depth = await _depthParts(upload.depthPath, upload.captureMetaPath);
    if (!await image.exists() || depth == null) {
      throw AppException(
        AppErrorType.localValidation,
        tr('校正照片不完整,請重拍'),
        code: 'IMAGE_MISSING',
      );
    }
    final data = await _client.postMultipart(
      AppConstants.calibrationPath,
      fields: {...upload.fields, 'capture_meta': depth.$2},
      files: [
        UploadPart(
          field: 'image',
          bytes: await image.readAsBytes(),
          fileName: p.basename(upload.imagePath),
          mimeType: 'image/png',
        ),
        depth.$1,
      ],
    );
    final result = CalibrationResult.fromJson(data);
    Log.i(
      '${upload.kind.wire} ${upload.clientRecordId} → ${result.calibrationId}: '
      '${result.status}${result.reason == null ? '' : ' (${result.reason})'}',
    );
    return result;
  }

  @override
  Future<bool> ping() => _client.ping();

  @override
  Future<ServerHealth> checkHealth() => _client.checkHealth();

  static List<Map<String, Object?>> _list(Object? value) => value is List
      ? value.whereType<Map>().map((m) => m.cast<String, Object?>()).toList()
      : const [];
}
