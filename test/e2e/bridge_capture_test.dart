// 真的 bridge (`deploy/realsense_bridge.py --mock`,需要 python3 + numpy) → App 的拍攝流程
// → 上傳內容:確認每一張照片都帶著同一次拍攝的深度圖與 capture_meta。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/data/api/mock_api_repository.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/data/models/local_meal_record.dart';
import 'package:spoonfull_flutter_app/services/hardware/camera_service.dart';

import '../helpers/test_services.dart';

void main() {
  final bridge = File('deploy/realsense_bridge.py').absolute.path;
  final hasPython = () {
    try {
      return Process.runSync('python3', ['-c', 'import numpy']).exitCode == 0;
    } on ProcessException {
      return false;
    }
  }();
  final skip = hasPython ? null : 'needs python3 with numpy';

  late MockApiRepository api;
  late TestEnv env;

  setUp(() async {
    api = MockApiRepository(latency: Duration.zero, pendingPolls: 0);
    env = await createTestEnv(
      api: api,
      prefs: configuredPrefs,
      camera: RealSenseCameraService(
        const CameraSettings(),
        bridgePath: bridge,
        python: 'python3',
        mock: true,
        environment: const {},
      ),
    );
    await pairWithMock(env);
    await env.services.sync.start();
    await env.services.sync.refreshCache(force: true);
  });

  tearDown(() => env.dispose());

  Future<void> expectDepthKept(dynamic result) async {
    expect(result.hasDepth, isTrue, reason: '深度圖被丟掉了');
    expect(File(result.depthPath as String).existsSync(), isTrue);
    final meta = jsonDecode(
      File(result.depthMetaPath as String).readAsStringSync(),
    ) as Map<String, Object?>;
    expect(meta['schema_version'], isA<String>());
  }

  test('--once capture keeps the depth of that shot', () async {
    final result = (await env.services.records.capture())!;
    await expectDepthKept(result);
  }, skip: skip);

  test('preview capture keeps the depth of that shot', () async {
    final records = env.services.records;
    final preview = records.openPreview();
    addTearDown(preview.close);
    await preview.ready;
    final result = (await records.capture(via: preview))!;
    await expectDepthKept(result);
  }, skip: skip);

  test('uploaded record carries the depth', () async {
    final records = env.services.records;
    final storage = env.services.storage;
    final result = (await records.capture())!;
    final beds = await storage.getBeds('demo', roomId: 'R101');
    final bed = beds.firstWhere((b) => b.patientId != null);
    final meals = await storage.getMeals('demo');
    final slots = await storage.getTimeSlots('demo');
    final outcome = await records.createAndUpload(
      bed: bed,
      roomBeds: beds,
      meal: null,
      meals: meals,
      timeSlot: slots.first,
      phase: MealPhase.before,
      imagePath: result.imagePath,
      depthPath: result.depthPath,
      depthMetaPath: result.depthMetaPath,
      deviceId: 'dev',
    );
    expect(outcome.record.depthPath, result.depthPath);
    expect(File(outcome.record.depthPath!).existsSync(), isTrue);
  }, skip: skip);
}
