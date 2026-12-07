import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 本機校正紀錄的一筆 (§6)。
class CalibrationLogEntry {
  const CalibrationLogEntry({
    required this.at,
    required this.item,
    this.cameraSerial = '',
    this.result = const {},
    this.operator = '',
  });

  final DateTime at;

  /// `health_check`、`on_chip`、`focal_length`、`tare`、`rgb_intrinsics`、
  /// `scale`、`world_calibration`、`daily_check`。
  final String item;
  final String cameraSerial;
  final Map<String, Object?> result;
  final String operator;

  Map<String, Object?> toJson() => {
    'at': CalibrationLog.isoWithOffset(at),
    'item': item,
    'camera_serial': cameraSerial,
    'result': result,
    'operator': operator,
  };

  static CalibrationLogEntry? tryParse(Object? json) {
    if (json is! Map) return null;
    final at = DateTime.tryParse(json['at'] as String? ?? '');
    final item = json['item'];
    if (at == null || item is! String) return null;
    final result = json['result'];
    return CalibrationLogEntry(
      at: at,
      item: item,
      cameraSerial: json['camera_serial'] as String? ?? '',
      result: result is Map ? result.cast<String, Object?>() : const {},
      operator: json['operator'] as String? ?? '',
    );
  }
}

/// `~/.config/spoonfull/calibration_log.jsonl`:一行一筆,App 與 realsense_tool 共用 (§6)。
class CalibrationLog {
  /// [path] 預設為 [defaultPath];測試請指定暫存目錄。
  CalibrationLog({String? path}) : path = path ?? defaultPath();

  final String path;

  /// `$XDG_CONFIG_HOME/spoonfull/calibration_log.jsonl`,
  /// 沒設 XDG_CONFIG_HOME 時用 `$HOME/.config/spoonfull/…`。
  static String defaultPath([Map<String, String>? environment]) {
    final env = environment ?? Platform.environment;
    final xdg = env['XDG_CONFIG_HOME'];
    final base = xdg != null && xdg.isNotEmpty
        ? xdg
        : p.join(env['HOME'] ?? env['USERPROFILE'] ?? '.', '.config');
    return p.join(base, 'spoonfull', 'calibration_log.jsonl');
  }

  /// 本地時間加時區,例如 `2026-11-16T10:02:11+08:00`。
  static String isoWithOffset(DateTime t) {
    final local = t.toLocal();
    final offset = local.timeZoneOffset;
    final sign = offset.isNegative ? '-' : '+';
    final abs = offset.abs();
    String two(int v) => v.toString().padLeft(2, '0');
    final base = local.toIso8601String().split('.').first;
    return '$base$sign${two(abs.inHours)}:${two(abs.inMinutes % 60)}';
  }

  /// 附加一筆。用同步 I/O:只寫一行,且在 widget 測試的 FakeAsync 裡也會完成。
  Future<void> append(CalibrationLogEntry entry) async {
    final file = File(path);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(
      '${jsonEncode(entry.toJson())}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  /// 全部紀錄,最新在上;壞掉的行略過。
  Future<List<CalibrationLogEntry>> entries() async {
    final file = File(path);
    if (!file.existsSync()) return const [];
    final out = <CalibrationLogEntry>[];
    for (final line in file.readAsLinesSync()) {
      if (line.trim().isEmpty) continue;
      try {
        final e = CalibrationLogEntry.tryParse(jsonDecode(line));
        if (e != null) out.add(e);
      } on FormatException {
        continue;
      }
    }
    out.sort((a, b) => b.at.compareTo(a.at));
    return out;
  }
}
