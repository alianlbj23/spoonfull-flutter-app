import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_plan.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_service.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_setup.dart';
import 'package:spoonfull_flutter_app/services/connectivity_service.dart';
import 'package:spoonfull_flutter_app/ui/screens/camera_runtime_gate.dart';

import '../helpers/fake_camera_runtime.dart';

const _childKey = Key('gate-child');

void main() {
  late FakeCameraRuntimeInstaller installer;
  late FakeProbe probe;

  setUp(() {
    installer = FakeCameraRuntimeInstaller(
      action: CameraRuntimeAction.installBlocking,
    );
    probe = FakeProbe();
  });

  Future<void> pumpGate(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: CameraRuntimeGate(
          createSetup: () => CameraRuntimeSetup(
            installer: installer,
            connectivity: FakeConnectivityService(online: false),
            source: CameraSource.realsense,
            probe: probe.call,
          ),
          child: const Text('welcome', key: _childKey),
        ),
      ),
    );
    await tester.pump();
  }

  String message(WidgetTester tester) => tester
      .widget<Text>(find.byKey(const Key('camera-runtime-message')))
      .data!;

  testWidgets('ready shows child immediately', (tester) async {
    installer.action = CameraRuntimeAction.ready;
    await pumpGate(tester);
    expect(find.byKey(_childKey), findsOneWidget);
    expect(find.byKey(const Key('camera-runtime-gate')), findsNothing);
  });

  testWidgets('installing shows title and MB progress', (tester) async {
    installer.gate = Completer();
    await pumpGate(tester);
    expect(find.text('正在安裝相機元件'), findsOneWidget);
    expect(find.textContaining('大約 173 MB'), findsOneWidget);
    expect(message(tester), '下載中 · 30% · 52 / 173 MB');
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, closeTo(0.30, 0.01));
    expect(find.byKey(_childKey), findsNothing);
    installer.gate!.complete();
    await tester.pump();
    // 收掉偵測相機的計時器
    await tester.tap(find.byKey(const Key('camera-runtime-skip')));
    await tester.pump();
  });

  testWidgets('unpacking shows a moving bar, not a full one', (tester) async {
    installer.progress = const [
      CameraRuntimeProgress(CameraRuntimeStage.extract, 173000000, 173000000),
    ];
    installer.gate = Completer();
    await pumpGate(tester);
    expect(message(tester), '解開檔案');
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, isNull, reason: '解開可能要好幾分鐘,滿格會像當掉');
    await tester.tap(find.byKey(const Key('camera-runtime-skip')));
    await tester.pump();
    installer.gate!.complete();
    await tester.pump();
  });

  testWidgets('waiting for network text', (tester) async {
    installer.installResults.add(runtimeFailure(CameraRuntimeFailure.network));
    await pumpGate(tester);
    expect(find.text('等待網路連線…'), findsOneWidget);
    expect(find.text('網路恢復後會自動繼續'), findsOneWidget);
    await tester.tap(find.byKey(const Key('camera-runtime-skip')));
    await tester.pump();
  });

  testWidgets('diskSpace shows shortfall MB and retry button', (tester) async {
    installer.installResults.add(
      runtimeFailure(CameraRuntimeFailure.diskSpace, shortfallBytes: 299500000),
    );
    await pumpGate(tester);
    expect(message(tester), '儲存空間不足,還需要約 300 MB');
    expect(find.byKey(const Key('camera-runtime-retry')), findsOneWidget);
  });

  testWidgets('skip button shows child', (tester) async {
    installer.gate = Completer();
    await pumpGate(tester);
    await tester.tap(find.byKey(const Key('camera-runtime-skip')));
    await tester.pump();
    expect(find.byKey(_childKey), findsOneWidget);
    installer.gate!.complete();
    await tester.pump();
    expect(find.byKey(_childKey), findsOneWidget);
  });

  testWidgets('unsupported → 進入 App → child', (tester) async {
    installer.action = CameraRuntimeAction.unsupported;
    await pumpGate(tester);
    expect(find.text('這版系統不支援自動安裝相機元件'), findsOneWidget);
    expect(find.byKey(const Key('camera-runtime-skip')), findsNothing);
    await tester.tap(find.byKey(const Key('camera-runtime-continue')));
    await tester.pump();
    expect(find.byKey(_childKey), findsOneWidget);
  });

  testWidgets('cameraFound shows summary', (tester) async {
    probe.found = true;
    await pumpGate(tester);
    expect(find.text('✅ 相機正常'), findsOneWidget);
    expect(message(tester), fakeCamera.summary);
    await tester.pump(const Duration(seconds: 3));
    expect(find.byKey(_childKey), findsOneWidget);
  });

  test('cameraRuntimeStatusText', () {
    String? text(CameraRuntimeStateKind k, {int? version, double? fraction}) =>
        cameraRuntimeStatusText(
          CameraRuntimeState(k, version: version, fraction: fraction),
        );
    expect(text(CameraRuntimeStateKind.notApplicable), isNull);
    expect(text(CameraRuntimeStateKind.checking), '檢查中…');
    expect(text(CameraRuntimeStateKind.ready, version: 1), 'v1');
    expect(text(CameraRuntimeStateKind.systemDriver), '使用系統的驅動');
    expect(text(CameraRuntimeStateKind.notInstalled), '未安裝');
    expect(text(CameraRuntimeStateKind.installing, fraction: 0.426), '安裝中 42%');
    expect(text(CameraRuntimeStateKind.unsupported), '不支援這版系統');
  });
}
