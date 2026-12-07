import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:spoonfull_flutter_app/core/theme/app_theme.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/services/hardware/scale_service.dart';
import 'package:spoonfull_flutter_app/state/hardware_state.dart';
import 'package:spoonfull_flutter_app/ui/screens/hardware_settings_screen.dart';
import 'package:spoonfull_flutter_app/ui/screens/scale_calibration_screen.dart';

import '../helpers/test_services.dart';

const _slope = 1 / 430.0;
const _offset = 84213.0;
const _serial = ScaleSettings(
  kind: ScaleKind.serial,
  device: '/dev/ttyUSB0',
  baudRate: 115200,
);

/// 原始值串流不會停,pumpAndSettle 等不到;改成推進固定時間。
Future<void> _wait(WidgetTester tester, [int ms = 300]) async {
  for (var i = 0; i < ms ~/ 50; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _tap(WidgetTester tester, String key) async {
  final f = find.byKey(Key(key));
  await tester.ensureVisible(f);
  await tester.pump();
  await tester.tap(f);
  await _wait(tester);
}

String _text(WidgetTester tester, String key) {
  var f = find.byKey(Key(key));
  if (tester.widget(f) is! Text) {
    f = find.descendant(of: f, matching: find.byType(Text)).first;
  }
  final w = tester.widget(f);
  return switch (w) {
    Text(:final data?) => data,
    Text(:final textSpan?) => textSpan.toPlainText(),
    _ => throw StateError('$key is not a Text'),
  };
}

void main() {
  testWidgets(
    'wizard: zero → weights → result → repeatability → save, then tare',
    (tester) async {
      useDesignViewport(tester);
      final reader = FakeRawScaleReader(trueSlope: _slope, trueOffset: _offset);
      final env = await createTestEnv(
        scale: ScaleService(reader, settings: _serial),
        prefs: {
          'hardware.config': jsonEncode(
            const HardwareConfig(scale: _serial).toJson(),
          ),
        },
      );

      await tester.pumpWidget(
        ChangeNotifierProvider(
          create: (_) => HardwareState(env.services),
          child: MaterialApp(
            theme: AppTheme.light,
            home: const HardwareSettingsScreen(),
          ),
        ),
      );
      await _wait(tester);
      expect(find.byKey(const Key('tare-scale')), findsNothing);
      expect(_text(tester, 'scale-calibration-info'), contains('尚未校正'));

      // 從硬體設定開精靈 (預設 100 g … 5 kg 各 3 次、重複性 10 次)
      await _tap(tester, 'scale-calibration');
      await _wait(tester, 600);
      expect(find.byType(ScaleCalibrationScreen), findsOneWidget);
      expect(_text(tester, 'cal-live-raw'), contains('84213'));
      // 序列埠只能有一個讀者:整個精靈只開一條串流
      expect(reader.openStreams, 1);

      // 1. 空秤歸零
      await _tap(tester, 'cal-record');
      expect(_text(tester, 'cal-zero-value'), contains('84213'));
      await _tap(tester, 'cal-next');

      // 2. 砝碼
      for (final w in ScaleCalibrationScreen.defaultWeights) {
        for (var i = 0; i < 3; i++) {
          reader.loadG = w;
          await _tap(tester, 'cal-record');
        }
      }
      expect(_text(tester, 'cal-progress'), '進度 15 / 15');
      expect(reader.openStreams, 1);
      reader.loadG = 0;
      await _tap(tester, 'cal-next');

      // 3. 結果
      expect(_text(tester, 'cal-r2'), contains('1.000000'));
      expect(_text(tester, 'cal-max-residual'), contains('0.00 g'));
      expect(find.byKey(const Key('cal-residual-warning')), findsNothing);
      await _tap(tester, 'cal-next');

      // 4. 重複性:放上 → 記錄 → 拿下 (讀數歸零後自動繼續)
      for (var i = 0; i < 10; i++) {
        reader.loadG = 500;
        await _tap(tester, 'cal-record');
        reader.loadG = 0;
        await _wait(tester, 100);
      }
      expect(_text(tester, 'cal-repeat-progress'), '10 / 10');
      expect(_text(tester, 'cal-repeat-std'), contains('0.000 g'));
      await _tap(tester, 'cal-next');

      // 5. 漂移:略過
      await _tap(tester, 'cal-skip');

      // 6. 儲存 (操作人員可不填;沒填過是空的)
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('cal-operator')))
            .controller!
            .text,
        '',
      );
      await tester.enterText(find.byKey(const Key('cal-operator')), '王小明');
      await _tap(tester, 'cal-save');
      await _wait(tester, 600);
      expect(find.byType(ScaleCalibrationScreen), findsNothing);

      final cal = env.services.hardware.config.scale.calibration!;
      expect(cal.slopeGPerCount, closeTo(_slope, _slope * 1e-9));
      expect(cal.offsetCounts, closeTo(_offset, 1e-3));
      expect(cal.points, hasLength(16));
      expect(cal.points.first.referenceG, 0);
      expect(cal.r2, closeTo(1, 1e-9));
      expect(cal.repeatabilityStdG, closeTo(0, 1e-6));
      expect(cal.driftG, isNull);
      expect(env.services.hardware.config.scale.kind, ScaleKind.serial);

      final log = File(env.calibrationLogPath).readAsLinesSync();
      expect(log, hasLength(1));
      final entry = jsonDecode(log.single) as Map<String, Object?>;
      expect(entry['item'], 'scale');
      expect(entry['operator'], '王小明');
      // 和空秤校正 / 每日檢查共用同一個記住的名字
      expect(env.services.storage.calibrationOperator, '王小明');
      final result = entry['result'] as Map<String, Object?>;
      expect(result['slope_g_per_count'], closeTo(_slope, _slope * 1e-9));
      expect(result['r2'], closeTo(1, 1e-9));
      expect(result.keys, containsAll(['max_residual_g', 'drift_g']));

      // 回到硬體設定:顯示校正資訊與歸零鍵;零點漂了 400 counts 後歸零
      expect(_text(tester, 'scale-calibration-info'), contains('已校正'));
      reader.trueOffset = _offset + 400;
      await _tap(tester, 'tare-scale');
      await _wait(tester, 600);
      final tared = env.services.hardware.config.scale.calibration!;
      expect(tared.offsetCounts, closeTo(_offset + 400, 1e-6));
      expect(tared.slopeGPerCount, cal.slopeGPerCount);
      expect(tared.taredAt, isNotNull);
      expect(File(env.calibrationLogPath).readAsLinesSync(), hasLength(2));

      await tester.pumpWidget(const SizedBox());
      await _wait(tester, 100);
      await tester.runAsync(env.dispose);
    },
  );

  testWidgets('weights list is editable and the residual warning shows', (
    tester,
  ) async {
    useDesignViewport(tester);
    final reader = FakeRawScaleReader(trueSlope: _slope, trueOffset: _offset);
    final env = await createTestEnv(
      scale: ScaleService(reader, settings: _serial),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => HardwareState(env.services),
        child: MaterialApp(
          theme: AppTheme.light,
          home: const ScaleCalibrationScreen(repeats: 1),
        ),
      ),
    );
    await _wait(tester);
    await _tap(tester, 'cal-record');
    await _tap(tester, 'cal-next');

    // 預設 100 g … 5 kg;移除 100 g、2 kg、5 kg,新增 250 g
    expect(find.byKey(const Key('cal-weight-5000')), findsOneWidget);
    for (final w in ['100', '2000', '5000']) {
      await _tap(tester, 'cal-remove-weight-$w');
    }
    await _tap(tester, 'cal-add-weight');
    for (final d in ['2', '5', '0']) {
      await tester.tap(find.byKey(Key('key-$d')));
      await tester.pump();
    }
    await _tap(tester, 'key-confirm');
    expect(find.byKey(const Key('cal-weight-250')), findsOneWidget);
    expect(find.byKey(const Key('cal-weight-100')), findsNothing);
    expect(_text(tester, 'cal-progress'), '進度 0 / 3');

    // 250 g、500 g 正常,1 kg 那次秤盤被碰到 (多 8 g)
    for (final w in [250.0, 500.0, 1008.0]) {
      reader.loadG = w;
      await _tap(tester, 'cal-record');
    }
    await _tap(tester, 'cal-next');
    expect(find.byKey(const Key('cal-residual-warning')), findsOneWidget);
    expect(find.byKey(const Key('cal-next')), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await _wait(tester, 100);
    await tester.runAsync(env.dispose);
  });

  testWidgets('no RAW lines with a non-firmware baud rate → baud warning', (
    tester,
  ) async {
    useDesignViewport(tester);
    final env = await createTestEnv(
      scale: ScaleService(
        _SilentReader(),
        settings: const ScaleSettings(kind: ScaleKind.serial, baudRate: 9600),
      ),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => HardwareState(env.services),
        child: MaterialApp(
          theme: AppTheme.light,
          home: const ScaleCalibrationScreen(),
        ),
      ),
    );
    await _wait(tester);
    expect(find.byKey(const Key('cal-no-data')), findsNothing);
    await _wait(tester, 3000);
    expect(_text(tester, 'cal-no-data'), contains('115200'));
    expect(_text(tester, 'cal-no-data'), contains('9600'));

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(env.dispose);
  });
}

/// 接上了但一行都沒收到 (例如鮑率不對,讀到的都不是 RAW 行)。
class _SilentReader extends FakeRawScaleReader {
  @override
  Stream<double> rawCounts() => Completer<double>().future.asStream();
}
