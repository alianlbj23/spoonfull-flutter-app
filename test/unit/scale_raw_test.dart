import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/core/errors/app_exception.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/data/models/scale_calibration.dart';
import 'package:spoonfull_flutter_app/services/calibration_log.dart';
import 'package:spoonfull_flutter_app/services/hardware/scale_service.dart';

import '../helpers/test_services.dart';

final _cal = ScaleCalibration(
  slopeGPerCount: 0.01,
  offsetCounts: 1000,
  calibratedAt: DateTime.utc(2026, 11, 16),
);

/// 依序吐出指定 counts,之後一直重複最後一筆。
class _CountsReader extends FakeRawScaleReader {
  _CountsReader(this.values) : super(interval: const Duration(milliseconds: 1));
  final List<double> values;

  @override
  Stream<double> rawCounts() async* {
    for (final v in values) {
      await Future<void>.delayed(interval);
      yield v;
    }
    while (true) {
      await Future<void>.delayed(interval);
      yield values.last;
    }
  }
}

void main() {
  group('LineScaleReader.parseRaw', () {
    test('ESP32 RAW lines give integer counts', () {
      expect(LineScaleReader.parseRaw('RAW,123456'), 123456);
      expect(LineScaleReader.parseRaw('RAW,-42\r'), -42);
      expect(LineScaleReader.parseRaw('raw, 8388607'), 8388607);
    });

    test('acknowledgements, errors and garbage are not readings', () {
      expect(LineScaleReader.parseRaw('OK,TARE'), isNull);
      expect(LineScaleReader.parseRaw('ERR,HX711 not ready'), isNull);
      expect(LineScaleReader.parseRaw(''), isNull);
      expect(LineScaleReader.parseRaw('RAW,'), isNull);
      expect(LineScaleReader.parseRaw('RAW,12x'), isNull);
    });

    test('every firmware reply / error line is skipped', () {
      for (final line in [
        'OK,TARE',
        'OK,INFO,esp32_hx711,1.0',
        'ERR,HX711_TIMEOUT',
        'ERR,UNKNOWN_CMD',
      ]) {
        expect(LineScaleReader.parseRaw(line), isNull, reason: line);
        expect(LineScaleReader.parseLine(line), isNull, reason: line);
        expect(
          LineScaleReader.parseLine(line, calibration: _cal),
          isNull,
          reason: line,
        );
      }
    });

    test('other numeric lines are taken as-is (units ignored)', () {
      expect(LineScaleReader.parseRaw('ST,GS,  123.4 g'), 123.4);
      expect(LineScaleReader.parseRaw('0.5 kg'), 0.5);
    });
  });

  group('LineScaleReader.parseLine', () {
    test('OK,TARE is ignored with and without calibration', () {
      expect(LineScaleReader.parseLine('OK,TARE'), isNull);
      expect(LineScaleReader.parseLine('OK,TARE', calibration: _cal), isNull);
    });

    test('without calibration the number stays grams (old behaviour)', () {
      expect(LineScaleReader.parseLine('RAW,1500')!.grams, 1500);
      expect(LineScaleReader.parseLine('0.25 kg')!.grams, 250);
    });

    test('with calibration counts convert: (counts − offset) × slope', () {
      final r = LineScaleReader.parseLine('RAW,43000', calibration: _cal)!;
      expect(r.grams, closeTo(420, 1e-9));
      expect(r.stable, isFalse);
      expect(r.raw, 'RAW,43000');
      expect(
        LineScaleReader.parseLine('RAW,500', calibration: _cal)!.grams,
        closeTo(-5, 1e-9),
      );
      expect(
        LineScaleReader.parseLine('ERR,HX711 not ready', calibration: _cal),
        isNull,
      );
    });

    test('ScaleReader.create hands the calibration to serial / tcp', () {
      final serial = ScaleReader.create(
        ScaleSettings(
          kind: ScaleKind.serial,
          device: '/dev/ttyUSB0',
          baudRate: 115200,
          calibration: _cal,
        ),
      );
      expect(serial, isA<LineScaleReader>());
      expect((serial as LineScaleReader).calibration, same(_cal));
      expect(serial.baudRate, 115200);
      expect(serial.supportsRawCounts, isTrue);
      final tcp = ScaleReader.create(
        ScaleSettings(kind: ScaleKind.tcp, calibration: _cal),
      );
      expect((tcp as LineScaleReader).calibration, same(_cal));
      expect(const MockScaleReader().supportsRawCounts, isFalse);
    });
  });

  test('new settings default to the firmware baud; stored baud is kept', () {
    expect(const ScaleSettings().baudRate, 115200);
    expect(
      ScaleSettings.fromJson({'kind': 'serial', 'baud_rate': 9600}).baudRate,
      9600,
    );
  });

  group('LineScaleReader over TCP', () {
    late ServerSocket server;

    setUp(() async {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((client) {
        // 讀取端拿到兩筆就斷線,伺服器這邊的錯誤不用管。
        client.done.ignore();
        client.listen(null, onError: (_) {});
        client.write('OK,TARE\nRAW,1000\nERR,HX711 not ready\nRAW,43000\n');
      });
    });

    tearDown(() => server.close());

    test('readings convert with calibration, rawCounts gives counts', () async {
      final reader = LineScaleReader.tcp(
        '127.0.0.1',
        server.port,
        calibration: _cal,
      );
      final grams = await reader.readings().take(2).toList();
      expect(grams.map((r) => r.grams), [0, closeTo(420, 1e-9)]);
      final raw = await reader.rawCounts().take(2).toList();
      expect(raw, [1000, 43000]);
    });
  });

  group('raw stability and tare', () {
    test('readStableRaw returns the mean once the window settles', () async {
      final reader = _CountsReader([0, 50000, 99990, 100010, 100000]);
      final scale = ScaleService(
        reader,
        settings: ScaleSettings(kind: ScaleKind.serial, calibration: _cal),
      );
      // 容許 2 g = 200 counts (校正斜率 0.01)
      final v = await scale.readStableRaw(window: 3);
      expect(v, closeTo(100000, 10));
    });

    test(
      'readStableRaw gives up (null) while the value keeps moving',
      () async {
        final reader = _CountsReader(List.generate(400, (i) => i * 1000.0));
        final scale = ScaleService(
          reader,
          settings: ScaleSettings(kind: ScaleKind.serial, calibration: _cal),
        );
        expect(
          await scale.readStableRaw(timeout: const Duration(milliseconds: 100)),
          isNull,
        );
      },
    );

    test('uncalibrated tolerance uses the provisional slope', () {
      final scale = ScaleService(
        FakeRawScaleReader(),
        settings: const ScaleSettings(kind: ScaleKind.serial),
      );
      expect(scale.countsTolerance(2), closeTo(860, 1e-9));
      final calibrated = ScaleService(
        FakeRawScaleReader(),
        settings: ScaleSettings(kind: ScaleKind.serial, calibration: _cal),
      );
      expect(calibrated.countsTolerance(2), closeTo(200, 1e-9));
    });

    test('tare moves only the offset to the current raw value', () async {
      final reader = FakeRawScaleReader(
        trueSlope: 0.01,
        trueOffset: 1234,
        interval: const Duration(milliseconds: 1),
      );
      final scale = ScaleService(
        reader,
        settings: ScaleSettings(kind: ScaleKind.serial, calibration: _cal),
      );
      final next = await scale.tare(now: DateTime.utc(2026, 11, 17));
      expect(next.calibration!.offsetCounts, closeTo(1234, 1e-9));
      expect(next.calibration!.slopeGPerCount, 0.01);
      expect(next.calibration!.taredAt, DateTime.utc(2026, 11, 17));
      expect(next.kind, ScaleKind.serial);
      expect(reader.openStreams, 0);
    });

    test('tare without calibration is refused', () async {
      final scale = ScaleService(
        FakeRawScaleReader(),
        settings: const ScaleSettings(kind: ScaleKind.serial),
      );
      await expectLater(
        scale.tare(),
        throwsA(
          isA<AppException>().having(
            (e) => e.code,
            'code',
            'SCALE_NOT_CALIBRATED',
          ),
        ),
      );
    });

    test('HardwareService.tareScale persists the offset and logs it', () async {
      final reader = FakeRawScaleReader(
        trueSlope: 0.01,
        trueOffset: 5000,
        interval: const Duration(milliseconds: 1),
      );
      final settings = ScaleSettings(kind: ScaleKind.serial, calibration: _cal);
      final env = await createTestEnv(
        scale: ScaleService(reader, settings: settings),
      );
      addTearDown(env.dispose);
      final hw = env.services.hardware;
      await hw.apply(hw.config.copyWith(scale: settings));

      final cal = await hw.tareScale();
      expect(cal.offsetCounts, closeTo(5000, 1e-9));
      // 重新從儲存讀回
      final stored = env.services.hardware.config.scale.calibration!;
      expect(stored.offsetCounts, closeTo(5000, 1e-9));
      expect(stored.slopeGPerCount, 0.01);
      expect(stored.taredAt, isNotNull);

      final lines = File(env.calibrationLogPath).readAsLinesSync();
      expect(lines, hasLength(1));
      final entry = jsonDecode(lines.single) as Map<String, Object?>;
      expect(entry['item'], 'tare');
      expect((entry['result'] as Map)['offset_counts'], closeTo(5000, 1e-9));
      // 舊 offset 1000 → 新 5000:4000 counts × 0.01 = 40 g
      expect((entry['result'] as Map)['change_g'], closeTo(40, 1e-9));
    });

    test(
      'saveScaleCalibration logs the operator (empty when not given)',
      () async {
        final env = await createTestEnv();
        addTearDown(env.dispose);
        final hw = env.services.hardware;

        await hw.saveScaleCalibration(_cal);
        await hw.saveScaleCalibration(_cal, operator: '  王小明 ');

        final entries = [
          for (final l in File(env.calibrationLogPath).readAsLinesSync())
            jsonDecode(l) as Map<String, Object?>,
        ];
        expect(entries, hasLength(2));
        for (final e in entries) {
          expect(e['item'], 'scale');
          expect(e.keys, ['at', 'item', 'camera_serial', 'result', 'operator']);
          expect((e['result'] as Map).containsKey('environment'), isFalse);
        }
        expect(entries[0]['operator'], '');
        expect(entries[1]['operator'], '王小明');
      },
    );
  });

  group('CalibrationLog', () {
    test('default path follows XDG_CONFIG_HOME, then HOME', () {
      expect(
        CalibrationLog.defaultPath({'XDG_CONFIG_HOME': '/x', 'HOME': '/h'}),
        '/x/spoonfull/calibration_log.jsonl',
      );
      expect(
        CalibrationLog.defaultPath({'HOME': '/home/pi'}),
        '/home/pi/.config/spoonfull/calibration_log.jsonl',
      );
    });

    test('timestamps carry the local UTC offset', () {
      final s = CalibrationLog.isoWithOffset(DateTime(2026, 11, 16, 10, 2, 11));
      expect(s, startsWith('2026-11-16T10:02:11'));
      expect(s, matches(RegExp(r'[+-]\d\d:\d\d$')));
    });

    test('append creates the folder; entries are newest first', () async {
      final dir = Directory.systemTemp.createTempSync('cal_log');
      addTearDown(() => dir.deleteSync(recursive: true));
      final log = CalibrationLog(path: '${dir.path}/a/b/log.jsonl');
      await log.append(
        CalibrationLogEntry(at: DateTime(2026, 1, 1), item: 'tare'),
      );
      await log.append(
        CalibrationLogEntry(
          at: DateTime(2026, 2, 1),
          item: 'scale',
          result: {'r2': 0.9999},
        ),
      );
      File(log.path).writeAsStringSync('not json\n', mode: FileMode.append);
      final entries = await log.entries();
      expect(entries.map((e) => e.item), ['scale', 'tare']);
      expect(entries.first.result['r2'], 0.9999);
    });
  });
}
