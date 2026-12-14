import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:spoonfull_flutter_app/services/connectivity_service.dart';
import 'package:spoonfull_flutter_app/services/update_service.dart';

const _base = 'https://updates.test/latest/';
const _asset = 'spoonfull-linux-x64.tar.gz';

void main() {
  late Directory temp;
  late Directory installDir;
  late List<int> archive;
  late List<String> requests;
  late int restarts;

  /// 目前安裝的「舊版」。
  void writeInstalled() {
    File(p.join(installDir.path, 'app')).writeAsStringSync('old');
    Directory(p.join(installDir.path, 'data')).createSync();
    File(p.join(installDir.path, 'data', 'asset.txt')).writeAsStringSync('old');
    // 不屬於 bundle 的檔案 (例如 hx711_bridge.py) 要留著
    File(p.join(installDir.path, 'keep.txt')).writeAsStringSync('keep');
  }

  /// 用系統 tar 打包一份「新版」bundle,結構與 CI 產生的相同。
  List<int> buildArchive() {
    final bundle = Directory(p.join(temp.path, 'src', 'bundle'))
      ..createSync(recursive: true);
    File(p.join(bundle.path, 'app')).writeAsStringSync('new');
    Process.runSync('chmod', ['755', p.join(bundle.path, 'app')]);
    Directory(p.join(bundle.path, 'data')).createSync();
    File(p.join(bundle.path, 'data', 'asset.txt')).writeAsStringSync('new');
    Directory(p.join(bundle.path, 'lib')).createSync();
    File(p.join(bundle.path, 'lib', 'added.so')).writeAsStringSync('added');
    final out = p.join(temp.path, _asset);
    final r = Process.runSync('tar', [
      '-czf', out, '-C', bundle.parent.path, 'bundle', //
    ]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    return File(out).readAsBytesSync();
  }

  UpdateService service({
    required int current,
    required int latest,
    String? checksum,
    Duration idle = Duration.zero,
    Duration healthyAfter = Duration.zero,
    int manifestStatus = 200,
    Duration installNotice = Duration.zero,
    Future<void>? assetGate,
  }) {
    final manifest = jsonEncode({
      'build': latest,
      'assets': {
        'linux-x64': {
          'file': _asset,
          'sha256': checksum ?? sha256.convert(archive).toString(),
        },
      },
    });
    final service = UpdateService(
      connectivity: FakeConnectivityService(),
      currentBuild: current,
      baseUrl: _base,
      platform: 'linux-x64',
      installDir: installDir,
      client: MockClient((request) async {
        requests.add(request.url.toString());
        return switch (request.url.pathSegments.last) {
          'version.json' => http.Response(manifest, manifestStatus),
          _asset => await (assetGate ?? Future<void>.value()).then(
            (_) => http.Response.bytes(archive, 200),
          ),
          _ => http.Response('', 404),
        };
      }),
      restart: () async => restarts++,
      idleBeforeRestart: idle,
      installNotice: installNotice,
      healthyAfter: healthyAfter,
    );
    addTearDown(service.dispose);
    return service;
  }

  String read(String rel) =>
      File(p.join(installDir.path, rel)).readAsStringSync();

  setUp(() {
    temp = Directory.systemTemp.createTempSync('spoonfull_update');
    installDir = Directory(p.join(temp.path, 'install'))..createSync();
    writeInstalled();
    archive = buildArchive();
    requests = [];
    restarts = 0;
  });

  tearDown(() => temp.deleteSync(recursive: true));

  test('newer build is downloaded, installed and the app restarts', () async {
    final updates = service(current: 5, latest: 6);
    await updates.check();

    expect(restarts, 1);
    expect(read('app'), 'new');
    expect(read(p.join('data', 'asset.txt')), 'new');
    expect(read(p.join('lib', 'added.so')), 'added');
    expect(read('keep.txt'), 'keep');
    // 執行權限要保留,否則重新啟動會失敗
    final mode = File(p.join(installDir.path, 'app')).statSync().mode;
    expect(mode & 0x49, 0x49, reason: 'app must stay executable');
    expect(Directory(p.join(installDir.path, '.update')).existsSync(), isFalse);
  });

  test('same or older build is left alone', () async {
    for (final latest in [5, 4]) {
      final updates = service(current: 5, latest: latest);
      await updates.check();
    }
    expect(restarts, 0);
    expect(read('app'), 'old');
    expect(requests, everyElement(endsWith('version.json')));
  });

  test('checksum mismatch installs nothing', () async {
    final updates = service(current: 5, latest: 6, checksum: 'deadbeef');
    await updates.check();

    expect(restarts, 0);
    expect(read('app'), 'old');
    expect(updates.status.value, UpdateStatus.idle);
    expect(Directory(p.join(installDir.path, '.update')).existsSync(), isFalse);
  });

  test('install waits while the app is busy', () async {
    final updates = service(current: 5, latest: 6);
    var busy = true;
    updates.isBusy = () => busy;

    await updates.check();
    expect(restarts, 0);
    expect(read('app'), 'old');
    expect(updates.status.value, UpdateStatus.ready);

    busy = false;
    await updates.check();
    expect(restarts, 1);
    expect(read('app'), 'new');
    // 第二次不必重新下載
    expect(requests.where((r) => r.endsWith(_asset)), hasLength(1));
  });

  test('install waits until the user has been idle', () async {
    final updates = service(
      current: 5,
      latest: 6,
      idle: const Duration(hours: 1),
    );
    updates.noteActivity();
    await updates.check();

    expect(restarts, 0);
    expect(updates.status.value, UpdateStatus.ready);
  });

  test('local builds never update themselves', () async {
    final updates = service(current: 0, latest: 6);
    expect(updates.enabled, isFalse);
    await updates.check();
    expect(requests, isEmpty);
  });

  bool exists(String rel) =>
      FileSystemEntity.typeSync(p.join(installDir.path, rel)) !=
      FileSystemEntityType.notFound;

  test('old files are kept until the new build is confirmed healthy', () async {
    final updates = service(current: 5, latest: 6);
    await updates.check();
    expect(read('app'), 'new');
    expect(read('app${UpdateService.oldSuffix}'), 'old');
    expect(read(UpdateService.pendingMarker), '6');

    // 新版 (另一個程序) 啟動並正常跑完 healthyAfter → 刪掉舊檔
    final next = service(current: 6, latest: 6);
    next.confirmHealthy();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(exists('app${UpdateService.oldSuffix}'), isFalse);
    expect(exists(UpdateService.pendingMarker), isFalse);
  });

  test(
    'a failed install puts the old files back and unblocks the screen',
    () async {
      // data/ 底下放一個同名資料夾,讓 data/asset.txt 換不進去
      File(p.join(installDir.path, 'data', 'asset.txt')).deleteSync();
      Directory(p.join(installDir.path, 'data', 'asset.txt')).createSync();
      final updates = service(current: 5, latest: 6);
      await updates.check();

      expect(restarts, 0);
      expect(read('app'), 'old', reason: '已換的檔案要換回來');
      expect(exists('app${UpdateService.oldSuffix}'), isFalse);
      expect(exists(p.join('lib', 'added.so')), isFalse);
      expect(exists(UpdateService.inProgressMarker), isFalse);
      expect(updates.status.value, UpdateStatus.idle, reason: '更新提示不能一直擋住畫面');
    },
  );

  test('an interrupted install is rolled back on the next start', () async {
    // 模擬斷電:舊檔已改名、新檔換到一半、標記還在
    File(p.join(installDir.path, 'app'))
        .renameSync(p.join(installDir.path, 'app${UpdateService.oldSuffix}'));
    File(p.join(installDir.path, 'app')).writeAsStringSync('new');
    File(p.join(installDir.path, UpdateService.inProgressMarker))
        .writeAsStringSync('6');

    final updates = service(current: 5, latest: 5);
    updates.start();
    await pumpEventQueue();
    expect(read('app'), 'old');
    expect(exists(UpdateService.inProgressMarker), isFalse);
  });

  test('a rolled-back build is not installed again', () async {
    File(p.join(installDir.path, UpdateService.badBuildMarker))
        .writeAsStringSync('6');
    final updates = service(current: 5, latest: 6);
    await updates.check();
    expect(restarts, 0);
    expect(read('app'), 'old');
    expect(requests, everyElement(endsWith('version.json')));
  });

  group('manual update (檢查更新 / 立即更新)', () {
    test('checkNow reports up to date and downloads nothing', () async {
      final updates = service(current: 5, latest: 5);
      final result = await updates.checkNow();

      expect(result.outcome, UpdateCheckOutcome.upToDate);
      expect(updates.availableBuild.value, isNull);
      expect(requests, everyElement(endsWith('version.json')));
    });

    test(
      'checkNow downloads a newer build and offers it without installing',
      () async {
        // 使用者剛按了按鈕 (正在操作):只下載,不自動安裝
        final updates = service(
          current: 5,
          latest: 6,
          idle: const Duration(hours: 1),
        );
        updates.noteActivity();
        final result = await updates.checkNow();

        expect(result.outcome, UpdateCheckOutcome.ready);
        expect(result.build, 6);
        expect(updates.availableBuild.value, 6);
        expect(updates.status.value, UpdateStatus.ready);
        expect(restarts, 0);
        expect(read('app'), 'old');
      },
    );

    test('installNow installs right away without waiting for idle', () async {
      final updates = service(
        current: 5,
        latest: 6,
        idle: const Duration(hours: 1),
      );
      updates.noteActivity();
      await updates.checkNow();

      final outcome = await updates.installNow();
      expect(outcome, UpdateInstallOutcome.installed);
      expect(restarts, 1);
      expect(read('app'), 'new');
      // 已經下載過,不重新下載
      expect(requests.where((r) => r.endsWith(_asset)), hasLength(1));
    });

    test('installNow refuses while taking a photo or uploading', () async {
      final updates = service(current: 5, latest: 6);
      var busy = true;
      updates.isBusy = () => busy;
      await updates.checkNow();

      expect(await updates.installNow(), UpdateInstallOutcome.busy);
      expect(restarts, 0);
      expect(read('app'), 'old');
      expect(updates.availableBuild.value, 6, reason: '新版還在,之後可以再按');

      busy = false;
      expect(await updates.installNow(), UpdateInstallOutcome.installed);
      expect(restarts, 1);
    });

    test('installNow with nothing downloaded does nothing', () async {
      final updates = service(current: 5, latest: 5);
      expect(await updates.installNow(), UpdateInstallOutcome.nothingReady);
      expect(restarts, 0);
    });

    test(
      'automatic check also offers the build while the app is busy',
      () async {
        // 主畫面的「有新版本」提示:自動檢查下載好、但還不能自動安裝時也要出現
        final updates = service(current: 5, latest: 6);
        updates.isBusy = () => true;
        await updates.check();
        expect(updates.availableBuild.value, 6);
      },
    );

    test('checkNow reports a network failure', () async {
      final updates = service(current: 5, latest: 6, manifestStatus: 503);
      final result = await updates.checkNow();

      expect(result.outcome, UpdateCheckOutcome.failed);
      expect(result.failure, UpdateFailure.network);
      expect(updates.availableBuild.value, isNull);
      expect(updates.status.value, UpdateStatus.idle);
    });

    test('checkNow reports a checksum mismatch', () async {
      final updates = service(current: 5, latest: 6, checksum: 'deadbeef');
      final result = await updates.checkNow();

      expect(result.outcome, UpdateCheckOutcome.failed);
      expect(result.failure, UpdateFailure.checksum);
      expect(updates.availableBuild.value, isNull);
      expect(read('app'), 'old');
    });

    test('checkNow on a local build says updates are off', () async {
      final updates = service(current: 0, latest: 6);
      final result = await updates.checkNow();
      expect(result.outcome, UpdateCheckOutcome.disabled);
      expect(requests, isEmpty);
    });

    test(
      'callers waiting on the same run never run at the same time',
      () async {
        // 自動檢查下載中,同時有人按「檢查更新」又按「立即更新」:兩個都在等同一次執行結束。
        // 結束後只能有一個先拿到執行權,不然第三個「立即更新」會在安裝途中再裝一次。
        final gate = Completer<void>();
        final updates = service(
          current: 5,
          latest: 6,
          idle: const Duration(hours: 1), // 自動檢查不會自己安裝
          installNotice: const Duration(milliseconds: 50),
          assetGate: gate.future,
        );
        updates.noteActivity();

        final auto = updates.check();
        await pumpEventQueue();
        final check = updates.checkNow();
        final install = updates.installNow();
        await pumpEventQueue();

        gate.complete();
        await auto;
        await check;
        // 再按一次立即更新:不能和 install 同時安裝。誰先拿到執行權不保證,
        // 但只能裝一次,另一個看到已經沒有待裝的新版 (修正前會有一個 failed)。
        final again = updates.installNow();

        final outcomes = [await install, await again];
        expect(
          outcomes,
          unorderedEquals([
            UpdateInstallOutcome.installed,
            UpdateInstallOutcome.nothingReady,
          ]),
        );
        expect(restarts, 1);
        expect(read('app'), 'new');
      },
    );

    test('a failed installNow restores the old files', () async {
      File(p.join(installDir.path, 'data', 'asset.txt')).deleteSync();
      Directory(p.join(installDir.path, 'data', 'asset.txt')).createSync();
      final updates = service(
        current: 5,
        latest: 6,
        idle: const Duration(hours: 1),
      );
      updates.noteActivity();
      await updates.checkNow();

      expect(await updates.installNow(), UpdateInstallOutcome.failed);
      expect(restarts, 0);
      expect(read('app'), 'old');
      expect(updates.availableBuild.value, isNull);
      expect(updates.status.value, UpdateStatus.idle);
    });
  });

  group('spoonfull-recover.sh', () {
    final script = File('deploy/spoonfull-recover.sh').absolute.path;

    void run() {
      final r = Process.runSync('sh', [script, installDir.path]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
    }

    test('rolls back after the new build fails to start repeatedly', () async {
      await service(current: 5, latest: 6).check();
      expect(read('app'), 'new');

      for (var i = 0; i < 3; i++) {
        run();
        expect(read('app'), 'new', reason: '前 3 次啟動先給新版機會');
      }
      run();
      expect(read('app'), 'old');
      expect(read(p.join('data', 'asset.txt')), 'old');
      expect(read(UpdateService.badBuildMarker), '6');
      expect(exists(UpdateService.pendingMarker), isFalse);
      expect(exists(UpdateService.bootCountFile), isFalse);
    }, skip: Platform.isWindows);

    test('restores old files after an interrupted install', () {
      File(p.join(installDir.path, 'app'))
          .renameSync(p.join(installDir.path, 'app${UpdateService.oldSuffix}'));
      File(p.join(installDir.path, 'app')).writeAsStringSync('half');
      File(p.join(installDir.path, UpdateService.inProgressMarker))
          .writeAsStringSync('6');
      run();
      expect(read('app'), 'old');
      expect(exists(UpdateService.inProgressMarker), isFalse);
    }, skip: Platform.isWindows);

    test('does nothing when there is no pending update', () {
      run();
      expect(read('app'), 'old');
      expect(exists(UpdateService.bootCountFile), isFalse);
    }, skip: Platform.isWindows);
  });
}
