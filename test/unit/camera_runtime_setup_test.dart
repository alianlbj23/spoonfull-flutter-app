import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_plan.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_service.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_setup.dart';
import 'package:spoonfull_flutter_app/services/connectivity_service.dart';

import '../helpers/fake_camera_runtime.dart';

void main() {
  late FakeCameraRuntimeInstaller installer;
  late FakeConnectivityService connectivity;
  late FakeProbe probe;

  CameraRuntimeSetup setup() => CameraRuntimeSetup(
    installer: installer,
    connectivity: connectivity,
    source: CameraSource.realsense,
    probe: probe.call,
    retryInterval: const Duration(seconds: 30),
    probeInterval: const Duration(seconds: 2),
    notFoundHintAfter: const Duration(seconds: 30),
    foundContinueAfter: const Duration(seconds: 2),
  );

  setUp(() {
    installer = FakeCameraRuntimeInstaller();
    connectivity = FakeConnectivityService();
    probe = FakeProbe();
  });

  /// 在 fakeAsync 裡建立並啟動。
  CameraRuntimeSetup started(FakeAsync async) {
    final s = setup();
    s.start();
    async.flushMicrotasks();
    return s;
  }

  test('ready → done without install', () {
    fakeAsync((async) {
      final s = started(async);
      expect(s.phase, CameraSetupPhase.done);
      expect(installer.installCalls, 0);
      s.dispose();
    });
  });

  test('ready → camera switch is checked with both probes before done', () {
    fakeAsync((async) {
      probe.found = false;
      final s = CameraRuntimeSetup(
        installer: installer,
        connectivity: connectivity,
        source: CameraSource.realsense,
        probe: probe.call,
        systemProbe: () async => fakeCamera,
      );
      s.start();
      async.flushMicrotasks();
      expect(installer.switchChecks, [(runtime: false, system: true)]);
      expect(s.phase, CameraSetupPhase.done);
      s.dispose();
    });
  });

  test('useSystemDriver and skip → done', () {
    fakeAsync((async) {
      for (final a in [
        CameraRuntimeAction.useSystemDriver,
        CameraRuntimeAction.skip,
      ]) {
        installer.action = a;
        final s = started(async);
        expect(s.phase, CameraSetupPhase.done, reason: a.name);
        s.dispose();
      }
      expect(installer.installCalls, 0);
    });
  });

  test('installBackground → background started, done', () {
    fakeAsync((async) {
      installer.action = CameraRuntimeAction.installBackground;
      final s = started(async);
      expect(s.phase, CameraSetupPhase.done);
      expect(installer.backgroundCalls, 1);
      expect(installer.installCalls, 0);
      s.dispose();
    });
  });

  test('unsupported shows notice once; continueFromNotice → done', () {
    fakeAsync((async) {
      installer.action = CameraRuntimeAction.unsupported;
      final s = started(async);
      expect(s.phase, CameraSetupPhase.unsupported);
      s.continueFromNotice();
      expect(s.phase, CameraSetupPhase.done);
      s.dispose();

      final again = started(async);
      expect(again.phase, CameraSetupPhase.done);
      again.dispose();
    });
  });

  test('blocking install success → installing → detecting → cameraFound → done after 2 s', () {
    fakeAsync((async) {
      installer.action = CameraRuntimeAction.installBlocking;
      installer.gate = Completer();
      final s = setup();
      final phases = <CameraSetupPhase>[];
      s.addListener(() => phases.add(s.phase));
      s.start();
      async.flushMicrotasks();
      expect(s.phase, CameraSetupPhase.installing);
      expect(s.progress?.received, 52000000);
      expect(s.progress?.total, 173000000);

      probe.found = true;
      installer.gate!.complete();
      async.flushMicrotasks();
      expect(
        phases,
        containsAllInOrder([
          CameraSetupPhase.installing,
          CameraSetupPhase.detecting,
          CameraSetupPhase.cameraFound,
        ]),
      );
      expect(s.camera?.serial, fakeCamera.serial);

      async.elapse(const Duration(milliseconds: 1900));
      expect(s.phase, CameraSetupPhase.cameraFound);
      async.elapse(const Duration(milliseconds: 200));
      expect(s.phase, CameraSetupPhase.done);
      s.dispose();
    });
  });

  test('camera not found → hint after 30 s → found later → cameraFound', () {
    fakeAsync((async) {
      installer.action = CameraRuntimeAction.installBlocking;
      final s = started(async);
      expect(s.phase, CameraSetupPhase.detecting);
      expect(s.showNotFoundHint, isFalse);

      async.elapse(const Duration(seconds: 29));
      expect(s.showNotFoundHint, isFalse);
      expect(probe.calls, greaterThan(10), reason: 'probes every 2 s');
      async.elapse(const Duration(seconds: 2));
      expect(s.showNotFoundHint, isTrue);
      expect(s.phase, CameraSetupPhase.detecting);

      probe.found = true;
      async.elapse(const Duration(seconds: 2));
      expect(s.phase, CameraSetupPhase.cameraFound);
      s.dispose();
    });
  });

  test('network failure → waitingForNetwork → online event → install again → detecting', () {
    fakeAsync((async) {
      installer.action = CameraRuntimeAction.installBlocking;
      installer.installResults.add(
        runtimeFailure(CameraRuntimeFailure.network),
      );
      final s = started(async);
      expect(s.phase, CameraSetupPhase.waitingForNetwork);
      expect(s.lastFailure, CameraRuntimeFailure.network);
      expect(installer.installCalls, 1);

      connectivity.online = true;
      async.flushMicrotasks();
      expect(installer.installCalls, 2);
      expect(s.phase, CameraSetupPhase.detecting);
      s.dispose();
    });
  });

  test('network failure retried after 30 s without connectivity event', () {
    fakeAsync((async) {
      installer.action = CameraRuntimeAction.installBlocking;
      installer.installResults.add(
        runtimeFailure(CameraRuntimeFailure.network),
      );
      final s = started(async);
      async.elapse(const Duration(seconds: 29));
      expect(installer.installCalls, 1);
      async.elapse(const Duration(seconds: 2));
      expect(installer.installCalls, 2);
      expect(s.phase, CameraSetupPhase.detecting);
      s.dispose();
    });
  });

  test('checksum fails 3 times → failed; retry() → installing', () {
    fakeAsync((async) {
      installer.action = CameraRuntimeAction.installBlocking;
      installer.installResults.addAll([
        for (var i = 0; i < 3; i++)
          runtimeFailure(CameraRuntimeFailure.checksum),
      ]);
      final s = started(async);
      expect(installer.installCalls, 3);
      expect(s.phase, CameraSetupPhase.failed);
      expect(s.lastFailure, CameraRuntimeFailure.checksum);

      installer.gate = Completer();
      s.retry();
      async.flushMicrotasks();
      expect(s.phase, CameraSetupPhase.installing);
      expect(installer.installCalls, 4);
      s.dispose();
    });
  });

  test(
    'diskSpace → failed with shortfallBytes, no further install after 60 s',
    () {
      fakeAsync((async) {
        installer.action = CameraRuntimeAction.installBlocking;
        installer.installResults.add(
          runtimeFailure(
            CameraRuntimeFailure.diskSpace,
            shortfallBytes: 300000000,
          ),
        );
        final s = started(async);
        expect(s.phase, CameraSetupPhase.failed);
        expect(s.lastFailure, CameraRuntimeFailure.diskSpace);
        expect(s.shortfallBytes, 300000000);
        connectivity.online = true;
        async.elapse(const Duration(seconds: 60));
        expect(installer.installCalls, 1);
        s.dispose();
      });
    },
  );

  test('skip while install in flight; install later completes → still done, no probe', () {
    fakeAsync((async) {
      installer.action = CameraRuntimeAction.installBlocking;
      installer.gate = Completer();
      final s = started(async);
      expect(s.phase, CameraSetupPhase.installing);
      s.skip();
      expect(s.phase, CameraSetupPhase.done);
      expect(installer.cancelCalls, 1, reason: '本次不再裝:停掉下載');

      installer.gate!.complete();
      async.elapse(const Duration(seconds: 10));
      expect(s.phase, CameraSetupPhase.done);
      expect(probe.calls, 0);
      s.dispose();
    });
  });

  test('skip while install in flight; install later fails → still done', () {
    fakeAsync((async) {
      installer.action = CameraRuntimeAction.installBlocking;
      installer.gate = Completer();
      installer.installResults.add(
        runtimeFailure(CameraRuntimeFailure.network),
      );
      final s = started(async);
      s.skip();
      installer.gate!.complete();
      async.elapse(const Duration(seconds: 60));
      expect(s.phase, CameraSetupPhase.done);
      expect(installer.installCalls, 1);
      s.dispose();
    });
  });

  test(
    'skip while waitingForNetwork → no more installs after online event',
    () {
      fakeAsync((async) {
        installer.action = CameraRuntimeAction.installBlocking;
        installer.installResults.add(
          runtimeFailure(CameraRuntimeFailure.network),
        );
        final s = started(async);
        expect(s.phase, CameraSetupPhase.waitingForNetwork);
        s.skip();
        connectivity.online = true;
        async.elapse(const Duration(seconds: 60));
        expect(installer.installCalls, 1);
        expect(s.phase, CameraSetupPhase.done);
        s.dispose();
      });
    },
  );
}
