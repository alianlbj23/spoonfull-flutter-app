import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:spoonfull_flutter_app/data/local/app_database.dart';

void main() {
  late Directory tmp;
  late Directory support;
  late String legacy;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('spoonfull_dbpath');
    support = Directory(p.join(tmp.path, 'support'));
    legacy = p.join(tmp.path, 'install', '.dart_tool', 'spoonfull.db');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<String> resolve() => AppDatabase.defaultPath(
    supportDirectory: () async => support,
    legacyPath: legacy,
  );

  test('fresh install uses the app data folder', () async {
    final path = await resolve();
    expect(path, p.join(support.path, 'spoonfull.db'));
    expect(File(path).existsSync(), isFalse);
    expect(support.existsSync(), isTrue);
  });

  test('a database in the install folder is copied over once and kept', () async {
    File(legacy)
      ..createSync(recursive: true)
      ..writeAsStringSync('old data');
    File('$legacy-wal').writeAsStringSync('pending writes');

    final path = await resolve();
    expect(File(path).readAsStringSync(), 'old data');
    expect(File('$path-wal').readAsStringSync(), 'pending writes');
    expect(File('$path.tmp').existsSync(), isFalse);
    // 舊檔不刪。
    expect(File(legacy).readAsStringSync(), 'old data');

    // 之後以新位置為準,不再被舊檔蓋掉。
    File(path).writeAsStringSync('new data');
    expect(await resolve(), path);
    expect(File(path).readAsStringSync(), 'new data');
  });

  test('falls back to the old location when the data folder is unusable', () async {
    File(legacy)
      ..createSync(recursive: true)
      ..writeAsStringSync('old data');
    final path = await AppDatabase.defaultPath(
      supportDirectory: () async => throw const FileSystemException('no'),
      legacyPath: legacy,
    );
    expect(path, legacy);
  });

  test('a real database survives the move', () async {
    final first = await AppDatabase.open(path: legacy);
    await first.db.insert('time_slots', {
      'place_id': 'demo',
      'time_slot_id': 'lunch',
      'time_slot_name': '午餐',
      'start_time': '11:30',
      'end_time': '13:30',
      'sort_order': 0,
    });
    await first.db.close();

    final moved = await AppDatabase.open(path: await resolve());
    final rows = await moved.db.query('time_slots');
    expect(rows.single['time_slot_id'], 'lunch');
    await moved.db.close();
  });
}
