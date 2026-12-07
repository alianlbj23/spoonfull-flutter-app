import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/errors/app_exception.dart';
import '../data/models/api_models.dart';
import '../data/models/hardware_config.dart';
import '../data/models/scale_calibration.dart';
import '../data/models/weight_reading.dart';
import '../l10n/l10n.dart';
import '../services/app_services.dart';
import '../services/calibration_service.dart';
import '../services/hardware/camera_service.dart';
import '../services/hardware/hardware_service.dart';
import '../services/hardware/scale_service.dart';

/// 硬體設定頁的狀態:設定值、測試拍照結果、即時秤重。
class HardwareState extends ChangeNotifier {
  HardwareState(this._services);

  final AppServices _services;

  HardwareConfig get config => _services.hardware.config;
  String get cameraDescription => _services.hardware.camera.description;
  String get scaleDescription => _services.hardware.scale.reader.description;

  bool busy = false;
  String? error;
  CaptureResult? lastTest;

  /// 最近一次「偵測相機」的結果。
  RealSenseInfo? cameraInfo;
  WeightReading? liveReading;
  StreamSubscription<WeightReading>? _liveSub;

  Future<void> save(HardwareConfig next) async {
    await _services.hardware.apply(next);
    await stopLiveWeight();
    notifyListeners();
  }

  /// 偵測 RealSense 相機;結果放在 [cameraInfo],失敗原因放在 [error]。
  Future<void> probeCamera() => _guard(() async {
    cameraInfo = null;
    cameraInfo = await _services.hardware.probeCamera();
  });

  Future<void> testCapture() => _guard(() async {
    lastTest = await _services.hardware.testCapture();
  });

  /// 刪掉上一張測試照片。
  Future<void> discardTest() async {
    final test = lastTest;
    lastTest = null;
    if (test != null) await _services.records.discardImage(test.imagePath);
  }

  String errorMessage(Object e) => _services.errors.userMessage(e);

  Future<void> captureReference() => _guard(() async {
    await _services.hardware.captureReference();
  });

  Future<void> clearReference() => _guard(_services.hardware.clearReference);

  /// 開始顯示即時讀數;再次呼叫會先停止前一次。
  Future<void> startLiveWeight() async {
    await stopLiveWeight();
    error = null;
    liveReading = null;
    if (!_services.hardware.scale.enabled) {
      error = tr('尚未設定秤');
      notifyListeners();
      return;
    }
    _liveSub = _services.hardware.liveWeight().listen(
      (r) {
        liveReading = r;
        notifyListeners();
      },
      onError: (Object e) {
        error = _services.errors.userMessage(e);
        notifyListeners();
      },
    );
    notifyListeners();
  }

  bool get liveWeightRunning => _liveSub != null;

  /// 目前的秤能做秤校正 (序列埠 / TCP)。
  bool get scaleSupportsCalibration =>
      _services.hardware.scale.supportsCalibration;

  /// 秤校正精靈用的秤 (原始值串流)。
  ScaleService get scale => _services.hardware.scale;

  /// 歸零;先停掉即時讀數 (序列埠只能有一個讀者)。失敗原因放在 [error]。
  Future<void> tareScale() async {
    await stopLiveWeight();
    await _guard(() async {
      await _services.hardware.tareScale();
    });
  }

  /// 儲存秤校正結果 (走同一條硬體設定存檔路徑) 並寫校正紀錄。
  /// [operator] (可不填) 寫進校正紀錄,並記成下次預填的名字。
  Future<void> saveScaleCalibration(
    ScaleCalibration cal, {
    String operator = '',
  }) async {
    await stopLiveWeight();
    await _services.hardware.saveScaleCalibration(cal, operator: operator);
    await _rememberOperator(operator);
    notifyListeners();
  }

  /// 上次做校正 / 每日檢查 / 秤校正的人填的名字 (預填用;沒填過為空字串)。
  String get lastOperator => _services.storage.calibrationOperator;

  /// 清空也照記:換人之後不會把上一個人的名字寫進紀錄。
  Future<void> _rememberOperator(String operator) async {
    final name = operator.trim();
    if (name != lastOperator) {
      await _services.storage.saveCalibrationOperator(name);
    }
  }

  Future<void> stopLiveWeight() async {
    final sub = _liveSub;
    _liveSub = null;
    if (sub != null) await ScaleService.cancelReading(sub);
  }

  // ---------------- 空秤校正與每日檢查 (PDF 3-4、每天開機檢查) ----------------

  /// 這台機器有深度相機,才有空秤校正與每日檢查。
  bool get calibrationApplicable => _services.calibration.applicable;

  /// 今天還沒有合格的每日檢查 (病房列表的提醒用)。
  bool get dailyCheckDue => _services.calibration.dailyCheckDue;

  /// 拍攝時發現相機或秤盤被移動過,還沒重做空秤校正 (病房列表的提醒用)。
  bool get recalibrationNeeded => _services.calibration.recalibrationNeeded;

  CalibrationRecord? get lastCalibration =>
      _services.calibration.lastCalibration;
  CalibrationRecord? get lastDailyCheck => _services.calibration.lastDailyCheck;

  /// 還要暖機多久 (PDF 3-1:通電 15 分鐘後再做)。
  Duration get warmupRemaining => _services.calibration.warmupRemaining;

  /// 這台的秤能歸零 (序列埠 / TCP 且已做過秤校正)。
  bool get scaleCanTare => scaleSupportsCalibration && config.scale.calibrated;

  /// 拍空秤盤前先歸零 (PDF:秤盤清空、歸零)。盡力而為:
  /// 回傳失敗原因給畫面當備註,成功為 null;不會往外丟、也不動 [error]。
  /// 呼叫前先確認 [scaleCanTare]。
  Future<String?> tareForCalibration() async {
    await stopLiveWeight();
    try {
      await _services.hardware.tareScale();
      return null;
    } on Object catch (e) {
      return _services.errors.userMessage(e);
    } finally {
      notifyListeners();
    }
  }

  /// 每次開 App 都要先確認世界座標能用才能開始使用
  /// ([CalibrationService.startupCalibrationDue])。
  bool get startupCalibrationDue => _services.calibration.startupCalibrationDue;

  Future<StartupPlaneCheck>? _startupCheck;

  /// 歡迎畫面一出來就先在背景比對秤盤標記 ([CalibrationService.checkStartupPlane]),
  /// 使用者按「開始使用」時多半已經比完,不用再等相機。重複呼叫沒有作用。
  void prewarmStartupCheck() {
    if (!startupCalibrationDue || _startupCheck != null) return;
    _startupCheck = _runStartupCheck();
  }

  /// 開 App 的比對結果:沒偏移就放行,否則回傳要校正的原因。
  /// 背景那次 ([prewarmStartupCheck]) 還在跑就等它;它比不出來 (例如當時標記被擋住)
  /// 就再拍一次,以按下去這一刻的秤盤為準。
  Future<StartupPlaneCheck> checkStartupPlane() async {
    final warm = _startupCheck;
    if (warm != null) {
      final result = await warm;
      _startupCheck = null;
      // 比不出來才重拍;已經確定偏移 / 沒有校正的,再拍一次結論也一樣。
      if (result.verdict != StartupPlaneVerdict.unknown) return result;
    }
    return _runStartupCheck();
  }

  Future<StartupPlaneCheck> _runStartupCheck() async {
    try {
      return await _services.calibration.checkStartupPlane();
    } finally {
      notifyListeners();
    }
  }

  /// 相機能即時預覽 (開機校正用它確認 4 個標記都看得到)。
  bool get previewSupported => _services.hardware.previewSupported;

  /// 開預覽串流;用完要 [CameraPreview.close]。
  CameraPreview openPreview() => _services.hardware.openPreview();

  /// 拍空秤盤並上傳。server 判定不合格是正常回傳 (看 [CalibrationRecord.ok]);
  /// 相機、網路的錯誤往外丟,畫面用 [calibrationErrorMessage] 顯示。
  ///
  /// [operator] 與 [environment] (都可不填) 只寫進本機紀錄;名字記成下次預填。
  Future<CalibrationRecord> runCalibration(
    CalibrationKind kind, {
    String operator = '',
    CalibrationEnvironment environment = CalibrationEnvironment.none,
  }) async {
    try {
      await _rememberOperator(operator);
      return await _services.calibration.run(
        kind,
        operator: operator,
        environment: environment,
      );
    } finally {
      // 上次結果與「今天做過了沒」變了:設定頁與病房列表的提醒要更新。
      notifyListeners();
    }
  }

  /// 每日檢查;發現空秤校正不能用了會自動接著重做空秤校正
  /// ([CalibrationService.runDailyCheck])。[onRecalibrating] 在開始自動校正時呼叫。
  Future<DailyCheckRun> runDailyCheck({
    String operator = '',
    CalibrationEnvironment environment = CalibrationEnvironment.none,
    void Function()? onRecalibrating,
  }) async {
    try {
      await _rememberOperator(operator);
      return await _services.calibration.runDailyCheck(
        operator: operator,
        environment: environment,
        onRecalibrating: onRecalibrating,
      );
    } finally {
      notifyListeners();
    }
  }

  /// 校正 / 每日檢查失敗的提示。離線時通用訊息說「稍後會同步」,
  /// 但這個步驟不進離線佇列,所以改用校正自己的說明。
  String calibrationErrorMessage(Object e) {
    if (e is AppException && e.type == AppErrorType.network) {
      return CalibrationService.offlineMessage;
    }
    return _services.errors.userMessage(e);
  }

  Future<void> _guard(Future<void> Function() op) async {
    busy = true;
    error = null;
    notifyListeners();
    try {
      await op();
    } on Object catch (e) {
      error = _services.errors.userMessage(e);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _liveSub?.cancel();
    super.dispose();
  }
}
