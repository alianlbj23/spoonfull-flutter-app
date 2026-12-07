import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:spoonfull_flutter_app/config/app_config.dart';
import 'package:spoonfull_flutter_app/config/app_constants.dart';
import 'package:spoonfull_flutter_app/core/errors/app_exception.dart';
import 'package:spoonfull_flutter_app/core/utils/time_utils.dart';
import 'package:spoonfull_flutter_app/data/api/mock_api_repository.dart';
import 'package:spoonfull_flutter_app/data/local/app_database.dart';
import 'package:spoonfull_flutter_app/data/models/api_models.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/data/models/image_quality.dart';
import 'package:spoonfull_flutter_app/data/models/local_meal_record.dart';
import 'package:spoonfull_flutter_app/data/models/meal_data.dart';
import 'package:spoonfull_flutter_app/data/models/weight_reading.dart';
import 'package:spoonfull_flutter_app/services/hardware/camera_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/capture_meta.dart';
import 'package:spoonfull_flutter_app/services/hardware/depth_image.dart';
import 'package:spoonfull_flutter_app/services/hardware/hardware_service.dart';
import 'package:spoonfull_flutter_app/services/record_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/scale_service.dart';
import 'package:spoonfull_flutter_app/state/record_state.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/bridge_fixture.dart';
import '../helpers/test_services.dart';

/// 記下每次上傳的欄位。
class _RecordingApi extends MockApiRepository {
  _RecordingApi() : super(latency: Duration.zero);
  final List<MealRecordUpload> uploads = [];

  @override
  Future<MealRecordResult> uploadMealRecord(MealRecordUpload upload) {
    uploads.add(upload);
    return super.uploadMealRecord(upload);
  }
}

/// 記下被呼叫幾次的模擬相機;[cancel] 時模擬使用者取消。
class _CountingCamera extends CameraService {
  _CountingCamera({this.cancel = false});
  final bool cancel;
  int calls = 0;

  @override
  String get description => 'counting';

  @override
  Future<RawCapture?> capture(String outputPath, {int frames = 1}) async {
    calls++;
    if (cancel) return null;
    return const MockCameraService(width: 640, height: 480).capture(outputPath);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TestEnv env;
  late _RecordingApi api;

  setUp(() async {
    api = _RecordingApi();
    env = await createTestEnv(api: api, prefs: configuredPrefs);
    await pairWithMock(env);
    await env.services.sync.start();
    await env.services.sync.refreshCache(force: true);
  });

  tearDown(() => env.dispose());

  Future<UploadOutcome> upload({
    required String imagePath,
    double? weightG,
    WeightSource source = WeightSource.none,
    ImageQualityReport? quality,
  }) async {
    final storage = env.services.storage;
    final beds = await storage.getBeds('demo', roomId: 'R101');
    final bed = beds.firstWhere((b) => b.hasPatient);
    final meals = await storage.getMeals('demo');
    final slots = await storage.getTimeSlots('demo');
    return env.services.records.createAndUpload(
      bed: bed,
      roomBeds: beds,
      meal: meals.first,
      meals: meals,
      timeSlot: slots.first,
      phase: MealPhase.before,
      imagePath: imagePath,
      deviceId: storage.deviceConfig.deviceId,
      weightG: weightG,
      weightSource: source,
      quality: quality,
    );
  }

  test('capture produces compressed JPEG, quality report and weight', () async {
    final result = await env.services.records.capture();
    expect(result, isNotNull);
    final file = File(result!.imagePath);
    expect(await file.exists(), isTrue);
    expect(result.imagePath, endsWith('.jpg'));
    expect(result.width <= AppConstants.uploadMaxLongSide, isTrue);
    expect(result.quality.passed, isTrue, reason: '${result.quality}');
    expect(result.weight, isNotNull);
    expect(result.weight!.grams, closeTo(testScaleWeightG, 0.01));
    expect(result.weight!.stable, isTrue);
    // 原始擷取檔已刪除
    expect(await File('${result.imagePath}.raw.jpg').exists(), isFalse);
  });

  group('RGB-D', () {
    late TestEnv rgbd;

    setUp(() async {
      rgbd = await createTestEnv(
        api: api,
        prefs: configuredPrefs,
        camera: const MockCameraService(
          width: 640,
          height: 480,
          withDepth: true,
        ),
      );
      await pairWithMock(rgbd);
      await rgbd.services.sync.start();
      await rgbd.services.sync.refreshCache(force: true);
    });

    test('capture through the preview stream keeps the depth', () async {
      final records = rgbd.services.records;
      expect(records.previewSupported, isTrue);
      final preview = records.openPreview() as MockCameraPreview;
      await preview.ready;
      final frame = await preview.frames.first;
      expect(frame.sublist(0, 2), [0xff, 0xd8], reason: '預覽影格是 JPEG');

      final result = (await records.capture(via: preview))!;
      expect(result.hasDepth, isTrue);
      expect(File(result.depthPath!).existsSync(), isTrue);
      expect(result.weight, isNotNull);

      await preview.close();
      expect(preview.closed, isTrue);
      await expectLater(preview.capture('x'), throwsA(isA<AppException>()));
    });

    tearDown(() => rgbd.dispose());

    const rgbdCamera = MockCameraService(
      width: 640,
      height: 480,
      withDepth: true,
    );

    /// 另一套 RGB-D 機台 (自訂相機 / 秤),配對並同步好,測試結束自動清掉。
    Future<TestEnv> rgbdEnv({
      CameraService camera = rgbdCamera,
      CameraService? filePicker,
      ScaleService? scale,
    }) async {
      final e = await createTestEnv(
        api: api,
        prefs: configuredPrefs,
        camera: camera,
        filePicker: filePicker,
        scale: scale,
      );
      addTearDown(e.dispose);
      await pairWithMock(e);
      await e.services.sync.start();
      await e.services.sync.refreshCache(force: true);
      return e;
    }

    /// 真的秤 (不是模擬秤的設定):讀數 420.0、420.4、419.8、420.2、420.1 → 第 5 筆判定穩定。
    ScaleService realScale({
      List<double> grams = const [420.0, 420.4, 419.8, 420.2, 420.1],
      List<String>? events,
      Exception? error,
      bool repeatLast = true,
    }) => ScaleService(
      ScriptedScaleReader(
        grams,
        events: events,
        error: error,
        repeatLast: repeatLast,
      ),
      settings: const ScaleSettings(kind: ScaleKind.serial),
    );

    Future<UploadOutcome> uploadRgbd(
      CaptureResult c, {
      TestEnv? on,
      double? weightG,
      WeightSource source = WeightSource.none,
      WeightReading? reading,
    }) async {
      final e = on ?? rgbd;
      final storage = e.services.storage;
      final beds = await storage.getBeds('demo', roomId: 'R101');
      final meals = await storage.getMeals('demo');
      final slots = await storage.getTimeSlots('demo');
      return e.services.records.createAndUpload(
        bed: beds.firstWhere((b) => b.hasPatient),
        roomBeds: beds,
        meal: meals.first,
        meals: meals,
        timeSlot: slots.first,
        phase: MealPhase.before,
        imagePath: c.imagePath,
        depthPath: c.depthPath,
        depthMetaPath: c.depthMetaPath,
        deviceId: storage.deviceConfig.deviceId,
        weightG: weightG,
        weightSource: source,
        weightReading: reading,
        quality: c.quality,
      );
    }

    Map<String, Object?> readMeta(CaptureResult c) =>
        (jsonDecode(File(c.depthMetaPath!).readAsStringSync()) as Map)
            .cast<String, Object?>();

    Map<String, Object?> edgeResult(MealRecordUpload u) =>
        (jsonDecode(u.fields['edge_result']!) as Map).cast<String, Object?>();

    test('capture keeps the color PNG, raw depth and capture_meta', () async {
      final result = (await rgbd.services.records.capture())!;
      expect(result.hasDepth, isTrue);
      final base = p.withoutExtension(result.imagePath);
      expect(result.imagePath, '$base.png', reason: '無損 PNG,不轉 JPEG');
      expect(result.depthPath, '${base}_depth.png');
      expect(result.depthMetaPath, '${base}_depth.json');
      expect(File(result.imagePath).existsSync(), isTrue);
      expect(File(result.depthPath!).existsSync(), isTrue);

      // 彩色:相機的解析度原封不動。
      expect((result.width, result.height), (640, 480));
      final color = pngHeader(File(result.imagePath).readAsBytesSync())!;
      expect((color.width, color.height), (640, 480));
      expect(result.quality.passed, isTrue, reason: '${result.quality}');

      // 深度:自己的解析度 (沒有對齊到彩色),尺寸與彩色不同也照留。
      final depth = pngHeader(File(result.depthPath!).readAsBytesSync())!;
      expect((depth.bitDepth, depth.colorType), (16, 0));
      expect((depth.width, depth.height), (424, 320));
      expect(
        (rgbdCamera.depthWidth, rgbdCamera.depthHeight),
        (424, 320),
        reason: '640x480 依 848/1280、480/720 縮放',
      );
      expect((result.depth!.width, result.depth!.height), (424, 320));
      expect(result.depth!.width, isNot(result.width));
      expect(result.depth!.validRatio, greaterThan(0.9));
      // 原始值 x depth_scale_m (0.0001):餐盒格子內 375 mm。
      expect(result.depth!.centerMedianMm, 375);
      expect(result.cameraSerial, MockCameraService.mockSerial);

      // meta 檔就是上傳用的 capture_meta:15 幀中位數、模擬秤 → scale 為 null。
      final meta = readMeta(result);
      expect(
        meta,
        jsonDecode(
          jsonEncode(
            CaptureMeta.fromBridge(
              rgbdCamera.bridgeMeta(frames: AppConstants.mealDepthFrames),
              appVersion: AppConfig.appVersion,
              scale: null,
            ),
          ),
        ),
      );
      expect(meta['schema_version'], '1.0');
      expect((meta['software'] as Map)['app'], AppConfig.appVersion);
      expect((meta['depth'] as Map)['frames_merged'], 15);
      expect((meta['depth'] as Map)['width'], 424);
      expect((meta['color'] as Map)['width'], 640);
      expect(meta.containsKey('format'), isFalse, reason: '不是 bridge 的原始 meta');
      expect(meta.containsKey('stats'), isFalse);
      expect(CaptureMeta.problem(meta), isNull);

      // 原始擷取檔都已清掉,資料夾裡只剩這三個檔。
      final files = (await rgbd.services.hardware.imagesDirectory())
          .listSync()
          .map((f) => f.path)
          .toSet();
      expect(files, {result.imagePath, result.depthPath, result.depthMetaPath});
    });

    test('color PNG and depth are kept byte-for-byte, never resized', () async {
      // 長邊 1344 > uploadMaxLongSide (1280):選擇檔案的照片會被縮,RGB-D 不行。
      final camera = RecordingCamera(
        const MockCameraService(width: 1344, height: 756, withDepth: true),
      );
      final e = await rgbdEnv(camera: camera);
      final result = (await e.services.records.capture())!;

      expect(AppConstants.uploadMaxLongSide, lessThan(1344));
      expect((result.width, result.height), (1344, 756));
      final kept = File(result.imagePath).readAsBytesSync();
      expect(kept, camera.colorBytes, reason: '彩色 PNG 不重新編碼');
      final header = pngHeader(kept)!;
      expect((header.width, header.height), (1344, 756));
      expect(
        File(result.depthPath!).readAsBytesSync(),
        camera.depthBytes,
        reason: '深度圖不改動',
      );
      expect((result.depth!.width, result.depth!.height), (890, 504));
      // 相機參數是 bridge 給的原值。
      final bridge = jsonDecode(camera.metaText!) as Map<String, Object?>;
      final meta = readMeta(result);
      expect(meta['color'], {
        'width': 1344,
        'height': 756,
        'intrinsics': (bridge['color'] as Map)['intrinsics'],
        'opencv_intrinsics': null,
      });
      expect(meta['depth_to_color'], bridge['depth_to_color']);
      expect(camera.frames, [AppConstants.mealDepthFrames]);
    });

    test(
      'unusable bridge meta fails the capture and asks for a retake',
      () async {
        final camera = RecordingCamera(
          rgbdCamera,
          editMeta: (m) => m.remove('depth_to_color'),
        );
        final e = await rgbdEnv(camera: camera);
        // 不送沒有深度的照片:深度不能用就整次拍攝作廢。
        await expectLater(
          e.services.records.capture(),
          throwsA(
            isA<AppException>()
                .having((x) => x.code, 'code', 'DEPTH_FAILED')
                .having((x) => x.message, 'message', contains('重拍')),
          ),
        );
        final files = (await e.services.hardware.imagesDirectory()).listSync();
        expect(files, isEmpty, reason: '照片、深度與 meta 都清掉');
      },
    );

    test('scale is read before the camera shoots', () async {
      final events = <String>[];
      final e = await rgbdEnv(
        camera: RecordingCamera(rgbdCamera, events: events),
        filePicker: RecordingCamera(
          const MockCameraService(width: 640, height: 480),
          events: events,
          name: 'picker',
        ),
        scale: realScale(events: events),
      );
      final result = (await e.services.records.capture())!;
      // 等秤穩定 (串流開始 → 結束) 之後才按快門。
      expect(events, ['scale:start', 'scale:end', 'camera']);
      expect(result.weight!.stable, isTrue);
      expect(result.weight!.grams, closeTo(420.1, 0.001));

      // 預覽串流拍照也一樣。
      events.clear();
      final preview = MockCameraPreview(rgbdCamera);
      addTearDown(preview.close);
      final viaEvents = RecordingCamera(preview, events: events, name: 'via');
      await e.services.records.capture(via: viaEvents);
      expect(events, ['scale:start', 'scale:end', 'via']);

      // 不讀秤時直接拍。
      events.clear();
      await e.services.hardware.capture(readWeight: false);
      expect(events, ['camera']);

      // 選擇檔案沒有「快門」:不等秤,兩邊同時進行。
      events.clear();
      final picked = (await e.services.records.capture(
        method: CaptureMethod.file,
      ))!;
      expect(picked.weight!.stable, isTrue);
      expect(events.toSet(), {'scale:start', 'scale:end', 'picker'});
      expect(
        events.indexOf('picker'),
        lessThan(events.indexOf('scale:end')),
        reason: '$events',
      );
    });

    test('mock scale is a dummy weight: no scale info, dummy source', () async {
      final c = (await rgbd.services.records.capture())!;
      expect(rgbd.services.hardware.scaleWeightSource, WeightSource.dummy);
      expect(rgbd.services.records.scaleWeightSource, WeightSource.dummy);
      expect(c.weightSource, WeightSource.dummy);
      expect(c.weight!.grams, closeTo(testScaleWeightG, 0.01));
      expect(readMeta(c)['scale'], isNull);

      final outcome = await uploadRgbd(
        c,
        weightG: c.weight!.grams,
        source: c.weightSource,
        reading: c.weight,
      );
      expect(outcome.status, UploadOutcomeStatus.synced);
      final sent = api.uploads.single;
      expect(sent.fields['weight_g'], '420.0', reason: '假值照填');
      expect(edgeResult(sent)['weight_source'], 'dummy');
      expect(edgeResult(sent)['depth_attached'], isTrue);
      expect(edgeResult(sent)['quality_check'], c.quality.toJson());
      expect(readMeta(c)['scale'], isNull);
      expect(outcome.record.weightSource, WeightSource.dummy);
      final saved = await rgbd.services.storage.getRecord(
        outcome.record.localId,
      );
      expect(saved!.weightSource, WeightSource.dummy);
    });

    test(
      'real scale fills capture_meta.scale with stable / samples / std_g',
      () async {
        final e = await rgbdEnv(scale: realScale());
        final c = (await e.services.records.capture())!;
        expect(e.services.hardware.scaleWeightSource, WeightSource.scale);
        expect(c.weightSource, WeightSource.scale);
        expect(c.weight!.samples, AppConstants.scaleStableWindow);
        expect(c.weight!.stdG, closeTo(0.2, 1e-9));
        expect(readMeta(c)['scale'], {
          'stable': true,
          'samples': 5,
          'std_g': 0.2,
        });

        // 照原本的秤讀數上傳:scale 不變。
        final before = readMeta(c);
        await uploadRgbd(
          c,
          on: e,
          weightG: c.weight!.grams,
          source: c.weightSource,
          reading: c.weight,
        );
        expect(readMeta(c), before);
        expect(edgeResult(api.uploads.single)['weight_source'], 'scale');
        expect(api.uploads.single.fields['weight_g'], '420.1');
      },
    );

    test('unstable reading still shoots and is flagged in the meta', () async {
      // 秤一直晃,讀數串流結束時還沒穩定。
      final e = await rgbdEnv(
        scale: realScale(grams: const [100, 130, 100, 130], repeatLast: false),
      );
      final c = (await e.services.records.capture())!;
      expect(c.hasDepth, isTrue);
      expect(c.weight!.stable, isFalse);
      expect(readMeta(c)['scale'], {
        'stable': false,
        'samples': 4,
        'std_g': 15.0,
      });
    });

    test('scale failure does not block the photo', () async {
      final events = <String>[];
      final e = await rgbdEnv(
        camera: RecordingCamera(rgbdCamera, events: events),
        scale: realScale(
          events: events,
          error: const AppException(
            AppErrorType.localValidation,
            '找不到秤',
            code: 'SCALE_UNAVAILABLE',
          ),
        ),
      );
      final c = (await e.services.records.capture())!;
      expect(events, ['scale:start', 'scale:end', 'camera']);
      expect(c.weight, isNull);
      expect(c.weightError, '找不到秤');
      expect(c.hasDepth, isTrue);
      expect(readMeta(c)['scale'], isNull);
    });

    test('manual weight rewrites capture_meta.scale to null', () async {
      final e = await rgbdEnv(scale: realScale());
      final c = (await e.services.records.capture())!;
      final before = readMeta(c);
      expect(before['scale'], isNotNull);

      // 確認頁改成手動輸入 (就算把舊的秤讀數一起傳進來)。
      final outcome = await uploadRgbd(
        c,
        on: e,
        weightG: 388.4,
        source: WeightSource.manual,
        reading: c.weight,
      );
      expect(outcome.status, UploadOutcomeStatus.synced);
      final after = readMeta(c);
      expect(after.containsKey('scale'), isTrue);
      expect(after['scale'], isNull);
      expect({...after}..remove('scale'), {...before}..remove('scale'));
      final sent = api.uploads.single;
      expect(edgeResult(sent)['weight_source'], 'manual');
      expect(sent.fields['weight_g'], '388.4');
      expect(sent.depthMetaPath, c.depthMetaPath);
    });

    test('no weight rewrites capture_meta.scale to null', () async {
      final e = await rgbdEnv(scale: realScale());
      final c = (await e.services.records.capture())!;
      expect(readMeta(c)['scale'], isNotNull);
      await uploadRgbd(c, on: e, reading: c.weight);
      expect(readMeta(c)['scale'], isNull);
      final sent = api.uploads.single;
      expect(edgeResult(sent)['weight_source'], 'none');
      expect(sent.fields.containsKey('weight_g'), isFalse);
    });

    test(
      're-weighing rewrites capture_meta.scale to the new reading',
      () async {
        final e = await rgbdEnv(scale: realScale());
        final c = (await e.services.records.capture())!;
        const again = WeightReading(
          grams: 400,
          stable: false,
          samples: 5,
          stdG: 3.456,
        );
        await uploadRgbd(
          c,
          on: e,
          weightG: again.grams,
          source: WeightSource.scale,
          reading: again,
        );
        expect(readMeta(c)['scale'], {
          'stable': false,
          'samples': 5,
          'std_g': 3.46,
        });
      },
    );

    test(
      'rewriteScaleInfo and discardCapture tolerate missing files',
      () async {
        final c = (await rgbd.services.records.capture())!;
        await HardwareService.rewriteScaleInfo(
          p.join(rgbd.tempDir.path, 'missing.json'),
          null,
        );
        await HardwareService.discardCapture(c.imagePath);
        expect(File(c.imagePath).existsSync(), isFalse);
        expect(File(c.depthPath!).existsSync(), isFalse);
        expect(File(c.depthMetaPath!).existsSync(), isFalse);
        // 再刪一次不會出錯
        await HardwareService.discardCapture(c.imagePath);
      },
    );

    test('upload carries depth paths and flags depth_attached', () async {
      final c = (await rgbd.services.records.capture())!;
      final outcome = await uploadRgbd(c);
      expect(outcome.status, UploadOutcomeStatus.synced);
      final sent = api.uploads.single;
      expect(sent.depthPath, c.depthPath);
      expect(sent.depthMetaPath, c.depthMetaPath);
      expect(sent.fields['edge_result'], contains('"depth_attached":true'));
      final saved = await rgbd.services.storage.getRecord(
        outcome.record.localId,
      );
      expect(saved!.depthPath, c.depthPath);
      expect(saved.depthMetaPath, c.depthMetaPath);
    });

    test('queued upload restores depth paths after restart', () async {
      rgbd.connectivity.online = false;
      await pumpEventQueue();
      final c = (await rgbd.services.records.capture())!;
      await uploadRgbd(c);
      final item = (await rgbd.services.queue.pendingItems()).single;
      final restored = MealRecordUpload.fromJson(item.requestData);
      expect(restored.depthPath, c.depthPath);
      expect(restored.depthMetaPath, c.depthMetaPath);
    });

    test('discarding a photo removes its depth files', () async {
      final c = (await rgbd.services.records.capture())!;
      await rgbd.services.records.discardImage(c.imagePath);
      expect(File(c.imagePath).existsSync(), isFalse);
      expect(File(c.depthPath!).existsSync(), isFalse);
      expect(File(c.depthMetaPath!).existsSync(), isFalse);
    });

    test(
      'missing depth file refuses the upload and asks for a retake',
      () async {
        final c = (await rgbd.services.records.capture())!;
        File(c.depthPath!).deleteSync();
        await expectLater(
          uploadRgbd(c),
          throwsA(
            isA<AppException>().having((x) => x.code, 'code', 'DEPTH_MISSING'),
          ),
        );
        expect(api.uploads, isEmpty);
      },
    );

    test('unreadable capture_meta refuses the upload', () async {
      final c = (await rgbd.services.records.capture())!;
      File(c.depthMetaPath!).writeAsStringSync('{"schema_version": ');
      await expectLater(
        uploadRgbd(c),
        throwsA(
          isA<AppException>().having((x) => x.code, 'code', 'DEPTH_MISSING'),
        ),
      );
      expect(api.uploads, isEmpty);
    });

    test('purge removes expired depth files with the photo', () async {
      final c = (await rgbd.services.records.capture())!;
      final outcome = await uploadRgbd(c);
      final old = DateTime.now().add(
        AppConstants.syncedImageRetention + const Duration(days: 1),
      );
      final deleted = await rgbd.services.records.purgeExpired(now: old);
      expect(deleted, 3);
      expect(File(c.imagePath).existsSync(), isFalse);
      expect(File(c.depthPath!).existsSync(), isFalse);
      expect(File(c.depthMetaPath!).existsSync(), isFalse);
      expect(
        await rgbd.services.storage.getRecord(outcome.record.localId),
        isNotNull,
        reason: '紀錄保留 90 天',
      );
    });

    test(
      'orphan cleanup leaves depth files of pending records alone',
      () async {
        rgbd.connectivity.online = false;
        await pumpEventQueue();
        final c = (await rgbd.services.records.capture())!;
        await uploadRgbd(c);
        final later = DateTime.now().add(const Duration(days: 2));
        await rgbd.services.records.purgeExpired(now: later);
        expect(File(c.depthPath!).existsSync(), isTrue);
        expect(File(c.depthMetaPath!).existsSync(), isTrue);
      },
    );

    test('reference capture does not keep depth files', () async {
      final ref = await rgbd.services.hardware.captureReference();
      expect(File(ref).existsSync(), isTrue);
      final dir = File(ref).parent.listSync().map((f) => p.basename(f.path));
      expect(dir.where((n) => n.contains('depth')), isEmpty);
    });
  });

  test('file capture uses the file picker instead of the camera', () async {
    final camera = _CountingCamera();
    final picker = _CountingCamera();
    final fileEnv = await createTestEnv(camera: camera, filePicker: picker);
    addTearDown(fileEnv.dispose);

    final result = await fileEnv.services.records.capture(
      method: CaptureMethod.file,
    );
    expect(result, isNotNull);
    expect(result!.quality.passed, isTrue, reason: '${result.quality}');
    expect(result.weight?.grams, testScaleWeightG);
    expect(picker.calls, 1);
    expect(camera.calls, 0);

    await fileEnv.services.records.capture();
    expect(camera.calls, 1);
    expect(picker.calls, 1);
  });

  test('cancelling the file picker returns null', () async {
    final fileEnv = await createTestEnv(
      filePicker: _CountingCamera(cancel: true),
    );
    addTearDown(fileEnv.dispose);
    expect(
      await fileEnv.services.records.capture(method: CaptureMethod.file),
      isNull,
    );
  });

  test('upload sends client_record_id, weight_g and edge_result', () async {
    final capture = (await env.services.records.capture())!;
    final outcome = await upload(
      imagePath: capture.imagePath,
      weightG: capture.weight!.grams,
      source: WeightSource.scale,
      quality: capture.quality,
    );
    expect(outcome.status, UploadOutcomeStatus.synced);

    final sent = api.uploads.single;
    expect(sent.clientRecordId, outcome.record.localId);
    expect(sent.fields['client_record_id'], outcome.record.localId);
    expect(sent.fields['weight_g'], '420.0');
    expect(sent.fields['edge_result'], contains('"tray_detected":true'));
    expect(sent.fields['edge_result'], contains('"weight_source":"scale"'));

    final saved = await env.services.storage.getRecord(outcome.record.localId);
    expect(saved!.weightG, 420);
    expect(saved.weightSource, WeightSource.scale);
    expect(saved.quality!.passed, isTrue);
  });

  test('upload without scale omits weight_g', () async {
    final capture = (await env.services.records.capture())!;
    await upload(imagePath: capture.imagePath);
    final sent = api.uploads.single;
    expect(sent.fields.containsKey('weight_g'), isFalse);
    expect(sent.fields.containsKey('client_record_id'), isTrue);
    // edge_result 一定送:沒有重量 → none;沒有深度、沒有品質檢查結果。
    expect(jsonDecode(sent.fields['edge_result']!), {
      'weight_source': 'none',
      'depth_attached': false,
    });
  });

  test('unreasonable weight is rejected locally', () async {
    final capture = (await env.services.records.capture())!;
    await expectLater(
      upload(imagePath: capture.imagePath, weightG: 50000),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'INVALID_WEIGHT'),
      ),
    );
    expect(api.uploads, isEmpty);
  });

  test(
    're-sending the same client_record_id returns the same record_id',
    () async {
      final capture = (await env.services.records.capture())!;
      final outcome = await upload(imagePath: capture.imagePath);
      final first = api.uploads.single;
      final again = await api.uploadMealRecord(first);
      expect(again.recordId, outcome.record.recordId);
    },
  );

  test(
    'queued upload keeps weight and client_record_id through restart',
    () async {
      env.connectivity.online = false;
      await pumpEventQueue();
      final capture = (await env.services.records.capture())!;
      await upload(
        imagePath: capture.imagePath,
        weightG: 388.4,
        source: WeightSource.manual,
      );
      final item = (await env.services.queue.pendingItems()).single;
      final restored = MealRecordUpload.fromJson(item.requestData);
      expect(restored.weightG, 388.4);
      expect(restored.clientRecordId, item.requestData['local_id']);
    },
  );

  test('mock camera without tray fails the quality check', () async {
    await env.dispose();
    env = await createTestEnv(
      api: api,
      prefs: configuredPrefs,
      camera: const MockCameraService(width: 640, height: 480, withTray: false),
    );
    final result = (await env.services.records.capture())!;
    expect(result.quality.issues, contains(QualityIssue.trayMissing));
  });

  test('empty-scale reference improves tray detection', () async {
    final hw = env.services.hardware;
    // 用「沒有餐盒」的模擬相機拍參考照
    await env.dispose();
    env = await createTestEnv(
      api: api,
      prefs: configuredPrefs,
      camera: const MockCameraService(width: 640, height: 480, withTray: false),
    );
    final ref = await env.services.hardware.captureReference();
    expect(await File(ref).exists(), isTrue);
    expect(env.services.hardware.config.referenceImagePath, ref);
    expect(hw, isNot(same(env.services.hardware)));
  });

  test('hardware config persists and apply() rebuilds the scale', () async {
    final hw = env.services.hardware;
    expect(hw.scale.enabled, isTrue);
    await hw.apply(
      hw.config.copyWith(scale: const ScaleSettings(kind: ScaleKind.none)),
    );
    // 測試注入的秤是固定的,設定仍要保存
    expect(env.services.storage.hardwareConfig.scale.kind, ScaleKind.none);
    expect(
      env.services.storage.hardwareConfig.camera.source,
      CameraSource.platformDefault,
    );
  });

  test('database upgrades v1 schema with the new record columns', () async {
    sqfliteFfiInit();
    final factory = databaseFactoryFfiNoIsolate;
    final path = '${env.tempDir.path}${Platform.pathSeparator}v1.db';
    final v1 = await factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE meal_records (
              local_id TEXT PRIMARY KEY, record_id TEXT, bed_id TEXT NOT NULL,
              patient_id TEXT NOT NULL, meal_id TEXT NOT NULL,
              meal_time_slot TEXT NOT NULL, before_after TEXT NOT NULL,
              image_path TEXT NOT NULL, capture_time INTEGER NOT NULL,
              ai_status TEXT NOT NULL, ai_result TEXT, sync_status TEXT NOT NULL,
              sync_attempts INTEGER NOT NULL DEFAULT 0,
              created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
              error_message TEXT)''');
          await db.execute('''
            CREATE TABLE meals (
              place_id TEXT NOT NULL, meal_id TEXT NOT NULL,
              meal_name TEXT NOT NULL, meal_type TEXT NOT NULL,
              meal_time_slot TEXT, last_updated INTEGER NOT NULL,
              PRIMARY KEY (place_id, meal_id))''');
          await db.insert('meals', {
            'place_id': 'A',
            'meal_id': 'm',
            'meal_name': '午餐',
            'meal_type': 'lunch',
            'last_updated': 1,
          });
          await db.insert('meal_records', {
            'local_id': 'old',
            'bed_id': 'b',
            'patient_id': 'p',
            'meal_id': 'm',
            'meal_time_slot': 't',
            'before_after': 'before',
            'image_path': '/x',
            'capture_time': 1,
            'ai_status': 'pending',
            'sync_status': 'synced',
            'created_at': 1,
            'updated_at': 1,
          });
        },
      ),
    );
    await v1.close();

    AppDatabase.initFactory();
    databaseFactory = factory;
    final upgraded = await AppDatabase.open(path: path);
    final rows = await upgraded.db.query('meal_records');
    final record = LocalMealRecord.fromDb(rows.single);
    expect(record.weightG, isNull);
    expect(record.weightSource, WeightSource.none);
    expect(record.quality, isNull);
    expect(record.serverFlags, isEmpty, reason: 'v3 server_flags 欄位');
    expect(record.depthPath, isNull, reason: 'v4 depth_path 欄位');
    expect(record.depthMetaPath, isNull);
    final meal = MealData.fromDb((await upgraded.db.query('meals')).single);
    expect(meal.assignedPatientIds, isEmpty, reason: 'v3 新欄位預設空');
    await upgraded.close();
  });

  test('capture records the shutter time', () async {
    final before = DateTime.now();
    final result = await env.services.records.capture();
    final after = DateTime.now();
    expect(result!.capturedAt, isNotNull);
    expect(result.capturedAt!.isBefore(before), isFalse);
    expect(result.capturedAt!.isAfter(after), isFalse);
  });

  test('RecordState passes the shutter time as capture_time', () async {
    final state = RecordState(env.services);
    addTearDown(state.dispose);
    await state.loadAll();
    final result = await env.services.records.capture();
    final shutter = DateTime(2026, 10, 14, 11, 58, 7);
    final bed = state.bedsFor('R101').firstWhere((b) => b.hasPatient);
    final slot = state.timeSlots.firstWhere((slot) => slot.contains(shutter));
    final outcome = await state.upload(
      bed: bed,
      meal: state.defaultMealFor(slot, patientId: bed.patientId),
      slot: slot,
      phase: MealPhase.before,
      imagePath: result!.imagePath,
      captureTime: shutter,
    );
    expect(outcome.status, UploadOutcomeStatus.synced);
    expect(api.uploads.last.captureTime, toUnix(shutter));
    expect(outcome.record.captureTime, toUnix(shutter));
  });

  test('server flags from the record response are stored', () async {
    final now = nowUnix();
    final record = LocalMealRecord(
      localId: 'flags',
      bedId: 'R101-B1',
      patientId: 'P1',
      mealId: 'M1',
      mealTimeSlot: 'T1',
      beforeAfter: MealPhase.after,
      imagePath: '/x.jpg',
      captureTime: now,
      createdAt: now,
      updatedAt: now,
    );
    final saved = await env.services.records.applyResult(
      record,
      MealRecordResult.fromJson({
        'record_id': '42',
        'ai_status': 'pending',
        'duplicate': false,
        'assignment_mismatch': true,
        'bed_mismatch': true,
      }),
    );
    expect(saved.bedMismatch, isTrue);
    expect(saved.assignmentMismatch, isTrue);
    final reloaded = await env.services.storage.getRecord('flags');
    expect(reloaded!.bedMismatch, isTrue);
    expect(reloaded.assignmentMismatch, isTrue);
    expect(reloaded.syncStatus, SyncStatus.synced);
  });
}
