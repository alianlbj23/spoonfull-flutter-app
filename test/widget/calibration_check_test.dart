import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:spoonfull_flutter_app/app.dart';
import 'package:spoonfull_flutter_app/core/theme/app_theme.dart';
import 'package:spoonfull_flutter_app/core/utils/time_utils.dart';
import 'package:spoonfull_flutter_app/data/api/mock_api_repository.dart';
import 'package:spoonfull_flutter_app/data/models/api_models.dart';
import 'package:spoonfull_flutter_app/data/models/auth_token.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/data/models/scale_calibration.dart';
import 'package:spoonfull_flutter_app/services/hardware/camera_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/hardware_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/scale_service.dart';
import 'package:spoonfull_flutter_app/state/hardware_state.dart';
import 'package:spoonfull_flutter_app/state/record_state.dart';
import 'package:spoonfull_flutter_app/ui/screens/calibration_check_screen.dart';
import 'package:spoonfull_flutter_app/ui/screens/hardware_settings_screen.dart';

import '../helpers/bridge_fixture.dart';
import '../helpers/test_services.dart';

const _depthCamera = MockCameraService(
  width: 640,
  height: 480,
  withDepth: true,
);

MockApiRepository _api(TestEnv env) => env.services.api as MockApiRepository;

/// 拍照會寫真正的檔案:testWidgets 的 FakeAsync 裡那些 I/O 不會自己完成,
/// 所以交替「讓真實事件迴圈跑一下」與「推進假時鐘」,直到 [done]。
/// (進度圈一直在轉,pumpAndSettle 也等不到。)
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

bool _has(String key) => find.byKey(Key(key)).evaluate().isNotEmpty;

Future<void> _tap(WidgetTester tester, String key) async {
  final f = find.byKey(Key(key));
  await tester.ensureVisible(f);
  await tester.pump();
  await tester.tap(f);
  await tester.pump();
}

/// 開流程:等拍攝前確認出現,再等換頁動畫跑完 (動畫中按鈕還在畫面外)。
Future<void> _open(WidgetTester tester, String key) async {
  await _tap(tester, key);
  await _until(tester, () => _has('calib-start'), what: 'checklist');
  await tester.pumpAndSettle();
}

/// 按「開始拍攝 / 重拍 / 重試」並等結果 (合格、不合格或錯誤) 出來。
Future<void> _run(WidgetTester tester, String key) async {
  await _tap(tester, key);
  await _until(
    tester,
    () =>
        !_has('calib-progress') &&
        (_has('calib-result') || _has('calib-error')),
    what: 'calibration result',
  );
}

String _field(WidgetTester tester, String key) =>
    tester.widget<TextField>(find.byKey(Key(key))).controller!.text;

List<Map<String, Object?>> _log(TestEnv env) {
  final file = File(env.calibrationLogPath);
  if (!file.existsSync()) return const [];
  return [
    for (final l in file.readAsLinesSync())
      (jsonDecode(l) as Map).cast<String, Object?>(),
  ];
}

String _text(WidgetTester tester, String key) {
  final w = tester.widget<Text>(find.byKey(Key(key)));
  return w.data ?? w.textSpan!.toPlainText();
}

Future<void> _pumpSettings(WidgetTester tester, TestEnv env) async {
  useDesignViewport(tester);
  await tester.pumpWidget(
    ChangeNotifierProvider(
      create: (_) => HardwareState(env.services),
      child: MaterialApp(
        theme: AppTheme.light,
        home: const HardwareSettingsScreen(),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 100));
}

Future<void> _teardown(WidgetTester tester, TestEnv env) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 100));
  await tester.runAsync(env.dispose);
}

Future<TestEnv> _pairedEnv({CameraService? camera}) async {
  final env = await createTestEnv(
    camera: camera,
    prefs: {...configuredPrefs, 'device_config.paired': true},
  );
  await env.tokens.write(
    AuthToken(deviceToken: 'mock-token', tokenAcquiredAt: nowUnix()),
  );
  // 開機校正另外在 startup_calibration_test.dart 測;這裡當作已經做過。
  env.services.calibration.markCalibratedThisSession();
  return env;
}

void main() {
  testWidgets('settings: 空秤校正 passes and shows id, stats and last result', (
    tester,
  ) async {
    final env = await createTestEnv(camera: _depthCamera);
    await _pumpSettings(tester, env);

    expect(find.byKey(const Key('world-calibration-section')), findsOneWidget);
    expect(_text(tester, 'last-calibration-info'), contains('尚未做過'));
    expect(_text(tester, 'last-daily-check-info'), contains('尚未做過'));

    await _open(tester, 'open-calibration');
    expect(find.byType(CalibrationCheckScreen), findsOneWidget);
    expect(_text(tester, 'calib-title'), '空秤校正');
    expect(find.text('相機與秤已通電暖機 15 分鐘'), findsOneWidget);
    expect(find.text('秤盤已清空,只留底墊與 4 個 ArUco 標記'), findsOneWidget);
    expect(find.text('手和袖子離開畫面'), findsOneWidget);
    expect(_text(tester, 'calib-when'), contains('更新相機韌體'));
    // 操作人員與溫濕度都可不填;沒填過就都是空的
    expect(_field(tester, 'calib-operator'), '');
    expect(_field(tester, 'calib-temperature'), '');
    expect(_field(tester, 'calib-humidity'), '');

    // 開始 → 先看到進度,再看到結果
    await _tap(tester, 'calib-start');
    expect(_text(tester, 'calib-progress'), contains('請勿碰觸秤盤'));
    await _until(tester, () => _has('calib-result'), what: 'result');
    expect(tester.takeException(), isNull);

    expect(_text(tester, 'calib-result'), '合格');
    expect(_text(tester, 'calib-message'), contains('空秤校正合格'));
    expect(_text(tester, 'calib-id'), contains('CAL-1'));
    // server 給的數字原樣列出 (標籤 = key)
    expect(find.text('inlier_ratio'), findsOneWidget);
    expect(find.text('0.97'), findsOneWidget);
    expect(find.text('rms_mm'), findsOneWidget);
    expect(find.text('tilt_deg'), findsOneWidget);
    expect(find.byKey(const Key('calib-retake')), findsNothing);
    // 模擬秤不能歸零 → 沒有歸零,也沒有備註
    expect(find.byKey(const Key('calib-tare-note')), findsNothing);
    expect(find.byKey(const Key('calib-tared')), findsNothing);

    final upload = _api(env).calibrationUploads.single;
    expect(upload.kind, CalibrationKind.calibration);

    // 都沒填:校正紀錄的格式不變,operator 是空字串
    final entry = _log(env).single;
    expect(entry.keys, ['at', 'item', 'camera_serial', 'result', 'operator']);
    expect(entry['item'], 'world_calibration');
    expect(entry['operator'], '');
    expect((entry['result'] as Map).keys, [
      'calibration_id',
      'status',
      'reason',
      'stats',
    ]);
    expect(_text(tester, 'calib-id'), isNot(contains('操作人員')));

    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();
    expect(find.byType(CalibrationCheckScreen), findsNothing);
    final info = _text(tester, 'last-calibration-info');
    expect(info, contains('合格'));
    expect(info, isNot(contains('不合格')));
    expect(info, contains('空秤校正合格'));
    expect(env.services.calibration.dailyCheckDue, isFalse);

    await _teardown(tester, env);
  });

  testWidgets('operator, temperature and humidity are logged locally; '
      'the name is remembered, the readings are not', (tester) async {
    final env = await createTestEnv(camera: _depthCamera);
    await _pumpSettings(tester, env);

    await _open(tester, 'open-calibration');
    await tester.enterText(find.byKey(const Key('calib-operator')), ' 王小明 ');
    await tester.enterText(find.byKey(const Key('calib-temperature')), '23.1');
    await tester.enterText(find.byKey(const Key('calib-humidity')), '55');
    await _run(tester, 'calib-start');
    expect(tester.takeException(), isNull);

    expect(_text(tester, 'calib-result'), '合格');
    expect(_text(tester, 'calib-id'), contains('操作人員 王小明 · 23.1 °C · 55 %'));

    final entry = _log(env).single;
    expect(entry.keys, ['at', 'item', 'camera_serial', 'result', 'operator']);
    expect(entry['item'], 'world_calibration');
    expect(entry['operator'], '王小明');
    expect((entry['result'] as Map)['environment'], {
      'temperature_c': 23.1,
      'humidity_pct': 55.0,
    });
    expect((entry['result'] as Map)['status'], 'ok');

    // 不上傳:server 的校正 API 沒有這些欄位
    expect(_api(env).calibrationUploads.single.fields.keys, [
      'kind',
      'device_id',
      'capture_time',
      'client_record_id',
    ]);

    // 回硬體設定:上次結果看得到人和溫濕度
    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();
    expect(
      _text(tester, 'last-calibration-info'),
      contains('操作人員 王小明 · 23.1 °C · 55 %'),
    );
    expect(env.services.storage.calibrationOperator, '王小明');

    // 再開 (每日檢查):名字預填,溫濕度不預填;這次只填濕度
    await _open(tester, 'open-daily-check');
    expect(_field(tester, 'calib-operator'), '王小明');
    expect(_field(tester, 'calib-temperature'), '');
    expect(_field(tester, 'calib-humidity'), '');
    await tester.enterText(find.byKey(const Key('calib-humidity')), '61.5');
    await _run(tester, 'calib-start');
    expect(_text(tester, 'calib-result'), '合格');
    final daily = _log(env).last;
    expect(daily['item'], 'daily_check');
    expect(daily['operator'], '王小明');
    expect((daily['result'] as Map)['environment'], {'humidity_pct': 61.5});

    // 把名字清掉 → 紀錄是空字串,下次也不再預填
    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();
    await _open(tester, 'open-daily-check');
    await tester.enterText(find.byKey(const Key('calib-operator')), '');
    await _run(tester, 'calib-start');
    final blank = _log(env).last;
    expect(blank['operator'], '');
    expect((blank['result'] as Map).containsKey('environment'), isFalse);
    expect(env.services.storage.calibrationOperator, '');
    expect(_text(tester, 'calib-id'), isNot(contains('操作人員')));

    await _teardown(tester, env);
  });

  testWidgets('invalid temperature / humidity shows an error and does not '
      'start the capture', (tester) async {
    final env = await createTestEnv(camera: _depthCamera);
    await _pumpSettings(tester, env);

    await _open(tester, 'open-calibration');
    await tester.enterText(find.byKey(const Key('calib-temperature')), 'abc');
    await tester.enterText(find.byKey(const Key('calib-humidity')), '120');
    await _tap(tester, 'calib-start');
    await tester.pump(const Duration(milliseconds: 200));

    expect(_text(tester, 'calib-temperature-error'), contains('請輸入數字'));
    expect(_text(tester, 'calib-humidity-error'), contains('0 到 100'));
    expect(find.byKey(const Key('calib-progress')), findsNothing);
    expect(find.byKey(const Key('calib-start')), findsOneWidget);
    expect(_api(env).calibrationUploads, isEmpty);
    expect(_log(env), isEmpty);

    // 改掉一個:那一格的錯誤消失,另一格還在,還是不拍
    await tester.enterText(find.byKey(const Key('calib-temperature')), '70');
    await tester.pump();
    expect(find.byKey(const Key('calib-temperature-error')), findsNothing);
    expect(find.byKey(const Key('calib-humidity-error')), findsOneWidget);
    await _tap(tester, 'calib-start');
    expect(_text(tester, 'calib-temperature-error'), contains('-10 到 60'));
    expect(_api(env).calibrationUploads, isEmpty);

    // 清空溫度 (可不填)、改對濕度 → 可以拍
    await tester.enterText(find.byKey(const Key('calib-temperature')), '');
    await tester.enterText(find.byKey(const Key('calib-humidity')), '100');
    await _run(tester, 'calib-start');
    expect(_text(tester, 'calib-result'), '合格');
    final entry = _log(env).single;
    expect(entry['operator'], '');
    expect((entry['result'] as Map)['environment'], {'humidity_pct': 100.0});

    await _teardown(tester, env);
  });

  testWidgets('settings: 每日檢查 before any calibration → no_calibration, '
      'calibrates automatically', (tester) async {
    final env = await createTestEnv(camera: _depthCamera);
    await _pumpSettings(tester, env);

    await _open(tester, 'open-daily-check');
    expect(_text(tester, 'calib-title'), '每日檢查');
    await _run(tester, 'calib-start');

    // 不用問人:接著自動做空秤校正,一句話說明發生了什麼
    expect(_text(tester, 'calib-title'), '空秤校正');
    expect(_text(tester, 'calib-result'), '合格');
    expect(_text(tester, 'calib-message'), '這台機器還沒有合格的空秤校正,已自動做空秤校正:合格');
    expect(find.byKey(const Key('calib-retake')), findsNothing);
    expect(find.byKey(const Key('calib-switch')), findsNothing);
    expect(env.services.calibration.dailyCheckDue, isFalse);
    expect(_api(env).calibrationUploads.map((u) => u.kind), [
      CalibrationKind.dailyCheck,
      CalibrationKind.calibration,
    ]);

    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();
    expect(_text(tester, 'last-daily-check-info'), contains('不合格'));
    expect(_text(tester, 'last-calibration-info'), contains('空秤校正合格'));

    await _teardown(tester, env);
  });

  testWidgets('server failure plate_not_empty → 重拍, no switch button', (
    tester,
  ) async {
    final env = await createTestEnv(camera: _depthCamera);
    await _pumpSettings(tester, env);

    _api(env).nextCalibrationFailure = 'plate_not_empty';
    await _open(tester, 'open-calibration');
    await _run(tester, 'calib-start');

    expect(_text(tester, 'calib-result'), '不合格');
    expect(_text(tester, 'calib-message'), contains('秤盤上有東西'));
    expect(find.byKey(const Key('calib-switch')), findsNothing);
    expect(find.byKey(const Key('calib-done')), findsNothing);

    // 清空後重拍 → 合格
    await _run(tester, 'calib-retake');
    expect(_text(tester, 'calib-result'), '合格');
    expect(_api(env).calibrationUploads, hasLength(2));

    // 每日檢查也一樣:秤盤有東西只給重拍,不叫人重做空秤校正
    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();
    _api(env).nextCalibrationFailure = 'plate_not_empty';
    await _open(tester, 'open-daily-check');
    await _run(tester, 'calib-start');
    expect(_text(tester, 'calib-result'), '不合格');
    expect(find.byKey(const Key('calib-retake')), findsOneWidget);
    expect(find.byKey(const Key('calib-switch')), findsNothing);

    // 不合格時也可以直接返回,不會被卡在這個畫面
    await _tap(tester, 'calib-back');
    await tester.pumpAndSettle();
    expect(find.byType(CalibrationCheckScreen), findsNothing);
    expect(_text(tester, 'last-daily-check-info'), contains('秤盤上有東西'));

    await _teardown(tester, env);
  });

  testWidgets('offline → error message and 重試', (tester) async {
    final env = await createTestEnv(camera: _depthCamera);
    await _pumpSettings(tester, env);

    env.connectivity.online = false;
    await _open(tester, 'open-daily-check');
    await _run(tester, 'calib-start');

    expect(find.byKey(const Key('calib-result')), findsNothing);
    expect(_text(tester, 'calib-error'), contains('需要連線到伺服器'));
    expect(_api(env).calibrationUploads, isEmpty);
    expect(env.services.calibration.lastDailyCheck, isNull);

    // 連上線後重試 → 有結果 (這台還沒有空秤校正 → 自動做了)
    env.connectivity.online = true;
    await _run(tester, 'calib-retry');
    expect(_text(tester, 'calib-result'), '合格');
    expect(_text(tester, 'calib-message'), contains('已自動做空秤校正:合格'));

    await _teardown(tester, env);
  });

  testWidgets('a calibrated scale is tared before the capture', (tester) async {
    const slope = 1 / 430.0;
    final settings = ScaleSettings(
      kind: ScaleKind.serial,
      device: '/dev/ttyUSB0',
      baudRate: 115200,
      calibration: ScaleCalibration(
        slopeGPerCount: slope,
        offsetCounts: 84213,
        calibratedAt: DateTime(2026, 11, 1),
      ),
    );
    // 零點漂了 400 counts
    final reader = FakeRawScaleReader(trueSlope: slope, trueOffset: 84613);
    final env = await createTestEnv(
      camera: _depthCamera,
      scale: ScaleService(reader, settings: settings),
      prefs: {
        'hardware.config': jsonEncode(HardwareConfig(scale: settings).toJson()),
      },
    );
    await _pumpSettings(tester, env);

    await _open(tester, 'open-calibration');
    await _tap(tester, 'calib-start');
    expect(_text(tester, 'calib-progress'), contains('秤歸零中'));
    await _until(tester, () => _has('calib-result'), what: 'result');

    expect(_text(tester, 'calib-result'), '合格');
    expect(find.byKey(const Key('calib-tared')), findsOneWidget);
    expect(find.byKey(const Key('calib-tare-note')), findsNothing);
    final cal = env.services.hardware.config.scale.calibration!;
    expect(cal.offsetCounts, closeTo(84613, 1e-6));
    expect(cal.taredAt, isNotNull);
    expect(reader.openStreams, 0);

    // 回硬體設定按儲存,不會把剛歸零的 offset 蓋回去
    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();
    await _tap(tester, 'save-hardware');
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      env.services.hardware.config.scale.calibration!.offsetCounts,
      closeTo(84613, 1e-6),
    );

    await _teardown(tester, env);
  });

  testWidgets('no depth camera: no section in settings, no banner', (
    tester,
  ) async {
    final env = await _pairedEnv();
    await _pumpSettings(tester, env);
    expect(find.text('相機'), findsOneWidget);
    expect(find.byKey(const Key('world-calibration-section')), findsNothing);
    expect(find.byKey(const Key('open-calibration')), findsNothing);
    expect(find.byKey(const Key('open-daily-check')), findsNothing);

    await tester.pumpWidget(SpoonfullApp(services: env.services));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('start-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('room-R101')), findsOneWidget);
    expect(find.byKey(const Key('daily-check-banner')), findsNothing);

    await _teardown(tester, env);
  });

  testWidgets('room list: banner while the daily check is due, gone after '
      'a passing check, never blocks the rooms', (tester) async {
    final env = await _pairedEnv(camera: _depthCamera);
    useDesignViewport(tester);
    await tester.pumpWidget(SpoonfullApp(services: env.services));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('start-button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('daily-check-banner')), findsOneWidget);
    expect(find.text('今天還沒做每日檢查'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 只是提醒:沒做檢查也能進病房
    await tester.tap(find.byKey(const Key('room-R101')));
    await tester.pumpAndSettle();
    expect(find.text('要幫誰紀錄呢?'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('返回').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('daily-check-banner')), findsOneWidget);

    // 膳食攝影紀錄那一頁不顯示
    await tester.tap(find.byKey(const Key('side-rail')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('menu-records')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('daily-check-banner')), findsNothing);
    await tester.tap(find.byKey(const Key('side-rail')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('menu-capture')));
    await tester.pumpAndSettle();

    // 開始每日檢查:秤盤上有東西 → 不合格,不會自動校正,提醒還在
    _api(env).nextCalibrationFailure = 'plate_not_empty';
    await _open(tester, 'daily-check-start');
    expect(_text(tester, 'calib-title'), '每日檢查');
    await _run(tester, 'calib-start');
    expect(_text(tester, 'calib-title'), '每日檢查');
    expect(_text(tester, 'calib-message'), contains('秤盤上有東西'));
    expect(_api(env).calibrationUploads, hasLength(1));
    await _tap(tester, 'calib-back');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('daily-check-banner')), findsOneWidget);
    expect(find.byKey(const Key('recalibration-banner')), findsNothing);

    // 再做一次:這台還沒有空秤校正 → 自動做空秤校正,合格,提醒消失
    await _open(tester, 'daily-check-start');
    await _run(tester, 'calib-start');
    expect(_text(tester, 'calib-result'), '合格');
    expect(_text(tester, 'calib-message'), contains('已自動做空秤校正:合格'));
    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();
    expect(find.byType(CalibrationCheckScreen), findsNothing);
    // 今天合格的空秤校正也算檢查過
    expect(find.byKey(const Key('daily-check-banner')), findsNothing);
    expect(find.byKey(const Key('room-R101')), findsOneWidget);

    await _teardown(tester, env);
  });

  testWidgets('room list: a passing daily check removes the banner', (
    tester,
  ) async {
    final env = await _pairedEnv(camera: _depthCamera);
    // 昨天以前就做過空秤校正 (server 有世界座標),今天還沒檢查
    // (Mock API 的延遲是計時器,在 FakeAsync 裡直接 await 會卡住 → runAsync)
    await tester.runAsync(
      () => _api(env).uploadCalibration(
        const CalibrationUpload(
          kind: CalibrationKind.calibration,
          imagePath: 'x.png',
          depthPath: 'x.depth.png',
          captureMetaPath: 'x.json',
          deviceId: 'dev',
          captureTime: 0,
          clientRecordId: 'seed',
        ),
      ),
    );
    useDesignViewport(tester);
    await tester.pumpWidget(SpoonfullApp(services: env.services));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('start-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('daily-check-banner')), findsOneWidget);

    await _open(tester, 'daily-check-start');
    await _run(tester, 'calib-start');
    expect(_text(tester, 'calib-result'), '合格');
    expect(_text(tester, 'calib-message'), contains('每日檢查合格'));
    expect(find.text('marker_shift_mm'), findsOneWidget);
    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('daily-check-banner')), findsNothing);
    expect(env.services.calibration.checkedToday, isTrue);

    await _teardown(tester, env);
  });

  testWidgets('daily check: the plane moved → calibrates by itself and shows '
      'one combined result', (tester) async {
    final camera = MovableDepthCamera(width: 640, height: 480);
    final env = await createTestEnv(camera: camera);
    await _pumpSettings(tester, env);

    await _open(tester, 'open-calibration');
    await _run(tester, 'calib-start');
    expect(_text(tester, 'calib-result'), '合格');
    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();

    // 秤裝上去了:標記高了 2 cm
    camera.depthOffsetM = -0.02;
    await _open(tester, 'open-daily-check');
    expect(_text(tester, 'calib-title'), '每日檢查');
    await _run(tester, 'calib-start');

    expect(_text(tester, 'calib-title'), '空秤校正');
    expect(_text(tester, 'calib-result'), '合格');
    expect(
      _text(tester, 'calib-message'),
      '每日檢查發現相機或秤盤被移動過 (深度差 20.0 mm),已自動重新校正:合格',
    );
    // 每日檢查那張沒上傳,直接重拍 30 幀校正
    expect(camera.frames, [30, 15, 30]);
    expect(_api(env).calibrationUploads.map((u) => u.kind), [
      CalibrationKind.calibration,
      CalibrationKind.calibration,
    ]);
    expect(env.services.calibration.recalibrationNeeded, isFalse);
    expect(env.services.calibration.checkedToday, isTrue);

    // 之後的每日檢查和新的校正比 → 沒動,照常上傳
    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();
    await _open(tester, 'open-daily-check');
    await _run(tester, 'calib-start');
    expect(_text(tester, 'calib-title'), '每日檢查');
    expect(_text(tester, 'calib-message'), '每日檢查合格,可以開始拍攝');

    await _teardown(tester, env);
  });

  testWidgets('daily check: the automatic calibration fails → its reason, '
      'no loop; 重拍 redoes the calibration', (tester) async {
    final camera = MovableDepthCamera(width: 640, height: 480);
    final env = await createTestEnv(camera: camera);
    await _pumpSettings(tester, env);
    await _open(tester, 'open-calibration');
    await _run(tester, 'calib-start');
    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();

    camera.shiftPx = 40;
    _api(env).nextCalibrationFailure = 'markers_missing';
    await _open(tester, 'open-daily-check');
    await _run(tester, 'calib-start');

    expect(_text(tester, 'calib-result'), '不合格');
    expect(
      _text(tester, 'calib-message'),
      startsWith('每日檢查發現相機或秤盤被移動過 (位移 40 px),已自動重新校正但不合格:有 ArUco 標記沒被拍到'),
    );
    expect(camera.frames, [30, 15, 30]);
    expect(env.services.calibration.recalibrationNeeded, isTrue);
    expect(find.byKey(const Key('calib-switch')), findsNothing);

    // 重拍:這個畫面已經是空秤校正
    expect(_text(tester, 'calib-title'), '空秤校正');
    await _run(tester, 'calib-retake');
    expect(camera.frames, [30, 15, 30, 30]);
    expect(_text(tester, 'calib-result'), '合格');
    expect(_text(tester, 'calib-message'), '空秤校正合格,世界座標已建立');
    expect(env.services.calibration.recalibrationNeeded, isFalse);

    await _teardown(tester, env);
  });

  testWidgets('room list: 重新校正 banner after the plane moved; one tap after '
      'the empty-plate confirmation; gone once the calibration is ok', (
    tester,
  ) async {
    final camera = MovableDepthCamera(width: 640, height: 480);
    final env = await _pairedEnv(camera: camera);
    await tester.runAsync(
      () => env.services.calibration.run(CalibrationKind.calibration),
    );
    useDesignViewport(tester);
    await tester.pumpWidget(SpoonfullApp(services: env.services));
    await tester.pumpAndSettle();
    final start = find.byKey(const Key('start-button'));
    final records = tester.element(start).read<RecordState>();
    await tester.tap(start);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('recalibration-banner')), findsNothing);
    camera.shiftPx = 24;
    final capture = await tester.runAsync(records.capture);
    expect(capture?.planeDrift.moved, isTrue);
    await tester.runAsync(
      () => HardwareService.discardCapture(capture!.imagePath),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('recalibration-banner')), findsOneWidget);
    expect(find.text('相機或秤盤被移動過,請清空秤盤重新校正'), findsOneWidget);
    expect(find.byKey(const Key('daily-check-banner')), findsNothing);
    expect(find.text('今天還沒做每日檢查'), findsNothing);
    expect(tester.takeException(), isNull);

    // 不擋用餐紀錄
    await tester.tap(find.byKey(const Key('room-R101')));
    await tester.pumpAndSettle();
    expect(find.text('要幫誰紀錄呢?'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('返回').last);
    await tester.pumpAndSettle();

    // 直接開空秤校正的拍攝前確認,按一下就開始
    await _open(tester, 'recalibration-start');
    expect(_text(tester, 'calib-title'), '空秤校正');
    expect(find.byKey(const Key('calib-moved')), findsOneWidget);
    expect(find.text('秤盤已清空,只留底墊與 4 個 ArUco 標記'), findsOneWidget);
    await _run(tester, 'calib-start');
    expect(_text(tester, 'calib-result'), '合格');
    await _tap(tester, 'calib-done');
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('recalibration-banner')), findsNothing);
    expect(find.byKey(const Key('daily-check-banner')), findsNothing);
    expect(env.services.calibration.recalibrationNeeded, isFalse);

    await _teardown(tester, env);
  });

  testWidgets('room list: 重新校正 takes priority over the daily-check '
      'reminder; a failed calibration keeps it', (tester) async {
    final env = await _pairedEnv(camera: _depthCamera);
    await tester.runAsync(
      () => env.services.storage.saveRecalibrationNeeded(true),
    );
    useDesignViewport(tester);
    await tester.pumpWidget(SpoonfullApp(services: env.services));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('start-button')));
    await tester.pumpAndSettle();

    expect(env.services.calibration.dailyCheckDue, isTrue);
    expect(find.byKey(const Key('recalibration-banner')), findsOneWidget);
    expect(find.byKey(const Key('daily-check-banner')), findsNothing);

    _api(env).nextCalibrationFailure = 'plate_not_empty';
    await _open(tester, 'recalibration-start');
    await _run(tester, 'calib-start');
    expect(_text(tester, 'calib-result'), '不合格');
    await _tap(tester, 'calib-back');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('recalibration-banner')), findsOneWidget);

    await _teardown(tester, env);
  });

  testWidgets('no depth camera: a stale flag shows no 重新校正 banner', (
    tester,
  ) async {
    final env = await _pairedEnv();
    await tester.runAsync(
      () => env.services.storage.saveRecalibrationNeeded(true),
    );
    useDesignViewport(tester);
    await tester.pumpWidget(SpoonfullApp(services: env.services));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('start-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('room-R101')), findsOneWidget);
    expect(find.byKey(const Key('recalibration-banner')), findsNothing);

    await _teardown(tester, env);
  });
}
