import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_plan.dart';

const _sha = '851aafe9cfcdb1ac0b3dd996a05b4e63aca24a26eb7ba8dd9a4d2b47d573a9a6';

Map<String, Object?> _asset(String file, {String sha = _sha, int size = 10}) =>
    {'file': file, 'sha256': sha, 'size': size, 'installed_size': 30};

void main() {
  group('parseGlibcVersion', () {
    test('reads getconf output', () {
      final v = parseGlibcVersion('glibc 2.39\n')!;
      expect((v.major, v.minor), (2, 39));
      expect(v.atLeast(minGlibc), isTrue);
    });

    test('older glibc is below the minimum', () {
      final v = parseGlibcVersion('glibc 2.36')!;
      expect((v.major, v.minor), (2, 36));
      expect(v.atLeast(minGlibc), isFalse);
    });

    test('unknown output gives null', () {
      expect(parseGlibcVersion('musl libc'), isNull);
      expect(parseGlibcVersion(''), isNull);
      expect(parseGlibcVersion('glibc 2'), isNull);
    });
  });

  group('parseDfAvailableBytes', () {
    test('reads the Available column of df -Pk', () {
      const out =
          'Filesystem     1024-blocks      Used Available Capacity Mounted on\n'
          '/dev/mmcblk0p2    30298176  12345678  16000000      44% /\n';
      expect(parseDfAvailableBytes(out), 16000000 * 1024);
    });

    test('header only gives null', () {
      expect(
        parseDfAvailableBytes(
          'Filesystem     1024-blocks      Used Available Capacity Mounted on\n',
        ),
        isNull,
      );
    });

    test('non-numeric Available gives null', () {
      expect(
        parseDfAvailableBytes(
          'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
          '/dev/sda1 100 50 lots 50% /\n',
        ),
        isNull,
      );
    });
  });

  group('CameraRuntimeManifest.parse', () {
    test('valid manifest round-trips and lowercases sha', () {
      final m = CameraRuntimeManifest.parse(
        jsonEncode({
          'version': 1,
          'assets': {
            'linux-arm64': _asset('a.tar.gz', sha: _sha.toUpperCase()),
            'linux-x64': _asset('b.tar.gz', size: 20),
          },
        }),
      );
      expect(m.version, 1);
      expect(m.assets.keys, unorderedEquals(['linux-arm64', 'linux-x64']));
      expect(m.assets['linux-arm64']!.sha256, _sha);
      expect(m.assets['linux-x64']!.file, 'b.tar.gz');
      expect(m.assets['linux-x64']!.size, 20);
      expect(m.assets['linux-x64']!.installedSize, 30);
    });

    test('HTML page is a FormatException', () {
      expect(
        () => CameraRuntimeManifest.parse('<html><body>Login</body></html>'),
        throwsFormatException,
      );
    });

    test('missing assets is a FormatException', () {
      expect(
        () => CameraRuntimeManifest.parse(jsonEncode({'version': 1})),
        throwsFormatException,
      );
    });

    test('bad sha is a FormatException', () {
      expect(
        () => CameraRuntimeManifest.parse(
          jsonEncode({
            'version': 1,
            'assets': {'linux-x64': _asset('b', sha: 'abc')},
          }),
        ),
        throwsFormatException,
      );
    });

    test('zero size is a FormatException', () {
      expect(
        () => CameraRuntimeManifest.parse(
          jsonEncode({
            'version': 1,
            'assets': {'linux-x64': _asset('b', size: 0)},
          }),
        ),
        throwsFormatException,
      );
    });
  });

  group('cameraRuntimeApplies', () {
    bool applies({
      String? platform = 'linux-arm64',
      CameraSource source = CameraSource.realsense,
      Map<String, String> env = const {},
    }) => cameraRuntimeApplies(platform: platform, source: source, env: env);

    test('linux with realsense applies', () {
      expect(applies(), isTrue);
      expect(applies(platform: 'linux-x64'), isTrue);
      expect(applies(env: {'SPOONFULL_PYTHON': ''}), isTrue);
    });

    test('other platforms or sources do not apply', () {
      expect(applies(platform: 'windows-x64'), isFalse);
      expect(applies(platform: null), isFalse);
      expect(applies(source: CameraSource.picker), isFalse);
    });

    test('developer overrides turn it off', () {
      expect(applies(env: {'SPOONFULL_PYTHON': '/usr/bin/python3'}), isFalse);
      expect(applies(env: {'SPOONFULL_REALSENSE_MOCK': '1'}), isFalse);
    });
  });

  group('decideCameraRuntime', () {
    CameraRuntimeAction decide(
      int? installed,
      GlibcVersion? glibc, {
      required bool sys,
    }) => decideCameraRuntime(
      installedVersion: installed,
      requiredVersion: 1,
      glibc: glibc,
      systemDriverWorks: sys,
    );
    const g239 = GlibcVersion(2, 39);
    const g236 = GlibcVersion(2, 36);

    test('installed version matches → ready', () {
      expect(decide(1, g236, sys: false), CameraRuntimeAction.ready);
    });
    test('nothing installed, no driver → install with full screen', () {
      expect(
        decide(null, g239, sys: false),
        CameraRuntimeAction.installBlocking,
      );
    });
    test(
      'nothing installed, existing driver works → install in background',
      () {
        expect(
          decide(null, g239, sys: true),
          CameraRuntimeAction.installBackground,
        );
      },
    );
    test('older runtime installed → install with full screen', () {
      expect(decide(0, g239, sys: true), CameraRuntimeAction.installBlocking);
    });
    test('old system with a working driver → use it', () {
      expect(
        decide(null, g236, sys: true),
        CameraRuntimeAction.useSystemDriver,
      );
    });
    test('old system without a driver → unsupported', () {
      expect(decide(null, g236, sys: false), CameraRuntimeAction.unsupported);
    });
    test('unknown glibc → try to install', () {
      expect(
        decide(null, null, sys: false),
        CameraRuntimeAction.installBlocking,
      );
    });
  });
}
