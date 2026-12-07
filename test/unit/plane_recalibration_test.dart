import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/core/errors/app_exception.dart';
import 'package:spoonfull_flutter_app/data/api/mock_api_repository.dart';
import 'package:spoonfull_flutter_app/data/models/api_models.dart';
import 'package:spoonfull_flutter_app/services/calibration_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/hardware_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/plane_drift.dart';
import 'package:spoonfull_flutter_app/state/record_state.dart';

import '../helpers/bridge_fixture.dart';
import '../helpers/test_services.dart';

/// 依序回 [replies] 裡的不合格原因 (null = 合格);用完之後照 Mock 的預設。
class _ScriptedApi extends MockApiRepository {
  _ScriptedApi() : super(latency: Duration.zero, pendingPolls: 0);

  final replies = <String?>[];
  Exception? failWith;
  final metas = <Map<String, Object?>>[];

  List<CalibrationKind> get kinds => [
    for (final u in calibrationUploads) u.kind,
  ];

  @override
  Future<CalibrationResult> uploadCalibration(CalibrationUpload upload) async {
    metas.add(
      (jsonDecode(File(upload.captureMetaPath).readAsStringSync()) as Map)
          .cast<String, Object?>(),
    );
    final error = failWith;
    if (error != null) throw error;
    if (replies.isNotEmpty) nextCalibrationFailure = replies.removeAt(0);
    return super.uploadCalibration(upload);
  }
}

const _calibration = CalibrationKind.calibration;
const _daily = CalibrationKind.dailyCheck;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TestEnv env;
  late _ScriptedApi api;
  late MovableDepthCamera camera;
  late CalibrationService service;

  setUp(() async {
    api = _ScriptedApi();
    camera = MovableDepthCamera();
    env = await createTestEnv(api: api, prefs: configuredPrefs, camera: camera);
    service = env.services.calibration;
  });

  tearDown(() => env.dispose());

  Future<CaptureResult> mealCapture() async {
    final capture = (await RecordState(env.services).capture())!;
    addTearDown(() => HardwareService.discardCapture(capture.imagePath));
    return capture;
  }

  group('plane reference', () {
    test('saved from an ok calibration only', () async {
      expect(service.planeReference, isNull);

      // 不合格的空秤校正不存參考。
      api.replies.add('plate_not_empty');
      expect((await service.run(_calibration)).ok, isFalse);
      expect(service.planeReference, isNull);

      expect((await service.run(_calibration)).ok, isTrue);
      final reference = service.planeReference!;
      expect(reference.map((m) => m.id), [0, 1, 2, 3]);
      expect(reference.first.depthM, closeTo(0.4, 1e-9));
      // 存在偏好設定裡,只有 id / center_px / depth_m。
      expect((env.services.storage.planeReference as List).first, {
        'id': 0,
        'center_px': [32.0, 216.0],
        'depth_m': 0.4,
      });

      // 之後相機被動過:不合格的校正、每日檢查都不會蓋掉參考。
      camera.depthOffsetM = -0.02;
      api.replies.add('plane_quality');
      expect((await service.run(_calibration)).ok, isFalse);
      expect(service.planeReference!.first.depthM, closeTo(0.4, 1e-9));
      camera.depthOffsetM = -0.001;
      expect((await service.run(_daily)).ok, isTrue);
      expect(service.planeReference!.first.depthM, closeTo(0.4, 1e-9));

      // 合格的校正換成新的參考。
      camera.depthOffsetM = -0.02;
      expect((await service.run(_calibration)).ok, isTrue);
      expect(service.planeReference!.first.depthM, closeTo(0.38, 1e-9));
    });

    test(
      'an ok calibration without markers clears the old reference',
      () async {
        await service.run(_calibration);
        expect(service.planeReference, isNotNull);
        camera.noMarkers = true;
        expect((await service.run(_calibration)).ok, isTrue);
        expect(service.planeReference, isNull);
      },
    );

    test('markers are not uploaded in capture_meta', () async {
      await service.run(_calibration);
      expect(api.metas.single.containsKey('markers'), isFalse);
      expect(api.metas.single['schema_version'], '1.0');
    });
  });

  group('meal captures', () {
    test('no reference yet → unknown, no flag', () async {
      final capture = await mealCapture();
      expect(capture.markers, hasLength(4));
      expect(capture.planeDrift.verdict, PlaneVerdict.unknown);
      expect(service.recalibrationNeeded, isFalse);
    });

    test('same plane → same, no flag', () async {
      await service.run(_calibration);
      camera.depthOffsetM = 0.0001;
      final capture = await mealCapture();
      expect(capture.planeDrift.verdict, PlaneVerdict.same);
      expect(capture.planeDrift.compared, 4);
      expect(service.recalibrationNeeded, isFalse);
    });

    test('bridge without markers → unknown, no flag', () async {
      await service.run(_calibration);
      camera
        ..noMarkers = true
        ..depthOffsetM = -0.05;
      final capture = await mealCapture();
      expect(capture.markers, isNull);
      expect(capture.planeDrift.verdict, PlaneVerdict.unknown);
      expect(service.recalibrationNeeded, isFalse);
    });

    test('moved plane → flag set until a calibration is ok', () async {
      await service.run(_calibration);
      camera.depthOffsetM = -0.0123;
      final capture = await mealCapture();
      expect(capture.planeDrift.moved, isTrue);
      expect(capture.planeDrift.maxDepthDiffMm, closeTo(12.3, 1e-6));
      expect(service.recalibrationNeeded, isTrue);
      // 照片與深度照樣留著可以上傳;capture_meta 沒有 markers。
      expect(capture.hasDepth, isTrue);
      final meta = jsonDecode(File(capture.depthMetaPath!).readAsStringSync());
      expect((meta as Map).containsKey('markers'), isFalse);

      // 之後一張沒動的照片不會清掉提醒 (只有合格的校正會)。
      camera.depthOffsetM = 0;
      expect((await mealCapture()).planeDrift.moved, isFalse);
      expect(service.recalibrationNeeded, isTrue);

      // 不合格的校正不清。
      camera.depthOffsetM = -0.0123;
      api.replies.add('markers_missing');
      await service.run(_calibration);
      expect(service.recalibrationNeeded, isTrue);

      await service.run(_calibration);
      expect(service.recalibrationNeeded, isFalse);
      expect((await mealCapture()).planeDrift.verdict, PlaneVerdict.same);
      expect(service.recalibrationNeeded, isFalse);
    });

    test('sideways shift → moved', () async {
      await service.run(_calibration);
      camera.shiftPx = 20;
      final capture = await mealCapture();
      expect(capture.planeDrift.moved, isTrue);
      expect(capture.planeDrift.summary, '位移 20 px');
      expect(service.recalibrationNeeded, isTrue);
    });
  });

  group('runDailyCheck', () {
    test('passing check: no recalibration', () async {
      await service.run(_calibration);
      final run = await service.runDailyCheck();
      expect(run.recalibrated, isFalse);
      expect(run.record.kind, _daily);
      expect(run.record.ok, isTrue);
      expect(run.drift.verdict, PlaneVerdict.same);
      expect(run.message, '每日檢查合格,可以開始拍攝');
      expect(camera.frames, [30, 15]);
      expect(api.kinds, [_calibration, _daily]);
      expect(service.recalibrationNeeded, isFalse);
    });

    test(
      'local drift → calibrates right away, daily check not uploaded',
      () async {
        await service.run(_calibration);
        camera.depthOffsetM = -0.0123;
        var announced = 0;
        final run = await service.runDailyCheck(
          operator: ' 王小明 ',
          onRecalibrating: () => announced++,
        );
        expect(announced, 1);
        expect(run.recalibrated, isTrue);
        expect(run.dailyCheck, isNull);
        expect(run.drift.moved, isTrue);
        expect(run.record.kind, _calibration);
        expect(run.record.ok, isTrue);
        expect(run.record.operator, '王小明');
        expect(run.message, '每日檢查發現相機或秤盤被移動過 (深度差 12.3 mm),已自動重新校正:合格');
        expect(camera.frames, [30, 15, 30]);
        expect(api.kinds, [_calibration, _calibration]);
        expect(service.lastDailyCheck, isNull);
        expect(service.checkedToday, isTrue);
        expect(service.recalibrationNeeded, isFalse);
        // 新的參考;每日檢查那張沒留在機台。
        expect(service.planeReference!.first.depthM, closeTo(0.3877, 1e-9));
        expect(
          (await env.services.hardware.imagesDirectory()).listSync(),
          isEmpty,
        );
      },
    );

    for (final (reason, message) in const [
      ('no_calibration', '這台機器還沒有合格的空秤校正,已自動做空秤校正:合格'),
      ('marker_shift', '每日檢查發現相機或秤盤被移動過,已自動重新校正:合格'),
      ('plate_height', '每日檢查發現空秤盤的高度偏離校正值,已自動重新校正:合格'),
    ]) {
      test('server says $reason → automatic calibration', () async {
        await service.run(_calibration);
        api.replies.add(reason);
        var announced = 0;
        final run = await service.runDailyCheck(
          onRecalibrating: () => announced++,
        );
        expect(announced, 1);
        expect(run.recalibrated, isTrue);
        expect(run.dailyCheck!.result.reason, reason);
        expect(run.record.kind, _calibration);
        expect(run.record.ok, isTrue);
        expect(run.message, message);
        expect(camera.frames, [30, 15, 30]);
        expect(api.kinds, [_calibration, _daily, _calibration]);
        expect(service.lastDailyCheck!.ok, isFalse);
        expect(service.recalibrationNeeded, isFalse);
        expect(service.checkedToday, isTrue);
      });
    }

    test('a machine that was never calibrated calibrates itself', () async {
      final run = await service.runDailyCheck();
      expect(run.recalibrated, isTrue);
      expect(run.record.ok, isTrue);
      expect(api.kinds, [_daily, _calibration]);
      expect(service.planeReference, isNotNull);
    });

    for (final reason in const [
      'plate_not_empty',
      'markers_missing',
      'too_few_points',
      'plane_quality',
      'something_new',
    ]) {
      test('$reason does not trigger it', () async {
        await service.run(_calibration);
        api.replies.add(reason);
        var announced = 0;
        final run = await service.runDailyCheck(
          onRecalibrating: () => announced++,
        );
        expect(announced, 0);
        expect(run.recalibrated, isFalse);
        expect(run.record.kind, _daily);
        expect(run.record.result.reason, reason);
        expect(run.message, run.record.message);
        expect(camera.frames, [30, 15]);
        expect(api.kinds, [_calibration, _daily]);
        expect(service.recalibrationNeeded, isFalse);
      });
    }

    test(
      'the automatic calibration fails → its reason, no second try',
      () async {
        await service.run(_calibration);
        // 之後 server 一直說不行:只會自動校正一次。
        api.replies.addAll(['marker_shift', 'plate_not_empty', 'marker_shift']);
        final run = await service.runDailyCheck();
        expect(run.recalibrated, isTrue);
        expect(run.record.kind, _calibration);
        expect(run.record.ok, isFalse);
        expect(run.record.result.reason, 'plate_not_empty');
        expect(run.message, '每日檢查發現相機或秤盤被移動過,已自動重新校正但不合格:秤盤上有東西,請清空秤盤重拍');
        expect(camera.frames, [30, 15, 30]);
        expect(api.kinds, [_calibration, _daily, _calibration]);
        expect(api.replies, ['marker_shift']);
        expect(service.recalibrationNeeded, isTrue);
        expect(service.lastCalibration!.ok, isFalse);
        // 參考還是原本那次合格的校正。
        expect(service.planeReference!.first.depthM, closeTo(0.4, 1e-9));
      },
    );

    test('local drift and the automatic calibration fails', () async {
      await service.run(_calibration);
      camera.shiftPx = 30;
      api.replies.add('markers_missing');
      final run = await service.runDailyCheck();
      expect(run.record.ok, isFalse);
      expect(
        run.message,
        startsWith(
          '每日檢查發現相機或秤盤被移動過 (位移 30 px),'
          '已自動重新校正但不合格:有 ArUco 標記沒被拍到',
        ),
      );
      expect(api.kinds, [_calibration, _calibration]);
      expect(camera.frames, [30, 15, 30]);
      expect(service.recalibrationNeeded, isTrue);
      expect(service.planeReference!.first.x, 32.0);
    });

    test('a network error during the automatic calibration is thrown and the '
        'reminder stays', () async {
      await service.run(_calibration);
      camera.depthOffsetM = 0.03;
      api.failWith = const AppException(AppErrorType.network, 'down');
      await expectLater(service.runDailyCheck(), throwsA(isA<AppException>()));
      expect(service.recalibrationNeeded, isTrue);
      expect(api.kinds, [_calibration]);
      expect(
        (await env.services.hardware.imagesDirectory()).listSync(),
        isEmpty,
      );
    });

    test('offline fails before capturing', () async {
      env.connectivity.online = false;
      await expectLater(
        service.runDailyCheck(),
        throwsA(same(CalibrationService.offline)),
      );
      expect(camera.frames, isEmpty);
    });
  });
}
