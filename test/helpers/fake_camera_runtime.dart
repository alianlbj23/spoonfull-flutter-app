import 'dart:async';

import 'package:spoonfull_flutter_app/core/errors/app_exception.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_plan.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_service.dart';
import 'package:spoonfull_flutter_app/services/connectivity_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/camera_service.dart';

/// 可以照劇本走的相機元件安裝器 (給 CameraRuntimeSetup 與安裝畫面的測試用)。
class FakeCameraRuntimeInstaller implements CameraRuntimeInstaller {
  FakeCameraRuntimeInstaller({
    this.action = CameraRuntimeAction.ready,
    List<Exception?>? installResults,
    this.unsupportedNoticeAvailable = true,
    this.progress = const [
      CameraRuntimeProgress(CameraRuntimeStage.download, 52000000, 173000000),
    ],
  }) : installResults = installResults ?? [];

  CameraRuntimeAction action;

  /// 每次 install 依序取一個:null = 成功,其他 = 丟出這個例外;用完之後都成功。
  final List<Exception?> installResults;

  /// 設了的話,install 回報進度後等它完成才給結果 (模擬下載中)。
  Completer<void>? gate;

  /// install 時依序回報的進度。
  List<CameraRuntimeProgress> progress;

  bool unsupportedNoticeAvailable;
  int installCalls = 0;
  int backgroundCalls = 0;

  @override
  Future<CameraRuntimeAction> evaluate(CameraSource source) async => action;

  @override
  Future<void> install({
    void Function(CameraRuntimeProgress)? onProgress,
  }) async {
    installCalls++;
    progress.forEach(onProgress ?? (_) {});
    final g = gate;
    if (g != null) await g.future;
    final result = installResults.isEmpty ? null : installResults.removeAt(0);
    if (result != null) throw result;
  }

  @override
  void installInBackground(ConnectivityService connectivity) =>
      backgroundCalls++;

  int cancelCalls = 0;

  @override
  void cancelInstall() => cancelCalls++;

  /// checkSwitch 被呼叫時兩個 probe 的結果。
  final List<({bool runtime, bool system})> switchChecks = [];

  @override
  Future<void> checkSwitch({
    required Future<bool> Function() runtimeFinds,
    required Future<bool> Function() systemFinds,
  }) async => switchChecks.add((
    runtime: await runtimeFinds(),
    system: await systemFinds(),
  ));

  @override
  bool takeUnsupportedNotice() {
    final available = unsupportedNoticeAvailable;
    unsupportedNoticeAvailable = false;
    return available;
  }
}

CameraRuntimeException runtimeFailure(
  CameraRuntimeFailure kind, {
  int? shortfallBytes,
}) => CameraRuntimeException(kind, 'test', shortfallBytes: shortfallBytes);

const fakeCamera = RealSenseInfo(
  serial: '123456789012',
  name: 'Intel RealSense D435f',
  usbType: '3.2',
);

/// 假的 `--probe`:[found] 為 false 時丟 CAMERA_NOT_FOUND。
class FakeProbe {
  bool found = false;
  int calls = 0;

  Future<RealSenseInfo> call() async {
    calls++;
    if (found) return fakeCamera;
    throw const AppException(
      AppErrorType.localValidation,
      'not found',
      code: 'CAMERA_NOT_FOUND',
    );
  }
}
