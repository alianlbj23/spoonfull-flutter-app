import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../../config/app_config.dart';
import '../../config/app_constants.dart';
import '../../core/utils/logger.dart';
import '../../data/models/hardware_config.dart';
import '../connectivity_service.dart';
import 'camera_runtime_plan.dart';

/// 安裝失敗的原因,給畫面決定文字與要不要自動重試。
enum CameraRuntimeFailure {
  /// 連不到 GitHub、逾時、下載中斷,或拿到的不是 camera-runtime.json (例如 Wi-Fi 登入頁)。
  network,

  /// 下載的檔案與 camera-runtime.json 的 SHA-256 不符。
  checksum,

  /// 儲存空間不夠,見 [CameraRuntimeException.shortfallBytes]。
  diskSpace,

  /// 其他 (解不開、自我測試失敗、版本不符),細節在 log。
  other,
}

class CameraRuntimeException implements Exception {
  const CameraRuntimeException(this.kind, this.detail, {this.shortfallBytes});

  final CameraRuntimeFailure kind;
  final String detail;

  /// [CameraRuntimeFailure.diskSpace] 時還差多少位元組。
  final int? shortfallBytes;

  @override
  String toString() => 'CameraRuntimeException(${kind.name}): $detail';
}

enum CameraRuntimeStage { download, verify, extract, test }

class CameraRuntimeProgress {
  const CameraRuntimeProgress(this.stage, this.received, this.total);

  final CameraRuntimeStage stage;

  /// 已下載的位元組 (下載以外的階段等於 [total])。
  final int received;
  final int total;

  double get fraction => total <= 0 ? 0 : (received / total).clamp(0, 1);
}

enum CameraRuntimeStateKind {
  /// 這台不需要相機元件。
  notApplicable,
  checking,
  ready,

  /// 系統太舊,使用原本的驅動。
  systemDriver,
  notInstalled,
  installing,
  unsupported,
}

/// 「系統狀態」對話框顯示的相機元件狀態。
class CameraRuntimeState {
  const CameraRuntimeState(this.kind, {this.version, this.fraction});

  final CameraRuntimeStateKind kind;

  /// [CameraRuntimeStateKind.ready] 時的版本。
  final int? version;

  /// [CameraRuntimeStateKind.installing] 時的下載進度 (0–1)。
  final double? fraction;
}

/// 啟動流程 ([CameraRuntimeSetup]) 用到的部分;測試可以換成假的。
abstract interface class CameraRuntimeInstaller {
  Future<CameraRuntimeAction> evaluate(CameraSource source);

  /// 安裝 (或接手正在進行的安裝),成功後這次執行就改用新的相機元件。
  /// 失敗丟 [CameraRuntimeException]。
  Future<void> install({void Function(CameraRuntimeProgress)? onProgress});

  /// 背景安裝:不換這次執行用的 Python,失敗只記 log,網路恢復時再試。
  void installInBackground(ConnectivityService connectivity);

  /// 停掉進行中的安裝 (「先進入 App」:本次不再裝)。進行中的 [install] 會丟例外,什麼都不換上。
  void cancelInstall();

  /// 「這版系統不支援」的提示還沒顯示過就回 true (並記下來),之後都回 false。
  bool takeUnsupportedNotice();

  /// 原本驅動能用、背景裝好相機元件的機台,換用相機元件後第一次啟動時用真相機確認:
  /// 相機元件找得到相機 → 確認完成;只有原本的驅動找得到 → 這次改回原本的驅動,下次再確認;
  /// 都找不到 (相機沒插) → 照用相機元件,下次再確認。沒有待確認的就什麼都不做。
  Future<void> checkSwitch({
    required Future<bool> Function() runtimeFinds,
    required Future<bool> Function() systemFinds,
  });
}

/// 執行外部指令,超過 [timeout] 就砍掉子行程並丟 [TimeoutException]。
typedef CommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
  Duration timeout,
);

Future<ProcessResult> _runWithTimeout(
  String exe,
  List<String> args,
  Duration timeout,
) async {
  final process = await Process.start(exe, args);
  final out = process.stdout.transform(systemEncoding.decoder).join();
  final err = process.stderr.transform(systemEncoding.decoder).join();
  final int code;
  try {
    code = await process.exitCode.timeout(timeout);
  } on TimeoutException {
    process.kill(ProcessSignal.sigkill);
    rethrow;
  }
  return ProcessResult(process.pid, code, await out, await err);
}

/// 相機元件 (可攜式 Python + pyrealsense2,設計文件 §7):每次啟動檢查,
/// 沒有就下載、驗證、解開、自我測試後換上。放在 App 的資料資料夾,不需要 root。
///
/// 換上的過程不留半套:先放在 [partialDirName],通過自我測試才把舊的改名成
/// [oldDirName]、新的改名成 [runtimeDirName]。中途斷電的話,下次 [evaluate] 會把舊的換回來。
class CameraRuntimeService implements CameraRuntimeInstaller {
  CameraRuntimeService({
    required this.baseDir,
    required this.platform,
    required Map<String, String> environment,
    this.requiredVersion = AppConstants.cameraRuntimeVersion,
    this._baseUrl = AppConfig.cameraRuntimeBaseUrl,
    http.Client? client,
    CommandRunner? run,
    this.stallTimeout = AppConstants.cameraRuntimeStallTimeout,
  }) : _env = environment,
       _client = client ?? http.Client(),
       _ownsClient = client == null,
       _run = run ?? _runWithTimeout {
    _sessionPython = _pythonIfPresent();
  }

  static const runtimeDirName = 'camera-runtime';
  static const partialDirName = 'camera-runtime.partial';
  static const oldDirName = 'camera-runtime.old';
  static const versionFileName = 'camera-version';
  static const unsupportedMarker = 'camera-runtime.unsupported-shown';

  /// 背景安裝完成 (機台原本的驅動能用) 時寫入;換用後用真相機確認過才刪 ([checkSwitch])。
  static const verifySwitchMarker = 'camera-runtime.verify-switch';

  /// 相機元件的 Python 要加的參數:不讀 ~/.local 與 PYTHON* 環境變數,不讓機器上的套件混進來。
  static const pythonArgs = ['-s', '-E'];

  final Directory baseDir;
  final String? platform;
  final int requiredVersion;
  final Duration stallTimeout;
  final Map<String, String> _env;
  final String _baseUrl;
  final http.Client _client;
  final bool _ownsClient;
  final CommandRunner _run;

  final ValueNotifier<CameraRuntimeState> state = ValueNotifier(
    const CameraRuntimeState(CameraRuntimeStateKind.checking),
  );

  PythonCommand? _sessionPython;
  Future<void>? _installing;
  void Function(CameraRuntimeProgress)? _onProgress;
  StreamSubscription<bool>? _backgroundSub;
  bool _backgroundDone = false;
  bool _cancelled = false;

  Directory get runtimeDir => Directory(p.join(baseDir.path, runtimeDirName));
  Directory get _partialDir => Directory(p.join(baseDir.path, partialDirName));
  Directory get _oldDir => Directory(p.join(baseDir.path, oldDirName));

  static String _pythonPath(Directory runtime) =>
      p.join(runtime.path, 'python', 'bin', 'python3');

  PythonCommand? _pythonIfPresent() {
    final path = _pythonPath(runtimeDir);
    return File(path).existsSync() ? PythonCommand(path, pythonArgs) : null;
  }

  /// 這次執行 bridge 要用的 Python;沒有相機元件時 null (用系統的 python3)。
  /// 啟動時決定,背景安裝完成也不換 (避免拍照到一半換驅動),下次啟動才換。
  PythonCommand? get sessionPython => _sessionPython;

  /// 已裝的相機元件版本;沒裝或讀不到時 null。
  int? installedVersion() => _readVersion(runtimeDir);

  int? _readVersion(Directory dir) {
    final f = File(p.join(dir.path, versionFileName));
    try {
      return f.existsSync() ? int.tryParse(f.readAsStringSync().trim()) : null;
    } on FileSystemException catch (e) {
      Log.e('camera runtime: cannot read ${f.path}', e);
      return null;
    }
  }

  @override
  Future<CameraRuntimeAction> evaluate(CameraSource source) async {
    _recoverLeftovers();
    if (!cameraRuntimeApplies(platform: platform, source: source, env: _env)) {
      state.value = const CameraRuntimeState(
        CameraRuntimeStateKind.notApplicable,
      );
      return CameraRuntimeAction.skip;
    }
    final installed = installedVersion();
    if (installed == requiredVersion) {
      _setIdleState();
      return CameraRuntimeAction.ready;
    }
    final glibc = await _glibc();
    // 原本的驅動只有在完全沒裝相機元件時才需要查 (決定全螢幕還是背景安裝)。
    final systemDriver = installed == null && await _systemDriverWorks();
    final action = decideCameraRuntime(
      installedVersion: installed,
      requiredVersion: requiredVersion,
      glibc: glibc,
      systemDriverWorks: systemDriver,
    );
    Log.i(
      'camera runtime: installed=$installed required=$requiredVersion '
      'glibc=$glibc systemDriver=$systemDriver → ${action.name}',
    );
    state.value = switch (action) {
      CameraRuntimeAction.useSystemDriver => const CameraRuntimeState(
        CameraRuntimeStateKind.systemDriver,
      ),
      CameraRuntimeAction.unsupported => const CameraRuntimeState(
        CameraRuntimeStateKind.unsupported,
      ),
      _ => _idleState(),
    };
    return action;
  }

  /// 上次換到一半斷電:新的不在、舊的還在 → 把舊的換回來;暫存資料夾一律刪掉。
  void _recoverLeftovers() {
    try {
      if (!runtimeDir.existsSync() && _oldDir.existsSync()) {
        Log.i('camera runtime: restoring $oldDirName after interrupted swap');
        _oldDir.renameSync(runtimeDir.path);
      }
      for (final d in [_partialDir, _oldDir]) {
        if (d.existsSync()) d.deleteSync(recursive: true);
      }
    } on FileSystemException catch (e) {
      Log.e('camera runtime: cannot clean leftovers', e);
    }
    _sessionPython ??= _pythonIfPresent();
  }

  Future<GlibcVersion?> _glibc() async {
    try {
      final r = await _run('getconf', [
        'GNU_LIBC_VERSION',
      ], AppConstants.cameraRuntimeCommandTimeout);
      return r.exitCode == 0 ? parseGlibcVersion('${r.stdout}') : null;
    } on Object catch (e) {
      Log.i('camera runtime: getconf failed: $e');
      return null;
    }
  }

  Future<bool> _systemDriverWorks() async {
    try {
      final r = await _run('python3', [
        '-s',
        '-c',
        'import pyrealsense2',
      ], AppConstants.cameraRuntimeCommandTimeout);
      return r.exitCode == 0;
    } on Object catch (e) {
      Log.i('camera runtime: system python check failed: $e');
      return false;
    }
  }

  CameraRuntimeState _idleState() {
    final installed = installedVersion();
    return installed == null
        ? const CameraRuntimeState(CameraRuntimeStateKind.notInstalled)
        : CameraRuntimeState(CameraRuntimeStateKind.ready, version: installed);
  }

  void _setIdleState() => state.value = _idleState();

  @override
  Future<void> install({
    void Function(CameraRuntimeProgress)? onProgress,
  }) async {
    _onProgress = onProgress;
    try {
      await _shared();
    } finally {
      _onProgress = null;
    }
    _sessionPython = _pythonIfPresent();
  }

  /// 同一時間只裝一份:同時呼叫的人等同一個下載。
  Future<void> _shared() =>
      _installing ??= _install().whenComplete(() => _installing = null);

  void _report(CameraRuntimeStage stage, int received, int total) {
    final progress = CameraRuntimeProgress(stage, received, total);
    state.value = CameraRuntimeState(
      CameraRuntimeStateKind.installing,
      fraction: progress.fraction,
    );
    _onProgress?.call(progress);
  }

  @override
  void cancelInstall() {
    if (_installing != null) _cancelled = true;
  }

  void _throwIfCancelled() {
    if (_cancelled) {
      throw const CameraRuntimeException(
        CameraRuntimeFailure.other,
        'cancelled',
      );
    }
  }

  Future<void> _install() async {
    _cancelled = false;
    state.value = const CameraRuntimeState(
      CameraRuntimeStateKind.installing,
      fraction: 0,
    );
    final partial = _partialDir;
    try {
      if (partial.existsSync()) partial.deleteSync(recursive: true);
      partial.createSync(recursive: true);

      final manifest = await _fetchManifest();
      if (manifest.version != requiredVersion) {
        throw CameraRuntimeException(
          CameraRuntimeFailure.other,
          'camera-runtime.json version ${manifest.version}, need $requiredVersion',
        );
      }
      final asset = manifest.assets[platform];
      if (asset == null) {
        throw CameraRuntimeException(
          CameraRuntimeFailure.other,
          'camera-runtime.json has no $platform asset',
        );
      }
      await _checkSpace(asset);

      final archive = File(p.join(partial.path, 'download.tar.gz'));
      await _download(asset, archive);

      _report(CameraRuntimeStage.verify, asset.size, asset.size);
      final digest = (await sha256.bind(archive.openRead()).first).toString();
      if (digest != asset.sha256) {
        throw CameraRuntimeException(
          CameraRuntimeFailure.checksum,
          '${asset.file}: sha256 $digest != ${asset.sha256}',
        );
      }

      _report(CameraRuntimeStage.extract, asset.size, asset.size);
      final files = Directory(p.join(partial.path, 'files'))..createSync();
      await _step('tar', [
        '-xzf',
        archive.path,
        '-C',
        files.path,
      ], AppConstants.cameraRuntimeExtractTimeout);
      archive.deleteSync();
      final staged = Directory(p.join(files.path, runtimeDirName));
      final version = _readVersion(staged);
      if (version != requiredVersion) {
        throw CameraRuntimeException(
          CameraRuntimeFailure.other,
          'archive camera-version $version, need $requiredVersion',
        );
      }
      final python = _pythonPath(staged);
      if (!File(python).existsSync()) {
        throw const CameraRuntimeException(
          CameraRuntimeFailure.other,
          'archive has no python/bin/python3',
        );
      }

      _report(CameraRuntimeStage.test, asset.size, asset.size);
      await _step(python, [
        ...pythonArgs,
        '-c',
        'import pyrealsense2, numpy, cv2',
      ], AppConstants.cameraRuntimeSelfTestTimeout);

      _throwIfCancelled();
      _swap(staged);
      Log.i('camera runtime v$requiredVersion installed');
      _setIdleState();
    } on Object catch (e) {
      final failure = _classify(e);
      // detail 已含原始錯誤;不印 stack (非同步的 stack 在 debugPrintStack 會出錯)
      Log.e('camera runtime install failed', failure);
      _setIdleState();
      throw failure;
    } finally {
      try {
        if (partial.existsSync()) partial.deleteSync(recursive: true);
      } on FileSystemException catch (e) {
        Log.e('camera runtime: cannot remove $partialDirName', e);
      }
    }
  }

  static CameraRuntimeException _classify(Object e) => switch (e) {
    CameraRuntimeException() => e,
    SocketException() ||
    // SSL 檢查的 proxy、攔截 HTTPS 的登入頁、開機時鐘還沒同步 (憑證「尚未生效」)
    TlsException() ||
    HttpException() ||
    TimeoutException() ||
    http.ClientException() => CameraRuntimeException(
      CameraRuntimeFailure.network,
      '$e',
    ),
    _ => CameraRuntimeException(CameraRuntimeFailure.other, '$e'),
  };

  Uri _url(String file) => Uri.parse(_baseUrl).resolve(file);

  Future<CameraRuntimeManifest> _fetchManifest() async {
    final res = await _client
        .get(_url('camera-runtime.json'))
        .timeout(AppConstants.requestTimeout);
    if (res.statusCode != 200) {
      throw HttpException('camera-runtime.json: HTTP ${res.statusCode}');
    }
    try {
      return CameraRuntimeManifest.parse(utf8.decode(res.bodyBytes));
    } on FormatException catch (e) {
      // 大多是 Wi-Fi 登入頁或 proxy 的錯誤頁:當成網路問題,等網路正常再試。
      throw CameraRuntimeException(CameraRuntimeFailure.network, '$e');
    }
  }

  /// 空間不夠就丟 [CameraRuntimeFailure.diskSpace];查不到空間時只記 log,照樣安裝。
  Future<void> _checkSpace(CameraRuntimeAsset asset) async {
    int? available;
    try {
      final r = await _run('df', [
        '-Pk',
        baseDir.path,
      ], AppConstants.cameraRuntimeCommandTimeout);
      if (r.exitCode == 0) available = parseDfAvailableBytes('${r.stdout}');
    } on Object catch (e) {
      Log.i('camera runtime: df failed: $e');
    }
    if (available == null) {
      Log.i('camera runtime: free space unknown, installing anyway');
      return;
    }
    final needed =
        asset.size +
        asset.installedSize +
        AppConstants.cameraRuntimeDiskMarginBytes;
    if (available < needed) {
      throw CameraRuntimeException(
        CameraRuntimeFailure.diskSpace,
        'need $needed bytes, have $available',
        shortfallBytes: needed - available,
      );
    }
  }

  Future<void> _download(CameraRuntimeAsset asset, File archive) async {
    _report(CameraRuntimeStage.download, 0, asset.size);
    final res = await _client
        .send(http.Request('GET', _url(asset.file)))
        .timeout(AppConstants.requestTimeout);
    if (res.statusCode != 200) {
      throw HttpException('${asset.file}: HTTP ${res.statusCode}');
    }
    final sink = archive.openWrite();
    var received = 0;
    try {
      // 不限制整體時間 (網路可能很慢),但太久沒收到資料就當成斷線。
      await for (final chunk in res.stream.timeout(stallTimeout)) {
        _throwIfCancelled();
        sink.add(chunk);
        received += chunk.length;
        _report(CameraRuntimeStage.download, received, asset.size);
      }
    } finally {
      await sink.close();
    }
  }

  /// 安裝中的外部指令:失敗、逾時都算 [CameraRuntimeFailure.other] (不是網路問題)。
  Future<void> _step(String exe, List<String> args, Duration timeout) async {
    final ProcessResult r;
    try {
      r = await _run(exe, args, timeout);
    } on Object catch (e) {
      throw CameraRuntimeException(
        CameraRuntimeFailure.other,
        '${p.basename(exe)}: $e',
      );
    }
    if (r.exitCode != 0) {
      throw CameraRuntimeException(
        CameraRuntimeFailure.other,
        '${p.basename(exe)} exit ${r.exitCode}: ${'${r.stderr}'.trim()}',
      );
    }
  }

  /// 舊的改名成 .old → 新的改名進來 → 刪 .old。第二步失敗就把舊的換回去。
  void _swap(Directory staged) {
    final old = _oldDir;
    if (old.existsSync()) old.deleteSync(recursive: true);
    final hadOld = runtimeDir.existsSync();
    if (hadOld) runtimeDir.renameSync(old.path);
    try {
      staged.renameSync(runtimeDir.path);
    } on FileSystemException {
      if (hadOld) old.renameSync(runtimeDir.path);
      rethrow;
    }
    if (hadOld) {
      try {
        old.deleteSync(recursive: true);
      } on FileSystemException catch (e) {
        // 下次 evaluate 會再刪
        Log.e('camera runtime: cannot remove $oldDirName', e);
      }
    }
  }

  @override
  void installInBackground(ConnectivityService connectivity) {
    if (_backgroundSub != null || _backgroundDone) return;
    void attempt() {
      if (_backgroundDone) return;
      unawaited(
        _shared().then(
          (_) {
            _backgroundDone = true;
            _writeVerifySwitchMarker();
            unawaited(_backgroundSub?.cancel());
            _backgroundSub = null;
          },
          onError: (Object e) =>
              Log.e('camera runtime background install failed', e),
        ),
      );
    }

    _backgroundSub = connectivity.onStatusChange.listen((online) {
      if (online) attempt();
    });
    attempt();
  }

  File get _verifySwitchFile => File(p.join(baseDir.path, verifySwitchMarker));

  void _writeVerifySwitchMarker() {
    try {
      _verifySwitchFile.writeAsStringSync(
        '${DateTime.now().toIso8601String()}\n',
      );
    } on FileSystemException catch (e) {
      Log.e('camera runtime: cannot write $verifySwitchMarker', e);
    }
  }

  @override
  Future<void> checkSwitch({
    required Future<bool> Function() runtimeFinds,
    required Future<bool> Function() systemFinds,
  }) async {
    if (_sessionPython == null || !_verifySwitchFile.existsSync()) return;
    if (await runtimeFinds()) {
      Log.i('camera runtime: camera found with the runtime, switch confirmed');
      try {
        _verifySwitchFile.deleteSync();
      } on FileSystemException catch (e) {
        Log.e('camera runtime: cannot remove $verifySwitchMarker', e);
      }
      return;
    }
    if (await systemFinds()) {
      Log.e(
        'camera runtime: camera found only with the system python; '
        'using the system driver this run',
      );
      _sessionPython = null;
      state.value = const CameraRuntimeState(
        CameraRuntimeStateKind.systemDriver,
      );
      return;
    }
    Log.i(
      'camera runtime: no camera to confirm the switch with, retry next start',
    );
  }

  @override
  bool takeUnsupportedNotice() {
    final marker = File(p.join(baseDir.path, unsupportedMarker));
    try {
      if (marker.existsSync()) return false;
      marker.writeAsStringSync('${DateTime.now().toIso8601String()}\n');
    } on FileSystemException catch (e) {
      Log.e('camera runtime: cannot write $unsupportedMarker', e);
    }
    return true;
  }

  Future<void> dispose() async {
    await _backgroundSub?.cancel();
    _backgroundSub = null;
    if (_ownsClient) _client.close();
  }
}
