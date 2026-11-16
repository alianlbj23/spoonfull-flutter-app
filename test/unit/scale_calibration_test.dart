import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/core/errors/app_exception.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/data/models/scale_calibration.dart';
import 'package:spoonfull_flutter_app/services/hardware/scale_calibration.dart';

/// 依 g = slope × (counts − offset) 產生合成量測點 (可加雜訊)。
List<ScaleCalibrationPoint> _synthetic({
  required double slope,
  required double offset,
  List<double> weights = const [0, 100, 500, 1000, 2000, 5000],
  int repeats = 1,
  double noiseG = 0,
  int seed = 1,
}) {
  final rnd = math.Random(seed);
  return [
    for (final w in weights)
      for (var i = 0; i < repeats; i++)
        ScaleCalibrationPoint(
          referenceG: w,
          rawCounts:
              (w + (rnd.nextDouble() * 2 - 1) * noiseG) / slope + offset,
        ),
  ];
}

void main() {
  group('ScaleCalibrationMath.fit', () {
    test('recovers exact slope and offset from noiseless data', () {
      // Zemic L6D 10 kg + HX711 128x 約 430 counts/g,空秤 8 萬多 counts
      const slope = 1 / 430.0;
      const offset = 84213.0;
      final fit = ScaleCalibrationMath.fit(
        _synthetic(slope: slope, offset: offset, repeats: 3),
      );
      expect(fit.slopeGPerCount, closeTo(slope, 1e-12));
      expect(fit.offsetCounts, closeTo(offset, 1e-4));
      expect(fit.r2, closeTo(1, 1e-12));
      expect(fit.residualsG, hasLength(18));
      for (final r in fit.residualsG) {
        expect(r.abs(), lessThan(1e-6));
      }
      expect(fit.maxAbsResidualG, lessThan(1e-6));
      expect(fit.exceedsResidualLimit, isFalse);
    });

    test('negative slope (reversed wiring) is a valid fit', () {
      const slope = -1 / 410.0;
      const offset = -12000.0;
      final fit = ScaleCalibrationMath.fit(
        _synthetic(slope: slope, offset: offset),
      );
      expect(fit.slopeGPerCount, closeTo(slope, 1e-12));
      expect(fit.offsetCounts, closeTo(offset, 1e-4));
      expect(fit.toGrams(offset + 1000 / slope), closeTo(1000, 1e-6));
    });

    test('noisy data: coefficients close, residuals reflect the noise', () {
      const slope = 1 / 430.0;
      const offset = 50000.0;
      final fit = ScaleCalibrationMath.fit(
        _synthetic(slope: slope, offset: offset, repeats: 3, noiseG: 0.5),
      );
      expect(fit.slopeGPerCount, closeTo(slope, slope * 1e-3));
      // 0.5 g 雜訊 ≈ 215 counts;偏移估計誤差遠小於此
      expect(fit.offsetCounts, closeTo(offset, 200));
      expect(fit.r2, greaterThan(0.99999));
      expect(fit.maxAbsResidualG, lessThan(1.0));
      expect(fit.exceedsResidualLimit, isFalse);
    });

    test('residual is fitted minus reference, per point in input order', () {
      // 1000 g 那點讀數偏高 10 g,殘差應為負 (擬合值比砝碼輕)
      const slope = 0.01;
      final points = [
        const ScaleCalibrationPoint(referenceG: 0, rawCounts: 0),
        const ScaleCalibrationPoint(referenceG: 500, rawCounts: 50000),
        const ScaleCalibrationPoint(referenceG: 1000, rawCounts: 101000),
        const ScaleCalibrationPoint(referenceG: 2000, rawCounts: 200000),
      ];
      final fit = ScaleCalibrationMath.fit(points);
      for (var i = 0; i < points.length; i++) {
        final p = points[i];
        expect(
          fit.residualsG[i],
          closeTo(fit.toGrams(p.rawCounts) - p.referenceG, 1e-9),
        );
      }
      expect(fit.slopeGPerCount, isNot(closeTo(slope, 1e-9)));
      expect(fit.maxAbsResidualG, greaterThan(2));
      expect(fit.exceedsResidualLimit, isTrue);
      expect(fit.r2, lessThan(1));
    });

    test('R² matches the textbook definition', () {
      final points = [
        const ScaleCalibrationPoint(referenceG: 0, rawCounts: 1),
        const ScaleCalibrationPoint(referenceG: 10, rawCounts: 12),
        const ScaleCalibrationPoint(referenceG: 20, rawCounts: 19),
        const ScaleCalibrationPoint(referenceG: 30, rawCounts: 33),
      ];
      final fit = ScaleCalibrationMath.fit(points);
      final mean = 15.0;
      var ssTot = 0.0, ssRes = 0.0;
      for (var i = 0; i < points.length; i++) {
        ssTot += math.pow(points[i].referenceG - mean, 2);
        ssRes += math.pow(fit.residualsG[i], 2);
      }
      expect(fit.r2, closeTo(1 - ssRes / ssTot, 1e-12));
    });

    test('degenerate input throws a user-facing error', () {
      Matcher fails = throwsA(
        isA<AppException>().having(
          (e) => e.code,
          'code',
          'SCALE_CALIBRATION',
        ),
      );
      expect(() => ScaleCalibrationMath.fit(const []), fails);
      expect(
        () => ScaleCalibrationMath.fit(const [
          ScaleCalibrationPoint(referenceG: 0, rawCounts: 100),
        ]),
        fails,
      );
      // 原始值都一樣 (秤沒接好 / 沒反應)
      expect(
        () => ScaleCalibrationMath.fit(const [
          ScaleCalibrationPoint(referenceG: 0, rawCounts: 100),
          ScaleCalibrationPoint(referenceG: 500, rawCounts: 100),
        ]),
        fails,
      );
      // 砝碼都一樣:無法分辨斜率
      expect(
        () => ScaleCalibrationMath.fit(const [
          ScaleCalibrationPoint(referenceG: 500, rawCounts: 100),
          ScaleCalibrationPoint(referenceG: 500, rawCounts: 200),
        ]),
        fails,
      );
      expect(
        () => ScaleCalibrationMath.fit(const [
          ScaleCalibrationPoint(referenceG: 0, rawCounts: double.nan),
          ScaleCalibrationPoint(referenceG: 500, rawCounts: 200),
        ]),
        fails,
      );
    });
  });

  group('statistics', () {
    test('sample standard deviation uses n − 1', () {
      // 2,4,4,4,5,5,7,9:母體 σ = 2,樣本 s = sqrt(32/7)
      expect(
        ScaleCalibrationMath.sampleStd([2, 4, 4, 4, 5, 5, 7, 9]),
        closeTo(math.sqrt(32 / 7), 1e-12),
      );
      expect(ScaleCalibrationMath.sampleStd(List.filled(10, 500.0)), 0);
      expect(
        () => ScaleCalibrationMath.sampleStd([1]),
        throwsA(isA<AppException>()),
      );
    });

    test('drift is max − min over the series', () {
      expect(ScaleCalibrationMath.drift([1000, 1000.4, 999.8, 1000.1]),
          closeTo(0.6, 1e-9));
      expect(ScaleCalibrationMath.drift([1000]), 0);
      expect(
        () => ScaleCalibrationMath.drift(const []),
        throwsA(isA<AppException>()),
      );
    });

    test('stableMean: window within tolerance → mean, else null', () {
      expect(
        ScaleCalibrationMath.stableMean(
          [0, 900, 1000, 1002, 998, 1001, 999],
          window: 5,
          tolerance: 5,
        ),
        closeTo(1000, 1e-9),
      );
      expect(
        ScaleCalibrationMath.stableMean(
          [1000, 1002, 1020],
          window: 3,
          tolerance: 5,
        ),
        isNull,
      );
      expect(
        ScaleCalibrationMath.stableMean([1000, 1000], window: 3, tolerance: 5),
        isNull,
      );
    });
  });

  group('ScaleCalibrationMath.build', () {
    test('turns a fit into a calibration with all fields', () {
      final points = _synthetic(slope: 0.002, offset: 1000);
      final fit = ScaleCalibrationMath.fit(points);
      final at = DateTime.utc(2026, 11, 16, 2);
      final cal = ScaleCalibrationMath.build(
        fit,
        points,
        at: at,
        repeatabilityStdG: 0.21,
        driftG: 0.4,
      );
      expect(cal.slopeGPerCount, fit.slopeGPerCount);
      expect(cal.offsetCounts, fit.offsetCounts);
      expect(cal.points, points);
      expect(cal.residualsG, fit.residualsG);
      expect(cal.r2, fit.r2);
      expect(cal.repeatabilityStdG, 0.21);
      expect(cal.driftG, 0.4);
      expect(cal.calibratedAt, at);
      expect(cal.toGrams(1000 + 500 / 0.002), closeTo(500, 1e-6));
    });
  });

  group('ScaleCalibration JSON', () {
    final cal = ScaleCalibration(
      slopeGPerCount: 0.0023255,
      offsetCounts: 84213.5,
      calibratedAt: DateTime.utc(2026, 11, 16, 2, 3, 4),
      points: const [
        ScaleCalibrationPoint(referenceG: 0, rawCounts: 84213.5),
        ScaleCalibrationPoint(referenceG: 100, rawCounts: 127214),
      ],
      residualsG: const [0.01, -0.02],
      r2: 0.999999,
      repeatabilityStdG: 0.12,
      driftG: 0.5,
      taredAt: DateTime.utc(2026, 11, 17, 0, 30),
    );

    test('round trip through ScaleSettings / HardwareConfig', () {
      final config = HardwareConfig(
        scale: ScaleSettings(
          kind: ScaleKind.serial,
          device: '/dev/ttyUSB0',
          baudRate: 115200,
          calibration: cal,
        ),
      );
      final back = HardwareConfig.fromJson(
        jsonDecode(jsonEncode(config.toJson())) as Map<String, Object?>,
      );
      final c = back.scale.calibration!;
      expect(back.scale.kind, ScaleKind.serial);
      expect(back.scale.baudRate, 115200);
      expect(c.slopeGPerCount, cal.slopeGPerCount);
      expect(c.offsetCounts, cal.offsetCounts);
      expect(c.calibratedAt, cal.calibratedAt);
      expect(c.points, cal.points);
      expect(c.residualsG, cal.residualsG);
      expect(c.r2, cal.r2);
      expect(c.repeatabilityStdG, 0.12);
      expect(c.driftG, 0.5);
      expect(c.taredAt, cal.taredAt);
      expect(c.maxAbsResidualG, 0.02);
    });

    test('JSON uses the spec field names', () {
      final json = cal.toJson();
      expect(
        json.keys,
        containsAll([
          'slope_g_per_count',
          'offset_counts',
          'calibrated_at',
          'points',
          'residuals',
          'r2',
          'repeatability_std_g',
          'drift_g',
        ]),
      );
      expect((json['points'] as List).first, {
        'reference_g': 0.0,
        'raw_counts': 84213.5,
      });
    });

    test('legacy settings without calibration still load', () {
      final legacy = {
        'kind': 'serial',
        'device': '/dev/ttyACM0',
        'baud_rate': 115200,
        'host': '127.0.0.1',
        'port': 9100,
        'mock_weight_g': 420,
      };
      final s = ScaleSettings.fromJson(legacy);
      expect(s.kind, ScaleKind.serial);
      expect(s.device, '/dev/ttyACM0');
      expect(s.calibration, isNull);
      expect(s.toJson().containsKey('calibration'), isFalse);
    });

    test('broken calibration is dropped instead of failing the settings', () {
      final s = ScaleSettings.fromJson({
        'kind': 'tcp',
        'calibration': {'slope_g_per_count': 0, 'offset_counts': 1},
      });
      expect(s.kind, ScaleKind.tcp);
      expect(s.calibration, isNull);
      expect(
        ScaleSettings.fromJson({'kind': 'tcp', 'calibration': 'oops'})
            .calibration,
        isNull,
      );
    });

    test('copyWith keeps or clears calibration', () {
      final s = ScaleSettings(kind: ScaleKind.serial, calibration: cal);
      expect(s.copyWith(port: 1).calibration, same(cal));
      expect(s.copyWith(clearCalibration: true).calibration, isNull);
      expect(
        s.copyWith(calibration: cal.copyWith(offsetCounts: 1)).calibration!
            .offsetCounts,
        1,
      );
    });
  });
}
