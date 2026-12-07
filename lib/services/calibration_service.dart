import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../config/app_constants.dart';
import '../core/errors/app_exception.dart';
import '../core/utils/logger.dart';
import '../core/utils/time_utils.dart';
import '../data/api/api_repository.dart';
import '../data/models/api_models.dart';
import '../l10n/l10n.dart';
import 'calibration_log.dart';
import 'connectivity_service.dart';
import 'hardware/hardware_service.dart';
import 'hardware/plane_drift.dart';
import 'local_storage_service.dart';

/// 當天的溫濕度 (每天開機檢查要記;機台沒有感測器,由操作的人輸入,都可不填)。
///
/// 只留在本機 (校正紀錄與上次結果),不上傳:server 的校正 API 沒有這些欄位。
class CalibrationEnvironment {
  const CalibrationEnvironment({this.temperatureC, this.humidityPct});

  static const none = CalibrationEnvironment();

  /// 合理範圍 (寬鬆檢查,只擋打錯的數字)。
  static const minTemperatureC = -10.0;
  static const maxTemperatureC = 60.0;
  static const minHumidityPct = 0.0;
  static const maxHumidityPct = 100.0;

  final double? temperatureC;
  final double? humidityPct;

  bool get isEmpty => temperatureC == null && humidityPct == null;

  /// 給畫面顯示,例如 `23.1 °C · 55 %`;都沒填為空字串。
  String get label => [
    if (temperatureC != null) '${_trim(temperatureC!)} °C',
    if (humidityPct != null) '${_trim(humidityPct!)} %',
  ].join(' · ');

  /// 只放有填的欄位。
  Map<String, Object?> toJson() => {
    'temperature_c': ?temperatureC,
    'humidity_pct': ?humidityPct,
  };

  static CalibrationEnvironment parse(Object? json) {
    if (json is! Map) return none;
    double? number(Object? v) => v is num && v.isFinite ? v.toDouble() : null;
    return CalibrationEnvironment(
      temperatureC: number(json['temperature_c']),
      humidityPct: number(json['humidity_pct']),
    );
  }

  /// 解析輸入框的文字:空白 → `(null, null)`;不是數字或超出 [min]..[max] →
  /// `(null, 錯誤訊息)`。[name]、[unit] 用在訊息裡。
  static (double?, String?) parseInput(
    String text, {
    required String name,
    required String unit,
    required double min,
    required double max,
  }) {
    final t = text.trim();
    if (t.isEmpty) return (null, null);
    final v = double.tryParse(t);
    if (v == null || !v.isFinite) {
      return (null, tr('{name}請輸入數字 (可不填)', {'name': name}));
    }
    if (v < min || v > max) {
      return (
        null,
        tr('{name}要在 {min} 到 {max} {unit} 之間', {
          'name': name,
          'min': _trim(min),
          'max': _trim(max),
          'unit': unit,
        }),
      );
    }
    return (v, null);
  }

  static String _trim(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
}

/// 一次空秤校正 / 每日檢查的結果 (存在偏好設定裡,給畫面顯示)。
class CalibrationRecord {
  const CalibrationRecord({
    required this.kind,
    required this.at,
    required this.result,
    this.cameraSerial,
    this.operator = '',
    this.environment = CalibrationEnvironment.none,
  });

  final CalibrationKind kind;
  final DateTime at;
  final CalibrationResult result;
  final String? cameraSerial;

  /// 做這次校正 / 檢查的人 (沒填為空字串)。
  final String operator;
  final CalibrationEnvironment environment;

  /// 操作人員與溫濕度合成一行,例如 `操作人員 王小明 · 23.1 °C · 55 %`;都沒填為空字串。
  String get attribution => [
    if (operator.isNotEmpty) tr('操作人員 {name}', {'name': operator}),
    if (!environment.isEmpty) environment.label,
  ].join(' · ');

  bool get ok => result.ok;

  /// 給操作的人看的一句話 (server 的 `status` + `reason`)。
  String get message => CalibrationService.describe(kind, result);

  Map<String, Object?> toJson() => {
    'kind': kind.wire,
    'at': at.toIso8601String(),
    'camera_serial': cameraSerial,
    ...result.toJson(),
    if (operator.isNotEmpty) 'operator': operator,
    if (!environment.isEmpty) 'environment': environment.toJson(),
  };

  static CalibrationRecord? tryParse(Object? json) {
    if (json is! Map) return null;
    final at = DateTime.tryParse(json['at'] as String? ?? '');
    if (at == null) return null;
    return CalibrationRecord(
      kind: CalibrationKind.parse(json['kind'] as String?),
      at: at,
      result: CalibrationResult.fromJson(json.cast<String, Object?>()),
      cameraSerial: json['camera_serial'] as String?,
      operator: json['operator'] is String ? json['operator'] as String : '',
      environment: CalibrationEnvironment.parse(json['environment']),
    );
  }
}

/// [CalibrationService.runDailyCheck] 的結果:每日檢查本身,或它觸發的自動空秤校正。
class DailyCheckRun {
  const DailyCheckRun(
    this.record, {
    this.recalibrated = false,
    this.dailyCheck,
    this.drift = PlaneDrift.unknown,
  });

  /// 要顯示的結果:沒有自動校正時是每日檢查,有的話是那次空秤校正。
  final CalibrationRecord record;

  /// 這次有自動重做空秤校正。
  final bool recalibrated;

  /// 觸發自動校正的那次每日檢查 (server 判定);機台自己發現平面動過時沒上傳,為 null。
  final CalibrationRecord? dailyCheck;

  /// 機台比對標記的結果。
  final PlaneDrift drift;

  /// 給操作的人看的一句話;有自動校正時把原因和校正結果合在一起。
  String get message {
    if (!recalibrated) return record.message;
    // 每種原因 × 合格與否各一整句 (翻譯要整句,不能用片段拼)。
    final reason = dailyCheck?.result.reason;
    if (record.ok) {
      return switch (reason) {
        'no_calibration' => tr('這台機器還沒有合格的空秤校正,已自動做空秤校正:合格'),
        'plate_height' => tr('每日檢查發現空秤盤的高度偏離校正值,已自動重新校正:合格'),
        'marker_shift' => tr('每日檢查發現相機或秤盤被移動過,已自動重新校正:合格'),
        _ => tr('每日檢查發現相機或秤盤被移動過 ({drift}),已自動重新校正:合格', {
          'drift': drift.summary,
        }),
      };
    }
    final msg = record.message;
    return switch (reason) {
      'no_calibration' => tr('這台機器還沒有合格的空秤校正,已自動做空秤校正但不合格:{msg}', {'msg': msg}),
      'plate_height' => tr('每日檢查發現空秤盤的高度偏離校正值,已自動重新校正但不合格:{msg}', {'msg': msg}),
      'marker_shift' => tr('每日檢查發現相機或秤盤被移動過,已自動重新校正但不合格:{msg}', {'msg': msg}),
      _ => tr('每日檢查發現相機或秤盤被移動過 ({drift}),已自動重新校正但不合格:{msg}', {
        'drift': drift.summary,
        'msg': msg,
      }),
    };
  }
}

/// [CalibrationService.checkStartupPlane] 的判定。
enum StartupPlaneVerdict {
  /// 和上次合格的空秤校正一樣,可以直接開始使用。
  same,

  /// 相機或秤盤被移動過。
  moved,

  /// 這台機器還沒有合格的空秤校正 (或沒有可比對的參考標記)。
  noCalibration,

  /// 比不出來 (標記被擋住、相機不回報標記、拍攝失敗)。
  unknown,
}

/// 開 App 時的比對結果:[ok] 就放行,否則要先重做空秤校正。
class StartupPlaneCheck {
  const StartupPlaneCheck(this.verdict, {this.drift = PlaneDrift.unknown});

  static const passed = StartupPlaneCheck(StartupPlaneVerdict.same);

  final StartupPlaneVerdict verdict;
  final PlaneDrift drift;

  bool get ok => verdict == StartupPlaneVerdict.same;

  /// 給操作的人看:為什麼要重新校正。
  String get message => switch (verdict) {
    StartupPlaneVerdict.same => '',
    StartupPlaneVerdict.moved when drift.moved => tr(
      '相機或秤盤和上次校正時的位置不一樣 ({drift}),要重新校正。',
      {'drift': drift.summary},
    ),
    StartupPlaneVerdict.moved => tr('相機或秤盤被移動過,要重新校正。'),
    StartupPlaneVerdict.noCalibration => tr('這台機器還沒有合格的空秤校正,要先校正。'),
    StartupPlaneVerdict.unknown => tr('無法確認相機和秤盤的位置和上次校正時一樣,要重新校正。'),
  };
}

/// 空秤校正與每日檢查 (《RealSense 便當攝食量測實驗流程》3-4、U2):
/// 機台只拍空秤盤 (RGB + 原始深度中位數 + capture_meta) 上傳,世界座標由 server 計算與保管,
/// server 當場回合格 / 不合格,這裡把結果顯示給操作的人並寫進本機校正紀錄。
///
/// 需要連線:結果要當場看,所以不進離線佇列,失敗就請操作的人再按一次。
class CalibrationService {
  CalibrationService({
    required this._api,
    required this._hardware,
    required this._storage,
    this._connectivity,
    DateTime Function()? clock,
    Duration? Function()? uptime,
  }) : _now = clock ?? DateTime.now,
       _uptime = uptime ?? HardwareService.systemUptime;

  final ApiRepository _api;
  final HardwareService _hardware;
  final LocalStorageService _storage;
  final ConnectivityService? _connectivity;
  final DateTime Function() _now;
  final Duration? Function() _uptime;

  static const _lastCalibration = 'last_calibration';
  static const _lastDailyCheck = 'last_daily_check';

  /// 相機與秤通電後要暖機這麼久,讀值才不會漂 (PDF 3-1)。
  static const warmup = Duration(minutes: 15);

  /// 最近一次空秤校正 (不論合格與否);沒做過為 null。
  CalibrationRecord? get lastCalibration =>
      CalibrationRecord.tryParse(_storage.calibrationStatus[_lastCalibration]);

  /// 最近一次每日檢查。
  CalibrationRecord? get lastDailyCheck =>
      CalibrationRecord.tryParse(_storage.calibrationStatus[_lastDailyCheck]);

  /// 這台機器有用 RealSense 拍深度 (沒有深度就沒有空秤校正與每日檢查這回事)。
  bool get applicable => _hardware.capturesDepth;

  /// 今天 (本機日期) 已經有一次合格的每日檢查或空秤校正。
  bool get checkedToday {
    final today = _now();
    bool isToday(CalibrationRecord? r) =>
        r != null &&
        r.ok &&
        r.at.year == today.year &&
        r.at.month == today.month &&
        r.at.day == today.day;
    return isToday(lastDailyCheck) || isToday(lastCalibration);
  }

  /// 這次開 App 已經確認過世界座標能用:開機比對沒有偏移,或做了一次合格的空秤校正
  /// (只記在記憶體,App 重開就要重新確認)。
  bool _calibratedThisSession = false;

  /// 開始使用前還要確認世界座標能不能用 ([checkStartupPlane]):每次開 App 一次,
  /// 確認過才能進病房列表。沒有深度相機的機台不適用。
  bool get startupCalibrationDue => applicable && !_calibratedThisSession;

  /// 測試用:當作這次開 App 已經確認過 (不經過開機比對與校正就進病房列表);
  /// 傳 false 則當作 App 剛重開。
  @visibleForTesting
  void markCalibratedThisSession([bool done = true]) =>
      _calibratedThisSession = done;

  /// 開 App 時拍一張,把秤盤的 ArUco 標記和上次合格的空秤校正比 ([PlaneDrift]):
  /// 沒有偏移就放行 (之後 [startupCalibrationDue] 為 false),否則回傳要重做空秤校正的
  /// 原因。只在機台上比對,不上傳、不需要連線。
  ///
  /// 放行的條件:這張 4 個標記都偵測到、每個的畫面位置都沒超過門檻,而且至少
  /// [startupMarkersRequired] 個有深度可比、深度也沒超過門檻。(靠近畫面邊緣的標記
  /// 常常量不到深度,所以深度不要求 4 個都有。)
  ///
  /// 其他都算「要校正」:沒有合格的校正或沒有參考標記、之前已經記下要重新校正、
  /// 有標記沒偵測到 (被擋住、相機不回報標記)、位置或深度超過門檻、拍攝失敗。
  Future<StartupPlaneCheck> checkStartupPlane() async {
    if (!startupCalibrationDue) return StartupPlaneCheck.passed;
    final reference = planeReference;
    if (lastCalibration?.ok != true || reference == null) {
      return const StartupPlaneCheck(StartupPlaneVerdict.noCalibration);
    }
    if (recalibrationNeeded) {
      return const StartupPlaneCheck(StartupPlaneVerdict.moved);
    }
    final CaptureResult capture;
    try {
      capture = await _hardware.captureForCalibration(
        frames: AppConstants.startupCheckFrames,
      );
    } on Object catch (e) {
      Log.e('startup plane check', e);
      return const StartupPlaneCheck(StartupPlaneVerdict.unknown);
    }
    await HardwareService.discardCapture(capture.imagePath);
    final drift = capture.planeDrift;
    final shift = _maxPixelShift(reference, capture.markers);
    Log.i(
      'startup plane check: $drift, all markers shift='
      '${shift?.toStringAsFixed(1) ?? 'n/a'}px',
    );
    final shifted =
        shift != null && shift - AppConstants.planeDriftMaxShiftPx > 1e-9;
    if (drift.moved || shifted) {
      await _storage.saveRecalibrationNeeded(true);
      return StartupPlaneCheck(
        StartupPlaneVerdict.moved,
        // 只有沒深度的那個標記位移時 drift 本身是 same:原因就不附數字。
        drift: drift.moved ? drift : PlaneDrift.unknown,
      );
    }
    if (shift == null ||
        drift.verdict != PlaneVerdict.same ||
        drift.compared < startupMarkersRequired) {
      return StartupPlaneCheck(StartupPlaneVerdict.unknown, drift: drift);
    }
    _calibratedThisSession = true;
    return StartupPlaneCheck(StartupPlaneVerdict.same, drift: drift);
  }

  /// 開機比對至少要這麼多個標記有深度可比 (3 個點才看得出秤盤有沒有傾斜)。
  static const startupMarkersRequired = 3;

  /// 4 個標記 (ID 0–3) 在畫面上的最大位移 (px);參考或這張少了任何一個回 null。
  static double? _maxPixelShift(
    List<PlaneMarker> reference,
    List<PlaneMarker>? current,
  ) {
    if (current == null) return null;
    var worst = 0.0;
    for (var id = 0; id <= 3; id++) {
      final ref = reference.where((m) => m.id == id).firstOrNull;
      final cur = current.where((m) => m.id == id).firstOrNull;
      if (ref == null || cur == null) return null;
      final dx = cur.x - ref.x, dy = cur.y - ref.y;
      final d = math.sqrt(dx * dx + dy * dy);
      if (d > worst) worst = d;
    }
    return worst;
  }

  /// 需要提醒操作的人做每日檢查。
  bool get dailyCheckDue => applicable && !checkedToday;

  /// 還要暖機多久;已經夠久或讀不到開機時間時為 [Duration.zero]。
  Duration get warmupRemaining {
    final up = _uptime();
    if (up == null || up >= warmup) return Duration.zero;
    return warmup - up;
  }

  /// 拍攝時發現相機或秤盤被移動過 (或 server 說校正不能用了),還沒重做空秤校正。
  /// 合格的空秤校正會清掉。
  bool get recalibrationNeeded => applicable && _storage.recalibrationNeeded;

  /// 上次合格的空秤校正拍到的標記 (比對平面有沒有動的參考);沒有為 null。
  List<PlaneMarker>? get planeReference =>
      PlaneMarker.parseList(_storage.planeReference);

  /// 用餐紀錄每拍一張都看一次 [CaptureResult.planeDrift]:動過就寫 log 並記下
  /// 「要重做空秤校正」(病房列表會提醒)。不擋上傳;沒有資料 (unknown) 不提醒。
  Future<void> noteMealCapture(CaptureResult capture) async {
    final drift = capture.planeDrift;
    if (!drift.moved) return;
    Log.i('plane moved since the last calibration: $drift');
    if (!_storage.recalibrationNeeded) {
      await _storage.saveRecalibrationNeeded(true);
    }
  }

  /// 拍空秤盤並上傳。相機、網路或 server 的錯誤往外丟;
  /// server 判定不合格**不是**例外,看回傳的 [CalibrationRecord.ok]。
  ///
  /// [operator] 與 [environment] 只寫進本機 (校正紀錄、上次結果),不上傳。
  Future<CalibrationRecord> run(
    CalibrationKind kind, {
    String operator = '',
    CalibrationEnvironment environment = CalibrationEnvironment.none,
  }) async {
    final capture = await _shoot(kind);
    return _submit(kind, capture, operator, environment);
  }

  /// 每日檢查;發現空秤校正不能用了就**自動重做空秤校正** (這時秤盤是空的,不用再問人):
  ///
  /// * 機台自己比對標記 ([CaptureResult.planeDrift]) 發現平面動過 → 這張每日檢查不上傳
  ///   (結果一定是不合格),直接重拍 30 幀做空秤校正;
  /// * server 回 `no_calibration` / `marker_shift` / `plate_height` → 接著做空秤校正。
  ///
  /// 每次呼叫最多自動校正一次;自動校正不合格就把它的結果回傳,不再重試。
  /// 秤盤有東西、標記被擋住等 (秤盤不是能校正的狀態) 不會觸發。
  /// [onRecalibrating] 在開始自動校正時呼叫 (畫面換提示文字)。
  Future<DailyCheckRun> runDailyCheck({
    String operator = '',
    CalibrationEnvironment environment = CalibrationEnvironment.none,
    void Function()? onRecalibrating,
  }) async {
    final capture = await _shoot(CalibrationKind.dailyCheck);
    final drift = capture.planeDrift;
    CalibrationRecord? check;
    if (drift.moved) {
      Log.i('daily check: plane moved ($drift) → automatic calibration');
      await HardwareService.discardCapture(capture.imagePath);
      await _storage.saveRecalibrationNeeded(true);
    } else {
      check = await _submit(
        CalibrationKind.dailyCheck,
        capture,
        operator,
        environment,
      );
      if (!needsRecalibration(check.result)) {
        return DailyCheckRun(check, drift: drift);
      }
      Log.i('daily check: ${check.result.reason} → automatic calibration');
    }
    onRecalibrating?.call();
    final record = await run(
      CalibrationKind.calibration,
      operator: operator,
      environment: environment,
    );
    return DailyCheckRun(
      record,
      recalibrated: true,
      dailyCheck: check,
      drift: drift,
    );
  }

  Future<CaptureResult> _shoot(CalibrationKind kind) async {
    // 結果要 server 當場算:離線時直接說明,不用白拍一次再等逾時。
    final connectivity = _connectivity;
    if (connectivity != null && !await connectivity.isOnline()) throw offline;
    return _hardware.captureForCalibration(
      frames: kind == CalibrationKind.calibration
          ? AppConstants.calibrationDepthFrames
          : AppConstants.mealDepthFrames,
    );
  }

  Future<CalibrationRecord> _submit(
    CalibrationKind kind,
    CaptureResult capture,
    String operator,
    CalibrationEnvironment environment,
  ) async {
    final at = capture.capturedAt ?? _now();
    try {
      final result = await _api.uploadCalibration(
        CalibrationUpload(
          kind: kind,
          imagePath: capture.imagePath,
          depthPath: capture.depthPath!,
          captureMetaPath: capture.depthMetaPath!,
          deviceId: _storage.deviceConfig.deviceId,
          captureTime: toUnix(at),
          clientRecordId: const Uuid().v4(),
        ),
      );
      final record = CalibrationRecord(
        kind: kind,
        at: at,
        result: result,
        cameraSerial: capture.cameraSerial,
        operator: operator.trim(),
        environment: environment,
      );
      await _remember(record, capture.markers);
      return record;
    } finally {
      // 原始檔由 server 保存;機台不留 (下次要重拍)。
      await HardwareService.discardCapture(capture.imagePath);
    }
  }

  Future<void> _remember(
    CalibrationRecord record,
    List<PlaneMarker>? markers,
  ) async {
    await _storage.saveCalibrationStatus({
      ..._storage.calibrationStatus,
      record.kind == CalibrationKind.calibration
          ? _lastCalibration
          : _lastDailyCheck: record
          .toJson(),
    });
    if (record.kind == CalibrationKind.calibration && record.ok) {
      _calibratedThisSession = true;
      // 新的世界座標:這張的標記就是之後比對的參考 (bridge 沒給就清掉舊的,不拿舊參考比)。
      await _storage.savePlaneReference(
        markers == null ? null : [for (final m in markers) m.toJson()],
      );
      await _storage.saveRecalibrationNeeded(false);
    } else if (needsRecalibration(record.result)) {
      await _storage.saveRecalibrationNeeded(true);
    }
    try {
      await _hardware.calibrationLog.append(
        CalibrationLogEntry(
          at: record.at,
          item: record.kind == CalibrationKind.calibration
              ? 'world_calibration'
              : 'daily_check',
          cameraSerial: record.cameraSerial ?? '',
          result: {
            ...record.result.toJson(),
            if (!record.environment.isEmpty)
              'environment': record.environment.toJson(),
          },
          operator: record.operator,
        ),
      );
    } on Object catch (e) {
      Log.e('calibration log', e);
    }
  }

  /// 把 server 的結果翻成給操作的人看的一句話。
  static String describe(CalibrationKind kind, CalibrationResult result) {
    if (result.ok) {
      return kind == CalibrationKind.calibration
          ? tr('空秤校正合格,世界座標已建立')
          : tr('每日檢查合格,可以開始拍攝');
    }
    return switch (result.reason) {
      'markers_missing' => tr('有 ArUco 標記沒被拍到 (要 4 個都看得到)。請把手和雜物移開、擦乾淨標記後重拍'),
      'too_few_points' => tr('秤盤量到的深度點太少。請清空秤盤、確認相機高度與照明後重拍'),
      'marker_order_wrong' => tr(
        'ArUco 標記貼錯位置。俯視時 ID 0 左前、1 右前、2 右後、3 左後,貼好後重拍',
      ),
      'plane_quality' => tr('秤盤平面量得不夠平整。請清空秤盤、確認秤盤沒有反光或翹起後重拍'),
      'no_calibration' => tr('這台機器還沒有合格的空秤校正,請先做空秤校正'),
      'marker_shift' => tr('相機或秤盤被移動過,請重做空秤校正'),
      'plate_height' => tr('空秤盤的高度偏離校正值,相機或秤盤可能被碰到,請重做空秤校正'),
      'plate_not_empty' => tr('秤盤上有東西,請清空秤盤重拍'),
      final String reason => tr('不合格 ({reason}),請清空秤盤重拍', {'reason': reason}),
      null => tr('不合格,請清空秤盤重拍'),
    };
  }

  /// 不合格時建議操作的人做什麼:重做空秤校正,或清空秤盤重拍。
  static bool needsRecalibration(CalibrationResult result) =>
      !result.ok &&
      const {
        'no_calibration',
        'marker_shift',
        'plate_height',
      }.contains(result.reason);

  /// 這次校正需要連線;離線時直接說明,不用等逾時。
  ///
  /// 這是 const (呼叫端用同一個實例比對),訊息固定是中文原文;
  /// 給畫面顯示請用 [offlineMessage] (會跟著介面語言翻譯)。
  static const offline = AppException(
    AppErrorType.network,
    '空秤校正與每日檢查需要連線到伺服器 (結果由伺服器當場計算),請確認網路後再試一次',
    code: 'CALIBRATION_OFFLINE',
  );

  /// [offline] 的訊息,翻成目前的介面語言 (原文要和 [offline] 的一樣)。
  static String get offlineMessage =>
      tr('空秤校正與每日檢查需要連線到伺服器 (結果由伺服器當場計算),請確認網路後再試一次');
}
