import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:spoonfull_flutter_app/data/models/weight_reading.dart';
import 'package:spoonfull_flutter_app/services/hardware/camera_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/scale_service.dart';

/// `deploy/realsense_bridge.py` 0.2.0 的 `build_meta` 寫出的 meta (`spoonfull-rgbd/2`),
/// 包含上傳用 `capture_meta` 不會帶的額外欄位 (name、usb_type、fps、stats…)。
Map<String, Object?> bridgeMetaFixture({
  String? serial = '123456789012',
  int colorWidth = 1280,
  int colorHeight = 720,
  int depthWidth = 848,
  int depthHeight = 480,
  int frames = 15,
  Object? healthCheck = const {'value': 0.12, 'checked_at': '2026-11-10'},
  Object? opencvIntrinsics,
  Object? markers = const [
    {
      'id': 0,
      'center_px': [387.0, 258.5],
      'depth_m': 0.41038,
      'points': 427,
    },
    {
      'id': 1,
      'center_px': [893.0, 257.0],
      'depth_m': 0.41051,
      'points': 431,
    },
    {
      'id': 2,
      'center_px': [895.5, 561.0],
      'depth_m': 0.41012,
      'points': 420,
    },
    {
      'id': 3,
      'center_px': [385.0, 563.5],
      'depth_m': 0.41020,
      'points': 425,
    },
  ],
}) => {
  'format': 'spoonfull-rgbd/2',
  'bridge_version': '0.2.0',
  'librealsense': '2.56.5',
  'mock': false,
  'camera': {
    'model': 'D435f',
    'name': 'Intel RealSense D435f',
    'serial': serial,
    'firmware': '5.16.0.1',
    'usb_type': '3.2',
    'preset': 'high_accuracy',
    'disparity_shift': 0,
    'emitter_enabled': true,
    'color_auto_exposure': false,
    'color_exposure': 156,
    'color_gain': 64,
    'color_auto_white_balance': false,
    'color_white_balance': 4600,
    'advanced_preset_file': null,
    'health_check': healthCheck,
  },
  'depth': {
    'width': depthWidth,
    'height': depthHeight,
    'fps': 30,
    'depth_scale_m': 0.0001,
    'frames_requested': frames,
    'frames_merged': frames,
    'merge': 'median_valid',
    'intrinsics': {
      'fx': 425.1,
      'fy': 425.1,
      'ppx': 423.6,
      'ppy': 238.9,
      'model': 'brown_conrady',
      'coeffs': [0.0, 0.0, 0.0, 0.0, 0.0],
    },
  },
  'color': {
    'width': colorWidth,
    'height': colorHeight,
    'fps': 30,
    'intrinsics': {
      'fx': 908.3,
      'fy': 907.9,
      'ppx': 641.2,
      'ppy': 362.5,
      'model': 'inverse_brown_conrady',
      'coeffs': [0.0, 0.0, 0.0, 0.0, 0.0],
    },
    'opencv_intrinsics': opencvIntrinsics,
  },
  'depth_to_color': {
    'rotation': [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0],
    'translation_m': [0.0148, 0.0001, 0.0003],
  },
  'captured_at': '2026-11-16T10:02:11+08:00',
  'stats': {'depth_valid_ratio': 0.97, 'center_median_mm': 375},
  'markers': markers,
};

final _colorPngCache = <(int, int), Uint8List>{};
final _depthPngCache = <(int, int), Uint8List>{};

/// 無損彩色 PNG (bridge 的 color 檔);同尺寸只編碼一次。
Uint8List colorPngFixture(int width, int height) => _colorPngCache.putIfAbsent((
  width,
  height,
), () => img.encodePng(MockCameraService.render(width, height)));

/// 16-bit 單通道原始深度 PNG (bridge 的 depth 檔);同尺寸只編碼一次。
Uint8List depthPngFixture(int width, int height) => _depthPngCache.putIfAbsent((
  width,
  height,
), () => img.encodePng(MockCameraService.renderDepth(width, height)));

/// 依序吐出 [grams] 後一直重複最後一筆的假秤;[events] 記下串流的開始與結束,
/// 用來檢查「先等秤、再拍照」的順序。
class ScriptedScaleReader extends ScaleReader {
  ScriptedScaleReader(
    this.grams, {
    this.interval = const Duration(milliseconds: 2),
    this.events,
    this.error,
    this.repeatLast = true,
  });

  final List<double> grams;

  /// false 時 [grams] 吐完串流就結束 (秤斷線),不再重複最後一筆。
  final bool repeatLast;
  final Duration interval;
  final List<String>? events;

  /// 有值時串流一開始就丟這個錯 (裝置不存在)。
  final Exception? error;

  @override
  String get description => 'scripted scale';

  @override
  Stream<WeightReading> readings() async* {
    events?.add('scale:start');
    try {
      if (error != null) throw error!;
      var i = 0;
      while (repeatLast || i < grams.length) {
        await Future<void>.delayed(interval);
        yield WeightReading(
          grams: grams[i < grams.length ? i : grams.length - 1],
          stable: false,
          at: DateTime.now(),
        );
        i++;
      }
    } finally {
      events?.add('scale:end');
    }
  }
}

/// 包住另一台相機:記下每次 [capture] 的 `frames` 與相機當下寫出的檔案內容。
class RecordingCamera extends CameraService {
  RecordingCamera(
    this.inner, {
    this.events,
    this.name = 'camera',
    this.editMeta,
  });

  /// 相機本身,或已經開著的預覽串流。
  final CaptureSource inner;

  /// 寫進 [events] 的名字。
  final String name;

  /// 拍完後改掉 bridge meta (模擬 bridge 寫出有問題的 meta)。
  final void Function(Map<String, Object?> meta)? editMeta;
  final List<String>? events;
  final frames = <int>[];
  Uint8List? colorBytes;
  Uint8List? depthBytes;
  String? metaText;

  @override
  String get description => 'recording($name)';

  @override
  Future<RawCapture?> capture(String outputPath, {int frames = 1}) async {
    events?.add(name);
    this.frames.add(frames);
    final raw = await inner.capture(outputPath, frames: frames);
    if (raw != null) {
      colorBytes = File(raw.imagePath).readAsBytesSync();
      if (raw.depthPath != null) {
        depthBytes = File(raw.depthPath!).readAsBytesSync();
      }
      final metaPath = raw.depthMetaPath;
      if (metaPath != null) {
        if (editMeta != null) {
          final meta = (jsonDecode(File(metaPath).readAsStringSync()) as Map)
              .cast<String, Object?>();
          editMeta!(meta);
          File(metaPath).writeAsStringSync(jsonEncode(meta));
        }
        metaText = File(metaPath).readAsStringSync();
      }
    }
    return raw;
  }
}

/// 可以「被移動」的模擬 RGB-D 相機:改 [depthOffsetM] / [shiftPx] 模擬秤盤變高或相機被推歪,
/// bridge meta 的 `markers` 跟著變。[markers] 有設定時 (含 null) 直接用它。
class MovableDepthCamera extends MockCameraService {
  MovableDepthCamera({super.width = 320, super.height = 240})
    : super(withDepth: true);

  double depthOffsetM = 0;
  double shiftPx = 0;

  /// true 時 meta 的 `markers` 為 null (OpenCV 沒有 aruco 模組)。
  bool noMarkers = false;

  /// 每次拍攝要求的 `frames`。
  final frames = <int>[];

  @override
  Future<RawCapture?> capture(String outputPath, {int frames = 1}) {
    this.frames.add(frames);
    return super.capture(outputPath, frames: frames);
  }

  @override
  Map<String, Object?> bridgeMeta({int frames = 1}) {
    final meta = super.bridgeMeta(frames: frames);
    meta['markers'] = noMarkers
        ? null
        : [
            for (final m in (meta['markers'] as List).cast<Map>())
              {
                ...m,
                'center_px': [
                  ((m['center_px'] as List)[0] as num) + shiftPx,
                  (m['center_px'] as List)[1],
                ],
                'depth_m': (m['depth_m'] as num) + depthOffsetM,
              },
          ];
    return meta;
  }
}
