import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../../config/app_constants.dart';
import '../../core/errors/app_exception.dart';
import '../../core/utils/logger.dart';
import '../../data/models/hardware_config.dart';
import '../../data/models/scale_calibration.dart';
import '../../data/models/weight_reading.dart';
import '../../l10n/l10n.dart';
import 'scale_calibration.dart';

/// 秤的資料來源:每次呼叫 [readings] 開啟裝置並持續輸出讀數,取消訂閱時關閉。
abstract class ScaleReader {
  const ScaleReader();

  Stream<WeightReading> readings();

  String get description;

  /// 能提供原始 counts ([rawCounts]),也就是能做秤校正。
  bool get supportsRawCounts => false;

  /// 原始 counts 串流 (秤校正精靈與歸零用);不支援的秤丟錯誤。
  Stream<double> rawCounts() => Stream.error(
    AppException(
      AppErrorType.localValidation,
      tr('這種秤沒有原始讀數,不能做秤校正'),
      code: 'SCALE_NO_RAW',
    ),
  );

  static ScaleReader create(ScaleSettings s) => switch (s.kind) {
    ScaleKind.none => const NoScaleReader(),
    ScaleKind.hid => HidScaleReader(s.device),
    ScaleKind.serial => LineScaleReader.serial(
      s.device,
      baudRate: s.baudRate,
      calibration: s.calibration,
    ),
    ScaleKind.tcp => LineScaleReader.tcp(
      s.host,
      s.port,
      calibration: s.calibration,
    ),
    ScaleKind.mock => MockScaleReader(grams: s.mockWeightG),
  };
}

class NoScaleReader extends ScaleReader {
  const NoScaleReader();

  @override
  Stream<WeightReading> readings() => const Stream.empty();

  @override
  String get description => tr('未設定秤');
}

/// 模擬秤:先給幾筆晃動的讀數,再穩定在 [grams]。
class MockScaleReader extends ScaleReader {
  const MockScaleReader({
    this.grams = 420,
    this.interval = const Duration(milliseconds: 120),
    this.unstableReadings = 3,
  });

  final double grams;
  final Duration interval;
  final int unstableReadings;

  @override
  String get description => tr('模擬秤 ({g} g)', {'g': grams.toStringAsFixed(0)});

  @override
  Stream<WeightReading> readings() async* {
    final rnd = math.Random();
    var i = 0;
    while (true) {
      await Future<void>.delayed(interval);
      final jitter = i < unstableReadings ? (rnd.nextDouble() - 0.5) * 40 : 0.0;
      yield WeightReading(
        grams: grams + jitter,
        stable: i >= unstableReadings,
        at: DateTime.now(),
      );
      i++;
    }
  }
}

/// USB HID 秤 (USB HID Point of Sale Usage Tables,usage page 0x8D)。
///
/// 從 `/dev/hidrawN` 讀取,每筆報告 6 bytes:
/// `[report_id(3), status, unit, exponent(int8), weight_lo, weight_hi]`,
/// 部分裝置不帶 report_id (5 bytes)。需要 udev 規則開放 hidraw 權限,見 deploy/。
class HidScaleReader extends ScaleReader {
  const HidScaleReader(this.devicePath);

  final String devicePath;

  @override
  String get description => tr('USB HID 秤 {path}', {'path': devicePath});

  @override
  Stream<WeightReading> readings() async* {
    final file = File(devicePath);
    if (!await file.exists()) {
      throw AppException(
        AppErrorType.localValidation,
        tr('找不到秤 ({path}),請確認 USB 已接上', {'path': devicePath}),
        code: 'SCALE_UNAVAILABLE',
      );
    }
    await for (final chunk in file.openRead()) {
      for (final report in splitReports(chunk)) {
        final r = parseReport(report);
        if (r != null) yield r;
      }
    }
  }

  /// hidraw 一次 read 通常剛好一筆報告;保險起見把連在一起的多筆拆開。
  static Iterable<List<int>> splitReports(List<int> chunk) sync* {
    if (chunk.length == 5 || chunk.length == 6) {
      yield chunk;
      return;
    }
    final size = chunk.length % 6 == 0 ? 6 : (chunk.length % 5 == 0 ? 5 : 0);
    if (size == 0) {
      yield chunk;
      return;
    }
    for (var i = 0; i + size <= chunk.length; i += size) {
      yield chunk.sublist(i, i + size);
    }
  }

  /// 解析一筆報告,換算成公克。狀態碼:1 故障、2 歸零穩定、3 移動中、4 穩定、
  /// 5 低於零、6 超重、7/8 需校正。
  static WeightReading? parseReport(List<int> bytes) {
    List<int> b;
    if (bytes.length >= 6 && (bytes[0] == 3 || bytes[0] == 4)) {
      b = bytes.sublist(1, 6);
    } else if (bytes.length == 5) {
      b = bytes;
    } else if (bytes.length >= 6) {
      b = bytes.sublist(1, 6);
    } else {
      return null;
    }
    final status = b[0];
    final unit = b[1];
    var exp = b[2];
    if (exp > 127) exp -= 256;
    final raw = b[3] | (b[4] << 8);
    final value = raw * math.pow(10, exp).toDouble();
    final grams = toGrams(value, unit);
    if (grams == null) return null;
    final stable = status == 4 || status == 2;
    final valid = status == 2 || status == 3 || status == 4 || status == 5;
    if (!valid) return null;
    return WeightReading(
      grams: status == 5 ? -grams : grams,
      stable: stable,
      at: DateTime.now(),
      raw: bytes.map((v) => v.toRadixString(16).padLeft(2, '0')).join(' '),
    );
  }

  /// HID 單位碼 → 公克倍率。
  static double? toGrams(double value, int unit) => switch (unit) {
    1 => value / 1000, // mg
    2 => value, // g
    3 => value * 1000, // kg
    4 => value * 0.2, // carat
    5 => value * 37.799, // tael
    6 => value * 0.06479891, // grain
    7 => value * 1.55517384, // pennyweight
    8 => value * 1e6, // metric ton
    9 => value * 907184.74, // avoir ton
    10 => value * 31.1034768, // troy oz
    11 => value * 28.349523125, // oz
    12 => value * 453.59237, // lb
    _ => null,
  };
}

/// 文字行協定:序列埠秤、HX711 + 微控制器 (USB 序列埠),或 deploy/spoonfull.py hx711-bridge 的 TCP 輸出。
///
/// 每行一個數值,例如 `ST,GS,  123.4 g`、`0.1234 kg`、`123.4`、`US,GS, 120.1 g`。
/// `ST` 視為穩定、`US` 視為不穩定;沒有單位時當公克。
///
/// ESP32 + HX711 韌體 (§5.1) 每行 `RAW,<int32 counts>`,`T` 指令回 `OK,TARE`。
/// 設定有 [calibration] 時,每行的數值一律視為原始 counts,
/// 以 `g = (counts − offset) × slope` 換算 (§5.2);沒有校正時維持舊行為。
class LineScaleReader extends ScaleReader {
  const LineScaleReader.serial(
    this.devicePath, {
    this.baudRate = 9600,
    this.calibration,
  }) : host = null,
       port = 0;

  const LineScaleReader.tcp(this.host, this.port, {this.calibration})
    : devicePath = null,
      baudRate = 0;

  final String? devicePath;
  final int baudRate;
  final String? host;
  final int port;
  final ScaleCalibration? calibration;

  bool get isTcp => host != null;

  @override
  String get description {
    if (isTcp) {
      return calibration == null
          ? 'HX711 bridge $host:$port'
          : tr('HX711 bridge {host}:{port} (已校正)', {
              'host': host,
              'port': port,
            });
    }
    final args = {'path': devicePath, 'baud': baudRate};
    return calibration == null
        ? tr('序列埠 {path} @ {baud}', args)
        : tr('序列埠 {path} @ {baud} (已校正)', args);
  }

  @override
  bool get supportsRawCounts => true;

  @override
  Stream<WeightReading> readings() async* {
    await for (final line in lines()) {
      final r = parseLine(line, calibration: calibration);
      if (r != null) yield r;
    }
  }

  @override
  Stream<double> rawCounts() async* {
    await for (final line in lines()) {
      final c = parseRaw(line);
      if (c != null) yield c;
    }
  }

  /// 開啟序列埠 / TCP 連線,逐行輸出;取消訂閱時關閉。
  Stream<String> lines() async* {
    final Stream<List<int>> bytes;
    Socket? socket;
    if (isTcp) {
      try {
        socket = await Socket.connect(
          host!,
          port,
          timeout: const Duration(seconds: 3),
        );
      } on Object catch (e) {
        throw AppException(
          AppErrorType.localValidation,
          tr('無法連線到秤的服務 ({host}:{port}): {error}', {
            'host': host,
            'port': port,
            'error': e,
          }),
          code: 'SCALE_UNAVAILABLE',
        );
      }
      // Socket 是 Stream<Uint8List>,直接 transform(Utf8Decoder) 會在執行期型別錯誤。
      bytes = socket.cast<List<int>>();
    } else {
      final file = File(devicePath!);
      if (!await file.exists()) {
        throw AppException(
          AppErrorType.localValidation,
          tr('找不到秤 ({path}),請確認 USB 已接上', {'path': devicePath}),
          code: 'SCALE_UNAVAILABLE',
        );
      }
      await configureSerial(devicePath!, baudRate);
      bytes = file.openRead();
    }
    try {
      await for (final line
          in bytes
              .transform(const Utf8Decoder(allowMalformed: true))
              .transform(const LineSplitter())) {
        yield line;
      }
    } finally {
      // 訂閱取消 (讀到穩定值) 時關閉連線,不留下開著的 socket。
      socket?.destroy();
    }
  }

  /// 以 `stty` 設定 raw 模式與鮑率 (沒有 stty 時略過,靠裝置預設)。
  static Future<void> configureSerial(String device, int baud) async {
    if (!Platform.isLinux) return;
    try {
      final r = await Process.run('stty', [
        '-F',
        device,
        '$baud',
        'raw',
        '-echo',
        '-echoe',
        '-echok',
        '-hupcl',
        'cs8',
        '-cstopb',
        '-parenb',
      ]);
      if (r.exitCode != 0) Log.i('stty failed: ${r.stderr}');
    } catch (e) {
      Log.i('stty unavailable: $e');
    }
  }

  // 數字前面不能緊接英數字:`ERR,HX711 not ready` 的 711 不是重量。
  static final _number = RegExp(r'(?<![A-Za-z0-9.])[-+]?\d+(?:\.\d+)?');
  static final _unit = RegExp(r'(kg|lb|oz|g)\b', caseSensitive: false);
  static final _separator = RegExp(r'[,;\s]+');

  static final _rawLine = RegExp(r'^RAW\s*[,;:\s]\s*([-+]?\d+(?:\.\d+)?)\s*$');

  /// 不是讀數的行:空行、`ERR,...` 錯誤、`OK,...` 指令回覆。
  static bool _isNotReading(String upper) =>
      upper.isEmpty || upper.startsWith('ERR') || upper.startsWith('OK');

  /// 解析一行的原始數值 (counts):`RAW,<int>` 或任何帶數字的讀數行 (忽略單位);
  /// 不是讀數的行回 null。
  static double? parseRaw(String line) {
    final text = line.trim();
    final upper = text.toUpperCase();
    if (_isNotReading(upper)) return null;
    if (upper.startsWith('RAW')) {
      final m = _rawLine.firstMatch(upper);
      return m == null ? null : double.tryParse(m.group(1)!);
    }
    final m = _number.firstMatch(text);
    return m == null ? null : double.tryParse(m.group(0)!);
  }

  static bool _flaggedStable(String upper) {
    // 只有秤明確說 ST 才算穩定;純數字協定沒有旗標,交給連續讀數判斷。
    // 以欄位比對,UNSTABLE 這類字串不會被當成 ST。
    final fields = upper.split(_separator);
    return fields.contains('ST') && !fields.contains('US');
  }

  /// 解析一行輸出;不是重量的行 (空行、`ERR,...` 錯誤、`OK,...` 回覆) 回傳 null。
  /// 有 [calibration] 時數值是原始 counts,換算成公克。
  static WeightReading? parseLine(
    String line, {
    ScaleCalibration? calibration,
  }) {
    final text = line.trim();
    final upper = text.toUpperCase();
    if (_isNotReading(upper)) return null;
    if (calibration != null) {
      final counts = parseRaw(text);
      if (counts == null) return null;
      return WeightReading(
        grams: calibration.toGrams(counts),
        stable: _flaggedStable(upper),
        at: DateTime.now(),
        raw: text,
      );
    }
    final m = _number.firstMatch(text);
    if (m == null) return null;
    final value = double.tryParse(m.group(0)!);
    if (value == null) return null;
    final unit = _unit
        .firstMatch(text.substring(m.end))
        ?.group(1)
        ?.toLowerCase();
    final grams = switch (unit) {
      'kg' => value * 1000,
      'lb' => value * 453.59237,
      'oz' => value * 28.349523125,
      _ => value,
    };
    return WeightReading(
      grams: grams,
      stable: _flaggedStable(upper),
      at: DateTime.now(),
      raw: text,
    );
  }
}

/// 秤重服務:提供即時讀數與「等到穩定再取值」。
class ScaleService {
  ScaleService(this.reader, {required this.settings});

  final ScaleReader reader;
  final ScaleSettings settings;

  bool get enabled => settings.enabled;

  /// 即時讀數 (硬體設定頁顯示用)。
  Stream<WeightReading> get readings => reader.readings();

  /// 等待穩定讀數:連續 [window] 筆落在 [toleranceG] 內,或秤連續回報穩定。
  /// 逾時回傳最後一筆 (標記為不穩定);完全沒有讀數時回 null。
  Future<WeightReading?> readStable({
    Duration timeout = AppConstants.scaleStableTimeout,
    int window = AppConstants.scaleStableWindow,
    double toleranceG = AppConstants.scaleStableToleranceG,
  }) async {
    if (!enabled) return null;
    final completer = Completer<WeightReading?>();
    final recent = <WeightReading>[];
    WeightReading? last;
    var deviceStable = 0;
    late final StreamSubscription<WeightReading> sub;
    final timer = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.complete(_withSpread(last, recent)?.copyWith(stable: false));
      }
    });

    void finish(WeightReading r) {
      if (completer.isCompleted) return;
      completer.complete(r);
    }

    sub = reader.readings().listen(
      (r) {
        last = r;
        recent.add(r);
        if (recent.length > window) recent.removeAt(0);
        deviceStable = r.stable ? deviceStable + 1 : 0;
        final stable = detectStable(
          recent,
          window: window,
          toleranceG: toleranceG,
        );
        if (stable != null) {
          finish(stable);
        } else if (deviceStable >= 3) {
          finish(_withSpread(r, recent)!.copyWith(stable: true));
        }
      },
      onError: (Object e) {
        if (!completer.isCompleted) completer.completeError(e);
      },
      onDone: () {
        if (!completer.isCompleted) {
          completer.complete(_withSpread(last, recent));
        }
      },
    );
    try {
      return await completer.future;
    } finally {
      timer.cancel();
      await cancelReading(sub);
    }
  }

  /// 取消讀數訂閱,但不無限等待:hidraw / 序列埠沒有資料時,底層的 read 會一直
  /// 卡住,cancel 也跟著不返回,拍照的進度對話框就永遠關不掉。
  static Future<void> cancelReading(StreamSubscription<WeightReading> sub) =>
      sub.cancel().timeout(
        const Duration(seconds: 1),
        onTimeout: () => Log.i('scale: device did not release in time'),
      );

  /// 把 [recent] 這段讀數的筆數與標準差掛到 [r] 上 (`capture_meta.scale`)。
  static WeightReading? _withSpread(
    WeightReading? r,
    List<WeightReading> recent,
  ) {
    if (r == null || recent.isEmpty) return r;
    return r.copyWith(samples: recent.length, stdG: stdOf(recent));
  }

  /// 母體標準差 (g)。
  static double stdOf(List<WeightReading> readings) {
    if (readings.isEmpty) return 0;
    final mean =
        readings.fold<double>(0, (s, r) => s + r.grams) / readings.length;
    final variance =
        readings.fold<double>(
          0,
          (s, r) => s + (r.grams - mean) * (r.grams - mean),
        ) /
        readings.length;
    return math.sqrt(variance);
  }

  /// 純函式:最近 [window] 筆的最大最小差 ≤ [toleranceG] → 回傳平均值 (穩定)。
  static WeightReading? detectStable(
    List<WeightReading> recent, {
    required int window,
    required double toleranceG,
  }) {
    if (recent.length < window) return null;
    final tail = recent.sublist(recent.length - window);
    var min = double.infinity, max = double.negativeInfinity, sum = 0.0;
    for (final r in tail) {
      min = math.min(min, r.grams);
      max = math.max(max, r.grams);
      sum += r.grams;
    }
    if (max - min > toleranceG) return null;
    return WeightReading(
      grams: sum / tail.length,
      stable: true,
      at: tail.last.at ?? DateTime.now(),
      raw: tail.last.raw,
      samples: tail.length,
      stdG: stdOf(tail),
    );
  }
}

/// 秤校正與歸零 (§5.2、§5.3):原始 counts 串流、等原始值穩定、歸零。
extension ScaleCalibrationOps on ScaleService {
  /// 能做秤校正 (序列埠 / TCP 且讀取器提供原始值)。
  bool get supportsCalibration =>
      settings.supportsCalibration && reader.supportsRawCounts;

  /// 原始 counts 串流。序列埠同時只能有一個讀者:精靈開一條、重複用
  /// [ScaleCalibrationOps.waitStableCounts],不要另外呼叫 [readStableRaw]。
  Stream<double> rawCounts() => reader.rawCounts();

  /// 把公克的穩定容許範圍換成 counts:有校正用校正斜率,沒有用約略斜率。
  double countsTolerance(double toleranceG) =>
      toleranceG /
      (settings.calibration?.slopeGPerCount ??
              ScaleCalibrationMath.provisionalSlopeGPerCount)
          .abs();

  /// 開一條原始值串流,等到穩定 (見 [waitStableCounts]) 就關閉。
  Future<double?> readStableRaw({
    Duration timeout = AppConstants.scaleStableTimeout,
    int window = AppConstants.scaleStableWindow,
    double toleranceG = AppConstants.scaleStableToleranceG,
  }) => waitStableCounts(
    rawCounts(),
    timeout: timeout,
    window: window,
    toleranceCounts: countsTolerance(toleranceG),
  );

  /// 等待 [counts] 連續 [window] 筆落在 [toleranceCounts] 內 → 回傳平均;
  /// 逾時或串流結束仍不穩定回 null。只計訂閱之後的新讀數。
  static Future<double?> waitStableCounts(
    Stream<double> counts, {
    Duration timeout = AppConstants.scaleStableTimeout,
    int window = AppConstants.scaleStableWindow,
    required double toleranceCounts,
  }) async {
    final completer = Completer<double?>();
    final recent = <double>[];
    final timer = Timer(timeout, () {
      if (!completer.isCompleted) completer.complete(null);
    });
    final sub = counts.listen(
      (c) {
        recent.add(c);
        if (recent.length > window) recent.removeAt(0);
        final mean = ScaleCalibrationMath.stableMean(
          recent,
          window: window,
          tolerance: toleranceCounts,
        );
        if (mean != null && !completer.isCompleted) completer.complete(mean);
      },
      onError: (Object e) {
        if (!completer.isCompleted) completer.completeError(e);
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete(null);
      },
    );
    try {
      return await completer.future;
    } finally {
      timer.cancel();
      await releaseReading(sub);
    }
  }

  /// 同 [cancelReading],給任意型別的讀數訂閱用。
  static Future<void> releaseReading(StreamSubscription<Object?> sub) =>
      sub.cancel().timeout(
        const Duration(seconds: 1),
        onTimeout: () => Log.i('scale: device did not release in time'),
      );

  /// 歸零 (§5.2 每天開機):讀穩定的原始值當新的 offset,斜率不變。
  /// 回傳更新後的設定,由呼叫端存檔 ([HardwareService.tareScale])。
  /// [base] 是要更新的設定 (預設為這個服務建立時的設定;存檔可能已經比它新)。
  ///
  /// 韌體雖然支援 `T` 指令,但這裡不送:韌體只輸出原始值,歸零完全在 App 端,
  /// 送了反而可能讓韌體自己扣掉皮重,原始值就跟校正對不起來。
  Future<ScaleSettings> tare({ScaleSettings? base, DateTime? now}) async {
    final current = base ?? settings;
    final cal = current.calibration;
    if (cal == null || !current.supportsCalibration) {
      throw AppException(
        AppErrorType.localValidation,
        tr('秤尚未校正,請先在硬體設定做「秤校正」'),
        code: 'SCALE_NOT_CALIBRATED',
      );
    }
    final zero = await waitStableCounts(
      rawCounts(),
      toleranceCounts:
          AppConstants.scaleStableToleranceG / cal.slopeGPerCount.abs(),
    );
    if (zero == null) {
      throw AppException(
        AppErrorType.localValidation,
        tr('秤的讀數不穩定,請清空秤盤、不要碰觸後再按歸零'),
        code: 'SCALE_UNSTABLE',
      );
    }
    return current.copyWith(
      calibration: cal.copyWith(
        offsetCounts: zero,
        taredAt: now ?? DateTime.now(),
      ),
    );
  }
}
