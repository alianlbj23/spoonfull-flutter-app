import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../config/app_config.dart';
import '../../config/app_constants.dart';
import '../../core/errors/app_exception.dart';
import '../../core/utils/logger.dart';
import '../../data/models/hardware_config.dart';
import '../../data/models/image_quality.dart';
import '../../data/models/scale_calibration.dart';
import '../../data/models/weight_reading.dart';
import '../../l10n/l10n.dart';
import '../calibration_log.dart';
import '../camera_runtime/camera_runtime_plan.dart';
import '../local_storage_service.dart';
import 'camera_service.dart';
import 'capture_meta.dart';
import 'depth_image.dart';
import 'image_pipeline.dart';
import 'plane_drift.dart';
import 'scale_service.dart';

typedef DirectoryProvider = Future<Directory> Function();

Future<Directory> _defaultDocumentsDir() => getApplicationDocumentsDirectory();

/// 照片來源:用設定好的相機拍,或由使用者選擇圖片檔案。
enum CaptureMethod { camera, file }

/// 一次「拍照 + 秤重」的結果。
class CaptureResult {
  const CaptureResult({
    required this.imagePath,
    required this.width,
    required this.height,
    required this.quality,
    this.depthPath,
    this.depthMetaPath,
    this.depth,
    this.cameraSerial,
    this.markers,
    this.planeDrift = PlaneDrift.unknown,
    this.weight,
    this.weightSource = WeightSource.scale,
    this.weightError,
    this.capturedAt,
  });

  final String imagePath;
  final int width;
  final int height;
  final ImageQualityReport quality;

  /// RealSense 的原始深度圖 (16-bit PNG,未對齊) 與上傳用的 `capture_meta` JSON 檔
  /// ([CaptureMeta]);選擇圖片時為 null。有深度時 [imagePath] 是相機的無損 PNG 原檔。
  final String? depthPath;
  final String? depthMetaPath;

  /// 深度圖統計 (有深度圖時)。
  final DepthStats? depth;

  bool get hasDepth => depthPath != null;

  /// 相機序號 (有深度時)。
  final String? cameraSerial;

  /// bridge 在這張照片上看到的秤盤 ArUco 標記;沒有深度或 bridge 沒給時為 null。
  /// 只留在機台 (比對平面有沒有動),不放進上傳的 capture_meta。
  final List<PlaneMarker>? markers;

  /// 秤盤平面和上次合格的空秤校正比起來有沒有動。
  final PlaneDrift planeDrift;

  /// 秤的讀數 (逾時沒穩定時 `stable` 為 false);沒有秤或沒讀到時為 null。
  final WeightReading? weight;

  /// [weight] 的來源:真的秤 → `scale`;模擬秤 (秤到貨前的假值) → `dummy`。
  final WeightSource weightSource;

  /// 秤讀取失敗的原因 (裝置不存在等),顯示給操作者。
  final String? weightError;

  /// 快門時間 (相機拍到 / 使用者選好檔案的那一刻),上傳時當 capture_time。
  final DateTime? capturedAt;

  /// 秤上幾乎沒有重量 → 多半是餐盒沒放上去。
  bool get scaleLooksEmpty =>
      weight != null && weight!.grams < AppConstants.scaleEmptyThresholdG;
}

/// 機台硬體的統一入口:相機、秤、影像處理與空秤參考照。
///
/// 設定變更 ([apply]) 會重建相機與秤;測試可注入固定的 [camera] / [scale]。
class HardwareService {
  HardwareService({
    required this._storage,
    CameraService? camera,
    this._filePicker,
    ScaleService? scale,
    ImagePipeline? pipeline,
    DirectoryProvider? documentsDir,
    this._calibrationLog,
    this._cameraPython,
  }) : _fixedCamera = camera,
       _fixedScale = scale,
       _pipeline = pipeline ?? const ImagePipeline(),
       _documentsDir = documentsDir ?? _defaultDocumentsDir {
    _camera = camera;
    _scale = scale;
  }

  final LocalStorageService _storage;

  /// 相機元件的 Python (設計文件 §7.5);建立 RealSense 相機時才問,所以啟動時才裝好的也用得到。
  final PythonCommand? Function()? _cameraPython;
  final CameraService? _fixedCamera;
  CameraService? _filePicker;
  final ScaleService? _fixedScale;
  final ImagePipeline _pipeline;
  final DirectoryProvider _documentsDir;
  CalibrationLog? _calibrationLog;

  /// 本機校正紀錄 (§6);沒注入時用 `~/.config/spoonfull/calibration_log.jsonl`。
  CalibrationLog get calibrationLog => _calibrationLog ??= CalibrationLog();

  CameraService? _camera;
  ScaleService? _scale;

  HardwareConfig get config => _storage.hardwareConfig;

  CameraService get camera => _camera ??= CameraService.create(
    config.camera,
    runtimePython: _cameraPython?.call(),
  );

  /// 「選擇檔案」用的來源,與相機設定無關。
  CameraService get filePicker =>
      _filePicker ??= ImagePickerCameraService(filesOnly: true);

  /// 設定的相機能真的拍照;桌面平台的 picker 只能選檔,這時不必提供兩種選擇。
  bool get cameraAvailable {
    final cam = camera;
    return cam is! ImagePickerCameraService || cam.opensCamera;
  }

  /// 設定的相機會拍深度 (RealSense);空秤校正與每日檢查只有這種機台需要做。
  bool get capturesDepth {
    final cam = camera;
    return cam is RealSenseCameraService ||
        (cam is MockCameraService && cam.withDepth);
  }

  /// 設定的相機能即時預覽 (拍照畫面先顯示畫面,按快門才拍)。
  bool get previewSupported => camera.supportsPreview;

  /// 開預覽串流;拍照時把它當 [capture] 的 `via` 傳入,用完要 [CameraPreview.close]。
  CameraPreview openPreview() => camera.openPreview();

  /// 偵測 RealSense 相機 (硬體設定頁)。相機來源不是 RealSense 時回 null。
  Future<RealSenseInfo?> probeCamera() async {
    final cam = camera;
    if (cam is! RealSenseCameraService) return null;
    return cam.probe();
  }

  ScaleService get scale => _scale ??= ScaleService(
    ScaleReader.create(config.scale),
    settings: config.scale,
  );

  /// 儲存設定並重建相機與秤。
  Future<void> apply(HardwareConfig next) async {
    await _storage.saveHardwareConfig(next);
    if (_fixedCamera == null) {
      await _camera?.dispose();
      _camera = null;
    }
    if (_fixedScale == null) _scale = null;
  }

  /// 餐點照片的資料夾 (不存在時建立)。
  Future<Directory> imagesDirectory() async {
    final dir = Directory(p.join((await _documentsDir()).path, 'meal_images'));
    await dir.create(recursive: true);
    return dir;
  }

  Future<String> _newImagePath() async =>
      p.join((await imagesDirectory()).path, '${const Uuid().v4()}.jpg');

  /// 秤讀數的來源:模擬秤是「秤到貨前的假值」→ `dummy`,其餘是秤的真實讀數。
  /// 以實際在用的秤為準 (注入的秤不一定等於存檔的設定)。
  WeightSource get scaleWeightSource => scale.settings.kind == ScaleKind.mock
      ? WeightSource.dummy
      : WeightSource.scale;

  /// 拍照並讀秤 (PDF U3)。使用者取消時回 null。
  ///
  /// 相機 (含 [via] 預覽串流):**先等秤穩定再拍** (逾時沒穩定照樣拍,讀數標成不穩定,
  /// 確認頁會提醒;現場照片不能因為秤晃就拍不了)。RealSense 的彩色 PNG 與原始深度原檔保留,
  /// 只做品質檢查,並把 bridge 的 meta 組成上傳用的 `capture_meta`。
  /// 相機拍了深度但深度或 meta 不能用時丟 `DEPTH_FAILED` (照片一併刪掉),不會回傳沒有深度的結果。
  /// [method] 為 [CaptureMethod.file] 時由使用者選擇圖片檔案 (沒有深度,照舊縮放成 JPEG)。
  /// [frames]:連續取幾幀深度做逐像素中位數。
  Future<CaptureResult?> capture({
    bool readWeight = true,
    CaptureMethod method = CaptureMethod.camera,
    CaptureSource? via,
    int frames = AppConstants.mealDepthFrames,
  }) async {
    final wantWeight = readWeight && scale.enabled;
    final Future<_WeightOutcome> weightFuture;
    if (wantWeight && method == CaptureMethod.camera) {
      // 等秤穩定才按快門;選擇檔案時沒有「快門」,照舊同時進行。
      weightFuture = Future.value(await _readWeightSafely());
    } else {
      weightFuture = wantWeight
          ? _readWeightSafely()
          : Future.value(const _WeightOutcome(null, null));
    }

    final target = await _newImagePath();
    final source = via ?? (method == CaptureMethod.file ? filePicker : camera);
    final RawCapture? raw;
    try {
      raw = await source.capture('$target.raw', frames: frames);
    } on Object {
      // 仍等秤結束,避免裝置握把未釋放。
      await weightFuture;
      rethrow;
    }
    if (raw == null) {
      // 使用者取消:仍等秤結束,避免裝置握把未釋放。
      await weightFuture;
      return null;
    }
    // 快門時間:擷取完成的那一刻,不是之後壓縮、品質檢查或使用者按上傳的時間。
    final capturedAt = DateTime.now();
    final ProcessedCapture processed;
    try {
      if (raw.hasDepth) {
        // RGB-D:彩色 PNG 原檔搬到正式位置,不縮放、不重新編碼。
        final png = p.setExtension(target, '.png');
        await _move(File(raw.imagePath), png);
        processed = await _pipeline.inspect(
          path: png,
          referencePath: config.referenceImagePath,
        );
      } else {
        processed = await _pipeline.process(
          sourcePath: raw.imagePath,
          outputPath: target,
          referencePath: config.referenceImagePath,
        );
      }
    } on Object {
      await _discardDepth(raw);
      for (final f in [raw.imagePath, p.setExtension(target, '.png')]) {
        try {
          await File(f).delete();
        } catch (_) {}
      }
      await weightFuture;
      rethrow;
    }
    final weight = await weightFuture;
    final source0 = scaleWeightSource;
    final depth = await _keepDepth(
      raw,
      processed,
      CaptureMeta.scaleInfo(weight.reading, source0),
    );
    if (raw.hasDepth && depth == null) {
      // 相機有拍深度卻留不下來:不讓沒有深度的照片往下走,請使用者重拍。
      await discardCapture(processed.path);
      throw AppException(
        AppErrorType.localValidation,
        tr('這次拍攝的深度資料不完整,請重拍'),
        code: 'DEPTH_FAILED',
      );
    }
    final drift = PlaneDrift.compare(
      PlaneMarker.parseList(_storage.planeReference),
      depth?.markers,
    );
    Log.i(
      'captured ${processed.path} ${processed.width}x${processed.height} '
      '${processed.quality} depth=${depth?.stats} weight=${weight.reading} '
      'plane=$drift',
    );
    return CaptureResult(
      imagePath: processed.path,
      width: processed.width,
      height: processed.height,
      quality: processed.quality,
      depthPath: depth?.path,
      depthMetaPath: depth?.metaPath,
      depth: depth?.stats,
      cameraSerial: depth?.serial,
      markers: depth?.markers,
      planeDrift: drift,
      weight: weight.reading,
      weightSource: source0,
      weightError: weight.error,
      capturedAt: capturedAt,
    );
  }

  /// 深度圖搬到正式照片旁邊 (`<uuid>_depth.png`),bridge 的 meta 組成上傳用的
  /// `capture_meta` 寫到 `<uuid>_depth.json`。深度圖不改動;這裡只讀一次統計給畫面顯示。
  Future<_KeptDepth?> _keepDepth(
    RawCapture raw,
    ProcessedCapture rgb,
    Map<String, Object?>? scaleInfo,
  ) async {
    final rawDepth = raw.depthPath, rawMeta = raw.depthMetaPath;
    if (rawDepth == null || rawMeta == null) return null;
    final depthPath = RealSenseCameraService.depthPathFor(rgb.path);
    final metaPath = RealSenseCameraService.depthMetaPathFor(rgb.path);
    try {
      final bridge = (jsonDecode(await File(rawMeta).readAsString()) as Map)
          .cast<String, Object?>();
      final meta = CaptureMeta.fromBridge(
        bridge,
        appVersion: AppConfig.appVersion,
        scale: scaleInfo,
      );
      final problem = CaptureMeta.problem(meta);
      if (problem != null) throw FormatException('capture_meta: no $problem');
      final depthMeta = (meta['depth'] as Map).cast<String, Object?>();
      final colorMeta = (meta['color'] as Map).cast<String, Object?>();
      // 照片尺寸必須等於相機回報的彩色解析度,否則內參對不上。
      if (colorMeta['width'] != rgb.width ||
          colorMeta['height'] != rgb.height) {
        throw FormatException(
          'photo ${rgb.width}x${rgb.height} != color '
          '${colorMeta['width']}x${colorMeta['height']}',
        );
      }
      await _move(File(rawDepth), depthPath);
      final stats = await _pipeline.analyzeDepth(
        depthPath,
        unitM: (depthMeta['depth_scale_m'] as num).toDouble(),
      );
      if (stats == null ||
          stats.width != depthMeta['width'] ||
          stats.height != depthMeta['height']) {
        throw FormatException(
          'depth ${stats?.width}x${stats?.height} != meta '
          '${depthMeta['width']}x${depthMeta['height']}',
        );
      }
      await File(metaPath).writeAsString(jsonEncode(meta), flush: true);
      if (rawMeta != metaPath) {
        try {
          await File(rawMeta).delete();
        } catch (_) {}
      }
      return _KeptDepth(
        depthPath,
        metaPath,
        stats,
        (meta['camera'] as Map)['serial'] as String?,
        PlaneMarker.parseList(bridge['markers']),
      );
    } on Object catch (e) {
      // 深度不能用:清掉檔案,由 [capture] 要求重拍。
      Log.e('depth unusable', e);
      await _discardDepth(raw);
      await discardDepthFor(rgb.path);
      return null;
    }
  }

  /// 把這次拍攝的 `capture_meta.scale` 換成 [scaleInfo] (確認頁重新秤重 / 手動輸入後)。
  static Future<void> rewriteScaleInfo(
    String metaPath,
    Map<String, Object?>? scaleInfo,
  ) async {
    final file = File(metaPath);
    try {
      final meta = (jsonDecode(await file.readAsString()) as Map)
          .cast<String, Object?>();
      await file.writeAsString(
        jsonEncode(CaptureMeta.withScale(meta, scaleInfo)),
        flush: true,
      );
    } on Object catch (e) {
      Log.e('capture_meta: cannot update scale', e);
    }
  }

  static Future<void> _move(File from, String to) async {
    await File(to).parent.create(recursive: true);
    try {
      await from.rename(to);
    } on FileSystemException {
      // 跨檔案系統時 rename 會失敗,改用複製。
      await from.copy(to);
      await from.delete();
    }
  }

  Future<void> _discardDepth(RawCapture raw) async {
    for (final path in [raw.depthPath, raw.depthMetaPath]) {
      if (path == null) continue;
      try {
        await File(path).delete();
      } catch (_) {}
    }
  }

  /// 刪掉照片對應的深度圖與 meta (照片本身由呼叫端處理)。
  static Future<void> discardDepthFor(String imagePath) async {
    for (final path in [
      RealSenseCameraService.depthPathFor(imagePath),
      RealSenseCameraService.depthMetaPathFor(imagePath),
    ]) {
      try {
        await File(path).delete();
      } catch (_) {}
    }
  }

  Future<_WeightOutcome> _readWeightSafely() async {
    try {
      return _WeightOutcome(await scale.readStable(), null);
    } on Object catch (e) {
      final msg = e is AppException
          ? e.message
          : tr('秤讀取失敗: {error}', {'error': e});
      Log.i('scale read failed: $e');
      return _WeightOutcome(null, msg);
    }
  }

  /// 單獨重新秤重 (確認畫面的「重新秤重」)。
  Future<WeightReading?> readWeight() {
    if (!scale.enabled) {
      throw AppException(
        AppErrorType.localValidation,
        tr('尚未設定秤,請到硬體設定選擇秤的類型'),
        code: 'SCALE_UNAVAILABLE',
      );
    }
    return scale.readStable();
  }

  /// 即時讀數 (硬體設定頁)。
  Stream<WeightReading> liveWeight() => scale.readings;

  /// 秤歸零 (§5.2):以目前穩定的原始值為新的 offset,存檔並寫校正紀錄。
  /// 呼叫前要先停掉其他讀數 (序列埠同時只能有一個讀者)。
  Future<ScaleCalibration> tareScale() async {
    // 以存檔的設定為準 (剛存的校正值可能比秤服務建立時的設定新)。
    final previous = config.scale.calibration;
    final next = await scale.tare(base: config.scale);
    await apply(config.copyWith(scale: next));
    final cal = next.calibration!;
    await calibrationLog.append(
      CalibrationLogEntry(
        at: cal.taredAt ?? DateTime.now(),
        item: 'tare',
        result: {
          'offset_counts': cal.offsetCounts,
          if (previous != null)
            'change_g': cal.toGrams(previous.offsetCounts).abs(),
        },
      ),
    );
    return cal;
  }

  /// 儲存秤校正精靈的結果 (§5.3 第 6 步) 並寫一筆 `scale` 校正紀錄。
  /// [operator] 是做校正的人 (可不填),只寫進校正紀錄。
  Future<void> saveScaleCalibration(
    ScaleCalibration cal, {
    String operator = '',
  }) async {
    await apply(
      config.copyWith(scale: config.scale.copyWith(calibration: cal)),
    );
    await calibrationLog.append(
      CalibrationLogEntry(
        at: cal.calibratedAt,
        item: 'scale',
        result: {
          'slope_g_per_count': cal.slopeGPerCount,
          'offset_counts': cal.offsetCounts,
          'r2': cal.r2,
          'max_residual_g': cal.maxAbsResidualG,
          'repeatability_std_g': cal.repeatabilityStdG,
          'drift_g': cal.driftG,
          'points': cal.points.length,
        },
        operator: operator.trim(),
      ),
    );
  }

  /// 拍攝「空秤參考照」:秤上不放任何東西,之後用來判斷餐盒是否在畫面。
  Future<String> captureReference() async {
    final dir = Directory(p.join((await _documentsDir()).path, 'reference'));
    await dir.create(recursive: true);
    final target = p.join(dir.path, 'empty_scale.jpg');
    final raw = await camera.capture('$target.raw');
    if (raw == null) {
      throw AppException(AppErrorType.localValidation, tr('已取消拍攝'));
    }
    // 參考照只比對 RGB,深度不需要。
    await _discardDepth(raw);
    final processed = await _pipeline.process(
      sourcePath: raw.imagePath,
      outputPath: target,
    );
    await apply(config.copyWith(referenceImagePath: processed.path));
    return processed.path;
  }

  Future<void> clearReference() async {
    final path = config.referenceImagePath;
    if (path != null) {
      try {
        await File(path).delete();
      } catch (_) {}
    }
    await apply(config.copyWith(clearReference: true));
  }

  /// 測試拍照 (硬體設定頁):不讀秤,回傳處理後的照片與品質報告。
  Future<CaptureResult?> testCapture() => capture(readWeight: false);

  /// 空秤校正 / 每日檢查用的拍攝 (PDF U2、U3):不讀秤、不看品質,一定要有深度。
  Future<CaptureResult> captureForCalibration({required int frames}) async {
    final result = await capture(readWeight: false, frames: frames);
    if (result == null) {
      throw AppException(AppErrorType.localValidation, tr('已取消拍攝'));
    }
    if (!result.hasDepth) {
      await discardCapture(result.imagePath);
      throw AppException(
        AppErrorType.localValidation,
        tr('這個步驟需要 RealSense 相機的深度資料,請到硬體設定把相機來源改成 RealSense'),
        code: 'DEPTH_REQUIRED',
      );
    }
    return result;
  }

  /// 機台開機多久了 (Linux `/proc/uptime`);讀不到 (其他平台) 回 null。
  static Duration? systemUptime() {
    try {
      final text = File('/proc/uptime').readAsStringSync();
      final seconds = double.parse(text.trim().split(RegExp(r'\s+')).first);
      return Duration(milliseconds: (seconds * 1000).round());
    } on Object {
      return null;
    }
  }

  /// 刪掉一次拍攝的照片、深度圖與 meta。
  static Future<void> discardCapture(String imagePath) async {
    try {
      await File(imagePath).delete();
    } catch (_) {}
    await discardDepthFor(imagePath);
  }

  Future<void> dispose() async {
    await _camera?.dispose();
  }
}

class _KeptDepth {
  const _KeptDepth(
    this.path,
    this.metaPath,
    this.stats,
    this.serial,
    this.markers,
  );
  final String path;
  final String metaPath;
  final DepthStats stats;
  final String? serial;
  final List<PlaneMarker>? markers;
}

class _WeightOutcome {
  const _WeightOutcome(this.reading, this.error);
  final WeightReading? reading;
  final String? error;
}
