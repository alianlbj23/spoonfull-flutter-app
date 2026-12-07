// 用 App 真正的上傳程式 (CaptureMeta.fromBridge + HttpApiRepository) 把 bridge 拍的檔案送到一台 server。
// 預設跳過;要跑時給環境變數:
//
//   python3 tools/mock_vision_server.py --port 8765 &
//   python3 deploy/realsense_bridge.py --once D/c.png D/d.png D/m.json --frames 15
//   python3 deploy/realsense_bridge.py --once D/cal_c.png D/cal_d.png D/cal_m.json --frames 30
//   SPOONFULL_E2E_SERVER=http://127.0.0.1:8765/ SPOONFULL_E2E_DIR=D \
//     flutter test test/e2e/real_upload_test.dart
//
// 打真的 server 時另外給 SPOONFULL_E2E_TOKEN (device token) 與測試資料的編號:
//   SPOONFULL_E2E_BED / SPOONFULL_E2E_PATIENT / SPOONFULL_E2E_MEAL / SPOONFULL_E2E_SLOT
//
// 這裡不初始化 Flutter 的測試 binding (它會擋掉真的 HTTP 連線)。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/data/api/api_client.dart';
import 'package:spoonfull_flutter_app/data/api/api_repository.dart';
import 'package:spoonfull_flutter_app/data/models/api_models.dart';
import 'package:spoonfull_flutter_app/data/models/weight_reading.dart';
import 'package:spoonfull_flutter_app/services/hardware/capture_meta.dart';

void main() {
  final server = Platform.environment['SPOONFULL_E2E_SERVER'];
  final dir = Platform.environment['SPOONFULL_E2E_DIR'];
  final skip = server == null || dir == null
      ? 'set SPOONFULL_E2E_SERVER and SPOONFULL_E2E_DIR to run'
      : null;

  HttpApiRepository repo() => HttpApiRepository(
    ApiClient(
      baseUrlProvider: () => server,
      interceptors: [
        AuthInterceptor(
          () async => Platform.environment['SPOONFULL_E2E_TOKEN'] ?? 'e2e',
        ),
      ],
    ),
  );

  /// bridge meta → capture_meta (schema 1.0),寫成 App 存在本機的那種檔案。
  String captureMeta(String bridgeMeta, Map<String, Object?>? scale) {
    final bridge = jsonDecode(
      File('$dir/$bridgeMeta').readAsStringSync(),
    ) as Map<String, Object?>;
    final meta = CaptureMeta.fromBridge(
      bridge,
      appVersion: 'e2e',
      scale: scale,
    );
    expect(CaptureMeta.problem(meta), isNull);
    final out = File('$dir/${bridgeMeta.replaceAll('.json', '')}_capture.json')
      ..writeAsStringSync(jsonEncode(meta));
    return out.path;
  }

  String env(String key, String fallback) =>
      Platform.environment[key] ?? fallback;

  int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
  String id(String tag) => 'e2e-$tag-${DateTime.now().microsecondsSinceEpoch}';

  MealRecordUpload meal(
    String clientRecordId,
    String beforeAfter, {
    bool withDepth = true,
  }) => MealRecordUpload(
    imagePath: '$dir/c.png',
    depthPath: withDepth ? '$dir/d.png' : null,
    depthMetaPath: withDepth
        ? captureMeta(
            'm.json',
            CaptureMeta.scaleInfo(
              const WeightReading(
                grams: 612.4,
                stable: true,
                samples: 20,
                stdG: 0.31,
              ),
              WeightSource.scale,
            ),
          )
        : null,
    bedId: env('SPOONFULL_E2E_BED', 'B1'),
    patientId: env('SPOONFULL_E2E_PATIENT', 'P1'),
    mealId: env('SPOONFULL_E2E_MEAL', 'M1'),
    mealTimeSlot: env('SPOONFULL_E2E_SLOT', 'lunch'),
    beforeAfter: beforeAfter,
    captureTime: now(),
    deviceId: 'e2e-device',
    clientRecordId: clientRecordId,
    weightG: 612.4,
    edgeResult: {
      'weight_source': 'scale',
      'depth_attached': withDepth,
      'note_tags': ['hard_to_chew'],
      'note': '端對端測試',
    },
  );

  test('meal record with depth and capture_meta is accepted', () async {
    final result = await repo().uploadMealRecord(meal(id('before'), 'before'));
    expect(result.recordId, isNotEmpty);
    expect(result.duplicate, isFalse);
  }, skip: skip);

  test('resending the same client_record_id is a duplicate', () async {
    final cid = id('after');
    final first = await repo().uploadMealRecord(meal(cid, 'after'));
    final again = await repo().uploadMealRecord(meal(cid, 'after'));
    expect(again.recordId, first.recordId);
    expect(again.duplicate, isTrue);
  }, skip: skip);

  test('photo-only record (no depth) is still accepted', () async {
    final result = await repo().uploadMealRecord(
      meal(id('photo-only'), 'before', withDepth: false),
    );
    expect(result.recordId, isNotEmpty);
  }, skip: skip);

  test('calibration then daily check get a status from the server', () async {
    final meta = captureMeta('cal_m.json', null);
    CalibrationUpload upload(CalibrationKind kind) => CalibrationUpload(
      kind: kind,
      imagePath: '$dir/cal_c.png',
      depthPath: '$dir/cal_d.png',
      captureMetaPath: meta,
      deviceId: 'e2e-device',
      captureTime: now(),
      clientRecordId: id(kind.wire),
    );
    final calibration = await repo().uploadCalibration(
      upload(CalibrationKind.calibration),
    );
    // ignore: avoid_print
    print(
      'calibration: ${calibration.status} ${calibration.reason} ${jsonEncode(calibration.stats)}',
    );
    expect(calibration.calibrationId, isNotEmpty);
    expect(calibration.status, anyOf('ok', 'failed'));

    final daily = await repo().uploadCalibration(
      upload(CalibrationKind.dailyCheck),
    );
    // ignore: avoid_print
    print(
      'daily_check: ${daily.status} ${daily.reason} ${jsonEncode(daily.stats)}',
    );
    expect(daily.status, anyOf('ok', 'failed'));
  }, skip: skip);
}
