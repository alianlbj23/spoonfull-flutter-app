import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';

import '../../config/app_constants.dart';
import '../../core/errors/app_exception.dart';
import '../../core/utils/logger.dart';
import '../../data/models/hardware_config.dart';
import '../camera_runtime/camera_runtime_plan.dart';
import '../../l10n/l10n.dart';
import 'bridge_protocol.dart';
import 'capture_meta.dart';
import 'depth_image.dart';

typedef ProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// 啟動長時間執行的外部程式 (預覽串流);測試可注入假的 [Process]。
typedef ProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments,
);

/// 執行外部擷取程式。超過 [AppConstants.captureTimeout] 就砍掉子行程再丟
/// [TimeoutException]:只放棄等待的話,卡住的程式會一直佔著相機,之後每次拍照都失敗。
Future<ProcessResult> _defaultRunner(String exe, List<String> args) async {
  final process = await Process.start(exe, args);
  final out = process.stdout.transform(systemEncoding.decoder).join();
  final err = process.stderr.transform(systemEncoding.decoder).join();
  final int code;
  try {
    code = await process.exitCode.timeout(AppConstants.captureTimeout);
  } on TimeoutException {
    process.kill(ProcessSignal.sigkill);
    // 等它真的結束,相機裝置才會釋放。
    await process.exitCode.timeout(
      const Duration(seconds: 3),
      onTimeout: () => -1,
    );
    out.ignore();
    err.ignore();
    rethrow;
  }
  return ProcessResult(process.pid, code, await out, await err);
}

/// 注入的 runner 沒有自己的逾時時的保險 (預設 runner 會先逾時並砍掉子行程)。
const _runnerGrace = Duration(seconds: 5);

/// 給現場人員看的訊息固定為幾種;技術細節 ([detail]) 只寫進 log。
AppException _cameraError(String code, Object? detail) {
  Log.e('camera $code', detail);
  return AppException(AppErrorType.localValidation, switch (code) {
    'CAMERA_UNAVAILABLE' => tr('這台機器的相機還沒設定好,請聯絡管理員'),
    'CAMERA_NOT_FOUND' => tr('找不到 RealSense 相機,請確認相機的 USB 線有接好,再試一次'),
    'CAMERA_TIMEOUT' => tr('相機沒有回應,請確認相機的線有接好,再試一次'),
    _ => tr('相機沒有拍到畫面,請確認相機的線有接好,再試一次'),
  }, code: code);
}

/// 相機擷取到的原始檔案:RGB 一定有;RealSense 另外有原始深度圖與 bridge 的 meta。
class RawCapture {
  const RawCapture({
    required this.imagePath,
    this.depthPath,
    this.depthMetaPath,
  });

  final String imagePath;

  /// 16-bit 單通道 PNG,相機原始值 (公尺 = 值 × meta 的 `depth.depth_scale_m`),
  /// 深度串流自己的解析度、**沒有**對齊到 RGB;0 = 量不到。
  final String? depthPath;

  /// bridge 的 meta (`spoonfull-rgbd/2`):相機、兩組內參、深度對彩色的外參。
  /// 有深度時 [imagePath] 是 bridge 寫的無損 PNG,不可以再縮放或重新編碼。
  final String? depthMetaPath;

  bool get hasDepth => depthPath != null;
}

/// 能拍一張原始照片的東西:相機本身,或已經開著的預覽串流 ([CameraPreview])。
abstract interface class CaptureSource {
  /// 擷取到 [outputPath] (副檔名由實作決定,回傳實際路徑);使用者取消時回 null。
  /// [frames]:連續取幾幀深度做逐像素中位數 (只有 RealSense 用得到)。
  Future<RawCapture?> capture(String outputPath, {int frames = 1});
}

/// 拍照畫面的即時預覽:畫面從 [frames] 來,按快門時 ([capture]) 從同一條串流拍。
/// 用完一定要 [close],相機才會釋放。
abstract class CameraPreview implements CaptureSource {
  /// 預覽影格 (JPEG)。串流結束 (程式退出或 [close]) 時關閉。
  Stream<Uint8List> get frames;

  /// 預覽畫面上看得到的 ArUco 標記 (RealSense 約每秒 2 次)。相機不偵測標記時
  /// (舊版 bridge、OpenCV 沒有 aruco 模組) 什麼都不送;和 [frames] 一起關閉。
  Stream<ArucoMarkers> get markers => const Stream.empty();

  /// 串流啟動完成;失敗時丟 [AppException] (找不到相機、bridge 沒裝…)。
  Future<void> get ready;

  Future<void> close();
}

/// 相機擷取:拍一張原始照片 (RealSense 連同深度圖) 寫到指定路徑。
/// 壓縮與品質檢查由 [ImagePipeline] 負責。
abstract class CameraService implements CaptureSource {
  const CameraService();

  @override
  Future<RawCapture?> capture(String outputPath, {int frames = 1});

  /// 顯示在硬體設定頁的說明。
  String get description;

  /// 能即時預覽 ([openPreview]);拍照畫面會先顯示畫面再等使用者按快門。
  bool get supportsPreview => false;

  /// 開預覽串流 (立刻回傳,啟動結果看 [CameraPreview.ready])。
  CameraPreview openPreview() => throw UnsupportedError('$description 不支援即時預覽');

  Future<void> dispose() async {}

  /// 依設定建立相機。
  static CameraService create(
    CameraSettings settings, {
    ProcessRunner? runner,
    ProcessStarter? starter,
    ImagePicker? picker,
    PythonCommand? runtimePython,
  }) => switch (settings.source) {
    CameraSource.realsense => RealSenseCameraService(
      settings,
      runner: runner,
      starter: starter,
      runtimePython: runtimePython,
    ),
    CameraSource.picker => ImagePickerCameraService(picker: picker),
  };
}

/// `--probe` 的結果:接上的 RealSense 相機資訊。
class RealSenseInfo {
  const RealSenseInfo({
    required this.serial,
    required this.name,
    this.firmware,
    this.usbType,
    this.mock = false,
    this.librealsense,
  });

  final String serial;
  final String name;
  final String? firmware;

  /// `3.2` = USB 3;`2.1` 代表接在 USB 2 (解析度 / fps 受限)。
  final String? usbType;
  final bool mock;
  final String? librealsense;

  bool get onUsb2 => usbType != null && usbType!.startsWith('2');

  factory RealSenseInfo.fromJson(Map<String, Object?> json) => RealSenseInfo(
    serial: json['serial']?.toString() ?? '',
    name: json['name']?.toString() ?? 'Intel RealSense',
    firmware: json['firmware']?.toString(),
    usbType: json['usb_type']?.toString(),
    mock: json['mock'] == true,
    librealsense: json['librealsense']?.toString(),
  );

  /// 給設定頁顯示的一行摘要。
  String get summary {
    final parts = [
      name,
      if (serial.isNotEmpty) tr('序號 {serial}', {'serial': serial}),
      if (firmware != null) tr('韌體 {fw}', {'fw': firmware}),
      if (usbType != null)
        onUsb2
            ? tr('USB {type} (請改接 USB 3 埠)', {'type': usbType})
            : 'USB $usbType',
      if (mock) tr('(模擬)'),
    ];
    return parts.join(' · ');
  }
}

/// Intel RealSense D435f:呼叫 `deploy/realsense_bridge.py` 拍一張 RGB-D。
///
/// bridge 寫出三個檔案:彩色無損 PNG (1280x720)、原始深度 16-bit PNG (848x480,
/// 不對齊、不換算) 與 meta JSON (`spoonfull-rgbd/2`)。App 不直接連結 librealsense,
/// 所以 Flutter 這邊只有「跑外部程序 + 逾時 + 檢查輸出檔」;對齊、濾波、補洞都在 server。
///
/// 環境變數:`SPOONFULL_REALSENSE_BRIDGE` 指定 bridge 路徑、`SPOONFULL_PYTHON`
/// 指定 python 執行檔、`SPOONFULL_REALSENSE_MOCK=1` 沒有相機時用合成影像。
/// 沒有指定 python 時,有相機元件 ([runtimePython],設計文件 §7.5) 就用它,否則用系統的 `python3`。
class RealSenseCameraService extends CameraService {
  RealSenseCameraService(
    this.settings, {
    ProcessRunner? runner,
    ProcessStarter? starter,
    String? bridgePath,
    String? python,
    bool? mock,
    Map<String, String>? environment,
    this.runtimePython,
  }) : _run = runner ?? _defaultRunner,
       _start = starter ?? Process.start,
       _env = environment ?? Platform.environment,
       _bridgeOverride = bridgePath,
       _pythonOverride = python,
       _mockOverride = mock;

  final CameraSettings settings;
  final ProcessRunner _run;
  final ProcessStarter _start;
  final Map<String, String> _env;
  final String? _bridgeOverride;
  final String? _pythonOverride;
  final bool? _mockOverride;

  /// 相機元件的 Python (`-s -E`);沒裝時 null。
  final PythonCommand? runtimePython;

  /// bridge 的檔名;隨 App 一起發佈 (pubspec assets),也可裝在 /opt/spoonfull。
  static const bridgeFileName = 'realsense_bridge.py';

  /// 機台安裝路徑 (deploy/spoonfull.py 的「安裝 / 更新機台」)。
  static const installedBridgePath = '/opt/spoonfull/$bridgeFileName';

  String? get _explicitPython {
    final env = _env['SPOONFULL_PYTHON'];
    return _pythonOverride ?? (env != null && env.isNotEmpty ? env : null);
  }

  /// 執行 bridge 的 python:指定的 (`SPOONFULL_PYTHON`) → 相機元件 → `python3`。
  String get python =>
      _explicitPython ?? runtimePython?.executable ?? 'python3';

  /// 放在 bridge 路徑前面的 python 參數;只有用相機元件的 Python 時才有 (`-s -E`)。
  List<String> get pythonArgs =>
      _explicitPython == null && runtimePython != null
      ? runtimePython!.args
      : const [];

  bool get mock => _mockOverride ?? _env['SPOONFULL_REALSENSE_MOCK'] == '1';

  /// 依序找 bridge:環境變數 → App bundle 內的 assets → 執行目錄的 deploy/
  /// (開發時 `flutter run`) → /opt/spoonfull。都沒有回 null。
  String? get bridgePath {
    final override = _bridgeOverride ?? _env['SPOONFULL_REALSENSE_BRIDGE'];
    if (override != null && override.isNotEmpty) {
      if (File(override).existsSync()) return override;
      Log.e('realsense bridge not found', override);
      return null;
    }
    for (final c in bridgeCandidates()) {
      if (File(c).existsSync()) return c;
    }
    return null;
  }

  static List<String> bridgeCandidates() {
    final exeDir = p.dirname(Platform.resolvedExecutable);
    return [
      p.join(exeDir, 'data', 'flutter_assets', 'deploy', bridgeFileName),
      p.join(Directory.current.path, 'deploy', bridgeFileName),
      installedBridgePath,
    ];
  }

  @override
  String get description {
    final serial = settings.device;
    if (serial.isEmpty) {
      return mock ? tr('RealSense D435f RGB-D (模擬)') : 'RealSense D435f RGB-D';
    }
    return mock
        ? tr('RealSense D435f RGB-D 序號 {serial} (模擬)', {'serial': serial})
        : tr('RealSense D435f RGB-D 序號 {serial}', {'serial': serial});
  }

  List<String> _commonArgs() => [
    if (mock) '--mock',
    if (settings.device.isNotEmpty) ...['--serial', settings.device],
  ];

  /// `--once` 的參數 (公開以便測試)。
  List<String> captureArgs(
    String rgb,
    String depth,
    String meta, {
    int frames = 1,
  }) => [
    bridgePath ?? bridgeFileName,
    '--once',
    rgb,
    depth,
    meta,
    '--frames',
    '${math.max(1, frames)}',
    ..._streamArgs(),
    '--warmup',
    '${math.max(0, settings.warmupFrames)}',
    '--timeout',
    '${_bridgeTimeoutSeconds(frames)}',
    ..._commonArgs(),
  ];

  List<String> _streamArgs() => [
    '--width',
    '${settings.width}',
    '--height',
    '${settings.height}',
    '--depth-width',
    '${AppConstants.depthWidth}',
    '--depth-height',
    '${AppConstants.depthHeight}',
  ];

  /// bridge 在 `--frames` > 1 時每幀自己多等 0.2 秒;這裡先扣掉,
  /// 讓它一定比 [AppConstants.captureTimeout] (到了就砍子行程) 早結束並回報原因。
  static int _bridgeTimeoutSeconds(int frames) {
    final extra = frames > 1 ? (frames * 0.2).ceil() : 0;
    return math.max(3, AppConstants.captureTimeout.inSeconds - 5 - extra);
  }

  List<String> probeArgs() => [
    bridgePath ?? bridgeFileName,
    '--probe',
    ..._commonArgs(),
  ];

  /// `--preview` 的參數:預覽影格縮到 640 寬、每秒 10 張 (Pi 也跑得動)。
  List<String> previewArgs() => [
    bridgePath ?? bridgeFileName,
    '--preview',
    ..._streamArgs(),
    '--preview-fps',
    '${AppConstants.previewFps}',
    '--preview-width',
    '${AppConstants.previewWidth}',
    ..._commonArgs(),
  ];

  @override
  bool get supportsPreview => true;

  @override
  CameraPreview openPreview() => RealSensePreview(this);

  /// 偵測相機 (硬體設定頁的「偵測相機」)。找不到 / bridge 沒裝都丟 [AppException]。
  Future<RealSenseInfo> probe() async {
    if (bridgePath == null) {
      throw _cameraError(
        'CAMERA_UNAVAILABLE',
        'realsense_bridge.py not found in ${bridgeCandidates()}',
      );
    }
    final ProcessResult result;
    try {
      result = await _run(python, [
        ...pythonArgs,
        ...probeArgs(),
      ]).timeout(AppConstants.cameraProbeTimeout + _runnerGrace);
    } on ProcessException catch (e) {
      throw _cameraError('CAMERA_UNAVAILABLE', '$python: ${e.message}');
    } on TimeoutException catch (e) {
      throw _cameraError('CAMERA_TIMEOUT', e);
    }
    final stderr = (result.stderr ?? '').toString().trim();
    if (result.exitCode == 2) {
      throw _cameraError('CAMERA_NOT_FOUND', stderr);
    }
    if (result.exitCode != 0) {
      throw _cameraError(
        'CAMERA_UNAVAILABLE',
        'probe exit ${result.exitCode}: $stderr',
      );
    }
    final json = _parseJsonLine(result.stdout.toString());
    if (json == null || json['found'] != true) {
      throw _cameraError('CAMERA_NOT_FOUND', result.stdout);
    }
    final info = RealSenseInfo.fromJson(json);
    Log.i('realsense probe: ${info.summary}');
    return info;
  }

  @override
  Future<RawCapture?> capture(String outputPath, {int frames = 1}) async {
    final rgb = p.setExtension(outputPath, '.png');
    final depth = depthPathFor(rgb);
    final meta = depthMetaPathFor(rgb);
    final bridge = bridgePath;
    if (bridge == null) {
      throw _cameraError(
        'CAMERA_UNAVAILABLE',
        'realsense_bridge.py not found in ${bridgeCandidates()}',
      );
    }
    await File(rgb).parent.create(recursive: true);
    void discard() {
      for (final f in [rgb, depth, meta]) {
        try {
          File(f).deleteSync();
        } catch (_) {}
      }
    }

    final ProcessResult result;
    try {
      result = await _run(python, [
        ...pythonArgs,
        ...captureArgs(rgb, depth, meta, frames: frames),
      ]).timeout(AppConstants.captureTimeout + _runnerGrace);
    } on ProcessException catch (e) {
      throw _cameraError('CAMERA_UNAVAILABLE', '$python: ${e.message}');
    } on TimeoutException catch (e) {
      discard();
      throw _cameraError('CAMERA_TIMEOUT', e);
    } on Object catch (e) {
      discard();
      throw _cameraError('CAMERA_FAILED', e);
    }

    final stderr = (result.stderr ?? '').toString().trim();
    if (result.exitCode != 0) {
      discard();
      throw _cameraError(switch (result.exitCode) {
        2 => 'CAMERA_NOT_FOUND',
        1 => 'CAMERA_UNAVAILABLE',
        _ => 'CAMERA_FAILED',
      }, 'bridge exit ${result.exitCode}: $stderr');
    }
    final raw = await validateOutput(rgb, depth, meta, stderr: stderr);
    Log.i('realsense capture: ${result.stdout.toString().trim()}');
    return raw;
  }

  /// 檢查 bridge 寫出的三個檔案 (PDF S1 第 3 步,server 也會再查一次):
  /// 彩色是 PNG 且尺寸等於 meta 的 `color`、深度是 16-bit 單通道 PNG 且尺寸等於 meta 的
  /// `depth`、meta 帶齊內參 / 外參 / depth scale / 序號。不合格時刪掉檔案再丟 [AppException]。
  static Future<RawCapture> validateOutput(
    String rgb,
    String depth,
    String meta, {
    String stderr = '',
  }) async {
    Never fail(String detail) {
      for (final f in [rgb, depth, meta]) {
        try {
          File(f).deleteSync();
        } catch (_) {}
      }
      throw _cameraError('CAMERA_FAILED', detail);
    }

    final rgbFile = File(rgb);
    final depthFile = File(depth);
    final metaFile = File(meta);
    if (!rgbFile.existsSync() || rgbFile.lengthSync() == 0) {
      fail('bridge wrote no RGB file: $stderr');
    }
    if (!depthFile.existsSync() || !metaFile.existsSync()) {
      fail('bridge wrote no depth / meta file: $stderr');
    }
    final Map<String, Object?> metaJson;
    try {
      metaJson = (jsonDecode(await metaFile.readAsString()) as Map)
          .cast<String, Object?>();
    } on Object catch (e) {
      fail('bad bridge meta: $e');
    }
    if (metaJson['format'] != CaptureMeta.bridgeFormat) {
      fail(
        'bridge meta format ${metaJson['format']} != '
        '${CaptureMeta.bridgeFormat} (old realsense_bridge.py?)',
      );
    }
    final problem = CaptureMeta.problem(metaJson);
    if (problem != null) fail('bridge meta has no usable $problem');
    final depthMeta = (metaJson['depth'] as Map).cast<String, Object?>();
    final colorMeta = (metaJson['color'] as Map).cast<String, Object?>();

    final color = pngHeader(await _readHead(rgbFile));
    if (color == null) fail('color image is not a PNG');
    if (color.width != colorMeta['width'] ||
        color.height != colorMeta['height']) {
      fail(
        'color ${color.width}x${color.height} != meta '
        '${colorMeta['width']}x${colorMeta['height']}',
      );
    }
    final head = pngHeader(await _readHead(depthFile));
    if (head == null || head.bitDepth != 16 || head.colorType != 0) {
      fail('depth is not a 16-bit gray PNG');
    }
    if (head.width != depthMeta['width'] ||
        head.height != depthMeta['height']) {
      fail(
        'depth ${head.width}x${head.height} != meta '
        '${depthMeta['width']}x${depthMeta['height']}',
      );
    }
    return RawCapture(imagePath: rgb, depthPath: depth, depthMetaPath: meta);
  }

  static Future<List<int>> _readHead(File f) async {
    final raf = await f.open();
    try {
      return await raf.read(64);
    } finally {
      await raf.close();
    }
  }

  static Map<String, Object?>? _parseJsonLine(String stdout) {
    for (final line in stdout.split('\n').reversed) {
      final t = line.trim();
      if (!t.startsWith('{')) continue;
      try {
        return (jsonDecode(t) as Map).cast<String, Object?>();
      } catch (_) {}
    }
    return null;
  }

  /// 深度圖與 meta 的檔名慣例:`<照片去掉副檔名>_depth.png` / `_depth.json`。
  static String depthPathFor(String imagePath) =>
      '${p.withoutExtension(imagePath)}_depth.png';
  static String depthMetaPathFor(String imagePath) =>
      '${p.withoutExtension(imagePath)}_depth.json';
}

/// RealSense 的預覽串流:`realsense_bridge.py --preview` 一直開著,stdout 送
/// 影格與 ArUco 標記、stdin 收拍照指令 (格式見 bridge 開頭與 [BridgeMessageParser])。
///
/// 啟動失敗 (bridge 沒裝、找不到相機、逾時) 從 [ready] 丟出;串流途中斷掉
/// (相機被拔) 時 [frames] 會關閉,之後的 [capture] 會失敗,畫面要提示重試。
class RealSensePreview extends CameraPreview {
  RealSensePreview(this._camera) {
    _ready.future.ignore();
    unawaited(_launch());
  }

  final RealSenseCameraService _camera;
  final _frames = StreamController<Uint8List>.broadcast();
  final _markers = StreamController<ArucoMarkers>.broadcast();
  final _ready = Completer<RealSenseInfo>();
  final _stderrTail = <String>[];
  Process? _process;
  Completer<BridgeMessage>? _reply;
  Timer? _readyTimer;
  bool _closing = false;

  /// `ready` 訊息帶回的相機資訊 (啟動完成後才有)。
  RealSenseInfo? info;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Stream<ArucoMarkers> get markers => _markers.stream;

  @override
  Future<void> get ready => _ready.future;

  /// 串流還活著 (程式在跑、還沒 [close])。
  bool get running => _process != null && !_closing;

  Future<void> _launch() async {
    final bridge = _camera.bridgePath;
    if (bridge == null) {
      _fail(
        _cameraError(
          'CAMERA_UNAVAILABLE',
          'realsense_bridge.py not found in '
              '${RealSenseCameraService.bridgeCandidates()}',
        ),
      );
      return;
    }
    final Process process;
    try {
      process = await _camera._start(_camera.python, [
        ..._camera.pythonArgs,
        ..._camera.previewArgs(),
      ]);
    } on ProcessException catch (e) {
      _fail(
        _cameraError('CAMERA_UNAVAILABLE', '${_camera.python}: ${e.message}'),
      );
      return;
    }
    if (_closing) {
      process.kill(ProcessSignal.sigkill);
      return;
    }
    _process = process;
    // 子行程結束後再寫 stdin 會出錯;錯誤從 flush() 回報,done 的不用再管。
    unawaited(process.stdin.done.catchError((_) {}));
    final parser = BridgeMessageParser(_onMessage);
    process.stdout.listen(
      (chunk) {
        try {
          parser.add(chunk);
        } on FormatException catch (e) {
          Log.e('realsense preview: bad message', e);
          process.kill(ProcessSignal.sigkill);
        }
      },
      onError: (Object e) => Log.e('realsense preview: stdout', e),
      cancelOnError: true,
    );
    process.stderr
        .transform(systemEncoding.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          _stderrTail.add(line);
          if (_stderrTail.length > 20) _stderrTail.removeAt(0);
          Log.d('realsense: $line');
        }, onError: (Object _) {});
    _readyTimer = Timer(AppConstants.cameraProbeTimeout + _runnerGrace, () {
      if (_ready.isCompleted) return;
      _fail(_cameraError('CAMERA_TIMEOUT', 'preview not ready'));
      process.kill(ProcessSignal.sigkill);
    });
    unawaited(process.exitCode.then(_onExit));
  }

  void _onMessage(BridgeMessage msg) {
    switch (msg.kind) {
      case 'ready':
        final json = RealSenseCameraService._parseJsonLine(
          utf8.decode(msg.payload, allowMalformed: true),
        );
        info = json == null ? null : RealSenseInfo.fromJson(json);
        Log.i('realsense preview ready: ${info?.summary}');
        if (!_ready.isCompleted) {
          _ready.complete(info ?? const RealSenseInfo(serial: '', name: ''));
        }
      case 'frame':
        if (!_frames.isClosed) _frames.add(msg.payload);
      case 'aruco':
        final markers = ArucoMarkers.tryParse(msg.payload);
        if (markers == null) {
          // 每秒 2 次,不當錯誤記;畫面上的標記提示過幾秒會自己消失
          Log.d(
            'realsense preview: bad aruco message: '
            '${utf8.decode(msg.payload, allowMalformed: true)}',
          );
        } else if (!_markers.isClosed) {
          _markers.add(markers);
        }
      case 'captured' || 'error':
        final reply = _reply;
        _reply = null;
        if (reply != null && !reply.isCompleted) {
          reply.complete(msg);
        } else if (msg.kind == 'error') {
          Log.e(
            'realsense preview',
            utf8.decode(msg.payload, allowMalformed: true),
          );
        }
      default:
        Log.e('realsense preview: unknown message', msg.kind);
    }
  }

  void _onExit(int code) {
    _readyTimer?.cancel();
    _process = null;
    if (!_closing) {
      final err = _cameraError(switch (code) {
        2 => 'CAMERA_NOT_FOUND',
        1 => 'CAMERA_UNAVAILABLE',
        _ => 'CAMERA_FAILED',
      }, 'preview exit $code: ${_stderrTail.join('\n')}');
      _fail(err);
    }
    _closeStreams();
  }

  void _fail(AppException error) {
    if (!_ready.isCompleted) _ready.completeError(error);
    final reply = _reply;
    _reply = null;
    if (reply != null && !reply.isCompleted) reply.completeError(error);
    if (_process == null) _closeStreams();
  }

  void _closeStreams() {
    _frames.close();
    _markers.close();
  }

  @override
  Future<RawCapture?> capture(String outputPath, {int frames = 1}) async {
    await ready;
    final process = _process;
    if (process == null || _closing) {
      throw _cameraError('CAMERA_FAILED', 'preview stream ended');
    }
    if (_reply != null) {
      throw _cameraError('CAMERA_FAILED', 'capture already in progress');
    }
    final rgb = p.setExtension(outputPath, '.png');
    final depth = RealSenseCameraService.depthPathFor(rgb);
    final meta = RealSenseCameraService.depthMetaPathFor(rgb);
    await File(rgb).parent.create(recursive: true);
    void discard() {
      for (final f in [rgb, depth, meta]) {
        try {
          File(f).deleteSync();
        } catch (_) {}
      }
    }

    final reply = _reply = Completer<BridgeMessage>();
    reply.future.ignore();
    try {
      process.stdin.writeln(
        jsonEncode({
          'cmd': 'capture',
          'color': rgb,
          'depth': depth,
          'meta': meta,
          'frames': math.max(1, frames),
        }),
      );
      await process.stdin.flush();
    } on Object catch (e) {
      _reply = null;
      throw _cameraError('CAMERA_FAILED', 'preview stdin: $e');
    }
    final BridgeMessage msg;
    try {
      msg = await reply.future.timeout(AppConstants.captureTimeout);
    } on TimeoutException catch (e) {
      _reply = null;
      discard();
      process.kill(ProcessSignal.sigkill);
      throw _cameraError('CAMERA_TIMEOUT', e);
    } on AppException {
      discard();
      rethrow;
    }
    if (msg.kind != 'captured') {
      discard();
      throw _cameraError(
        'CAMERA_FAILED',
        utf8.decode(msg.payload, allowMalformed: true),
      );
    }
    final raw = await RealSenseCameraService.validateOutput(
      rgb,
      depth,
      meta,
      stderr: _stderrTail.join('\n'),
    );
    Log.i(
      'realsense capture: ${utf8.decode(msg.payload, allowMalformed: true)}',
    );
    return raw;
  }

  @override
  Future<void> close() async {
    if (_closing) return;
    _closing = true;
    _readyTimer?.cancel();
    final process = _process;
    if (process != null) {
      try {
        process.stdin.writeln('{"cmd": "quit"}');
        await process.stdin.flush();
        await process.stdin.close();
      } catch (_) {}
      var code = await process.exitCode.timeout(
        const Duration(seconds: 3),
        onTimeout: () => -1,
      );
      if (code == -1) {
        process.kill(ProcessSignal.sigkill);
        code = await process.exitCode.timeout(
          const Duration(seconds: 3),
          onTimeout: () => -1,
        );
      }
    }
    if (!_ready.isCompleted) {
      _ready.completeError(
        AppException(
          AppErrorType.localValidation,
          tr('已取消'),
          code: 'CAMERA_CLOSED',
        ),
      );
    }
    final reply = _reply;
    _reply = null;
    if (reply != null && !reply.isCompleted) {
      reply.completeError(
        AppException(
          AppErrorType.localValidation,
          tr('已取消'),
          code: 'CAMERA_CLOSED',
        ),
      );
    }
    if (!_frames.isClosed) await _frames.close();
    if (!_markers.isClosed) await _markers.close();
  }
}

/// image_picker:Android / iOS 開相機,桌面平台為選擇檔案 (開發用)。
///
/// [filesOnly] 為 true 時一律選擇檔案 (行動裝置開相簿),給「選擇檔案」按鈕用。
class ImagePickerCameraService extends CameraService {
  ImagePickerCameraService({ImagePicker? picker, this.filesOnly = false})
    : _picker = picker ?? ImagePicker();

  final ImagePicker _picker;
  final bool filesOnly;

  bool get _isMobile => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  /// 這個 picker 實際會開相機 (而不是選檔)。
  bool get opensCamera =>
      !filesOnly && _picker.supportsImageSource(ImageSource.camera);

  @override
  String get description => opensCamera ? tr('系統相機') : tr('選擇圖片檔案 (無深度)');

  @override
  Future<RawCapture?> capture(String outputPath, {int frames = 1}) async {
    if (opensCamera && _isMobile) {
      final status = await Permission.camera.request();
      if (!status.isGranted) {
        throw AppException(AppErrorType.localValidation, tr('需要相機權限才能拍攝照片'));
      }
    }
    final picked = await _picker.pickImage(
      source: opensCamera ? ImageSource.camera : ImageSource.gallery,
    );
    if (picked == null) return null;
    var ext = p.extension(picked.path).toLowerCase();
    if (ext != '.png') ext = '.jpg';
    final out = p.setExtension(outputPath, ext);
    await File(out).parent.create(recursive: true);
    await picked.saveTo(out);
    return RawCapture(imagePath: out);
  }
}

/// 模擬相機 (測試用):畫一個放在秤面上的餐盒 (四格、有紋理),品質檢查會通過。
/// [withDepth] 為 true 時連深度圖一起產生 (與 realsense_bridge.py --mock 相同格式)。
class MockCameraService extends CameraService {
  const MockCameraService({
    this.width = AppConstants.captureWidth,
    this.height = AppConstants.captureHeight,
    this.withTray = true,
    this.withDepth = false,
    this.seed = 42,
  });

  final int width;
  final int height;

  /// false 時只畫空秤面 (用來產生參考照或測試「餐盒不在畫面」)。
  final bool withTray;
  final bool withDepth;
  final int seed;

  @override
  String get description => withDepth
      ? tr('模擬相機 ({w}x{h}, RGB-D)', {'w': width, 'h': height})
      : tr('模擬相機 ({w}x{h})', {'w': width, 'h': height});

  @override
  bool get supportsPreview => true;

  @override
  CameraPreview openPreview() => MockCameraPreview(this);

  @override
  Future<RawCapture?> capture(String outputPath, {int frames = 1}) async {
    final rendered = render(width, height, withTray: withTray, seed: seed);
    if (!withDepth) {
      final out = p.setExtension(outputPath, '.jpg');
      await File(out).parent.create(recursive: true);
      await File(out)
          .writeAsBytes(img.encodeJpg(rendered, quality: 92), flush: true);
      return RawCapture(imagePath: out);
    }
    // RGB-D:與 realsense_bridge.py --mock 相同的三個檔 (彩色 PNG、原始深度、meta)。
    final out = p.setExtension(outputPath, '.png');
    await File(out).parent.create(recursive: true);
    await File(out).writeAsBytes(img.encodePng(rendered), flush: true);
    final depth = RealSenseCameraService.depthPathFor(out);
    final meta = RealSenseCameraService.depthMetaPathFor(out);
    await File(depth).writeAsBytes(
      img.encodePng(renderDepth(depthWidth, depthHeight, withTray: withTray)),
      flush: true,
    );
    await File(meta)
        .writeAsString(jsonEncode(bridgeMeta(frames: frames)), flush: true);
    return RawCapture(imagePath: out, depthPath: depth, depthMetaPath: meta);
  }

  /// 深度圖的解析度:與彩色不同 (真相機是 848x480 對 1280x720),沒有對齊。
  int get depthWidth => math.max(8, width * 848 ~/ 1280);
  int get depthHeight => math.max(8, height * 480 ~/ 720);

  /// 深度圖的單位 (公尺 / 單位),同相機設定的 depth units 0.0001。
  static const depthScaleM = 0.0001;
  static const mockSerial = 'MOCK000000';

  /// 與 bridge 相同格式 (`spoonfull-rgbd/2`) 的 meta。
  Map<String, Object?> bridgeMeta({int frames = 1}) => {
    'format': CaptureMeta.bridgeFormat,
    'bridge_version': 'mock',
    'librealsense': null,
    'mock': true,
    'camera': {
      'model': 'D435f',
      'name': 'Intel RealSense D435f (mock)',
      'serial': mockSerial,
      'firmware': '0.0.0.0',
      'usb_type': '3.2',
      'preset': 'high_accuracy',
      'disparity_shift': 0,
      'health_check': null,
    },
    'depth': {
      'width': depthWidth,
      'height': depthHeight,
      'fps': 30,
      'depth_scale_m': depthScaleM,
      'frames_requested': frames,
      'frames_merged': frames,
      'merge': 'median_valid',
      'intrinsics': {
        'fx': depthWidth * 0.5,
        'fy': depthWidth * 0.5,
        'ppx': depthWidth / 2,
        'ppy': depthHeight / 2,
        'model': 'brown_conrady',
        'coeffs': [0.0, 0.0, 0.0, 0.0, 0.0],
      },
    },
    'color': {
      'width': width,
      'height': height,
      'fps': 30,
      'intrinsics': {
        'fx': width * 0.71,
        'fy': width * 0.71,
        'ppx': width / 2,
        'ppy': height / 2,
        'model': 'inverse_brown_conrady',
        'coeffs': [0.0, 0.0, 0.0, 0.0, 0.0],
      },
      'opencv_intrinsics': null,
    },
    'depth_to_color': {
      'rotation': [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0],
      'translation_m': [0.0148, 0.0001, 0.0003],
    },
    // 秤盤四角的 ArUco 標記 (秤面 400 mm),同 realsense_bridge.py --mock。
    'markers': [
      for (final (id, fx, fy) in const [
        (0, 0.1, 0.9),
        (1, 0.9, 0.9),
        (2, 0.9, 0.1),
        (3, 0.1, 0.1),
      ])
        {
          'id': id,
          'center_px': [width * fx, height * fy],
          'depth_m': 0.4,
          'points': 400,
        },
    ],
  };

  /// 對應 [render] 構圖的原始深度 (單位 [depthScaleM]):秤面 400 mm,餐盒邊緣高 40 mm,
  /// 格子裡的食物再凸起。
  static img.Image renderDepth(int width, int height, {bool withTray = true}) {
    final depth = img.Image(
      width: width,
      height: height,
      format: img.Format.uint16,
      numChannels: 1,
    );
    final x0 = (width * 0.22).round(), y0 = (height * 0.18).round();
    final x1 = (width * 0.78).round(), y1 = (height * 0.82).round();
    for (final px in depth) {
      var mm = 400.0;
      if (withTray && px.x >= x0 && px.x < x1 && px.y >= y0 && px.y < y1) {
        final inset = math.min(
          math.min(px.x - x0, x1 - 1 - px.x),
          math.min(px.y - y0, y1 - 1 - px.y),
        );
        mm = inset < 2 ? 0 : (inset < 6 ? 360 : 375);
      }
      px.r = (mm / 1000 / depthScaleM).round();
    }
    return depth;
  }

  static img.Image render(
    int width,
    int height, {
    bool withTray = true,
    int seed = 42,
  }) {
    final image = img.Image(width: width, height: height);
    img.fill(image, color: img.ColorRgb8(196, 198, 204));
    if (withTray) {
      final x0 = (width * 0.22).round(), y0 = (height * 0.18).round();
      final x1 = (width * 0.78).round(), y1 = (height * 0.82).round();
      img.fillRect(
        image,
        x1: x0,
        y1: y0,
        x2: x1,
        y2: y1,
        color: img.ColorRgb8(245, 245, 240),
      );
      final mx = (x0 + x1) ~/ 2, my = (y0 + y1) ~/ 2;
      final pad = (width * 0.015).round();
      final colors = [
        img.ColorRgb8(230, 226, 210), // 飯
        img.ColorRgb8(96, 150, 70), // 葉菜
        img.ColorRgb8(180, 110, 70), // 肉
        img.ColorRgb8(220, 170, 60), // 蛋
      ];
      final cells = [
        (x0 + pad, y0 + pad, mx - pad, my - pad),
        (mx + pad, y0 + pad, x1 - pad, my - pad),
        (x0 + pad, my + pad, mx - pad, y1 - pad),
        (mx + pad, my + pad, x1 - pad, y1 - pad),
      ];
      // 餐盒邊框與分隔線 (深色),模擬真實餐盒的強邊緣
      final rim = img.ColorRgb8(70, 70, 75);
      img.drawRect(
        image,
        x1: x0,
        y1: y0,
        x2: x1,
        y2: y1,
        color: rim,
        thickness: 3,
      );
      img.drawLine(
        image,
        x1: mx,
        y1: y0,
        x2: mx,
        y2: y1,
        color: rim,
        thickness: 3,
      );
      img.drawLine(
        image,
        x1: x0,
        y1: my,
        x2: x1,
        y2: my,
        color: rim,
        thickness: 3,
      );
      final cellCount = (width * height / 2500).round();
      for (var i = 0; i < cells.length; i++) {
        final (cx0, cy0, cx1, cy1) = cells[i];
        img.fillRect(
          image,
          x1: cx0,
          y1: cy0,
          x2: cx1,
          y2: cy1,
          color: colors[i],
        );
        final rnd = math.Random(seed + i);
        // 食物紋理:大量明暗不一的小圓 (飯粒、菜葉、肉塊)
        for (var k = 0; k < cellCount; k++) {
          final shade = rnd.nextInt(160) - 80;
          img.fillCircle(
            image,
            x: cx0 + rnd.nextInt(math.max(1, cx1 - cx0)),
            y: cy0 + rnd.nextInt(math.max(1, cy1 - cy0)),
            radius: 2 + rnd.nextInt(math.max(2, width ~/ 160)),
            color: img.ColorRgb8(
              (colors[i].r + shade).clamp(0, 255).toInt(),
              (colors[i].g + shade).clamp(0, 255).toInt(),
              (colors[i].b + shade).clamp(0, 255).toInt(),
            ),
          );
        }
      }
    }
    img.noise(image, 6, random: math.Random(seed));
    return image;
  }
}

/// 模擬相機的預覽:固定間隔送同一張合成畫面,快門時交給 [MockCameraService.capture]。
/// 不會自己送 ArUco 標記;測試用 [sendMarkers] 模擬 bridge 的 `aruco` 訊息。
class MockCameraPreview extends CameraPreview {
  MockCameraPreview(
    this._camera, {
    Duration interval = const Duration(milliseconds: 100),
  }) {
    _jpeg = Uint8List.fromList(
      img.encodeJpg(
        MockCameraService.render(
          math.max(16, _camera.width ~/ 2),
          math.max(12, _camera.height ~/ 2),
          withTray: _camera.withTray,
          seed: _camera.seed,
        ),
        quality: 70,
      ),
    );
    _timer = Timer.periodic(interval, (_) {
      if (_frames.isClosed) return;
      frameCount++;
      _frames.add(_jpeg);
    });
  }

  final MockCameraService _camera;
  final _frames = StreamController<Uint8List>.broadcast();
  final _markers = StreamController<ArucoMarkers>.broadcast();
  late final Uint8List _jpeg;
  late final Timer _timer;

  /// 送出過的影格數 (測試用)。
  int frameCount = 0;
  bool closed = false;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Stream<ArucoMarkers> get markers => _markers.stream;

  /// 模擬收到一則 `aruco` 訊息 (測試用)。
  void sendMarkers(Iterable<int> ids) {
    if (!_markers.isClosed) _markers.add(ArucoMarkers(ids));
  }

  @override
  Future<void> get ready => Future.value();

  @override
  Future<RawCapture?> capture(String outputPath, {int frames = 1}) async {
    if (closed) {
      throw _cameraError('CAMERA_FAILED', 'preview closed');
    }
    return _camera.capture(outputPath, frames: frames);
  }

  @override
  Future<void> close() async {
    closed = true;
    _timer.cancel();
    if (!_frames.isClosed) await _frames.close();
    if (!_markers.isClosed) await _markers.close();
  }
}
