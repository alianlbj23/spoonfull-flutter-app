import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/core/errors/app_exception.dart';
import 'package:spoonfull_flutter_app/core/utils/time_utils.dart';
import 'package:spoonfull_flutter_app/data/local/app_database.dart';
import 'package:spoonfull_flutter_app/data/local/preferences_storage.dart';
import 'package:spoonfull_flutter_app/data/local/secure_token_storage.dart';
import 'package:spoonfull_flutter_app/data/models/local_meal_record.dart';
import 'package:spoonfull_flutter_app/data/models/missing_after_mark.dart';
import 'package:spoonfull_flutter_app/services/local_storage_service.dart';
import 'package:spoonfull_flutter_app/state/record_state.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/test_services.dart';

final _day = DateTime(2026, 11, 16, 12);

LocalMealRecord _record({
  String id = 'r1',
  MealPhase phase = MealPhase.before,
  String patientId = 'P1',
  String mealId = 'M1',
  String slot = 'T1',
  DateTime? at,
}) {
  final t = toUnix(at ?? _day);
  return LocalMealRecord(
    localId: id,
    bedId: 'B1',
    patientId: patientId,
    mealId: mealId,
    mealTimeSlot: slot,
    beforeAfter: phase,
    imagePath: '/tmp/none.png',
    captureTime: t,
    syncStatus: SyncStatus.synced,
    createdAt: t,
    updatedAt: t,
  );
}

MissingAfterMark _mark({String date = '2026-11-16', int? createdAt}) =>
    MissingAfterMark(
      bedId: 'B1',
      patientId: 'P1',
      mealId: 'M1',
      mealTimeSlot: 'T1',
      localDate: date,
      createdAt: createdAt ?? toUnix(_day),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('缺餐後: which meals can be marked', () {
    List<String> candidates(List<LocalMealRecord> records) => [
      for (final r in RecordState.missingAfterCandidates(
        records,
        patientId: 'P1',
        day: _day,
      ))
        r.localId,
    ];

    test('only a meal with 餐前 and no 餐後', () {
      expect(candidates([]), isEmpty);
      expect(candidates([_record()]), ['r1']);
      expect(candidates([_record(phase: MealPhase.after)]), isEmpty);
      expect(
        candidates([_record(), _record(id: 'a', phase: MealPhase.after)]),
        isEmpty,
      );
    });

    test('other resident / other day do not count; one per slot, latest', () {
      expect(candidates([_record(patientId: 'P2')]), isEmpty);
      expect(candidates([_record(at: DateTime(2026, 11, 15, 12))]), isEmpty);
      // 另一個時段的餐後不影響這一餐
      expect(
        candidates([
          _record(),
          _record(id: 'a', phase: MealPhase.after, slot: 'T2'),
        ]),
        ['r1'],
      );
      // 重拍過的餐前只算最新的一筆;每個時段各一筆
      expect(
        candidates([
          _record(),
          _record(id: 'r2', at: DateTime(2026, 11, 16, 12, 5)),
          _record(id: 'r3', slot: 'T2', at: DateTime(2026, 11, 16, 18)),
        ]),
        unorderedEquals(['r2', 'r3']),
      );
    });
  });

  test('afterBlockedByMissingMark matches resident + meal + slot + day', () {
    bool blocked({
      String patientId = 'P1',
      String mealId = 'M1',
      String slot = 'T1',
      DateTime? day,
    }) => RecordState.afterBlockedByMissingMark(
      [_mark()],
      patientId: patientId,
      mealId: mealId,
      timeSlotId: slot,
      day: day ?? _day,
    );

    expect(blocked(), isTrue);
    expect(blocked(day: DateTime(2026, 11, 16, 23, 59)), isTrue);
    expect(blocked(patientId: 'P2'), isFalse);
    expect(blocked(mealId: 'M2'), isFalse);
    expect(blocked(slot: 'T2'), isFalse);
    expect(blocked(day: DateTime(2026, 11, 17)), isFalse);
    expect(MissingAfterMark.dateOf(DateTime(2026, 1, 5, 23)), '2026-01-05');
  });

  group('缺餐後: mark / undo', () {
    late TestEnv env;
    late RecordState state;

    setUp(() async {
      env = await createTestEnv();
      state = RecordState(env.services);
    });
    tearDown(() async {
      state.dispose();
      await env.dispose();
    });

    Future<bool> afterBlocked() async => RecordState.afterBlockedByMissingMark(
      await state.missingAfterMarksFor('B1', _day),
      patientId: 'P1',
      mealId: 'M1',
      timeSlotId: 'T1',
      day: _day,
    );

    test('mark blocks 餐後 but not a 餐前 retake; undo allows it again', () async {
      final before = _record();
      await env.services.storage.saveRecord(before);
      expect(await afterBlocked(), isFalse);

      var changes = 0;
      state.addListener(() => changes++);
      final mark = await state.markMissingAfter(before);
      await Future<void>.delayed(Duration.zero);
      expect(changes, greaterThan(0), reason: 'screens reload on a mark');
      expect(mark.bedId, 'B1');
      expect(mark.patientId, 'P1');
      expect(mark.mealId, 'M1');
      expect(mark.mealTimeSlot, 'T1');
      expect(mark.localDate, '2026-11-16');
      expect(nowUnix() - mark.createdAt, lessThan(5));

      expect(await afterBlocked(), isTrue);
      // 餐前照常可以重拍
      expect(
        RecordState.beforeBlockedByAfter(
          await state.recordsFor('B1', _day),
          patientId: 'P1',
          mealId: 'M1',
          timeSlotId: 'T1',
          day: _day,
        ),
        isFalse,
      );
      // 別的床位、別的日期查不到這筆標記
      expect(await state.missingAfterMarksFor('B2', _day), isEmpty);
      expect(
        await state.missingAfterMarksFor('B1', DateTime(2026, 11, 17)),
        isEmpty,
      );

      // 再標一次不會變成兩筆
      await state.markMissingAfter(before);
      expect(await state.missingAfterMarksFor('B1', _day), hasLength(1));

      await state.unmarkMissingAfter(mark);
      expect(await state.missingAfterMarksFor('B1', _day), isEmpty);
      expect(await afterBlocked(), isFalse);
    });

    test('cannot mark without a stored 餐前', () async {
      final matcher = throwsA(
        isA<AppException>().having(
          (e) => e.type,
          'type',
          AppErrorType.localValidation,
        ),
      );
      // 本機沒有這筆餐前
      await expectLater(state.markMissingAfter(_record()), matcher);
      // 拿餐後紀錄來標記
      final after = _record(id: 'a', phase: MealPhase.after);
      await env.services.storage.saveRecord(after);
      await expectLater(state.markMissingAfter(after), matcher);
      expect(await state.missingAfterMarksFor('B1', _day), isEmpty);
    });

    test('cannot mark once 餐後 exists', () async {
      final before = _record();
      await env.services.storage.saveRecord(before);
      await env.services.storage.saveRecord(
        _record(id: 'a', phase: MealPhase.after),
      );
      await expectLater(
        state.markMissingAfter(before),
        throwsA(
          isA<AppException>().having(
            (e) => e.message,
            'message',
            contains('已經拍過餐後'),
          ),
        ),
      );
      expect(await state.missingAfterMarksFor('B1', _day), isEmpty);
    });

    test('purgeExpired drops marks as old as expired records', () async {
      final storage = env.services.storage;
      final now = DateTime(2026, 11, 16, 12);
      await storage.saveMissingAfterMark(
        _mark(
          date: '2026-08-01',
          createdAt: toUnix(now.subtract(const Duration(days: 91))),
        ),
      );
      await storage.saveMissingAfterMark(
        _mark(createdAt: toUnix(now.subtract(const Duration(days: 1)))),
      );
      await env.services.records.purgeExpired(now: now);
      expect(await storage.getMissingAfterMarks('B1', '2026-08-01'), isEmpty);
      expect(
        await storage.getMissingAfterMarks('B1', '2026-11-16'),
        hasLength(1),
      );
    });
  });

  group('缺餐後: local database', () {
    late Directory tmp;

    setUp(() => tmp = Directory.systemTemp.createTempSync('spoonfull_miss'));
    tearDown(() => tmp.deleteSync(recursive: true));

    Future<LocalStorageService> storageOn(AppDatabase db) async {
      SharedPreferences.setMockInitialValues({});
      return LocalStorageService(
        prefs: await PreferencesStorage.create(),
        tokens: InMemoryTokenStorage(),
        database: db,
      );
    }

    test('a mark survives closing and reopening the database', () async {
      final path = '${tmp.path}/app.db';
      var db = await AppDatabase.open(path: path);
      var storage = await storageOn(db);
      await storage.saveMissingAfterMark(_mark());
      await storage.dispose();
      await db.close();

      db = await AppDatabase.open(path: path);
      addTearDown(db.close);
      storage = await storageOn(db);
      addTearDown(storage.dispose);
      final marks = await storage.getMissingAfterMarks('B1', '2026-11-16');
      expect(marks, hasLength(1));
      expect(marks.single.patientId, 'P1');
      expect(marks.single.mealId, 'M1');
      expect(marks.single.mealTimeSlot, 'T1');
      expect(marks.single.createdAt, toUnix(_day));
    });

    test('v5 → v6 migration adds missing_after_marks, keeps records', () async {
      AppDatabase.initFactory();
      sqfliteFfiInit();
      final path = '${tmp.path}/old.db';
      // v5 的 meal_records (還沒有 missing_after_marks)
      final old = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 5,
          onCreate: (db, _) => db.execute('''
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
            )'''),
        ),
      );
      await old.insert('meal_records', _record(id: 'legacy').toDb());
      await old.close();

      final upgraded = await AppDatabase.open(path: path);
      addTearDown(upgraded.close);
      expect(await upgraded.db.getVersion(), 6);
      expect(await upgraded.db.query('missing_after_marks'), isEmpty);
      final kept = await upgraded.db.query('meal_records');
      expect(LocalMealRecord.fromDb(kept.single).localId, 'legacy');

      final storage = await storageOn(upgraded);
      addTearDown(storage.dispose);
      await storage.saveMissingAfterMark(_mark());
      expect(
        await storage.getMissingAfterMarks('B1', '2026-11-16'),
        hasLength(1),
      );
    });
  });
}
