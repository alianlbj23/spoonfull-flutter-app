import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/config/app_constants.dart';
import 'package:spoonfull_flutter_app/core/errors/app_exception.dart';
import 'package:spoonfull_flutter_app/data/api/mock_api_repository.dart';
import 'package:spoonfull_flutter_app/data/models/api_models.dart';
import 'package:spoonfull_flutter_app/services/calibration_log.dart';
import 'package:spoonfull_flutter_app/services/calibration_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/camera_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/depth_image.dart';

import '../helpers/test_services.dart';

/// 記下每次拍攝要求的 `frames` 的模擬 RGB-D 相機。
class _FramesCamera extends MockCameraService {
  _FramesCamera({super.withDepth = true}) : super(width: 320, height: 240);

  final frames = <int>[];

  @override
  Future<RawCapture?> capture(String outputPath, {int frames = 1}) {
    this.frames.add(frames);
    return super.capture(outputPath, frames: frames);
  }
}

/// 上傳當下看一眼檔案 (上傳完機台就刪掉了);[failWith] 模擬 server / 網路錯誤。
class _InspectingApi extends MockApiRepository {
  _InspectingApi() : super(latency: Duration.zero, pendingPolls: 0);

  Exception? failWith;
  int calls = 0;
  final metas = <Map<String, Object?>>[];
  final colorSizes = <(int, int)>[];
  final depthSizes = <(int, int, int)>[];

  @override
  Future<CalibrationResult> uploadCalibration(CalibrationUpload upload) async {
    calls++;
    final color = pngHeader(File(upload.imagePath).readAsBytesSync())!;
    final depth = pngHeader(File(upload.depthPath).readAsBytesSync())!;
    colorSizes.add((color.width, color.height));
    depthSizes.add((depth.width, depth.height, depth.bitDepth));
    metas.add(
      (jsonDecode(File(upload.captureMetaPath).readAsStringSync()) as Map)
          .cast<String, Object?>(),
    );
    final error = failWith;
    if (error != null) throw error;
    return super.uploadCalibration(upload);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TestEnv env;
  late _InspectingApi api;
  late _FramesCamera camera;
  late DateTime now;
  Duration? uptime;

  CalibrationService serviceFor(TestEnv e) => CalibrationService(
    api: api,
    hardware: e.services.hardware,
    storage: e.services.storage,
    connectivity: e.connectivity,
    clock: () => now,
    uptime: () => uptime,
  );

  late CalibrationService service;

  setUp(() async {
    api = _InspectingApi();
    camera = _FramesCamera();
    now = DateTime.now();
    uptime = const Duration(hours: 1);
    env = await createTestEnv(api: api, prefs: configuredPrefs, camera: camera);
    service = serviceFor(env);
  });

  tearDown(() => env.dispose());

  Future<List<String>> localFiles() async =>
      (await env.services.hardware.imagesDirectory())
          .listSync()
          .map((f) => f.path)
          .toList();

  Future<List<CalibrationLogEntry>> logEntries() =>
      CalibrationLog(path: env.calibrationLogPath).entries();

  test('AppServices exposes the calibration service', () {
    expect(env.services.calibration, isA<CalibrationService>());
    expect(env.services.calibration.applicable, isTrue);
    expect(env.services.calibration.lastCalibration, isNull);
    expect(env.services.calibration.lastDailyCheck, isNull);
  });

  test(
    'calibration shoots 30 frames, uploads and remembers the result',
    () async {
      expect(service.lastCalibration, isNull);
      final before = DateTime.now();
      final record = await service.run(CalibrationKind.calibration);
      final after = DateTime.now();

      expect(AppConstants.calibrationDepthFrames, 30);
      expect(camera.frames, [30]);

      // 上傳內容:kind、機台、拍攝時間、去重鍵;檔案是彩色 PNG + 原始深度 + capture_meta。
      final sent = api.calibrationUploads.single;
      expect(sent.kind, CalibrationKind.calibration);
      expect(sent.fields['kind'], 'calibration');
      expect(sent.deviceId, env.services.storage.deviceConfig.deviceId);
      expect(sent.captureTime, record.at.millisecondsSinceEpoch ~/ 1000);
      expect(
        sent.clientRecordId,
        matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-')),
      );
      expect(sent.imagePath, endsWith('.png'));
      expect(sent.depthPath, endsWith('_depth.png'));
      expect(sent.captureMetaPath, endsWith('_depth.json'));
      expect(api.colorSizes.single, (320, 240));
      expect(api.depthSizes.single, (
        camera.depthWidth,
        camera.depthHeight,
        16,
      ));
      final meta = api.metas.single;
      expect(meta['schema_version'], '1.0');
      expect((meta['depth'] as Map)['frames_merged'], 30);
      expect(meta['scale'], isNull, reason: '校正不讀秤');

      // 結果
      expect(record.kind, CalibrationKind.calibration);
      expect(record.ok, isTrue);
      expect(record.result.status, 'ok');
      expect(record.result.calibrationId, 'CAL-1');
      expect(record.result.stats['inlier_ratio'], 0.97);
      expect(record.cameraSerial, MockCameraService.mockSerial);
      expect(record.at.isBefore(before), isFalse, reason: '快門時間');
      expect(record.at.isAfter(after), isFalse);
      expect(record.message, '空秤校正合格,世界座標已建立');

      // 存進偏好設定:換一個 service (App 重開) 還讀得到。
      final saved = serviceFor(env).lastCalibration!;
      expect(saved.kind, CalibrationKind.calibration);
      expect(saved.ok, isTrue);
      expect(saved.at, record.at);
      expect(saved.cameraSerial, MockCameraService.mockSerial);
      expect(saved.result.calibrationId, 'CAL-1');
      expect(saved.result.stats, record.result.stats);
      expect(service.lastDailyCheck, isNull);
      expect(
        (env.services.storage.calibrationStatus['last_calibration']
            as Map)['status'],
        'ok',
      );
    },
  );

  test('daily check shoots 15 frames and is stored separately', () async {
    await service.run(CalibrationKind.calibration);
    final record = await service.run(CalibrationKind.dailyCheck);

    expect(AppConstants.mealDepthFrames, 15);
    expect(camera.frames, [30, 15]);
    expect(api.calibrationUploads.last.kind, CalibrationKind.dailyCheck);
    expect(api.calibrationUploads.last.fields['kind'], 'daily_check');
    expect((api.metas.last['depth'] as Map)['frames_merged'], 15);
    expect(
      api.calibrationUploads.map((u) => u.clientRecordId).toSet(),
      hasLength(2),
      reason: '每次上傳一個新的去重鍵',
    );

    expect(record.kind, CalibrationKind.dailyCheck);
    expect(record.ok, isTrue);
    expect(record.message, '每日檢查合格,可以開始拍攝');
    expect(record.result.stats['marker_shift_mm'], 0.4);

    final daily = service.lastDailyCheck!;
    expect(daily.kind, CalibrationKind.dailyCheck);
    expect(daily.result.calibrationId, record.result.calibrationId);
    // 空秤校正的結果還在,沒有被蓋掉。
    expect(service.lastCalibration!.kind, CalibrationKind.calibration);
    expect(service.lastCalibration!.result.calibrationId, 'CAL-1');
  });

  test('a failed result is returned, not thrown, and remembered', () async {
    // 還沒做過空秤校正就做每日檢查。
    final record = await service.run(CalibrationKind.dailyCheck);
    expect(record.ok, isFalse);
    expect(record.result.status, 'failed');
    expect(record.result.reason, 'no_calibration');
    expect(record.message, '這台機器還沒有合格的空秤校正,請先做空秤校正');
    expect(CalibrationService.needsRecalibration(record.result), isTrue);

    final saved = service.lastDailyCheck!;
    expect(saved.ok, isFalse);
    expect(saved.result.reason, 'no_calibration');
    expect(service.lastCalibration, isNull);
    expect(service.checkedToday, isFalse, reason: '不合格不算做過');
    expect(service.dailyCheckDue, isTrue);

    // 空秤校正不合格 (秤盤上有東西)。
    api.nextCalibrationFailure = 'plate_not_empty';
    final failed = await service.run(CalibrationKind.calibration);
    expect(failed.ok, isFalse);
    expect(failed.result.reason, 'plate_not_empty');
    expect(failed.message, '秤盤上有東西,請清空秤盤重拍');
    expect(CalibrationService.needsRecalibration(failed.result), isFalse);
    expect(service.lastCalibration!.ok, isFalse);
    expect(service.checkedToday, isFalse);

    // 重拍合格後蓋掉上一次的不合格。
    final retry = await service.run(CalibrationKind.calibration);
    expect(retry.ok, isTrue);
    expect(service.lastCalibration!.ok, isTrue);
    expect(service.checkedToday, isTrue);
  });

  test('checkedToday / dailyCheckDue follow the injected clock', () async {
    expect(service.checkedToday, isFalse);
    expect(service.dailyCheckDue, isTrue);

    // 合格的空秤校正當天也算檢查過。
    await service.run(CalibrationKind.calibration);
    expect(service.checkedToday, isTrue);
    expect(service.dailyCheckDue, isFalse);

    // 隔天開機:要再做每日檢查。
    final today = now;
    now = today.add(const Duration(days: 1));
    expect(service.checkedToday, isFalse);
    expect(service.dailyCheckDue, isTrue);

    await service.run(CalibrationKind.dailyCheck);
    // 紀錄的時間是快門時間 (今天),時鐘還在明天 → 還是沒做。
    expect(service.checkedToday, isFalse);
    now = today;
    expect(service.checkedToday, isTrue);
    expect(service.dailyCheckDue, isFalse);

    // 同一天的深夜還算今天;一個月後同一日不算。
    now = DateTime(today.year, today.month, today.day, 23, 59, 59);
    expect(service.checkedToday, isTrue);
    now = DateTime(today.year, today.month + 1, today.day);
    expect(service.checkedToday, isFalse);
    now = DateTime(today.year + 1, today.month, today.day);
    expect(service.checkedToday, isFalse);
  });

  test('results are appended to the calibration log', () async {
    await service.run(CalibrationKind.calibration);
    await service.run(CalibrationKind.dailyCheck);
    api.nextCalibrationFailure = 'marker_shift';
    await service.run(CalibrationKind.dailyCheck);

    final lines = File(env.calibrationLogPath).readAsLinesSync();
    expect(lines, hasLength(3));
    final items = [for (final l in lines) jsonDecode(l) as Map];
    expect(items.map((e) => e['item']), [
      'world_calibration',
      'daily_check',
      'daily_check',
    ]);
    for (final e in items) {
      expect(e['camera_serial'], MockCameraService.mockSerial);
      // 沒填操作人員 / 溫濕度:格式不變,operator 是空字串,沒有 environment。
      expect(e.keys, ['at', 'item', 'camera_serial', 'result', 'operator']);
      expect(e['operator'], '');
      expect((e['result'] as Map).containsKey('environment'), isFalse);
    }
    expect(items[0]['result'], {
      'calibration_id': 'CAL-1',
      'status': 'ok',
      'reason': null,
      'stats': {'inlier_ratio': 0.97, 'rms_mm': 0.6, 'tilt_deg': 1.8},
    });
    expect(items[1]['result']['status'], 'ok');
    expect(items[2]['result']['status'], 'failed');
    expect(items[2]['result']['reason'], 'marker_shift');
    expect(items[2]['result']['stats'], isA<Map>());

    final entries = await logEntries();
    expect(entries, hasLength(3));
    // 紀錄的時間是快門時間 (寫到秒,帶時區)。
    expect(
      entries
          .firstWhere((e) => e.item == 'world_calibration')
          .at
          .isAtSameMomentAs(
            service.lastCalibration!.at.copyWith(
              millisecond: 0,
              microsecond: 0,
            ),
          ),
      isTrue,
    );
  });

  test('operator and environment go to the log and the last result, '
      'not to the upload', () async {
    final record = await service.run(
      CalibrationKind.calibration,
      operator: '  王小明 ',
      environment: const CalibrationEnvironment(
        temperatureC: 23.1,
        humidityPct: 55,
      ),
    );
    expect(record.operator, '王小明');
    expect(record.environment.temperatureC, 23.1);
    expect(record.environment.humidityPct, 55.0);
    expect(record.attribution, '操作人員 王小明 · 23.1 °C · 55 %');

    // 只填溫度、沒填名字 (不合格的結果也照記)。
    api.nextCalibrationFailure = 'marker_shift';
    await service.run(
      CalibrationKind.dailyCheck,
      environment: const CalibrationEnvironment(temperatureC: -2.5),
    );
    // 只填名字。
    await service.run(CalibrationKind.dailyCheck, operator: 'Lin');

    final items = [
      for (final l in File(env.calibrationLogPath).readAsLinesSync())
        jsonDecode(l) as Map<String, Object?>,
    ];
    expect(items, hasLength(3));
    for (final e in items) {
      expect(e.keys, ['at', 'item', 'camera_serial', 'result', 'operator']);
    }
    expect(items[0]['item'], 'world_calibration');
    expect(items[0]['operator'], '王小明');
    expect(items[0]['result'], {
      'calibration_id': 'CAL-1',
      'status': 'ok',
      'reason': null,
      'stats': {'inlier_ratio': 0.97, 'rms_mm': 0.6, 'tilt_deg': 1.8},
      'environment': {'temperature_c': 23.1, 'humidity_pct': 55.0},
    });
    expect(items[1]['operator'], '');
    expect((items[1]['result'] as Map)['status'], 'failed');
    expect((items[1]['result'] as Map)['environment'], {'temperature_c': -2.5});
    expect(items[2]['operator'], 'Lin');
    expect((items[2]['result'] as Map).containsKey('environment'), isFalse);

    // 讀回來 (CalibrationLog) 也看得到。
    final entries = await logEntries();
    expect(entries.map((e) => e.operator).toSet(), {'王小明', '', 'Lin'});

    // 上次結果也留著 (App 重開還在)。
    final saved = serviceFor(env).lastCalibration!;
    expect(saved.operator, '王小明');
    expect(saved.environment.temperatureC, 23.1);
    expect(saved.environment.humidityPct, 55.0);
    expect(saved.result.calibrationId, 'CAL-1');
    final daily = serviceFor(env).lastDailyCheck!;
    expect(daily.operator, 'Lin');
    expect(daily.environment.isEmpty, isTrue);
    expect(daily.attribution, '操作人員 Lin');

    // 不上傳:欄位和沒填時一樣,server 的 API 沒有這些欄位。
    expect(api.calibrationUploads, hasLength(3));
    for (final sent in api.calibrationUploads) {
      expect(sent.fields.keys, [
        'kind',
        'device_id',
        'capture_time',
        'client_record_id',
      ]);
      expect(sent.fields.values.join('|'), isNot(contains('王小明')));
    }
    for (final meta in api.metas) {
      final text = jsonEncode(meta);
      expect(text, isNot(contains('王小明')));
      expect(text, isNot(contains('temperature_c')));
      expect(text, isNot(contains('humidity_pct')));
    }
  });

  group('CalibrationEnvironment', () {
    (double?, String?) temperature(String text) =>
        CalibrationEnvironment.parseInput(
          text,
          name: '溫度',
          unit: '°C',
          min: CalibrationEnvironment.minTemperatureC,
          max: CalibrationEnvironment.maxTemperatureC,
        );
    (double?, String?) humidity(String text) =>
        CalibrationEnvironment.parseInput(
          text,
          name: '濕度',
          unit: '%',
          min: CalibrationEnvironment.minHumidityPct,
          max: CalibrationEnvironment.maxHumidityPct,
        );

    test('blank input is allowed', () {
      expect(temperature(''), (null, null));
      expect(humidity('   '), (null, null));
    });

    test('numbers in range are accepted, decimals and negatives included', () {
      expect(temperature(' 23.1 '), (23.1, null));
      expect(temperature('-10'), (-10.0, null));
      expect(temperature('60'), (60.0, null));
      expect(humidity('0'), (0.0, null));
      expect(humidity('55.5'), (55.5, null));
      expect(humidity('100'), (100.0, null));
    });

    test('non-numeric and out-of-range input is rejected with a message', () {
      for (final bad in ['abc', '23,1', '23 度', 'NaN', 'Infinity', '--1']) {
        final (value, error) = temperature(bad);
        expect(value, isNull, reason: bad);
        expect(error, '溫度請輸入數字 (可不填)', reason: bad);
      }
      expect(temperature('-10.1'), (null, '溫度要在 -10 到 60 °C 之間'));
      expect(temperature('60.5'), (null, '溫度要在 -10 到 60 °C 之間'));
      expect(humidity('-1'), (null, '濕度要在 0 到 100 % 之間'));
      expect(humidity('101'), (null, '濕度要在 0 到 100 % 之間'));
    });

    test('toJson keeps only the filled keys; parse tolerates junk', () {
      expect(CalibrationEnvironment.none.isEmpty, isTrue);
      expect(CalibrationEnvironment.none.toJson(), isEmpty);
      expect(CalibrationEnvironment.none.label, '');
      const humid = CalibrationEnvironment(humidityPct: 61.5);
      expect(humid.isEmpty, isFalse);
      expect(humid.toJson(), {'humidity_pct': 61.5});
      expect(humid.label, '61.5 %');

      expect(CalibrationEnvironment.parse(null).isEmpty, isTrue);
      expect(CalibrationEnvironment.parse('x').isEmpty, isTrue);
      final parsed = CalibrationEnvironment.parse(const {
        'temperature_c': 23,
        'humidity_pct': 'wet',
      });
      expect(parsed.temperatureC, 23.0);
      expect(parsed.humidityPct, isNull);
    });
  });

  test('local files are deleted after a successful upload', () async {
    await service.run(CalibrationKind.calibration);
    expect(await localFiles(), isEmpty);
    final sent = api.calibrationUploads.single;
    expect(File(sent.imagePath).existsSync(), isFalse);
    expect(File(sent.depthPath).existsSync(), isFalse);
    expect(File(sent.captureMetaPath).existsSync(), isFalse);

    // 不合格也一樣不留檔。
    api.nextCalibrationFailure = 'markers_missing';
    await service.run(CalibrationKind.calibration);
    expect(await localFiles(), isEmpty);
  });

  test(
    'upload error is thrown; files are deleted and nothing is stored',
    () async {
      api.failWith = const AppException(
        AppErrorType.server,
        'boom',
        statusCode: 500,
      );
      await expectLater(
        service.run(CalibrationKind.calibration),
        throwsA(isA<AppException>().having((e) => e.statusCode, 'status', 500)),
      );
      expect(api.calls, 1);
      expect(camera.frames, [30]);
      expect(await localFiles(), isEmpty, reason: '上傳失敗也不留檔,下次重拍');
      expect(service.lastCalibration, isNull);
      expect(service.checkedToday, isFalse);
      expect(await logEntries(), isEmpty);
      expect(env.services.storage.calibrationStatus, isEmpty);
      // 不進離線佇列:結果要當場看。
      expect(await env.services.queue.pendingItems(), isEmpty);
    },
  );

  test('offline fails with CALIBRATION_OFFLINE before capturing', () async {
    env.connectivity.online = false;
    for (final kind in CalibrationKind.values) {
      await expectLater(
        service.run(kind),
        throwsA(
          isA<AppException>()
              .having((e) => e.code, 'code', 'CALIBRATION_OFFLINE')
              .having((e) => e.type, 'type', AppErrorType.network),
        ),
      );
    }
    expect(camera.frames, isEmpty, reason: '不用白拍一次');
    expect(api.calls, 0);
    expect(await localFiles(), isEmpty);
    expect(service.lastCalibration, isNull);
    expect(await env.services.queue.pendingItems(), isEmpty);

    env.connectivity.online = true;
    expect((await service.run(CalibrationKind.calibration)).ok, isTrue);
  });

  test('camera without depth fails with DEPTH_REQUIRED', () async {
    final plain = _FramesCamera(withDepth: false);
    final rgbOnly = await createTestEnv(
      api: api,
      prefs: configuredPrefs,
      camera: plain,
    );
    addTearDown(rgbOnly.dispose);
    final s = serviceFor(rgbOnly);
    expect(s.applicable, isFalse);
    expect(s.dailyCheckDue, isFalse, reason: '沒有深度就沒有每日檢查');

    await expectLater(
      s.run(CalibrationKind.calibration),
      throwsA(
        isA<AppException>()
            .having((e) => e.code, 'code', 'DEPTH_REQUIRED')
            .having((e) => e.type, 'type', AppErrorType.localValidation),
      ),
    );
    expect(plain.frames, [30]);
    expect(api.calls, 0);
    expect(
      (await rgbOnly.services.hardware.imagesDirectory()).listSync(),
      isEmpty,
      reason: '拍到的照片不留',
    );
    expect(s.lastCalibration, isNull);
  });

  test('warmupRemaining counts down from 15 minutes of uptime', () {
    expect(CalibrationService.warmup, const Duration(minutes: 15));
    uptime = Duration.zero;
    expect(service.warmupRemaining, const Duration(minutes: 15));
    uptime = const Duration(minutes: 5, seconds: 30);
    expect(service.warmupRemaining, const Duration(minutes: 9, seconds: 30));
    uptime = const Duration(minutes: 15);
    expect(service.warmupRemaining, Duration.zero);
    uptime = const Duration(hours: 3);
    expect(service.warmupRemaining, Duration.zero);
    // 讀不到開機時間 (不是 Linux) → 不擋
    uptime = null;
    expect(service.warmupRemaining, Duration.zero);
  });

  group('describe / needsRecalibration', () {
    CalibrationResult failed(String? reason) =>
        CalibrationResult(calibrationId: '1', status: 'failed', reason: reason);
    const ok = CalibrationResult(calibrationId: '1', status: 'ok');

    test('ok results depend on the kind', () {
      expect(
        CalibrationService.describe(CalibrationKind.calibration, ok),
        '空秤校正合格,世界座標已建立',
      );
      expect(
        CalibrationService.describe(CalibrationKind.dailyCheck, ok),
        '每日檢查合格,可以開始拍攝',
      );
      expect(CalibrationService.needsRecalibration(ok), isFalse);
      // 合格時就算帶了 reason 也不用重做。
      expect(
        CalibrationService.needsRecalibration(
          const CalibrationResult(
            calibrationId: '1',
            status: 'ok',
            reason: 'marker_shift',
          ),
        ),
        isFalse,
      );
    });

    test('every known reason has its own instruction', () {
      // reason → (訊息裡要有的字, 要不要重做空秤校正)
      const expected = <String, (String, bool)>{
        'markers_missing': ('4 個都看得到', false),
        'too_few_points': ('深度點太少', false),
        'marker_order_wrong': ('貼錯位置', false),
        'plane_quality': ('不夠平整', false),
        'no_calibration': ('請先做空秤校正', true),
        'marker_shift': ('被移動過', true),
        'plate_height': ('高度偏離', true),
        'plate_not_empty': ('秤盤上有東西', false),
      };
      final messages = <String>{};
      for (final MapEntry(key: reason, value: (text, redo))
          in expected.entries) {
        final result = failed(reason);
        for (final kind in CalibrationKind.values) {
          final message = CalibrationService.describe(kind, result);
          expect(message, contains(text), reason: reason);
          expect(message, isNot(contains(reason)), reason: '不顯示代碼');
          messages.add(message);
        }
        expect(
          CalibrationService.needsRecalibration(result),
          redo,
          reason: reason,
        );
        if (redo) {
          expect(
            CalibrationService.describe(CalibrationKind.dailyCheck, result),
            contains('空秤校正'),
            reason: reason,
          );
        }
      }
      expect(messages, hasLength(expected.length), reason: '每個原因的說明都不同');
    });

    test('unknown or missing reason falls back to a generic message', () {
      expect(
        CalibrationService.describe(
          CalibrationKind.dailyCheck,
          failed('something_new'),
        ),
        '不合格 (something_new),請清空秤盤重拍',
      );
      expect(
        CalibrationService.describe(CalibrationKind.calibration, failed(null)),
        '不合格,請清空秤盤重拍',
      );
      expect(
        CalibrationService.needsRecalibration(failed('something_new')),
        isFalse,
      );
      expect(CalibrationService.needsRecalibration(failed(null)), isFalse);
    });
  });

  group('CalibrationRecord', () {
    test('round-trips through JSON', () {
      final record = CalibrationRecord(
        kind: CalibrationKind.dailyCheck,
        at: DateTime(2026, 11, 16, 7, 30, 12),
        cameraSerial: '123456789012',
        result: const CalibrationResult(
          calibrationId: 'CAL-9',
          status: 'failed',
          reason: 'plate_height',
          stats: {'plate_height_median_mm': 3.2},
        ),
      );
      final json = jsonDecode(jsonEncode(record.toJson()));
      expect(json, {
        'kind': 'daily_check',
        'at': '2026-11-16T07:30:12.000',
        'camera_serial': '123456789012',
        'calibration_id': 'CAL-9',
        'status': 'failed',
        'reason': 'plate_height',
        'stats': {'plate_height_median_mm': 3.2},
      });
      final back = CalibrationRecord.tryParse(json)!;
      expect(back.kind, CalibrationKind.dailyCheck);
      expect(back.at, record.at);
      expect(back.cameraSerial, '123456789012');
      expect(back.ok, isFalse);
      expect(back.result.reason, 'plate_height');
      expect(back.result.stats, record.result.stats);
      expect(back.message, record.message);
      expect(back.operator, '');
      expect(back.environment.isEmpty, isTrue);
      expect(back.attribution, '');
    });

    test('operator and environment round-trip when present', () {
      final record = CalibrationRecord(
        kind: CalibrationKind.calibration,
        at: DateTime(2026, 11, 16, 7, 30, 12),
        result: const CalibrationResult(calibrationId: 'CAL-9', status: 'ok'),
        operator: '王小明',
        environment: const CalibrationEnvironment(humidityPct: 48),
      );
      final json = jsonDecode(jsonEncode(record.toJson())) as Map;
      expect(json['operator'], '王小明');
      expect(json['environment'], {'humidity_pct': 48.0});
      final back = CalibrationRecord.tryParse(json)!;
      expect(back.operator, '王小明');
      expect(back.environment.temperatureC, isNull);
      expect(back.environment.humidityPct, 48.0);
      expect(back.ok, isTrue);
      // 壞掉的值不影響其他欄位。
      final odd = CalibrationRecord.tryParse({
        ...json,
        'operator': 7,
        'environment': 'hot',
      })!;
      expect(odd.operator, '');
      expect(odd.environment.isEmpty, isTrue);
      expect(odd.result.calibrationId, 'CAL-9');
    });

    test('unreadable stored values are ignored', () async {
      expect(CalibrationRecord.tryParse(null), isNull);
      expect(CalibrationRecord.tryParse('ok'), isNull);
      expect(CalibrationRecord.tryParse(const {'kind': 'calibration'}), isNull);
      expect(
        CalibrationRecord.tryParse(const {'kind': 'calibration', 'at': 'x'}),
        isNull,
      );
      await env.services.storage.saveCalibrationStatus({
        'last_calibration': 'garbage',
        'last_daily_check': {'at': 'not a date'},
      });
      expect(service.lastCalibration, isNull);
      expect(service.lastDailyCheck, isNull);
      expect(service.checkedToday, isFalse);
    });
  });
}
