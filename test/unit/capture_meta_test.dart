import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/data/models/weight_reading.dart';
import 'package:spoonfull_flutter_app/services/hardware/camera_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/capture_meta.dart';

import '../helpers/bridge_fixture.dart';

/// 深拷貝 (JSON 往返),方便改掉其中一個欄位。
Map<String, Object?> _clone(Map<String, Object?> m) =>
    (jsonDecode(jsonEncode(m)) as Map).cast<String, Object?>();

Map<String, Object?> _sub(Map<String, Object?> m, String key) =>
    (m[key] as Map).cast<String, Object?>();

void main() {
  const scale = <String, Object?>{'stable': true, 'samples': 20, 'std_g': 0.3};

  group('fromBridge', () {
    test('builds exactly the U4 capture_meta from a bridge meta', () {
      const opencv = {
        'camera_matrix': [906.8, 0, 639.7, 0, 906.2, 361.1, 0, 0, 1],
        'dist_coeffs': [0.11, -0.23, 0.0004, -0.0002, 0.09],
        'rms_px': 0.21,
        'calibrated_at': '2026-11-10',
      };
      final meta = CaptureMeta.fromBridge(
        bridgeMetaFixture(opencvIntrinsics: opencv),
        appVersion: '1.4.2',
        scale: scale,
      );
      expect(meta, {
        'schema_version': '1.0',
        'software': {
          'app': '1.4.2',
          'realsense_bridge': '0.2.0',
          'librealsense': '2.56.5',
        },
        'camera': {
          'model': 'D435f',
          'serial': '123456789012',
          'firmware': '5.16.0.1',
          'preset': 'high_accuracy',
          'disparity_shift': 0,
          'health_check': {'value': 0.12, 'checked_at': '2026-11-10'},
        },
        'depth': {
          'width': 848,
          'height': 480,
          'depth_scale_m': 0.0001,
          'frames_merged': 15,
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
          'width': 1280,
          'height': 720,
          'intrinsics': {
            'fx': 908.3,
            'fy': 907.9,
            'ppx': 641.2,
            'ppy': 362.5,
            'model': 'inverse_brown_conrady',
            'coeffs': [0.0, 0.0, 0.0, 0.0, 0.0],
          },
          'opencv_intrinsics': opencv,
        },
        'depth_to_color': {
          'rotation': [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0],
          'translation_m': [0.0148, 0.0001, 0.0003],
        },
        'scale': scale,
      });
    });

    test('has the U4 key set and none of the bridge extras', () {
      final meta = CaptureMeta.fromBridge(
        bridgeMetaFixture(),
        appVersion: 'dev',
      );
      expect(meta.keys.toSet(), {
        'schema_version',
        'software',
        'camera',
        'depth',
        'color',
        'depth_to_color',
        'scale',
      });
      expect(_sub(meta, 'software').keys.toSet(), {
        'app',
        'realsense_bridge',
        'librealsense',
      });
      expect(_sub(meta, 'camera').keys.toSet(), {
        'model',
        'serial',
        'firmware',
        'preset',
        'disparity_shift',
        'health_check',
      });
      expect(_sub(meta, 'depth').keys.toSet(), {
        'width',
        'height',
        'depth_scale_m',
        'frames_merged',
        'intrinsics',
      });
      expect(_sub(meta, 'color').keys.toSet(), {
        'width',
        'height',
        'intrinsics',
        'opencv_intrinsics',
      });
      expect(_sub(meta, 'depth_to_color').keys.toSet(), {
        'rotation',
        'translation_m',
      });
      // bridge 自己用的欄位 (格式代號、統計、拍攝時間、相機曝光設定…) 不上傳。
      final text = jsonEncode(meta);
      for (final extra in [
        'format',
        'bridge_version',
        'mock',
        'captured_at',
        'stats',
        'usb_type',
        'emitter_enabled',
        'color_exposure',
        'fps',
        'frames_requested',
        'merge',
        'name',
      ]) {
        expect(text, isNot(contains('"$extra":')), reason: extra);
      }
      // 沒有秤、沒有 OpenCV 校正時整個填 null (鍵還在)。
      expect(meta.containsKey('scale'), isTrue);
      expect(meta['scale'], isNull);
      expect(_sub(meta, 'color').containsKey('opencv_intrinsics'), isTrue);
      expect(_sub(meta, 'color')['opencv_intrinsics'], isNull);
    });

    test('camera parameters are copied verbatim, not recomputed', () {
      final bridge = bridgeMetaFixture(depthWidth: 640, depthHeight: 360);
      final meta = CaptureMeta.fromBridge(bridge, appVersion: 'dev');
      expect(
        _sub(meta, 'depth')['intrinsics'],
        _sub(bridge, 'depth')['intrinsics'],
      );
      expect(
        _sub(meta, 'color')['intrinsics'],
        _sub(bridge, 'color')['intrinsics'],
      );
      expect(meta['depth_to_color'], bridge['depth_to_color']);
      expect(_sub(meta, 'depth')['width'], 640);
      expect(_sub(meta, 'depth')['height'], 360);
    });

    test('is idempotent on an already-built capture_meta', () {
      final first = CaptureMeta.fromBridge(
        bridgeMetaFixture(),
        appVersion: '1.0.7',
        scale: scale,
      );
      // 存檔再讀回來 (確認頁、離線佇列重送都會走這條路)。
      final again = CaptureMeta.fromBridge(
        _clone(first),
        appVersion: 'other-version',
        scale: scale,
      );
      expect(again, first);
      expect(_sub(again, 'software')['app'], '1.0.7');

      // 只有 scale 跟著傳進來的值換。
      final rescaled = CaptureMeta.fromBridge(_clone(first), appVersion: 'x');
      expect(rescaled['scale'], isNull);
      expect({...rescaled}..remove('scale'), {...first}..remove('scale'));
    });

    test('mock camera meta has the same shape as the bridge meta', () {
      const cam = MockCameraService(width: 640, height: 480, withDepth: true);
      final mock = CaptureMeta.fromBridge(
        cam.bridgeMeta(frames: 15),
        appVersion: 'dev',
      );
      final real = CaptureMeta.fromBridge(
        bridgeMetaFixture(),
        appVersion: 'dev',
      );
      expect(mock.keys.toSet(), real.keys.toSet());
      for (final k in ['software', 'camera', 'depth', 'color']) {
        expect(
          _sub(mock, k).keys.toSet(),
          _sub(real, k).keys.toSet(),
          reason: k,
        );
      }
      expect(CaptureMeta.problem(mock), isNull);
      expect(_sub(mock, 'depth')['frames_merged'], 15);
      expect(_sub(mock, 'camera')['serial'], MockCameraService.mockSerial);
    });
  });

  test('preformatted capture metadata also excludes local markers', () {
    final meta = {
      'schema_version': '1.0',
      'markers': bridgeMetaFixture()['markers'],
    };
    final uploaded = CaptureMeta.fromBridge(meta, appVersion: 'test');
    expect(uploaded.containsKey('markers'), isFalse);
    expect(CaptureMeta.withScale(meta, null).containsKey('markers'), isFalse);
    expect(meta.containsKey('markers'), isTrue);
  });

  test('withScale replaces only the scale block for upload metadata', () {
    final meta = CaptureMeta.fromBridge(
      bridgeMetaFixture(),
      appVersion: 'dev',
      scale: scale,
    );
    final cleared = CaptureMeta.withScale(meta, null);
    expect(cleared.containsKey('scale'), isTrue);
    expect(cleared['scale'], isNull);
    expect(meta['scale'], scale, reason: '原本的 map 不被改動');
    const other = {'stable': false, 'samples': 5, 'std_g': 12.5};
    final replaced = CaptureMeta.withScale(cleared, other);
    expect(replaced['scale'], other);
    expect({...replaced}..remove('scale'), {...meta}..remove('scale'));
  });

  group('scaleInfo', () {
    const reading = WeightReading(
      grams: 420,
      stable: true,
      samples: 5,
      stdG: 0.2349,
    );

    test('real scale reading gives stable / samples / std_g', () {
      expect(CaptureMeta.scaleInfo(reading, WeightSource.scale), {
        'stable': true,
        'samples': 5,
        'std_g': 0.23,
      });
      expect(
        CaptureMeta.scaleInfo(
          const WeightReading(
            grams: 1,
            stable: false,
            samples: 3,
            stdG: 14.697,
          ),
          WeightSource.scale,
        ),
        {'stable': false, 'samples': 3, 'std_g': 14.7},
      );
    });

    test('single live reading has no samples / std_g', () {
      expect(
        CaptureMeta.scaleInfo(
          const WeightReading(grams: 10, stable: true),
          WeightSource.scale,
        ),
        {'stable': true, 'samples': null, 'std_g': null},
      );
    });

    test('is null for manual, dummy, none and when there is no reading', () {
      expect(CaptureMeta.scaleInfo(reading, WeightSource.manual), isNull);
      expect(CaptureMeta.scaleInfo(reading, WeightSource.dummy), isNull);
      expect(CaptureMeta.scaleInfo(reading, WeightSource.none), isNull);
      expect(CaptureMeta.scaleInfo(null, WeightSource.scale), isNull);
    });
  });

  group('problem', () {
    /// 改掉 bridge meta 的一個欄位後,回報缺的那一項。
    String? after(void Function(Map<String, Object?> meta) edit) {
      final meta = _clone(bridgeMetaFixture());
      edit(meta);
      return CaptureMeta.problem(meta);
    }

    test('complete bridge meta and capture_meta have no problem', () {
      final bridge = bridgeMetaFixture();
      expect(CaptureMeta.problem(bridge), isNull);
      expect(
        CaptureMeta.problem(
          CaptureMeta.fromBridge(bridge, appVersion: 'dev', scale: null),
        ),
        isNull,
      );
      // 存檔讀回來 (List<dynamic>、Map<String, dynamic>) 也一樣。
      expect(CaptureMeta.problem(_clone(bridge)), isNull);
    });

    test('depth intrinsics', () {
      expect(
        after((m) => _sub(m, 'depth').remove('intrinsics')),
        'depth.intrinsics',
      );
      expect(
        after((m) => (_sub(m, 'depth')['intrinsics'] as Map).remove('fx')),
        'depth.intrinsics',
      );
      expect(
        after((m) => (_sub(m, 'depth')['intrinsics'] as Map)['ppy'] = '238.9'),
        'depth.intrinsics',
      );
    });

    test('depth scale', () {
      expect(
        after((m) => _sub(m, 'depth').remove('depth_scale_m')),
        'depth.depth_scale_m',
      );
      expect(
        after((m) => (m['depth'] as Map)['depth_scale_m'] = 0),
        'depth.depth_scale_m',
      );
      expect(
        after((m) => (m['depth'] as Map)['depth_scale_m'] = -0.001),
        'depth.depth_scale_m',
      );
      expect(
        after((m) => (m['depth'] as Map)['depth_scale_m'] = '0.0001'),
        'depth.depth_scale_m',
      );
    });

    test('color intrinsics', () {
      expect(
        after((m) => (m['color'] as Map).remove('intrinsics')),
        'color.intrinsics',
      );
      expect(
        after((m) => ((m['color'] as Map)['intrinsics'] as Map).remove('fy')),
        'color.intrinsics',
      );
    });

    test('depth_to_color rotation and translation', () {
      expect(
        after((m) => m.remove('depth_to_color')),
        'depth_to_color.rotation',
      );
      expect(
        after(
          (m) => (m['depth_to_color'] as Map)['rotation'] = [1, 0, 0, 0, 1, 0],
        ),
        'depth_to_color.rotation',
      );
      expect(
        after(
          (m) => (m['depth_to_color'] as Map)['rotation'] = [
            1,
            0,
            0,
            0,
            1,
            0,
            0,
            0,
            'x',
          ],
        ),
        'depth_to_color.rotation',
      );
      expect(
        after((m) => (m['depth_to_color'] as Map).remove('translation_m')),
        'depth_to_color.translation_m',
      );
      expect(
        after((m) => (m['depth_to_color'] as Map)['translation_m'] = [0.1, 0]),
        'depth_to_color.translation_m',
      );
    });

    test('camera serial', () {
      expect(
        after((m) => (m['camera'] as Map).remove('serial')),
        'camera.serial',
      );
      expect(
        after((m) => (m['camera'] as Map)['serial'] = ''),
        'camera.serial',
      );
      expect(after((m) => m.remove('camera')), 'camera.serial');
    });

    test('image sizes', () {
      expect(after((m) => (m['depth'] as Map).remove('width')), 'depth.width');
      expect(after((m) => (m['depth'] as Map)['height'] = 0), 'depth.height');
      expect(
        after((m) => (m['color'] as Map)['width'] = '1280'),
        'color.width',
      );
      expect(
        after((m) => (m['color'] as Map).remove('height')),
        'color.height',
      );
    });

    test('empty and old-format meta are rejected', () {
      expect(CaptureMeta.problem(const {}), 'depth.intrinsics');
      // 0.1.x bridge:對齊到彩色、單位 mm 的舊 meta。
      expect(
        CaptureMeta.problem(const {
          'serial': '123456789012',
          'width': 1280,
          'height': 720,
          'depth_unit_m': 0.001,
          'fx': 908.3,
          'fy': 907.9,
        }),
        isNotNull,
      );
    });
  });
}
