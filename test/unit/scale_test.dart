import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/data/models/weight_reading.dart';
import 'package:spoonfull_flutter_app/services/hardware/scale_service.dart';

/// 依序吐出指定讀數的假秤。
class _ScriptedReader extends ScaleReader {
  _ScriptedReader(this.values, {this.interval = Duration.zero});
  final List<WeightReading> values;
  final Duration interval;

  @override
  String get description => 'scripted';

  @override
  Stream<WeightReading> readings() async* {
    for (final v in values) {
      if (interval > Duration.zero) await Future<void>.delayed(interval);
      yield v;
    }
    // 之後維持最後一筆,模擬秤持續回報
    while (true) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      yield values.last;
    }
  }
}

WeightReading _r(double g, {bool stable = false}) =>
    WeightReading(grams: g, stable: stable);

void main() {
  group('HidScaleReader.parseReport', () {
    test('grams with report id, stable', () {
      // report 3, status 4 (stable), unit 2 (g), exp 0, 0x012C = 300
      final r = HidScaleReader.parseReport([3, 4, 2, 0, 0x2C, 0x01]);
      expect(r, isNotNull);
      expect(r!.grams, 300);
      expect(r.stable, isTrue);
    });

    test('negative exponent and kilograms', () {
      // 1234 * 10^-3 kg = 1.234 kg = 1234 g
      final r = HidScaleReader.parseReport([3, 4, 3, 0xFD, 0xD2, 0x04]);
      expect(r!.grams, closeTo(1234, 0.01));
    });

    test('ounces convert to grams, in-motion is not stable', () {
      // 10.0 oz: raw 100, exp -1, unit 11, status 3 (in motion)
      final r = HidScaleReader.parseReport([3, 3, 11, 0xFF, 100, 0]);
      expect(r!.grams, closeTo(283.5, 0.1));
      expect(r.stable, isFalse);
    });

    test('five-byte report without id and zero status', () {
      final r = HidScaleReader.parseReport([2, 2, 0, 0, 0]);
      expect(r!.grams, 0);
      expect(r.stable, isTrue);
    });

    test('fault / calibration statuses are dropped', () {
      expect(HidScaleReader.parseReport([3, 1, 2, 0, 5, 0]), isNull);
      expect(HidScaleReader.parseReport([3, 7, 2, 0, 5, 0]), isNull);
      expect(HidScaleReader.parseReport([3, 4]), isNull);
    });

    test('splitReports separates concatenated reports', () {
      final chunks = HidScaleReader.splitReports([
        3, 4, 2, 0, 10, 0, //
        3, 4, 2, 0, 20, 0,
      ]).toList();
      expect(chunks, hasLength(2));
      expect(HidScaleReader.parseReport(chunks[1])!.grams, 20);
    });
  });

  group('LineScaleReader.parseLine', () {
    test('serial protocol with ST/US flags and unit', () {
      final stable = LineScaleReader.parseLine('ST,GS,  123.4 g');
      expect(stable!.grams, closeTo(123.4, 0.001));
      expect(stable.stable, isTrue);

      final moving = LineScaleReader.parseLine('US,GS,  120.1 g');
      expect(moving!.grams, closeTo(120.1, 0.001));
      expect(moving.stable, isFalse);
    });

    test('kilograms, pounds and bare numbers', () {
      expect(
        LineScaleReader.parseLine('0.1234 kg')!.grams,
        closeTo(123.4, 0.001),
      );
      expect(LineScaleReader.parseLine('1.0 lb')!.grams, closeTo(453.59, 0.01));
      expect(LineScaleReader.parseLine('  -5 ')!.grams, -5);
      expect(LineScaleReader.parseLine('W: 87g')!.grams, 87);
    });

    test('bare numbers are not assumed stable (window decides)', () {
      expect(LineScaleReader.parseLine('123.4')!.stable, isFalse);
      expect(LineScaleReader.parseLine('0.5 kg')!.stable, isFalse);
    });

    test('garbage lines are ignored', () {
      expect(LineScaleReader.parseLine(''), isNull);
      expect(LineScaleReader.parseLine('ready'), isNull);
    });

    test('HX711 bridge error lines are not read as a weight', () {
      // 以前會取到 HX711 的 711,連續幾筆後還被判定為穩定的 711 g。
      expect(LineScaleReader.parseLine('ERR,HX711 not ready'), isNull);
      expect(LineScaleReader.parseLine('sensor HX711 busy'), isNull);
    });

    test('stability flags are matched as whole fields', () {
      expect(LineScaleReader.parseLine('UNSTABLE, 120.0 g')!.stable, isFalse);
      expect(LineScaleReader.parseLine('ST,GS,  5.0 g')!.stable, isTrue);
    });
  });

  group('ScaleService.readStable', () {
    const settings = ScaleSettings(kind: ScaleKind.mock);

    test('returns averaged value once readings settle', () async {
      final service = ScaleService(
        _ScriptedReader([
          _r(100), _r(380), _r(410), // 放上餐盒時晃動
          _r(420.5), _r(419.8), _r(420.1), _r(420.3), _r(419.9),
        ]),
        settings: settings,
      );
      final w = await service.readStable(
        timeout: const Duration(seconds: 2),
        window: 5,
        toleranceG: 2,
      );
      expect(w, isNotNull);
      expect(w!.stable, isTrue);
      expect(w.grams, closeTo(420.1, 0.2));
    });

    test('device-reported stable flag finishes early', () async {
      final service = ScaleService(
        _ScriptedReader([
          _r(300, stable: true),
          _r(300, stable: true),
          _r(300, stable: true),
        ]),
        settings: settings,
      );
      final w = await service.readStable(timeout: const Duration(seconds: 2));
      expect(w!.grams, 300);
      expect(w.stable, isTrue);
    });

    test('times out with last reading marked unstable', () async {
      final values = [for (var i = 0; i < 50; i++) _r(100.0 + (i % 2) * 30)];
      final service = ScaleService(
        _ScriptedReader(values, interval: const Duration(milliseconds: 5)),
        settings: settings,
      );
      final w = await service.readStable(
        timeout: const Duration(milliseconds: 150),
      );
      expect(w, isNotNull);
      expect(w!.stable, isFalse);
    });

    test('disabled scale returns null immediately', () async {
      final service = ScaleService(
        const NoScaleReader(),
        settings: const ScaleSettings(kind: ScaleKind.none),
      );
      expect(await service.readStable(), isNull);
    });

    test('mock reader settles on configured weight', () async {
      final service = ScaleService(
        const MockScaleReader(grams: 512, interval: Duration(milliseconds: 1)),
        settings: const ScaleSettings(kind: ScaleKind.mock, mockWeightG: 512),
      );
      final w = await service.readStable(timeout: const Duration(seconds: 3));
      // 模擬秤前幾筆帶隨機抖動 (±20 g):剛好落在穩定視窗 (2 g) 內的那筆會被算進平均,
      // 所以平均最多差不到 1 g,不是剛好 512。(原本容許 0.01 g,CI 上偶爾會失敗。)
      expect(w!.grams, closeTo(512, 1));
      expect(w.stable, isTrue);
    });

    test('mock reader without jitter reads the configured weight exactly', () async {
      final service = ScaleService(
        const MockScaleReader(
          grams: 512,
          interval: Duration(milliseconds: 1),
          unstableReadings: 0,
        ),
        settings: const ScaleSettings(kind: ScaleKind.mock, mockWeightG: 512),
      );
      final w = await service.readStable(timeout: const Duration(seconds: 3));
      expect(w!.grams, closeTo(512, 0.01));
      expect(w.stable, isTrue);
    });
  });

  group('samples and std_g (capture_meta.scale)', () {
    const settings = ScaleSettings(kind: ScaleKind.serial);

    test('stdOf is the population standard deviation', () {
      expect(ScaleService.stdOf(const []), 0);
      expect(ScaleService.stdOf([_r(420)]), 0);
      expect(ScaleService.stdOf([_r(100), _r(130)]), closeTo(15, 1e-9));
      // 2, 4, 4, 4, 5, 5, 7, 9 → 平均 5、母體標準差 2
      expect(
        ScaleService.stdOf([
          for (final g in <double>[2, 4, 4, 4, 5, 5, 7, 9]) _r(g),
        ]),
        closeTo(2, 1e-9),
      );
    });

    test('detectStable reports the window size and its spread', () {
      final w = ScaleService.detectStable(
        // 前兩筆 (放上餐盒時的晃動) 不在視窗內,不算進去。
        [
          _r(100),
          _r(380),
          _r(420.0),
          _r(420.4),
          _r(419.8),
          _r(420.2),
          _r(420.1),
        ],
        window: 5,
        toleranceG: 2,
      )!;
      expect(w.stable, isTrue);
      expect(w.grams, closeTo(420.1, 1e-9));
      expect(w.samples, 5);
      expect(w.stdG, closeTo(0.2, 1e-9));

      final flat = ScaleService.detectStable(
        [_r(300), _r(300), _r(300)],
        window: 3,
        toleranceG: 2,
      )!;
      expect(flat.samples, 3);
      expect(flat.stdG, 0);
    });

    test('single live readings carry no samples / std_g', () {
      final r = LineScaleReader.parseLine('ST,GS,  123.4 g')!;
      expect(r.samples, isNull);
      expect(r.stdG, isNull);
      // copyWith 保留 / 更新這兩個值
      final c = r.copyWith(samples: 4, stdG: 1.5);
      expect((c.samples, c.stdG), (4, 1.5));
      expect(c.copyWith(stable: false).samples, 4);
      expect(c.copyWith(stable: false).stdG, 1.5);
    });

    test('readStable (window settled) fills samples and std_g', () async {
      final service = ScaleService(
        _ScriptedReader([
          _r(100), _r(380), _r(410), // 放上餐盒時晃動
          _r(420.0), _r(420.4), _r(419.8), _r(420.2), _r(420.1),
        ]),
        settings: settings,
      );
      final w = (await service.readStable(
        timeout: const Duration(seconds: 2),
        window: 5,
        toleranceG: 2,
      ))!;
      expect(w.stable, isTrue);
      expect(w.grams, closeTo(420.1, 1e-9));
      expect(w.samples, 5);
      expect(w.stdG, closeTo(0.2, 1e-9));
    });

    test(
      'readStable (device-reported stable) fills samples and std_g',
      () async {
        // 秤自己說穩定:第 3 筆 ST 就結束,這時視窗還沒滿 → 用到目前為止的讀數。
        final service = ScaleService(
          _ScriptedReader([
            _r(290, stable: true),
            _r(300, stable: true),
            _r(310, stable: true),
          ]),
          settings: settings,
        );
        final w = (await service.readStable(
          timeout: const Duration(seconds: 2),
          window: 5,
          toleranceG: 2,
        ))!;
        expect(w.stable, isTrue);
        expect(w.grams, 310, reason: '回最後一筆');
        expect(w.samples, 3);
        expect(w.stdG, closeTo(8.16496580927726, 1e-9));
      },
    );

    test('readStable (timeout) reports the last window as unstable', () async {
      final values = [for (var i = 0; i < 50; i++) _r(100.0 + (i % 2) * 30)];
      final service = ScaleService(
        _ScriptedReader(values, interval: const Duration(milliseconds: 5)),
        settings: settings,
      );
      final w = (await service.readStable(
        timeout: const Duration(milliseconds: 150),
        window: 4,
        toleranceG: 2,
      ))!;
      expect(w.stable, isFalse);
      // 視窗裡 100 / 130 各兩筆 → 標準差 15。
      expect(w.samples, 4);
      expect(w.stdG, closeTo(15, 1e-9));
    });

    test(
      'readStable (timeout before the window fills) counts what it saw',
      () async {
        final service = ScaleService(
          _ScriptedReader([
            for (var i = 0; i < 10; i++) _r(100.0 + (i % 2) * 30),
          ], interval: const Duration(milliseconds: 60)),
          settings: settings,
        );
        // 60 ms 一筆、150 ms 逾時 → 只收到 100、130 兩筆。
        final w = (await service.readStable(
          timeout: const Duration(milliseconds: 150),
          window: 5,
          toleranceG: 2,
        ))!;
        expect(w.stable, isFalse);
        expect(w.grams, 130);
        expect(w.samples, 2);
        expect(w.stdG, closeTo(15, 1e-9));
      },
    );

    test('readStable with no readings at all returns null', () async {
      final service = ScaleService(const NoScaleReader(), settings: settings);
      expect(
        await service.readStable(timeout: const Duration(milliseconds: 50)),
        isNull,
      );
    });
  });

  test('detectStable requires a full window within tolerance', () {
    final recent = [_r(1), _r(2), _r(3)];
    expect(ScaleService.detectStable(recent, window: 5, toleranceG: 2), isNull);
    expect(
      ScaleService.detectStable(
        [_r(10), _r(10.5), _r(9.8), _r(10.2), _r(10.1)],
        window: 5,
        toleranceG: 2,
      )!.grams,
      closeTo(10.12, 0.01),
    );
    expect(
      ScaleService.detectStable(
        [_r(10), _r(30), _r(9.8), _r(10.2), _r(10.1)],
        window: 5,
        toleranceG: 2,
      ),
      isNull,
    );
  });
}
