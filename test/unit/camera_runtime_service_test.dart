import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:spoonfull_flutter_app/config/app_constants.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_plan.dart';
import 'package:spoonfull_flutter_app/services/camera_runtime/camera_runtime_service.dart';
import 'package:spoonfull_flutter_app/services/connectivity_service.dart';

const _base = 'https://runtime.test/camera-runtime-v1/';
const _asset = 'spoonfull-camera-linux-x64.tar.gz';
const _installedSize = 1000;
const _dfHeader =
    'Filesystem     1024-blocks      Used Available Capacity Mounted on\n';

void main() {
  late Directory temp;
  late Directory baseDir;
  late List<int> archive;
  late List<String> requests;
  late List<List<String>> calls;

  // 每個測試可改的假環境
  late Object? Function() manifestBody; // String 或 Exception
  late int manifestStatus;
  late Object? Function(int attempt) assetResponse; // null = 正常
  late int availableKib;
  late int runtimeImportExit;
  late int systemImportExit;

  String runtimePath(String rel) => p.join(baseDir.path, 'camera-runtime', rel);

  /// 用系統 tar 打包一份相機元件,結構與 CI 的 assemble.sh 相同。
  List<int> buildArchive({String version = '1'}) {
    final src = Directory(p.join(temp.path, 'src', 'camera-runtime'))
      ..createSync(recursive: true);
    final py = File(p.join(src.path, 'python', 'bin', 'python3'))
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/bin/sh\nexit 0\n');
    Process.runSync('chmod', ['755', py.path]);
    File(p.join(src.path, 'camera-version')).writeAsStringSync('$version\n');
    final out = p.join(temp.path, _asset);
    final r = Process.runSync('tar', [
      '-czf', out, '-C', src.parent.path, 'camera-runtime', //
    ]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    return File(out).readAsBytesSync();
  }

  /// 預先放一份「已裝好」的相機元件。
  void writeInstalled(String dirName, int version) {
    final dir = Directory(p.join(baseDir.path, dirName));
    File(p.join(dir.path, 'python', 'bin', 'python3'))
        .createSync(recursive: true);
    File(p.join(dir.path, 'camera-version')).writeAsStringSync('$version\n');
  }

  String manifest({int version = 1, String? sha}) => jsonEncode({
    'version': version,
    'assets': {
      'linux-x64': {
        'file': _asset,
        'sha256': sha ?? sha256.convert(archive).toString(),
        'size': archive.length,
        'installed_size': _installedSize,
      },
    },
  });

  Future<ProcessResult> fakeRun(
    String exe,
    List<String> args,
    Duration timeout,
  ) async {
    calls.add([exe, ...args]);
    if (exe == 'getconf') return ProcessResult(0, 0, 'glibc 2.39\n', '');
    if (exe == 'df') {
      return ProcessResult(
        0,
        0,
        '$_dfHeader/dev/sda1 99999999 1 $availableKib 1% /\n',
        '',
      );
    }
    if (exe == 'tar') return Process.run(exe, args);
    if (exe == 'python3') return ProcessResult(0, systemImportExit, '', '');
    if (exe.endsWith('python3')) {
      return ProcessResult(0, runtimeImportExit, '', '');
    }
    throw StateError('unexpected command $exe');
  }

  var assetAttempts = 0;

  CameraRuntimeService service({
    Map<String, String> env = const {},
    Duration stallTimeout = const Duration(seconds: 5),
  }) {
    final s = CameraRuntimeService(
      baseDir: baseDir,
      platform: 'linux-x64',
      environment: env,
      requiredVersion: 1,
      baseUrl: _base,
      stallTimeout: stallTimeout,
      run: fakeRun,
      client: MockClient.streaming((request, _) async {
        requests.add(request.url.pathSegments.last);
        switch (request.url.pathSegments.last) {
          case 'camera-runtime.json':
            final body = manifestBody();
            if (body is Exception) throw body;
            return http.StreamedResponse(
              Stream.value(utf8.encode(body! as String)),
              manifestStatus,
            );
          case _asset:
            final custom = assetResponse(assetAttempts++);
            if (custom is Exception) throw custom;
            if (custom is http.StreamedResponse) return custom;
            return http.StreamedResponse(
              Stream.fromIterable([
                archive.sublist(0, archive.length ~/ 2),
                archive.sublist(archive.length ~/ 2),
              ]),
              200,
              contentLength: archive.length,
            );
        }
        return http.StreamedResponse(const Stream.empty(), 404);
      }),
    );
    addTearDown(s.dispose);
    return s;
  }

  Future<void> until(bool Function() condition) async {
    for (var i = 0; i < 500 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(condition(), isTrue, reason: 'condition never became true');
  }

  Future<CameraRuntimeException> installFails(CameraRuntimeService s) async {
    try {
      await s.install();
    } on CameraRuntimeException catch (e) {
      return e;
    }
    fail('install should have failed');
  }

  setUp(() {
    temp = Directory.systemTemp.createTempSync('spoonfull_camera_runtime');
    baseDir = Directory(p.join(temp.path, 'support'))..createSync();
    archive = buildArchive();
    requests = [];
    calls = [];
    manifestBody = manifest;
    manifestStatus = 200;
    assetResponse = (_) => null;
    assetAttempts = 0;
    availableKib = 16000000;
    runtimeImportExit = 0;
    systemImportExit = 1;
  });

  tearDown(() => temp.deleteSync(recursive: true));

  group('install', () {
    test('install happy path', () async {
      final s = service();
      final progress = <CameraRuntimeProgress>[];
      await s.install(onProgress: progress.add);

      expect(
        File(runtimePath('camera-version')).readAsStringSync().trim(),
        '1',
      );
      expect(File(runtimePath('python/bin/python3')).existsSync(), isTrue);
      expect(
        Directory(p.join(baseDir.path, 'camera-runtime.partial')).existsSync(),
        isFalse,
      );
      final stages = [for (final e in progress) e.stage];
      expect(stages.toSet().toList(), [
        CameraRuntimeStage.download,
        CameraRuntimeStage.verify,
        CameraRuntimeStage.extract,
        CameraRuntimeStage.test,
      ]);
      final lastDownload = progress.lastWhere(
        (e) => e.stage == CameraRuntimeStage.download,
      );
      expect(lastDownload.received, archive.length);
      expect(lastDownload.total, archive.length);
      expect(
        s.sessionPython,
        PythonCommand(runtimePath('python/bin/python3'), const ['-s', '-E']),
      );
      expect(s.state.value.kind, CameraRuntimeStateKind.ready);
      expect(s.state.value.version, 1);
      // 自我測試在換上之前,用解開的那份 Python 載入三個套件
      final selfTest = calls.where(
        (c) => c.first.endsWith(
          p.join('camera-runtime', 'python', 'bin', 'python3'),
        ),
      );
      expect(selfTest, hasLength(1));
      expect(selfTest.single.first, contains('camera-runtime.partial'));
      expect(selfTest.single.sublist(1), [
        '-s',
        '-E',
        '-c',
        'import pyrealsense2, numpy, cv2',
      ]);
    });

    test('socket error → network, existing runtime untouched', () async {
      writeInstalled('camera-runtime', 0);
      assetResponse = (_) => const SocketException('no route');
      final e = await installFails(service());
      expect(e.kind, CameraRuntimeFailure.network);
      expect(
        File(runtimePath('camera-version')).readAsStringSync().trim(),
        '0',
      );
    });

    test('TLS handshake failure (SSL proxy, clock wrong) → network', () async {
      manifestBody = () =>
          const HandshakeException('certificate not yet valid');
      final e = await installFails(service());
      expect(e.kind, CameraRuntimeFailure.network);
    });

    test('manifest HTTP 404 → network', () async {
      manifestStatus = 404;
      final e = await installFails(service());
      expect(e.kind, CameraRuntimeFailure.network);
    });

    test('manifest is an HTML page → network', () async {
      manifestBody = () => '<html><body>Wi-Fi login</body></html>';
      final e = await installFails(service());
      expect(e.kind, CameraRuntimeFailure.network);
      expect(requests, isNot(contains(_asset)));
    });

    test(
      'checksum mismatch → checksum, no camera-runtime dir, no .partial',
      () async {
        manifestBody = () => manifest(sha: 'a' * 64);
        final e = await installFails(service());
        expect(e.kind, CameraRuntimeFailure.checksum);
        expect(Directory(runtimePath('')).existsSync(), isFalse);
        expect(
          Directory(p.join(baseDir.path, 'camera-runtime.partial'))
              .existsSync(),
          isFalse,
        );
      },
    );

    test(
      'not enough space → diskSpace with shortfallBytes, asset never requested',
      () async {
        availableKib = 1;
        final e = await installFails(service());
        expect(e.kind, CameraRuntimeFailure.diskSpace);
        expect(
          e.shortfallBytes,
          archive.length +
              _installedSize +
              AppConstants.cameraRuntimeDiskMarginBytes -
              1024,
        );
        expect(requests, isNot(contains(_asset)));
      },
    );

    test('self-test exit 1 → other, old runtime kept', () async {
      writeInstalled('camera-runtime', 0);
      runtimeImportExit = 1;
      final s = service();
      final e = await installFails(s);
      expect(e.kind, CameraRuntimeFailure.other);
      expect(
        File(runtimePath('camera-version')).readAsStringSync().trim(),
        '0',
      );
      expect(s.sessionPython?.executable, runtimePath('python/bin/python3'));
    });

    test('archive camera-version 2 → other', () async {
      archive = buildArchive(version: '2');
      final e = await installFails(service());
      expect(e.kind, CameraRuntimeFailure.other);
      expect(Directory(runtimePath('')).existsSync(), isFalse);
    });

    test('manifest version 2 → other', () async {
      manifestBody = () => manifest(version: 2);
      final e = await installFails(service());
      expect(e.kind, CameraRuntimeFailure.other);
      expect(requests, isNot(contains(_asset)));
    });

    test('stalled download → network', () async {
      final never = StreamController<List<int>>();
      addTearDown(never.close);
      assetResponse = (_) => http.StreamedResponse(
        never.stream,
        200,
        contentLength: archive.length,
      );
      final e = await installFails(
        service(stallTimeout: const Duration(milliseconds: 50)),
      );
      expect(e.kind, CameraRuntimeFailure.network);
      expect(
        Directory(p.join(baseDir.path, 'camera-runtime.partial')).existsSync(),
        isFalse,
      );
    });

    test('cancelInstall during download stops it, nothing installed', () async {
      final body = StreamController<List<int>>();
      assetResponse = (_) => http.StreamedResponse(
        body.stream,
        200,
        contentLength: archive.length,
      );
      final s = service();
      final progress = <CameraRuntimeProgress>[];
      final result = s.install(onProgress: progress.add);
      body.add(archive.sublist(0, 10));
      await until(() => progress.any((e) => e.received == 10));
      s.cancelInstall();
      body.add(archive.sublist(10));
      unawaited(body.close());
      await expectLater(
        result,
        throwsA(isA<CameraRuntimeException>().having(
          (e) => e.kind,
          'kind',
          CameraRuntimeFailure.other,
        )),
      );
      expect(Directory(runtimePath('')).existsSync(), isFalse);
      expect(s.sessionPython, isNull);
      expect(
        Directory(p.join(baseDir.path, 'camera-runtime.partial')).existsSync(),
        isFalse,
      );
    });

    test('two concurrent installs download once', () async {
      final s = service();
      await Future.wait([s.install(), s.install()]);
      expect(requests.where((r) => r == _asset), hasLength(1));
    });
  });

  group('evaluate', () {
    test(
      'evaluate restores camera-runtime.old after interrupted swap',
      () async {
        writeInstalled('camera-runtime.old', 1);
        Directory(p.join(baseDir.path, 'camera-runtime.partial', 'junk'))
            .createSync(recursive: true);
        final s = service();
        expect(
          await s.evaluate(CameraSource.realsense),
          CameraRuntimeAction.ready,
        );
        expect(
          File(runtimePath('camera-version')).readAsStringSync().trim(),
          '1',
        );
        expect(
          Directory(p.join(baseDir.path, 'camera-runtime.old')).existsSync(),
          isFalse,
        );
        expect(
          Directory(p.join(baseDir.path, 'camera-runtime.partial'))
              .existsSync(),
          isFalse,
        );
      },
    );

    test('evaluate ready does not run getconf or python', () async {
      writeInstalled('camera-runtime', 1);
      final s = service();
      expect(
        await s.evaluate(CameraSource.realsense),
        CameraRuntimeAction.ready,
      );
      expect(calls, isEmpty);
      expect(s.state.value.kind, CameraRuntimeStateKind.ready);
    });

    test('evaluate skip when SPOONFULL_PYTHON is set', () async {
      final s = service(env: {'SPOONFULL_PYTHON': '/usr/bin/python3'});
      expect(
        await s.evaluate(CameraSource.realsense),
        CameraRuntimeAction.skip,
      );
      expect(s.state.value.kind, CameraRuntimeStateKind.notApplicable);
    });

    test('evaluate without runtime and working system pyrealsense2 → installBackground', () async {
      systemImportExit = 0;
      final s = service();
      expect(
        await s.evaluate(CameraSource.realsense),
        CameraRuntimeAction.installBackground,
      );
      expect(
        calls,
        contains(equals(['python3', '-s', '-c', 'import pyrealsense2'])),
      );
    });

    test('evaluate without runtime or driver → installBlocking', () async {
      final s = service();
      expect(
        await s.evaluate(CameraSource.realsense),
        CameraRuntimeAction.installBlocking,
      );
      expect(s.state.value.kind, CameraRuntimeStateKind.notInstalled);
    });
  });

  group('background', () {
    test('background install does not change sessionPython', () async {
      final s = service();
      expect(s.sessionPython, isNull);
      s.installInBackground(FakeConnectivityService());
      await until(() => s.state.value.kind == CameraRuntimeStateKind.ready);
      expect(s.sessionPython, isNull);
      expect(File(runtimePath('camera-version')).existsSync(), isTrue);
    });

    test('background install retries when connectivity comes back', () async {
      assetResponse = (attempt) =>
          attempt == 0 ? const SocketException('offline') : null;
      final connectivity = FakeConnectivityService(online: false);
      final s = service();
      s.installInBackground(connectivity);
      await until(() => assetAttempts == 1);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(s.state.value.kind, isNot(CameraRuntimeStateKind.ready));

      connectivity.online = true;
      await until(() => s.state.value.kind == CameraRuntimeStateKind.ready);
      expect(assetAttempts, 2);
    });
  });

  group('switch check (machines that had a working driver)', () {
    File marker() =>
        File(p.join(baseDir.path, CameraRuntimeService.verifySwitchMarker));

    Future<void> checkSwitch(
      CameraRuntimeService s, {
      required bool runtime,
      required bool system,
      List<String>? probes,
    }) => s.checkSwitch(
      runtimeFinds: () async {
        probes?.add('runtime');
        return runtime;
      },
      systemFinds: () async {
        probes?.add('system');
        return system;
      },
    );

    test('background install marks the switch for a camera check', () async {
      final s = service();
      s.installInBackground(FakeConnectivityService());
      await until(() => s.state.value.kind == CameraRuntimeStateKind.ready);
      expect(marker().existsSync(), isTrue);
    });

    test('foreground install does not need a switch check', () async {
      await service().install();
      expect(marker().existsSync(), isFalse);
    });

    test('runtime finds the camera → check done, runtime kept', () async {
      writeInstalled('camera-runtime', 1);
      marker().writeAsStringSync('');
      final s = service();
      final probes = <String>[];
      await checkSwitch(s, runtime: true, system: true, probes: probes);
      expect(probes, ['runtime']);
      expect(marker().existsSync(), isFalse);
      expect(s.sessionPython?.executable, runtimePath('python/bin/python3'));
    });

    test('only the system driver finds the camera → system python this run, check kept', () async {
      writeInstalled('camera-runtime', 1);
      marker().writeAsStringSync('');
      final s = service();
      await checkSwitch(s, runtime: false, system: true);
      expect(s.sessionPython, isNull);
      expect(marker().existsSync(), isTrue);
      expect(s.state.value.kind, CameraRuntimeStateKind.systemDriver);
    });

    test('camera not plugged in → runtime kept, check kept', () async {
      writeInstalled('camera-runtime', 1);
      marker().writeAsStringSync('');
      final s = service();
      await checkSwitch(s, runtime: false, system: false);
      expect(s.sessionPython?.executable, runtimePath('python/bin/python3'));
      expect(marker().existsSync(), isTrue);
    });

    test('no pending check → no probe', () async {
      writeInstalled('camera-runtime', 1);
      final probes = <String>[];
      await checkSwitch(
        service(),
        runtime: false,
        system: true,
        probes: probes,
      );
      expect(probes, isEmpty);
    });
  });

  test('takeUnsupportedNotice true then false', () {
    final s = service();
    expect(s.takeUnsupportedNotice(), isTrue);
    expect(s.takeUnsupportedNotice(), isFalse);
    expect(service().takeUnsupportedNotice(), isFalse);
  });
}
