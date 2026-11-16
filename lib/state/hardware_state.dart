import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/models/hardware_config.dart';
import '../data/models/scale_calibration.dart';
import '../data/models/weight_reading.dart';
import '../services/app_services.dart';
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
      error = '尚未設定秤';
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

  /// 歸零;即時讀數開著的話先停掉 (序列埠只能有一個讀者),歸零後再開回來。
  Future<void> tareScale() async {
    final wasLive = liveWeightRunning;
    await stopLiveWeight();
    await _guard(() async {
      await _services.hardware.tareScale();
    });
    if (wasLive && error == null) await startLiveWeight();
  }

  /// 儲存秤校正結果 (走同一條硬體設定存檔路徑) 並寫校正紀錄。
  Future<void> saveScaleCalibration(ScaleCalibration cal) async {
    await stopLiveWeight();
    await _services.hardware.saveScaleCalibration(cal);
    notifyListeners();
  }

  Future<void> stopLiveWeight() async {
    final sub = _liveSub;
    _liveSub = null;
    if (sub != null) await ScaleService.cancelReading(sub);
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
