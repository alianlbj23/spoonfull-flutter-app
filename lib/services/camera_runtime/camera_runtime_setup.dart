import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../config/app_constants.dart';
import '../../core/utils/logger.dart';
import '../../data/models/hardware_config.dart';
import '../connectivity_service.dart';
import '../hardware/camera_service.dart';
import 'camera_runtime_plan.dart';
import 'camera_runtime_service.dart';

enum CameraSetupPhase {
  /// 檢查中 (通常不到 1 秒)。
  checking,

  /// 全螢幕安裝中 (看 [CameraRuntimeSetup.progress])。
  installing,

  /// 沒網路,網路恢復或過一段時間會自動再試。
  waitingForNetwork,

  /// 失敗且不會自動重試,等使用者按「重試」或「先進入 App」。
  failed,

  /// 裝好了,等使用者把相機插上。
  detecting,

  /// 偵測到相機,稍後自動進 App。
  cameraFound,

  /// 系統太舊不能裝,等使用者按「進入 App」。
  unsupported,

  /// 進 App。
  done,
}

/// App 啟動時的相機元件流程 (設計文件 §7.3):檢查 → 需要時全螢幕安裝 (失敗自動重試)
/// → 偵測相機 → 進 App。任何時候按「先進入 App」([skip]) 都會立刻結束,之後的結果一律不理。
class CameraRuntimeSetup extends ChangeNotifier {
  CameraRuntimeSetup({
    required this.installer,
    required this.connectivity,
    required this.source,
    required this.probe,
    this.systemProbe,
    this.retryInterval = AppConstants.cameraRuntimeRetryInterval,
    this.probeInterval = AppConstants.cameraRuntimeProbeInterval,
    this.notFoundHintAfter = AppConstants.cameraRuntimeNotFoundHintAfter,
    this.foundContinueAfter = AppConstants.cameraRuntimeFoundContinueAfter,
  });

  final CameraRuntimeInstaller installer;
  final ConnectivityService connectivity;
  final CameraSource source;

  /// 偵測相機 (bridge `--probe`);找不到時丟例外。
  final Future<RealSenseInfo> Function() probe;

  /// 用系統的 python3 偵測相機 (確認換用相機元件時比對用,[CameraRuntimeInstaller.checkSwitch])。
  final Future<RealSenseInfo> Function()? systemProbe;
  final Duration retryInterval;
  final Duration probeInterval;
  final Duration notFoundHintAfter;
  final Duration foundContinueAfter;

  CameraSetupPhase _phase = CameraSetupPhase.checking;
  CameraRuntimeProgress? _progress;
  CameraRuntimeFailure? _lastFailure;
  int? _shortfallBytes;
  bool _showNotFoundHint = false;
  RealSenseInfo? _camera;
  int _checksumFailures = 0;
  bool _disposed = false;

  Timer? _retryTimer;
  StreamSubscription<bool>? _onlineSub;
  Timer? _probeTimer;
  Timer? _hintTimer;
  Timer? _continueTimer;

  CameraSetupPhase get phase => _phase;
  CameraRuntimeProgress? get progress => _progress;

  /// 最近一次失敗的原因;安裝中且為 checksum 時代表「重新下載中」。
  CameraRuntimeFailure? get lastFailure => _lastFailure;
  int? get shortfallBytes => _shortfallBytes;
  bool get showNotFoundHint => _showNotFoundHint;
  RealSenseInfo? get camera => _camera;

  /// 已經進 App (或已 dispose):之後的安裝 / 偵測結果都不理。
  bool get _closed => _disposed || _phase == CameraSetupPhase.done;

  void _set(CameraSetupPhase phase) {
    if (_disposed) return;
    _phase = phase;
    notifyListeners();
  }

  Future<void> start() async {
    final CameraRuntimeAction action;
    try {
      action = await installer.evaluate(source);
    } on Object catch (e) {
      // 檢查本身出錯不能擋住 App:記下來直接進 App,相機照舊用系統的 python3。
      Log.e('camera runtime check failed', e);
      _finish();
      return;
    }
    if (_closed) return;
    switch (action) {
      case CameraRuntimeAction.ready:
        await _checkSwitch();
        if (!_closed) _finish();
      case CameraRuntimeAction.skip:
      case CameraRuntimeAction.useSystemDriver:
        _finish();
      case CameraRuntimeAction.installBackground:
        installer.installInBackground(connectivity);
        _finish();
      case CameraRuntimeAction.unsupported:
        if (installer.takeUnsupportedNotice()) {
          _set(CameraSetupPhase.unsupported);
        } else {
          _finish();
        }
      case CameraRuntimeAction.installBlocking:
        await _install();
    }
  }

  static Future<bool> _finds(Future<RealSenseInfo> Function() probe) async {
    try {
      await probe();
      return true;
    } on Object catch (e) {
      Log.i('camera runtime: probe did not find a camera: $e');
      return false;
    }
  }

  Future<void> _checkSwitch() async {
    final system = systemProbe;
    try {
      await installer.checkSwitch(
        runtimeFinds: () => _finds(probe),
        systemFinds: () async => system != null && await _finds(system),
      );
    } on Object catch (e) {
      // 確認失敗不能擋住 App:記下來照常進 App,下次啟動再確認。
      Log.e('camera runtime switch check failed', e);
    }
  }

  /// 「重試」按鈕。
  Future<void> retry() async {
    if (_closed) return;
    _checksumFailures = 0;
    await _install();
  }

  /// 「先進入 App (相機暫時不能用)」:本次不再裝,進行中的下載也停掉。
  void skip() {
    if (_phase == CameraSetupPhase.installing) installer.cancelInstall();
    _finish();
  }

  /// 「這版系統不支援」畫面的「進入 App」。
  void continueFromNotice() => _finish();

  Future<void> _install() async {
    _cancelRetry();
    _shortfallBytes = null;
    _set(CameraSetupPhase.installing);
    try {
      await installer.install(
        onProgress: (p) {
          if (_closed) return;
          _progress = p;
          notifyListeners();
        },
      );
    } on CameraRuntimeException catch (e) {
      if (!_closed) _onFailure(e);
      return;
    } on Object catch (e) {
      Log.e('camera runtime install failed unexpectedly', e);
      if (!_closed) {
        _onFailure(CameraRuntimeException(CameraRuntimeFailure.other, '$e'));
      }
      return;
    }
    if (_closed) return;
    _checksumFailures = 0;
    _lastFailure = null;
    _startDetecting();
  }

  void _onFailure(CameraRuntimeException e) {
    _lastFailure = e.kind;
    switch (e.kind) {
      case CameraRuntimeFailure.network:
        _set(CameraSetupPhase.waitingForNetwork);
        _onlineSub = connectivity.onStatusChange.listen((online) {
          if (online) unawaited(_install());
        });
        _retryTimer = Timer(retryInterval, () => unawaited(_install()));
      case CameraRuntimeFailure.checksum:
        _checksumFailures++;
        if (_checksumFailures < AppConstants.cameraRuntimeMaxChecksumRetries) {
          unawaited(_install());
        } else {
          _set(CameraSetupPhase.failed);
        }
      case CameraRuntimeFailure.diskSpace:
        _shortfallBytes = e.shortfallBytes;
        _set(CameraSetupPhase.failed);
      case CameraRuntimeFailure.other:
        _set(CameraSetupPhase.failed);
    }
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
    unawaited(_onlineSub?.cancel());
    _onlineSub = null;
  }

  void _startDetecting() {
    _showNotFoundHint = false;
    _set(CameraSetupPhase.detecting);
    _hintTimer = Timer(notFoundHintAfter, () {
      if (_closed || _phase != CameraSetupPhase.detecting) return;
      _showNotFoundHint = true;
      notifyListeners();
    });
    unawaited(_probeOnce());
  }

  Future<void> _probeOnce() async {
    final RealSenseInfo info;
    try {
      info = await probe();
    } on Object catch (e) {
      // 還沒插上是正常的;記一行就好,等下一次。
      Log.i('camera runtime: camera not detected yet: $e');
      if (!_closed) _probeTimer = Timer(probeInterval, _probeOnce);
      return;
    }
    if (_closed) return;
    _hintTimer?.cancel();
    _camera = info;
    _set(CameraSetupPhase.cameraFound);
    _continueTimer = Timer(foundContinueAfter, _finish);
  }

  void _finish() {
    _cancelAll();
    if (_phase != CameraSetupPhase.done) _set(CameraSetupPhase.done);
  }

  void _cancelAll() {
    _cancelRetry();
    _probeTimer?.cancel();
    _hintTimer?.cancel();
    _continueTimer?.cancel();
  }

  @override
  void dispose() {
    _cancelAll();
    _disposed = true;
    super.dispose();
  }
}
