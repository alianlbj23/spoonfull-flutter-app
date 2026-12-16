/// 相機元件 (可攜式 Python + pyrealsense2) 的純邏輯:解析系統資訊、
/// `camera-runtime.json`,以及啟動時要不要安裝 (設計文件 §7.2)。不碰檔案、網路、行程。
library;

import 'dart:convert';

import '../../data/models/hardware_config.dart';

class GlibcVersion {
  const GlibcVersion(this.major, this.minor);

  final int major;
  final int minor;

  bool atLeast(GlibcVersion other) =>
      major > other.major || (major == other.major && minor >= other.minor);

  @override
  String toString() => '$major.$minor';
}

/// PyPI 的 aarch64 pyrealsense2 實際需要 GLIBC 2.38 (PROGRESS 實驗 2)。
const minGlibc = GlibcVersion(2, 38);

final _glibcPattern = RegExp(r'^glibc (\d+)\.(\d+)');

/// `getconf GNU_LIBC_VERSION` 的輸出 (例如 `glibc 2.39`);認不得時 null。
GlibcVersion? parseGlibcVersion(String getconfOutput) {
  final m = _glibcPattern.firstMatch(getconfOutput.trim());
  if (m == null) return null;
  return GlibcVersion(int.parse(m[1]!), int.parse(m[2]!));
}

/// `df -Pk <目錄>` 第二行的 Available 欄 (KiB) 換成位元組;格式不對時 null。
int? parseDfAvailableBytes(String dfPkOutput) {
  final lines = dfPkOutput
      .split('\n')
      .where((l) => l.trim().isNotEmpty)
      .toList();
  if (lines.length < 2) return null;
  final cols = lines[1].trim().split(RegExp(r'\s+'));
  if (cols.length < 4) return null;
  final kib = int.tryParse(cols[3]);
  return kib == null ? null : kib * 1024;
}

class CameraRuntimeAsset {
  const CameraRuntimeAsset({
    required this.file,
    required this.sha256,
    required this.size,
    required this.installedSize,
  });

  final String file;
  final String sha256;

  /// 壓縮檔大小 (位元組)。
  final int size;

  /// 解開後的大小 (位元組)。
  final int installedSize;
}

/// Release `camera-runtime-v<N>` 裡的 `camera-runtime.json` (CI 產生)。
class CameraRuntimeManifest {
  const CameraRuntimeManifest({required this.version, required this.assets});

  final int version;

  /// 平台 (`linux-arm64` / `linux-x64`) → 壓縮檔。
  final Map<String, CameraRuntimeAsset> assets;

  static final _sha = RegExp(r'^[0-9a-f]{64}$');

  /// 格式不對 (不是 JSON、型別不對、SHA-256 不是 64 個十六進位字、大小 ≤ 0) 丟 [FormatException]。
  factory CameraRuntimeManifest.parse(String body) {
    final Object? json;
    try {
      json = jsonDecode(body);
    } on FormatException catch (e) {
      throw FormatException('camera-runtime.json is not JSON: ${e.message}');
    }
    if (json is! Map) {
      throw const FormatException('camera-runtime.json: not an object');
    }
    final version = json['version'];
    final assets = json['assets'];
    if (version is! int) {
      throw const FormatException('camera-runtime.json: version');
    }
    if (assets is! Map) {
      throw const FormatException('camera-runtime.json: assets');
    }
    return CameraRuntimeManifest(
      version: version,
      assets: {
        for (final e in assets.entries) '${e.key}': _asset('${e.key}', e.value),
      },
    );
  }

  static CameraRuntimeAsset _asset(String platform, Object? v) {
    FormatException bad(String field) =>
        FormatException('camera-runtime.json: $platform.$field');
    if (v is! Map) throw bad('asset');
    final file = v['file'];
    final sha = v['sha256'];
    final size = v['size'];
    final installed = v['installed_size'];
    if (file is! String || file.isEmpty) throw bad('file');
    if (sha is! String || !_sha.hasMatch(sha.toLowerCase())) {
      throw bad('sha256');
    }
    if (size is! int || size <= 0) throw bad('size');
    if (installed is! int || installed <= 0) throw bad('installed_size');
    return CameraRuntimeAsset(
      file: file,
      sha256: sha.toLowerCase(),
      size: size,
      installedSize: installed,
    );
  }
}

enum CameraRuntimeAction {
  /// 這台不需要相機元件 (非 Linux、不是 RealSense、開發者自己指定 Python)。
  skip,

  /// 已裝好需要的版本。
  ready,

  /// 沒有可用的驅動:全螢幕安裝。
  installBlocking,

  /// 原本的驅動能用:先照用,背景安裝,下次啟動才換。
  installBackground,

  /// 系統太舊不能裝,但原本的驅動能用。
  useSystemDriver,

  /// 系統太舊不能裝,也沒有可用的驅動。
  unsupported,
}

/// 這台要不要管相機元件。[platform] 是 `UpdateService.detectPlatform()` 的值。
bool cameraRuntimeApplies({
  required String? platform,
  required CameraSource source,
  required Map<String, String> env,
}) {
  if (platform != 'linux-arm64' && platform != 'linux-x64') return false;
  if (source != CameraSource.realsense) return false;
  if ((env['SPOONFULL_PYTHON'] ?? '').isNotEmpty) return false;
  if (env['SPOONFULL_REALSENSE_MOCK'] == '1') return false;
  return true;
}

/// 設計文件 §7.2 的表格。[glibc] 為 null 代表查不到,當成夠新 (安裝後的自我測試會擋下不能用的)。
/// [systemDriverWorks] 在已裝好需要的版本時不會用到 (呼叫端可以不查)。
CameraRuntimeAction decideCameraRuntime({
  required int? installedVersion,
  required int requiredVersion,
  required GlibcVersion? glibc,
  required bool systemDriverWorks,
}) {
  if (installedVersion == requiredVersion) return CameraRuntimeAction.ready;
  if (glibc != null && !glibc.atLeast(minGlibc)) {
    return systemDriverWorks
        ? CameraRuntimeAction.useSystemDriver
        : CameraRuntimeAction.unsupported;
  }
  if (installedVersion == null && systemDriverWorks) {
    return CameraRuntimeAction.installBackground;
  }
  return CameraRuntimeAction.installBlocking;
}

/// 執行 bridge 用的 Python:執行檔與放在腳本前面的參數 (相機元件用 `-s -E`)。
class PythonCommand {
  const PythonCommand(this.executable, [this.args = const []]);

  final String executable;
  final List<String> args;

  @override
  bool operator ==(Object other) =>
      other is PythonCommand &&
      other.executable == executable &&
      _listEquals(other.args, args);

  @override
  int get hashCode => Object.hash(executable, Object.hashAll(args));

  @override
  String toString() => [executable, ...args].join(' ');

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
