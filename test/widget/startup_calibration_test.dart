import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/app.dart';
import 'package:spoonfull_flutter_app/core/utils/time_utils.dart';
import 'package:spoonfull_flutter_app/data/api/mock_api_repository.dart';
import 'package:spoonfull_flutter_app/data/models/api_models.dart';
import 'package:spoonfull_flutter_app/data/models/auth_token.dart';
import 'package:spoonfull_flutter_app/l10n/l10n.dart';
import 'package:spoonfull_flutter_app/services/hardware/camera_service.dart';
import 'package:spoonfull_flutter_app/ui/screens/startup_calibration_screen.dart';
import 'package:spoonfull_flutter_app/ui/widgets/buttons.dart';

import '../helpers/test_services.dart';

/// 有深度的模擬相機;留著最近開的預覽串流,測試用它送 ArUco 標記。
class _MarkerCamera extends MockCameraService {
  _MarkerCamera() : super(width: 640, height: 480, withDepth: true);

  MockCameraPreview? preview;
  int previewsOpened = 0;

  @override
  CameraPreview openPreview() {
    previewsOpened++;
    return preview = MockCameraPreview(this);
  }
}

/// 有深度但不能預覽的相機 (看不到即時畫面,也不會回報標記)。
class _NoPreviewCamera extends MockCameraService {
  const _NoPreviewCamera() : super(width: 640, height: 480, withDepth: true);

  @override
  bool get supportsPreview => false;
}

MockApiRepository _api(TestEnv env) => env.services.api as MockApiRepository;

bool _has(String key) => find.byKey(Key(key)).evaluate().isNotEmpty;

/// 拍照會寫真正的檔案,testWidgets 的假時鐘裡那些 I/O 不會自己完成:
/// 交替讓真實事件迴圈跑一下與推進假時鐘,直到 [done]。
Future<void> _until(
  WidgetTester tester,
  bool Function() done, {
  String what = 'condition',
}) async {
  for (var i = 0; i < 400; i++) {
    if (done()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
  fail('timed out waiting for $what');
}

Future<void> _tap(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(Key(key)));
  await tester.pump();
}

bool _enabled(WidgetTester tester, String key) =>
    tester.widget<PrimaryButton>(find.byKey(Key(key))).onPressed != null;

Future<TestEnv> _pairedEnv(CameraService? camera) async {
  final env = await createTestEnv(
    camera: camera,
    prefs: {...configuredPrefs, 'device_config.paired': true},
  );
  await env.tokens.write(
    AuthToken(deviceToken: 'mock-token', tokenAcquiredAt: nowUnix()),
  );
  return env;
}

Future<void> _pumpApp(WidgetTester tester, TestEnv env) async {
  useDesignViewport(tester);
  await tester.pumpWidget(SpoonfullApp(services: env.services));
  await tester.pumpAndSettle();
}

Future<void> _teardown(WidgetTester tester, TestEnv env) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 100));
  await tester.runAsync(env.dispose);
}

/// 歡迎畫面按「開始使用」→ 開機校正第 1 步 → 按「下一步」到第 2 步,等相機畫面出來。
Future<void> _toMarkerStep(WidgetTester tester) async {
  await _tap(tester, 'start-button');
  await tester.pumpAndSettle();
  expect(find.byType(StartupCalibrationScreen), findsOneWidget);
  expect(find.text('清空秤盤'), findsOneWidget);
  await _tap(tester, 'startup-next');
  await tester.pump(const Duration(milliseconds: 250));
}

Future<void> _send(
  WidgetTester tester,
  _MarkerCamera camera,
  List<int> ids,
) async {
  camera.preview!.sendMarkers(ids);
  await tester.pump();
  await tester.pump();
}

/// 先做一次合格的空秤校正 (留下比對用的參考標記),再當作 App 重開。
Future<void> _calibrateThenRestart(WidgetTester tester, TestEnv env) async {
  final record = await tester.runAsync(
    () => env.services.calibration.run(CalibrationKind.calibration),
  );
  expect(record!.ok, isTrue);
  env.services.calibration.markCalibratedThisSession(false);
  expect(env.services.calibration.startupCalibrationDue, isTrue);
}

void main() {
  testWidgets('start skips calibration when the markers match the last '
      'calibration', (tester) async {
    final env = await _pairedEnv(_MarkerCamera());
    await _calibrateThenRestart(tester, env);
    await _pumpApp(tester, env);

    await _tap(tester, 'start-button');
    await _until(tester, () => _has('room-R101'), what: 'room list');
    await tester.pumpAndSettle();
    expect(find.byType(StartupCalibrationScreen), findsNothing);
    expect(env.services.calibration.startupCalibrationDue, isFalse);
    // 比對只在機台上做:沒有多上傳一次校正。
    expect(_api(env).calibrationUploads, hasLength(1));
    expect(tester.takeException(), isNull);
    await _teardown(tester, env);
  });

  testWidgets('start works offline when the markers match', (tester) async {
    final env = await _pairedEnv(_MarkerCamera());
    await _calibrateThenRestart(tester, env);
    env.connectivity.online = false;
    await _pumpApp(tester, env);

    await _tap(tester, 'start-button');
    // 離線時病房列表沒有資料可顯示,看有沒有進到主畫面 (側邊欄)。
    await _until(tester, () => _has('side-rail'), what: 'main shell');
    await tester.pumpAndSettle();
    expect(find.byType(StartupCalibrationScreen), findsNothing);
    expect(env.services.calibration.startupCalibrationDue, isFalse);
    expect(_api(env).calibrationUploads, hasLength(1));
    await _teardown(tester, env);
  });

  testWidgets('start asks for calibration when the markers moved', (
    tester,
  ) async {
    final env = await _pairedEnv(_MarkerCamera());
    await _calibrateThenRestart(tester, env);
    // 參考標記改成偏 30 px (門檻 12 px):等於相機或秤盤被移動過。
    final reference = env.services.calibration.planeReference!;
    await env.services.storage.savePlaneReference([
      for (final m in reference)
        {...m.toJson(), 'center_px': [m.x + 30, m.y]},
    ]);
    await _pumpApp(tester, env);

    await _tap(tester, 'start-button');
    await _until(tester, () => _has('startup-reason'), what: 'wizard');
    await tester.pumpAndSettle();
    expect(find.byType(StartupCalibrationScreen), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('startup-reason'))).data,
      contains('30 px'),
    );
    expect(env.services.calibration.recalibrationNeeded, isTrue);
    expect(env.services.calibration.startupCalibrationDue, isTrue);
    expect(find.byKey(const Key('room-R101')), findsNothing);
    expect(tester.takeException(), isNull);
    await _teardown(tester, env);
  });

  testWidgets('start is blocked until the calibration passes with all 4 '
      'markers visible', (tester) async {
    final camera = _MarkerCamera();
    final env = await _pairedEnv(camera);
    expect(env.services.calibration.startupCalibrationDue, isTrue);
    await _pumpApp(tester, env);

    await _toMarkerStep(tester);
    expect(find.byKey(const Key('startup-frame')), findsOneWidget);
    expect(find.text('4 個標記都要在畫面裡看得到,才能繼續。'), findsOneWidget);
    // 還沒收到標記回報:不能開始。
    expect(_enabled(tester, 'startup-calibrate'), isFalse);

    // 只看到 2 個:說出哪幾個沒看到,仍然不能開始。
    await _send(tester, camera, [1, 3]);
    expect(find.text('只看到 2/4 個標記'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('startup-markers-hint'))).data,
      contains('0、2'),
    );
    expect(_enabled(tester, 'startup-calibrate'), isFalse);
    await _tap(tester, 'startup-calibrate');
    expect(_api(env).calibrationUploads, isEmpty);

    // 4 個都看到才能按。
    await _send(tester, camera, [0, 1, 2, 3]);
    expect(find.byKey(const Key('startup-markers-ok')), findsOneWidget);
    expect(_enabled(tester, 'startup-calibrate'), isTrue);

    await _tap(tester, 'startup-calibrate');
    expect(find.byKey(const Key('startup-progress')), findsOneWidget);
    await _until(tester, () => _has('startup-passed'), what: 'passed');
    expect(tester.takeException(), isNull);
    expect(
      _api(env).calibrationUploads.single.kind,
      CalibrationKind.calibration,
    );
    expect(env.services.calibration.startupCalibrationDue, isFalse);

    // 合格 → 「開始使用」進病房列表。
    await _tap(tester, 'startup-done');
    await tester.pumpAndSettle();
    expect(find.byType(StartupCalibrationScreen), findsNothing);
    expect(find.byKey(const Key('room-R101')), findsOneWidget);

    // 同一次開 App:登出再開始,不用再校正。
    await tester.tap(find.byKey(const Key('side-rail')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('menu-logout')));
    await tester.pumpAndSettle();
    await _tap(tester, 'start-button');
    await tester.pumpAndSettle();
    expect(find.byType(StartupCalibrationScreen), findsNothing);
    expect(find.byKey(const Key('room-R101')), findsOneWidget);
    await _teardown(tester, env);
  });

  testWidgets('leaving without calibrating stays on the welcome screen', (
    tester,
  ) async {
    final env = await _pairedEnv(_MarkerCamera());
    await _pumpApp(tester, env);
    await _toMarkerStep(tester);

    await _tap(tester, 'startup-back');
    await tester.pumpAndSettle();
    expect(find.byType(StartupCalibrationScreen), findsNothing);
    expect(find.byKey(const Key('start-button')), findsOneWidget);
    expect(find.byKey(const Key('room-R101')), findsNothing);
    expect(env.services.calibration.startupCalibrationDue, isTrue);

    // 再按一次還是先校正。
    await _tap(tester, 'start-button');
    await tester.pumpAndSettle();
    expect(find.byType(StartupCalibrationScreen), findsOneWidget);
    await _teardown(tester, env);
  });

  testWidgets('a failed calibration cannot be skipped; retry goes back to '
      'the marker step', (tester) async {
    final camera = _MarkerCamera();
    final env = await _pairedEnv(camera);
    _api(env).nextCalibrationFailure = 'markers_missing';
    await _pumpApp(tester, env);
    await _toMarkerStep(tester);
    await _send(tester, camera, [0, 1, 2, 3]);
    await _tap(tester, 'startup-calibrate');
    await _until(tester, () => _has('startup-failed'), what: 'failed');

    expect(
      tester.widget<Text>(find.byKey(const Key('startup-failure'))).data,
      contains('要 4 個都看得到'),
    );
    expect(find.byKey(const Key('startup-done')), findsNothing);
    expect(env.services.calibration.startupCalibrationDue, isTrue);

    // 重試:回到確認標記,重新開相機,要再看到 4 個才能按。
    await _tap(tester, 'startup-retry');
    await tester.pump(const Duration(milliseconds: 250));
    expect(camera.previewsOpened, 2);
    expect(_enabled(tester, 'startup-calibrate'), isFalse);
    await _send(tester, camera, [0, 1, 2, 3]);
    await _tap(tester, 'startup-calibrate');
    await _until(tester, () => _has('startup-passed'), what: 'passed');
    expect(env.services.calibration.startupCalibrationDue, isFalse);
    await _teardown(tester, env);
  });

  testWidgets('offline: explains why and lets the user retry', (tester) async {
    final camera = _MarkerCamera();
    final env = await _pairedEnv(camera);
    await _pumpApp(tester, env);
    await _toMarkerStep(tester);
    await _send(tester, camera, [0, 1, 2, 3]);
    env.connectivity.online = false;
    await _tap(tester, 'startup-calibrate');
    await _until(tester, () => _has('startup-failed'), what: 'failed');
    expect(_api(env).calibrationUploads, isEmpty);
    expect(find.byKey(const Key('startup-retry')), findsOneWidget);
    expect(env.services.calibration.startupCalibrationDue, isTrue);
    await _teardown(tester, env);
  });

  testWidgets('markers that stop being reported disable the button again', (
    tester,
  ) async {
    final camera = _MarkerCamera();
    final env = await _pairedEnv(camera);
    await _pumpApp(tester, env);
    await _toMarkerStep(tester);
    await _send(tester, camera, [0, 1, 2, 3]);
    expect(_enabled(tester, 'startup-calibrate'), isTrue);

    await tester.pump(
      StartupCalibrationScreen.markersStaleAfter +
          const Duration(milliseconds: 100),
    );
    expect(_enabled(tester, 'startup-calibrate'), isFalse);
    await _teardown(tester, env);
  });

  testWidgets('camera that never reports markers: the user confirms by eye '
      'after a timeout', (tester) async {
    final camera = _MarkerCamera();
    final env = await _pairedEnv(camera);
    await _pumpApp(tester, env);
    await _toMarkerStep(tester);
    expect(_enabled(tester, 'startup-calibrate'), isFalse);

    await tester.pump(
      StartupCalibrationScreen.markerInfoTimeout +
          const Duration(milliseconds: 200),
    );
    expect(find.byKey(const Key('startup-markers-unknown')), findsOneWidget);
    expect(_enabled(tester, 'startup-calibrate'), isTrue);
    await _teardown(tester, env);
  });

  testWidgets('camera without preview: the user confirms by eye', (
    tester,
  ) async {
    final env = await _pairedEnv(const _NoPreviewCamera());
    await _pumpApp(tester, env);
    await _toMarkerStep(tester);
    expect(find.byKey(const Key('startup-markers-unknown')), findsOneWidget);
    await _tap(tester, 'startup-calibrate');
    await _until(tester, () => _has('startup-passed'), what: 'passed');
    await _teardown(tester, env);
  });

  testWidgets('no depth camera: start goes straight to the rooms', (
    tester,
  ) async {
    final env = await _pairedEnv(null);
    expect(env.services.calibration.startupCalibrationDue, isFalse);
    await _pumpApp(tester, env);
    await _tap(tester, 'start-button');
    await tester.pumpAndSettle();
    expect(find.byType(StartupCalibrationScreen), findsNothing);
    expect(find.byKey(const Key('room-R101')), findsOneWidget);
    await _teardown(tester, env);
  });

  group('every language', () {
    tearDown(() => L10n.language.value = AppLanguage.zhTW);

    for (final language in AppLanguage.values) {
      testWidgets('all steps lay out without overflow in ${language.code}', (
        tester,
      ) async {
        final camera = _MarkerCamera();
        final env = await _pairedEnv(camera);
        _api(env).nextCalibrationFailure = 'markers_missing';
        L10n.language.value = language;
        await _pumpApp(tester, env);

        await _tap(tester, 'start-button');
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'step 1');
        await _tap(tester, 'startup-next');
        await tester.pump(const Duration(milliseconds: 250));
        expect(tester.takeException(), isNull, reason: 'waiting for markers');
        await _send(tester, camera, [2]);
        expect(tester.takeException(), isNull, reason: 'markers missing');
        await _send(tester, camera, [0, 1, 2, 3]);
        expect(tester.takeException(), isNull, reason: 'markers ok');

        await _tap(tester, 'startup-calibrate');
        expect(tester.takeException(), isNull, reason: 'running');
        await _until(tester, () => _has('startup-failed'), what: 'failed');
        expect(tester.takeException(), isNull, reason: 'failed');

        await _tap(tester, 'startup-retry');
        await tester.pump(const Duration(milliseconds: 250));
        await _send(tester, camera, [0, 1, 2, 3]);
        await _tap(tester, 'startup-calibrate');
        await _until(tester, () => _has('startup-passed'), what: 'passed');
        expect(tester.takeException(), isNull, reason: 'passed');
        await _teardown(tester, env);
      });
    }
  });
}
