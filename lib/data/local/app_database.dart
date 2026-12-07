import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../core/utils/logger.dart';

/// SQLite 快取與離線佇列 (規格 3.1.3 ~ 3.1.6)。
class AppDatabase {
  AppDatabase._(this.db);

  final Database db;

  /// v2:meal_records 新增 weight_g / weight_source / edge_result (ARCHITECTURE.md §6.4)。
  /// v3:meals 新增 assigned_patient_ids;meal_records 新增 server_flags
  /// (server 回的 bed_mismatch / assignment_mismatch)。
  /// v4:meal_records 新增 depth_path / depth_meta_path (RealSense 深度圖)。
  /// v5:meal_records 新增 note_tags / note (照服員備註,實驗流程 6-4.7)。
  /// v6:新增 missing_after_marks (「缺餐後」標記,只存在本機)。
  static const int _version = 6;

  /// Jetson / Raspberry Pi (Linux) 與其他桌面平台透過 FFI 使用 SQLite。
  static bool _factoryReady = false;

  static void initFactory() {
    if (_factoryReady) return;
    _factoryReady = true;
    if (!kIsWeb &&
        (Platform.isLinux || Platform.isWindows || Platform.isMacOS)) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }
  }

  static const fileName = 'spoonfull.db';

  /// 資料庫檔的位置。
  ///
  /// 桌面平台 (Linux 機台) 放在使用者的 App 資料夾 (`~/.local/share/<app id>/`,
  /// 和 token、log 同一處)。sqflite FFI 預設的位置是「執行時的工作目錄」底下的
  /// `.dart_tool/sqflite_common_ffi/databases/`,也就是安裝資料夾裡面:重新安裝會把
  /// 拍攝紀錄和還沒上傳的佇列一起換掉,從不同資料夾啟動還會各用各的資料庫。
  ///
  /// 新位置還沒有檔案、舊位置有 → 先把舊的複製過來 (舊檔留著不刪)。複製失敗就繼續用舊位置,
  /// 不讓 App 因此開不起來或看起來資料不見。
  static Future<String> defaultPath({
    Future<Directory> Function()? supportDirectory,
    String? legacyPath,
  }) async {
    initFactory();
    final legacy = legacyPath ?? p.join(await getDatabasesPath(), fileName);
    if (kIsWeb ||
        !(Platform.isLinux || Platform.isWindows || Platform.isMacOS)) {
      return legacy;
    }
    try {
      final dir = await (supportDirectory ?? getApplicationSupportDirectory)();
      await dir.create(recursive: true);
      final target = p.join(dir.path, fileName);
      if (!File(target).existsSync() && File(legacy).existsSync()) {
        // SQLite 的附屬檔 (還沒併回主檔的寫入) 先複製,主檔最後才出現在新位置。
        for (final suffix in const ['-wal', '-shm', '-journal']) {
          final side = File('$legacy$suffix');
          if (side.existsSync()) await side.copy('$target$suffix');
        }
        await File(legacy).copy('$target.tmp');
        await File('$target.tmp').rename(target);
        Log.i('database moved from $legacy to $target');
      }
      return target;
    } on Object catch (e) {
      Log.e('database: cannot use the app data folder, staying at $legacy', e);
      return legacy;
    }
  }

  static Future<AppDatabase> open({String? path}) async {
    initFactory();
    final dbPath = path ?? await defaultPath();
    final db = await openDatabase(
      dbPath,
      version: _version,
      onCreate: (db, _) => _create(db),
      onUpgrade: _upgrade,
    );
    return AppDatabase._(db);
  }

  /// 測試可傳入 `databaseFactoryFfiNoIsolate`,讓查詢在同一 isolate 同步完成。
  static Future<AppDatabase> openInMemory({DatabaseFactory? factory}) async {
    initFactory();
    final db = await (factory ?? databaseFactory).openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: _version,
        onCreate: (db, _) => _create(db),
        onUpgrade: _upgrade,
      ),
    );
    return AppDatabase._(db);
  }

  static Future<void> _upgrade(Database db, int from, int to) async {
    if (from < 2) {
      await db.execute('ALTER TABLE meal_records ADD COLUMN weight_g REAL');
      await db.execute(
        "ALTER TABLE meal_records ADD COLUMN weight_source TEXT NOT NULL DEFAULT 'none'",
      );
      await db.execute('ALTER TABLE meal_records ADD COLUMN edge_result TEXT');
    }
    if (from < 3) {
      await db.execute(
        'ALTER TABLE meals ADD COLUMN assigned_patient_ids TEXT',
      );
      await db.execute('ALTER TABLE meal_records ADD COLUMN server_flags TEXT');
    }
    if (from < 4) {
      // RealSense 深度圖 (RGB-D)
      await db.execute('ALTER TABLE meal_records ADD COLUMN depth_path TEXT');
      await db.execute(
        'ALTER TABLE meal_records ADD COLUMN depth_meta_path TEXT',
      );
    }
    if (from < 5) {
      // 照服員備註:勾選項目 (代碼以逗號相連) 與自由文字
      await db.execute('ALTER TABLE meal_records ADD COLUMN note_tags TEXT');
      await db.execute('ALTER TABLE meal_records ADD COLUMN note TEXT');
    }
    if (from < 6) {
      for (final sql in _missingAfterMarksSql) {
        await db.execute(sql);
      }
    }
  }

  /// 「缺餐後」標記:一餐 (住民 + 膳食 + 時段 + 機台日期) 一筆。
  static const _missingAfterMarksSql = [
    '''
        CREATE TABLE missing_after_marks (
          bed_id TEXT NOT NULL,
          patient_id TEXT NOT NULL,
          meal_id TEXT NOT NULL,
          meal_time_slot TEXT NOT NULL,
          local_date TEXT NOT NULL,
          created_at INTEGER NOT NULL,
          PRIMARY KEY (patient_id, meal_id, meal_time_slot, local_date)
        )''',
    'CREATE INDEX idx_missing_after_bed ON missing_after_marks (bed_id, local_date)',
  ];

  static Future<void> _create(Database db) async {
    final batch = db.batch()
      ..execute('''
        CREATE TABLE rooms (
          place_id TEXT NOT NULL,
          room_id TEXT NOT NULL,
          room_name TEXT NOT NULL,
          beds_count INTEGER NOT NULL,
          last_updated INTEGER NOT NULL,
          PRIMARY KEY (place_id, room_id)
        )''')
      ..execute('''
        CREATE TABLE beds (
          place_id TEXT NOT NULL,
          room_id TEXT NOT NULL,
          bed_id TEXT NOT NULL,
          bed_name TEXT NOT NULL,
          patient_id TEXT,
          patient_name TEXT,
          patient_age INTEGER,
          last_updated INTEGER NOT NULL,
          PRIMARY KEY (place_id, bed_id)
        )''')
      ..execute('CREATE INDEX idx_beds_room ON beds (place_id, room_id)')
      ..execute('''
        CREATE TABLE meals (
          place_id TEXT NOT NULL,
          meal_id TEXT NOT NULL,
          meal_name TEXT NOT NULL,
          meal_type TEXT NOT NULL,
          meal_time_slot TEXT,
          assigned_patient_ids TEXT,
          last_updated INTEGER NOT NULL,
          PRIMARY KEY (place_id, meal_id)
        )''')
      ..execute('''
        CREATE TABLE time_slots (
          place_id TEXT NOT NULL,
          time_slot_id TEXT NOT NULL,
          time_slot_name TEXT NOT NULL,
          start_time TEXT NOT NULL,
          end_time TEXT NOT NULL,
          sort_order INTEGER NOT NULL,
          PRIMARY KEY (place_id, time_slot_id)
        )''')
      ..execute('''
        CREATE TABLE meal_records (
          local_id TEXT PRIMARY KEY,
          record_id TEXT,
          bed_id TEXT NOT NULL,
          patient_id TEXT NOT NULL,
          meal_id TEXT NOT NULL,
          meal_time_slot TEXT NOT NULL,
          before_after TEXT NOT NULL,
          image_path TEXT NOT NULL,
          depth_path TEXT,
          depth_meta_path TEXT,
          capture_time INTEGER NOT NULL,
          weight_g REAL,
          weight_source TEXT NOT NULL DEFAULT 'none',
          edge_result TEXT,
          server_flags TEXT,
          note_tags TEXT,
          note TEXT,
          ai_status TEXT NOT NULL,
          ai_result TEXT,
          sync_status TEXT NOT NULL,
          sync_attempts INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          error_message TEXT
        )''')
      ..execute(
        'CREATE INDEX idx_records_bed ON meal_records (bed_id, capture_time)',
      )
      ..execute('''
        CREATE TABLE offline_queue (
          queue_id TEXT PRIMARY KEY,
          operation_type TEXT NOT NULL,
          endpoint TEXT NOT NULL,
          request_data TEXT NOT NULL,
          file_path TEXT,
          status TEXT NOT NULL,
          attempts INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          error_message TEXT,
          next_attempt_at INTEGER NOT NULL DEFAULT 0
        )''');
    for (final sql in _missingAfterMarksSql) {
      batch.execute(sql);
    }
    await batch.commit(noResult: true);
  }

  Future<void> close() => db.close();
}
