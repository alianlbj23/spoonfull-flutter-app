import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:spoonfull_flutter_app/config/app_constants.dart';
import 'package:spoonfull_flutter_app/core/errors/app_exception.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_plan.dart';
import 'package:spoonfull_flutter_app/services/hardware/bridge_protocol.dart';
import 'package:spoonfull_flutter_app/services/hardware/camera_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/capture_meta.dart';
import 'package:spoonfull_flutter_app/services/hardware/depth_image.dart';

import '../helpers/bridge_fixture.dart';

/// 模擬 realsense_bridge.py 0.2.0 的 `--once`:照參數 (`--width/--height`、
/// `--depth-width/--depth-height`、`--frames`) 寫出無損彩色 PNG、原始深度 16-bit PNG
/// 與 `spoonfull-rgbd/2` meta 三個檔案。其餘參數用來模擬壞掉的輸出。
ProcessRunner fakeBridge({
  int exitCode = 0,
  bool writeRgb = true,
  bool writeDepth = true,
  bool writeMeta = true,
  // 壞掉的輸出
  bool colorAsJpeg = false,
  bool depth8bit = false,
  int? colorFileWidth,
  int? depthFileWidth,
  void Function(Map<String, Object?> meta)? editMeta,
  String? rawMeta,
  String stderr = '',
  void Function(String exe, List<String> args)? onRun,
}) => (exe, args) async {
  onRun?.call(exe, args);
  if (args.contains('--probe')) {
    return ProcessResult(
      1,
      exitCode,
      exitCode == 0
          ? jsonEncode({
              'found': true,
              'serial': '123456789012',
              'name': 'Intel RealSense D435f',
              'firmware': '5.16.0.1',
              'usb_type': '3.2',
            })
          : jsonEncode({'found': false}),
      stderr,
    );
  }
  int arg(String name) => int.parse(args[args.indexOf(name) + 1]);
  final i = args.indexOf('--once');
  final rgb = args[i + 1], depth = args[i + 2], meta = args[i + 3];
  final width = arg('--width'), height = arg('--height');
  final dw = arg('--depth-width'), dh = arg('--depth-height');
  if (writeRgb) {
    final w = colorFileWidth ?? width;
    File(rgb).writeAsBytesSync(
      colorAsJpeg
          ? img.encodeJpg(MockCameraService.render(w, height))
          : colorPngFixture(w, height),
    );
  }
  if (writeDepth) {
    File(depth).writeAsBytesSync(
      depth8bit
          ? img.encodePng(img.Image(width: dw, height: dh, numChannels: 1))
          : depthPngFixture(depthFileWidth ?? dw, dh),
    );
  }
  if (writeMeta) {
    final json = bridgeMetaFixture(
      colorWidth: width,
      colorHeight: height,
      depthWidth: dw,
      depthHeight: dh,
      frames: arg('--frames'),
    );
    editMeta?.call(json);
    File(meta).writeAsStringSync(rawMeta ?? jsonEncode(json));
  }
  return ProcessResult(1, exitCode, '{"serial": "123456789012"}', stderr);
};

void main() {
  late Directory tmp;
  late String bridge;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('spoonfull_rs');
    bridge = p.join(tmp.path, 'realsense_bridge.py');
    File(bridge).writeAsStringSync('# fake');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  RealSenseCameraService service(
    ProcessRunner runner, {
    CameraSettings settings = const CameraSettings(width: 64, height: 48),
    String? bridgePath,
  }) => RealSenseCameraService(
    settings,
    runner: runner,
    bridgePath: bridgePath ?? bridge,
    python: 'python3',
    mock: false,
    environment: const {},
  );

  String out() => p.join(tmp.path, 'out', 'x.jpg.raw');

  test('capture writes color PNG, raw depth PNG and rgbd/2 meta', () async {
    late String exe;
    late List<String> args;
    final cam = service(
      fakeBridge(
        onRun: (e, a) {
          exe = e;
          args = a;
        },
      ),
    );
    final raw = (await cam.capture(out()))!;

    expect(exe, 'python3');
    expect(args.first, bridge);
    // 三個輸出檔依序緊接在 --once 後面:彩色 PNG、深度 PNG、meta JSON。
    expect(args.sublist(1, 5), [
      '--once',
      raw.imagePath,
      raw.depthPath,
      raw.depthMetaPath,
    ]);
    expect(args, containsAllInOrder(['--frames', '1']));
    expect(args, containsAllInOrder(['--width', '64', '--height', '48']));
    // 深度用自己的解析度 (848x480),不跟著彩色、不對齊。
    expect(
      args,
      containsAllInOrder(['--depth-width', '848', '--depth-height', '480']),
    );
    expect(AppConstants.depthWidth, 848);
    expect(AppConstants.depthHeight, 480);
    expect(
      args,
      containsAllInOrder([
        '--warmup',
        '${AppConstants.captureWarmupFrames}',
        '--timeout',
        '${AppConstants.captureTimeout.inSeconds - 5}',
      ]),
    );
    expect(args, isNot(contains('--serial')));
    expect(args, isNot(contains('--mock')));

    final dir = p.join(tmp.path, 'out');
    expect(raw.imagePath, p.join(dir, 'x.jpg.png'), reason: '無損 PNG,不是 JPEG');
    expect(raw.depthPath, p.join(dir, 'x.jpg_depth.png'));
    expect(raw.depthMetaPath, p.join(dir, 'x.jpg_depth.json'));
    expect(raw.hasDepth, isTrue);

    final color = pngHeader(File(raw.imagePath).readAsBytesSync())!;
    expect((color.width, color.height), (64, 48));
    expect(
      File(raw.imagePath).readAsBytesSync(),
      colorPngFixture(64, 48),
      reason: 'bridge 寫的彩色檔不被改動',
    );

    final header = pngHeader(File(raw.depthPath!).readAsBytesSync())!;
    expect(header.bitDepth, 16);
    expect(header.colorType, 0);
    expect((header.width, header.height), (848, 480));

    final meta = jsonDecode(
      File(raw.depthMetaPath!).readAsStringSync(),
    ) as Map<String, Object?>;
    expect(meta['format'], CaptureMeta.bridgeFormat);
    expect(meta['format'], 'spoonfull-rgbd/2');
    expect(meta, bridgeMetaFixture(colorWidth: 64, colorHeight: 48, frames: 1));

    final stats = DepthStats.analyze(
      File(raw.depthPath!).readAsBytesSync(),
      unitM: ((meta['depth'] as Map)['depth_scale_m'] as num).toDouble(),
    )!;
    expect((stats.width, stats.height), (848, 480));
    expect(stats.validRatio, greaterThan(0.9));
    expect(stats.centerMedianMm, 375, reason: '餐盒格子內的深度 (原始值 x 0.0001 m)');
  });

  test('frames are passed through and shorten the bridge timeout', () async {
    final runs = <List<String>>[];
    final cam = service(fakeBridge(onRun: (_, a) => runs.add(a)));
    for (final frames in [
      AppConstants.mealDepthFrames,
      AppConstants.calibrationDepthFrames,
      0,
    ]) {
      final raw = (await cam.capture(out(), frames: frames))!;
      final meta = jsonDecode(File(raw.depthMetaPath!).readAsStringSync());
      expect(meta['depth']['frames_merged'], frames < 1 ? 1 : frames);
    }
    expect(runs[0], containsAllInOrder(['--frames', '15']));
    expect(runs[1], containsAllInOrder(['--frames', '30']));
    expect(runs[2], containsAllInOrder(['--frames', '1']), reason: '至少 1 幀');
    // 多幀時 bridge 每幀多等 0.2 秒,--timeout 先扣掉,比 App 的逾時早結束。
    int timeoutOf(List<String> a) => int.parse(a[a.indexOf('--timeout') + 1]);
    final limit = AppConstants.captureTimeout.inSeconds - 5;
    expect(timeoutOf(runs[2]), limit);
    for (final (run, frames) in [(runs[0], 15), (runs[1], 30)]) {
      final t = timeoutOf(run);
      expect(t + frames * 0.2, lessThanOrEqualTo(limit), reason: '$frames');
      expect(t + frames * 0.2, greaterThan(limit - 1.5), reason: '$frames');
      expect(t, greaterThanOrEqualTo(3));
    }
  });

  test('serial and mock flags are passed to the bridge', () async {
    late List<String> args;
    final cam = RealSenseCameraService(
      const CameraSettings(device: '123456789012', width: 64, height: 48),
      runner: fakeBridge(onRun: (_, a) => args = a),
      bridgePath: bridge,
      mock: true,
      environment: const {},
    );
    final raw = await cam.capture(out());
    expect(raw!.hasDepth, isTrue);
    expect(args, containsAllInOrder(['--serial', '123456789012']));
    expect(args, contains('--mock'));
    expect(cam.description, contains('模擬'));
  });

  test('exit code 2 means no camera attached', () async {
    final cam = service(fakeBridge(exitCode: 2, writeRgb: false));
    await expectLater(
      cam.capture(out()),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_NOT_FOUND'),
      ),
    );
    expect(Directory(p.join(tmp.path, 'out')).listSync(), isEmpty);
  });

  test('exit code 1 (pyrealsense2 missing) is CAMERA_UNAVAILABLE', () async {
    final cam = service(fakeBridge(exitCode: 1, writeRgb: false));
    await expectLater(
      cam.capture(out()),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_UNAVAILABLE'),
      ),
    );
  });

  test('missing bridge script or python is CAMERA_UNAVAILABLE', () async {
    final noScript = service(
      fakeBridge(),
      bridgePath: p.join(tmp.path, 'missing.py'),
    );
    await expectLater(
      noScript.capture(out()),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_UNAVAILABLE'),
      ),
    );
    final noPython = service(
      (exe, args) => throw ProcessException(exe, args, 'not found'),
    );
    await expectLater(
      noPython.capture(out()),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_UNAVAILABLE'),
      ),
    );
  });

  test('timeout kills the capture and reports CAMERA_TIMEOUT', () async {
    final cam = service((_, _) => throw TimeoutException('slow'));
    await expectLater(
      cam.capture(out()),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_TIMEOUT'),
      ),
    );
  });

  test('missing depth output fails and cleans up', () async {
    final cam = service(fakeBridge(writeDepth: false));
    await expectLater(
      cam.capture(out()),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_FAILED'),
      ),
    );
    expect(Directory(p.join(tmp.path, 'out')).listSync(), isEmpty);
  });

  group('output validation', () {
    Future<void> expectRejected(ProcessRunner runner, String reason) async {
      final cam = service(runner);
      await expectLater(
        cam.capture(out()),
        throwsA(
          isA<AppException>().having((e) => e.code, 'code', 'CAMERA_FAILED'),
        ),
        reason: reason,
      );
      expect(
        Directory(p.join(tmp.path, 'out')).listSync(),
        isEmpty,
        reason: '$reason: 三個檔都要清掉',
      );
    }

    test('depth size differing from meta fails', () async {
      await expectRejected(fakeBridge(depthFileWidth: 424), 'depth size');
    });

    test('color size differing from meta fails', () async {
      await expectRejected(fakeBridge(colorFileWidth: 32), 'color size');
    });

    test('JPEG color image is rejected (must be lossless PNG)', () async {
      await expectRejected(fakeBridge(colorAsJpeg: true), 'jpeg');
    });

    test('8-bit depth is rejected (must be 16-bit gray)', () async {
      await expectRejected(fakeBridge(depth8bit: true), '8-bit depth');
    });

    test('missing meta or RGB file fails', () async {
      await expectRejected(fakeBridge(writeMeta: false), 'no meta');
      await expectRejected(fakeBridge(writeRgb: false), 'no rgb');
    });

    test('old bridge meta format is rejected', () async {
      // 0.1.x bridge:對齊到彩色、單位 mm 的舊 meta。
      await expectRejected(
        fakeBridge(
          rawMeta: jsonEncode({
            'serial': '123456789012',
            'width': 64,
            'height': 48,
            'depth_unit_m': 0.001,
          }),
        ),
        'old meta',
      );
      await expectRejected(
        fakeBridge(editMeta: (m) => m['format'] = 'spoonfull-rgbd/1'),
        'rgbd/1',
      );
      await expectRejected(fakeBridge(rawMeta: 'not json'), 'bad json');
    });

    test('meta without the keys the server needs is rejected', () async {
      final edits = <String, void Function(Map<String, Object?>)>{
        'depth.intrinsics': (m) => (m['depth'] as Map).remove('intrinsics'),
        'depth.depth_scale_m': (m) => (m['depth'] as Map)['depth_scale_m'] = 0,
        'color.intrinsics': (m) => (m['color'] as Map).remove('intrinsics'),
        'depth_to_color': (m) => m.remove('depth_to_color'),
        'translation_m': (m) =>
            (m['depth_to_color'] as Map)['translation_m'] = [0.0],
        'camera.serial': (m) => (m['camera'] as Map)['serial'] = null,
      };
      for (final e in edits.entries) {
        await expectRejected(fakeBridge(editMeta: e.value), e.key);
      }
    });

    test('validateOutput accepts what the mock camera writes', () async {
      const cam = MockCameraService(width: 64, height: 48, withDepth: true);
      final raw = (await cam.capture(out(), frames: 15))!;
      final checked = await RealSenseCameraService.validateOutput(
        raw.imagePath,
        raw.depthPath!,
        raw.depthMetaPath!,
      );
      expect(checked.imagePath, raw.imagePath);
      expect(checked.depthPath, raw.depthPath);
      expect(checked.depthMetaPath, raw.depthMetaPath);
      final depth = pngHeader(File(raw.depthPath!).readAsBytesSync())!;
      expect((depth.width, depth.height), (cam.depthWidth, cam.depthHeight));
      expect((depth.bitDepth, depth.colorType), (16, 0));
      expect(cam.depthWidth, isNot(cam.width), reason: '深度與彩色解析度不同 (沒有對齊)');
    });
  });

  group('which python runs the bridge', () {
    const runtime = PythonCommand('/rt/python/bin/python3', ['-s', '-E']);
    late String exe;
    late List<String> args;
    RealSenseCameraService cam({
      Map<String, String> env = const {},
      PythonCommand? rt,
    }) => RealSenseCameraService(
      const CameraSettings(width: 64, height: 48),
      runner: fakeBridge(
        onRun: (e, a) {
          exe = e;
          args = a;
        },
      ),
      bridgePath: bridge,
      mock: false,
      environment: env,
      runtimePython: rt,
    );

    test('runtime python is used with -s -E', () async {
      final c = cam(rt: runtime);
      await c.probe();
      expect(exe, '/rt/python/bin/python3');
      expect(args.take(4), ['-s', '-E', bridge, '--probe']);

      await c.capture(out());
      expect(exe, '/rt/python/bin/python3');
      expect(args.take(4), ['-s', '-E', bridge, '--once']);
    });

    test('SPOONFULL_PYTHON wins over runtime and gets no -s -E', () async {
      await cam(env: {'SPOONFULL_PYTHON': '/dev/python'}, rt: runtime).probe();
      expect(exe, '/dev/python');
      expect(args.take(2), [bridge, '--probe']);
    });

    test('no runtime → python3 with unchanged args', () async {
      await cam().probe();
      expect(exe, 'python3');
      expect(args.take(2), [bridge, '--probe']);
    });
  });

  test('probe parses the device description', () async {
    final info = await service(fakeBridge()).probe();
    expect(info.serial, '123456789012');
    expect(info.firmware, '5.16.0.1');
    expect(info.onUsb2, isFalse);
    expect(info.summary, contains('D435f'));

    await expectLater(
      service(fakeBridge(exitCode: 2)).probe(),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_NOT_FOUND'),
      ),
    );
  });

  test('USB 2 link is flagged in the summary', () {
    final info = RealSenseInfo.fromJson({
      'serial': '1',
      'name': 'D435f',
      'usb_type': '2.1',
    });
    expect(info.onUsb2, isTrue);
    expect(info.summary, contains('USB 3'));
  });

  group('CameraSource', () {
    test('legacy values all map to RealSense', () {
      for (final v in [
        'auto',
        'v4l2',
        'nvargus',
        'libcamera',
        'folder',
        'mock',
      ]) {
        expect(CameraSource.parse(v), CameraSource.realsense, reason: v);
      }
      expect(CameraSource.parse('picker'), CameraSource.picker);
      expect(CameraSource.parse(null), CameraSource.platformDefault);
    });

    test('legacy device paths are dropped from the serial field', () {
      for (final v in ['/dev/video0', '0', 'test_images']) {
        final s = CameraSettings.fromJson({'source': 'v4l2', 'device': v});
        expect(s.source, CameraSource.realsense);
        expect(s.device, '', reason: v);
      }
      final kept = CameraSettings.fromJson({
        'source': 'realsense',
        'device': '123456789012',
      });
      expect(kept.device, '123456789012');
    });

    test('create() builds the service for each source', () {
      expect(
        CameraService.create(
          const CameraSettings(source: CameraSource.realsense),
        ),
        isA<RealSenseCameraService>(),
      );
      expect(
        CameraService.create(const CameraSettings(source: CameraSource.picker)),
        isA<ImagePickerCameraService>(),
      );
    });
  });

  test('pngHeader rejects non-PNG data', () {
    expect(pngHeader(img.encodeJpg(MockCameraService.render(8, 8))), isNull);
    expect(pngHeader([1, 2, 3]), isNull);
  });

  group('preview', previewTests);
}

/// 模擬 `realsense_bridge.py --preview` 的子行程:stdin 收 JSON 指令、stdout 送訊息。
class FakePreviewProcess implements Process {
  FakePreviewProcess({
    this.width = 64,
    this.height = 48,
    this.depthWidth = 848,
    this.depthHeight = 480,
    this.metaDepthWidth,
    this.readyExit,
    this.failCapture = false,
    this.writeDepth = true,
  }) {
    stdin = IOSink(_StdinConsumer(_onLine));
    if (readyExit != null) {
      // 啟動就失敗 (例如找不到相機 → 2)
      Future<void>.microtask(() => exit(readyExit!));
    } else {
      send(
        'ready',
        utf8.encode(jsonEncode({'serial': 'ABC', 'name': 'D435f'})),
      );
    }
  }

  final int width;
  final int height;
  final int depthWidth;
  final int depthHeight;

  /// meta 回報的深度寬度 (與檔案不符時用來模擬壞掉的輸出)。
  final int? metaDepthWidth;
  final int? readyExit;
  final bool failCapture;
  final bool writeDepth;
  final commands = <Map<String, Object?>>[];
  final _out = StreamController<List<int>>();
  final _err = StreamController<List<int>>();
  final _exit = Completer<int>();
  bool killed = false;

  /// 不關:quit 指令在 consumer 的 addStream 裡處理,那時 close() 會丟 StateError。
  @override
  // ignore: close_sinks
  late final IOSink stdin;
  @override
  Stream<List<int>> get stdout => _out.stream;
  @override
  Stream<List<int>> get stderr => _err.stream;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  int get pid => 4242;

  void send(String kind, List<int> payload) {
    if (_out.isClosed) return;
    _out.add([...utf8.encode('$kind ${payload.length}\n'), ...payload]);
  }

  void sendFrame() => send('frame', [0xff, 0xd8, 1, 2, 3]);

  void exit(int code) {
    if (_exit.isCompleted) return;
    _out.close();
    _err.close();
    _exit.complete(code);
  }

  void _onLine(String line) {
    final cmd = (jsonDecode(line) as Map).cast<String, Object?>();
    commands.add(cmd);
    switch (cmd['cmd']) {
      case 'quit':
        exit(0);
      case 'capture':
        if (failCapture) {
          send('error', utf8.encode('擷取失敗:test'));
          return;
        }
        File(cmd['color'] as String)
            .writeAsBytesSync(colorPngFixture(width, height));
        if (writeDepth) {
          File(cmd['depth'] as String)
              .writeAsBytesSync(depthPngFixture(depthWidth, depthHeight));
        }
        File(cmd['meta'] as String).writeAsStringSync(
          jsonEncode(
            bridgeMetaFixture(
              serial: 'ABC',
              colorWidth: width,
              colorHeight: height,
              depthWidth: metaDepthWidth ?? depthWidth,
              depthHeight: depthHeight,
              frames: cmd['frames'] as int,
            ),
          ),
        );
        send('captured', utf8.encode('{"serial": "ABC"}'));
    }
  }

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    exit(-9);
    return true;
  }
}

class _StdinConsumer implements StreamConsumer<List<int>> {
  _StdinConsumer(this.onLine);
  final void Function(String line) onLine;
  final _buf = StringBuffer();

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      _buf.write(utf8.decode(chunk));
      var text = _buf.toString();
      var nl = text.indexOf('\n');
      while (nl >= 0) {
        final line = text.substring(0, nl).trim();
        text = text.substring(nl + 1);
        if (line.isNotEmpty) onLine(line);
        nl = text.indexOf('\n');
      }
      _buf
        ..clear()
        ..write(text);
    }
  }

  @override
  Future<void> close() async {}
}

void previewTests() {
  late Directory tmp;
  late String bridge;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('spoonfull_rs_preview');
    bridge = p.join(tmp.path, 'realsense_bridge.py');
    File(bridge).writeAsStringSync('# fake');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  RealSenseCameraService camera(
    FakePreviewProcess process, {
    List<String>? args,
  }) => RealSenseCameraService(
    const CameraSettings(width: 64, height: 48),
    starter: (_, a) async {
      args?.addAll(a);
      return process;
    },
    bridgePath: bridge,
    python: 'python3',
    mock: false,
    environment: const {},
  );

  test(
    'preview streams frames and captures through the same process',
    () async {
      final process = FakePreviewProcess();
      final args = <String>[];
      final cam = camera(process, args: args);
      expect(cam.supportsPreview, isTrue);

      final preview = cam.openPreview() as RealSensePreview;
      final frames = <Uint8List>[];
      final sub = preview.frames.listen(frames.add);
      await preview.ready;
      expect(args, containsAllInOrder([bridge, '--preview']));
      expect(args, containsAllInOrder(['--width', '64', '--height', '48']));
      expect(
        args,
        containsAllInOrder(['--depth-width', '848', '--depth-height', '480']),
      );
      expect(
        args,
        containsAllInOrder([
          '--preview-fps',
          '${AppConstants.previewFps}',
          '--preview-width',
          '${AppConstants.previewWidth}',
        ]),
      );
      expect(args, isNot(contains('--once')));
      expect(preview.info?.serial, 'ABC');
      expect(preview.running, isTrue);

      process.sendFrame();
      process.sendFrame();
      await Future<void>.delayed(Duration.zero);
      expect(frames.length, 2);
      expect(frames.first.sublist(0, 2), [0xff, 0xd8]);

      final dir = p.join(tmp.path, 'out');
      final raw = (await preview.capture(
        p.join(dir, 'a.jpg.raw'),
        frames: AppConstants.mealDepthFrames,
      ))!;
      // stdin 指令用新的鍵:color / depth / meta / frames (沒有舊的 rgb)。
      expect(process.commands.last, {
        'cmd': 'capture',
        'color': p.join(dir, 'a.jpg.png'),
        'depth': p.join(dir, 'a.jpg_depth.png'),
        'meta': p.join(dir, 'a.jpg_depth.json'),
        'frames': 15,
      });
      expect(raw.imagePath, p.join(dir, 'a.jpg.png'));
      expect(raw.depthPath, p.join(dir, 'a.jpg_depth.png'));
      expect(raw.depthMetaPath, p.join(dir, 'a.jpg_depth.json'));
      expect(File(raw.imagePath).readAsBytesSync(), colorPngFixture(64, 48));
      final depth = pngHeader(File(raw.depthPath!).readAsBytesSync())!;
      expect((depth.width, depth.height, depth.bitDepth), (848, 480, 16));
      final meta = jsonDecode(File(raw.depthMetaPath!).readAsStringSync());
      expect(meta['format'], 'spoonfull-rgbd/2');
      expect(meta['depth']['frames_merged'], 15);
      // 拍完串流還在,可以再拍 (frames 省略 = 1)
      expect(preview.running, isTrue);
      final again = (await preview.capture(p.join(dir, 'b.jpg.raw')))!;
      expect(File(again.imagePath).existsSync(), isTrue);
      expect(process.commands.last['frames'], 1);
      expect(process.commands.last.containsKey('rgb'), isFalse);

      await preview.close();
      expect(process.commands.last['cmd'], 'quit');
      expect(process.killed, isFalse, reason: '正常 quit 不用 kill');
      expect(preview.running, isFalse);
      await sub.cancel();
    },
  );

  test('preview forwards aruco messages and skips malformed ones', () async {
    final process = FakePreviewProcess();
    final preview = camera(process).openPreview();
    final seen = <ArucoMarkers>[];
    var done = false;
    final sub = preview.markers.listen(seen.add, onDone: () => done = true);
    await preview.ready;

    process.send('aruco', utf8.encode('{"ids": [0, 1, 2, 3], "count": 4}'));
    process.send('aruco', utf8.encode('{"ids": oops'));
    process.sendFrame();
    process.send('aruco', utf8.encode('{"ids": [1, 3, 7], "count": 3}'));
    await Future<void>.delayed(Duration.zero);
    expect(seen, [
      ArucoMarkers([0, 1, 2, 3]),
      ArucoMarkers([1, 3, 7]),
    ]);
    expect(seen.last.missing, [0, 2]);
    expect(process.killed, isFalse, reason: '壞掉的 aruco 訊息不影響串流');

    await preview.close();
    await Future<void>.delayed(Duration.zero);
    expect(done, isTrue);
    await sub.cancel();
  });

  test(
    'no camera: ready fails with CAMERA_NOT_FOUND and frames close',
    () async {
      final preview = camera(FakePreviewProcess(readyExit: 2)).openPreview();
      await expectLater(
        preview.ready,
        throwsA(
          isA<AppException>().having((e) => e.code, 'code', 'CAMERA_NOT_FOUND'),
        ),
      );
      await expectLater(preview.frames.toList(), completion(isEmpty));
      await expectLater(
        preview.capture(p.join(tmp.path, 'c.raw')),
        throwsA(isA<AppException>()),
      );
      await preview.close();
    },
  );

  test('missing bridge fails without starting anything', () async {
    var started = false;
    final cam = RealSenseCameraService(
      const CameraSettings(),
      starter: (_, _) async {
        started = true;
        return FakePreviewProcess();
      },
      bridgePath: p.join(tmp.path, 'missing.py'),
      environment: const {},
    );
    final preview = cam.openPreview();
    await expectLater(
      preview.ready,
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_UNAVAILABLE'),
      ),
    );
    expect(started, isFalse);
    await preview.close();
  });

  test('bridge error reply fails the capture but keeps the stream', () async {
    final process = FakePreviewProcess(failCapture: true);
    final preview = camera(process).openPreview();
    await preview.ready;
    final out = p.join(tmp.path, 'out', 'e.jpg.raw');
    await expectLater(
      preview.capture(out),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_FAILED'),
      ),
    );
    expect((preview as RealSensePreview).running, isTrue);
    expect(Directory(p.dirname(out)).listSync(), isEmpty);
    await preview.close();
  });

  test('bad depth output is rejected and files are removed', () async {
    final process = FakePreviewProcess(writeDepth: false);
    final preview = camera(process).openPreview();
    await preview.ready;
    final out = p.join(tmp.path, 'out', 'd.jpg.raw');
    await expectLater(
      preview.capture(out),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_FAILED'),
      ),
    );
    expect(Directory(p.dirname(out)).listSync(), isEmpty);
    await preview.close();
  });

  test('depth not matching the meta is rejected', () async {
    final process = FakePreviewProcess(metaDepthWidth: 1280);
    final preview = camera(process).openPreview();
    await preview.ready;
    final out = p.join(tmp.path, 'out', 'm.jpg.raw');
    await expectLater(
      preview.capture(out),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_FAILED'),
      ),
    );
    expect(Directory(p.dirname(out)).listSync(), isEmpty);
    expect((preview as RealSensePreview).running, isTrue);
    await preview.close();
  });

  test('process dying mid-stream fails a pending capture', () async {
    final process = FakePreviewProcess();
    final preview = camera(process).openPreview();
    await preview.ready;
    // 這次 capture 送出後子行程直接掛掉 (相機被拔)
    process.exit(3);
    await Future<void>.delayed(Duration.zero);
    await expectLater(
      preview.capture(p.join(tmp.path, 'out', 'x.jpg.raw')),
      throwsA(
        isA<AppException>().having((e) => e.code, 'code', 'CAMERA_FAILED'),
      ),
    );
    await expectLater(preview.frames.toList(), completion(isEmpty));
    await preview.close();
  });

  test('close before the process started kills it when it appears', () async {
    final process = FakePreviewProcess();
    final starter = Completer<Process>();
    final cam = RealSenseCameraService(
      const CameraSettings(),
      starter: (_, _) => starter.future,
      bridgePath: bridge,
      environment: const {},
    );
    final preview = cam.openPreview();
    final closing = preview.close();
    starter.complete(process);
    await closing;
    await Future<void>.delayed(Duration.zero);
    expect(process.killed, isTrue);
  });
}
