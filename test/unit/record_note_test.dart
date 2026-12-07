import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:spoonfull_flutter_app/core/utils/time_utils.dart';
import 'package:spoonfull_flutter_app/data/api/mock_api_repository.dart';
import 'package:spoonfull_flutter_app/data/local/app_database.dart';
import 'package:spoonfull_flutter_app/data/models/api_models.dart';
import 'package:spoonfull_flutter_app/data/models/local_meal_record.dart';
import 'package:spoonfull_flutter_app/services/record_service.dart';
import 'package:spoonfull_flutter_app/state/record_state.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/test_services.dart';

class _RecordingApi extends MockApiRepository {
  _RecordingApi() : super(latency: Duration.zero, pendingPolls: 0);

  final List<MealRecordUpload> uploads = [];

  @override
  Future<MealRecordResult> uploadMealRecord(MealRecordUpload upload) {
    uploads.add(upload);
    return super.uploadMealRecord(upload);
  }
}

LocalMealRecord _record({
  String id = 'r1',
  MealPhase phase = MealPhase.before,
  String patientId = 'P1',
  String mealId = 'M1',
  String slot = 'T1',
  DateTime? at,
  List<String> noteTags = const [],
  String? note,
  String imagePath = '/tmp/none.png',
}) {
  final t = toUnix(at ?? DateTime(2026, 11, 16, 12));
  return LocalMealRecord(
    localId: id,
    bedId: 'B1',
    patientId: patientId,
    mealId: mealId,
    mealTimeSlot: slot,
    beforeAfter: phase,
    imagePath: imagePath,
    captureTime: t,
    noteTags: noteTags,
    note: note,
    createdAt: t,
    updatedAt: t,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('重拍規則: beforeBlockedByAfter', () {
    final day = DateTime(2026, 11, 16, 18, 30);
    bool blocked(List<LocalMealRecord> records) =>
        RecordState.beforeBlockedByAfter(
          records,
          patientId: 'P1',
          mealId: 'M1',
          timeSlotId: 'T1',
          day: day,
        );

    test('no records, or only 餐前 records → not blocked', () {
      expect(blocked([]), isFalse);
      expect(blocked([_record(), _record(id: 'r2')]), isFalse);
    });

    test('餐後 for the same resident + meal + slot + day → blocked', () {
      expect(blocked([_record(phase: MealPhase.after)]), isTrue);
      expect(
        blocked([_record(), _record(id: 'r2', phase: MealPhase.after)]),
        isTrue,
      );
    });

    test('餐後 of another resident / meal / slot / day does not block', () {
      const after = MealPhase.after;
      expect(blocked([_record(phase: after, patientId: 'P2')]), isFalse);
      expect(blocked([_record(phase: after, mealId: 'M2')]), isFalse);
      expect(blocked([_record(phase: after, slot: 'T2')]), isFalse);
      expect(
        blocked([_record(phase: after, at: DateTime(2026, 11, 15, 23, 59))]),
        isFalse,
      );
      expect(
        blocked([_record(phase: after, at: DateTime(2026, 11, 17, 0, 0))]),
        isFalse,
      );
      // 同一天的邊界
      expect(
        blocked([_record(phase: after, at: DateTime(2026, 11, 16, 0, 0))]),
        isTrue,
      );
      expect(
        blocked([_record(phase: after, at: DateTime(2026, 11, 16, 23, 59))]),
        isTrue,
      );
    });
  });

  group('note fields on LocalMealRecord', () {
    test('toDb / fromDb round trip, empty values stored as NULL', () {
      final r = _record(noteTags: ['hard_to_chew', 'spilled'], note: '只喝了湯');
      final row = r.toDb();
      expect(row['note_tags'], 'hard_to_chew,spilled');
      expect(row['note'], '只喝了湯');
      final back = LocalMealRecord.fromDb(row);
      expect(back.noteTags, ['hard_to_chew', 'spilled']);
      expect(back.note, '只喝了湯');
      expect(back.hasNote, isTrue);
      expect(back.noteSummary, '咬不動、打翻或灑出;只喝了湯');

      final empty = _record();
      expect(empty.toDb()['note_tags'], isNull);
      expect(empty.toDb()['note'], isNull);
      final emptyBack = LocalMealRecord.fromDb(empty.toDb());
      expect(emptyBack.noteTags, isEmpty);
      expect(emptyBack.note, isNull);
      expect(emptyBack.hasNote, isFalse);
      expect(emptyBack.noteSummary, '');
    });

    test('copyWith keeps the note; unknown tag codes are shown as-is', () {
      final r = _record(noteTags: ['unwell', 'future_tag'], note: 'x');
      final c = r.copyWith(syncStatus: SyncStatus.failed, errorMessage: 'e');
      expect(c.noteTags, ['unwell', 'future_tag']);
      expect(c.note, 'x');
      expect(c.noteSummary, '身體不適、future_tag;x');
    });

    test('tag codes are stable (they are sent to the server)', () {
      expect(
        {for (final t in MealNoteTag.values) t.code: t.label},
        {
          'hard_to_chew': '咬不動',
          'unwell': '身體不適',
          'left_early': '提早離席',
          'takeaway': '帶走留著吃',
          'spilled': '打翻或灑出',
          'extra_or_shared': '另外加菜或分給別人',
        },
      );
    });
  });

  group('database', () {
    late Directory tmp;

    setUp(() => tmp = Directory.systemTemp.createTempSync('spoonfull_note'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test(
      'v4 → v5 migration adds note_tags / note and keeps old rows',
      () async {
        AppDatabase.initFactory();
        sqfliteFfiInit();
        final path = '${tmp.path}/old.db';
        // v4 的 meal_records (還沒有備註欄位)
        final old = await databaseFactoryFfi.openDatabase(
          path,
          options: OpenDatabaseOptions(
            version: 4,
            onCreate: (db, _) async {
              await db.execute('''
              CREATE TABLE meals (
                place_id TEXT NOT NULL,
                meal_id TEXT NOT NULL,
                meal_name TEXT NOT NULL,
                meal_type TEXT NOT NULL,
                meal_time_slot TEXT,
                assigned_patient_ids TEXT,
                last_updated INTEGER NOT NULL,
                PRIMARY KEY (place_id, meal_id)
              )''');
              await db.execute('''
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
                ai_status TEXT NOT NULL,
                ai_result TEXT,
                sync_status TEXT NOT NULL,
                sync_attempts INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL,
                error_message TEXT
              )''');
            },
          ),
        );
        final legacy = _record(id: 'legacy').toDb()
          ..remove('note_tags')
          ..remove('note');
        await old.insert('meal_records', legacy);
        await old.close();

        final upgraded = await AppDatabase.open(path: path);
        addTearDown(upgraded.close);
        expect(await upgraded.db.getVersion(), 6);
        final columns = [
          for (final c in await upgraded.db.rawQuery(
            'PRAGMA table_info(meal_records)',
          ))
            c['name'],
        ];
        expect(columns, containsAll(['note_tags', 'note']));

        final rows = await upgraded.db.query('meal_records');
        final kept = LocalMealRecord.fromDb(rows.single);
        expect(kept.localId, 'legacy');
        expect(kept.noteTags, isEmpty);
        expect(kept.note, isNull);

        await upgraded.db.insert(
          'meal_records',
          _record(id: 'new', noteTags: ['takeaway'], note: '帶回房間').toDb(),
        );
        final added = LocalMealRecord.fromDb(
          (await upgraded.db.query(
            'meal_records',
            where: 'local_id = ?',
            whereArgs: ['new'],
          )).single,
        );
        expect(added.noteTags, ['takeaway']);
        expect(added.note, '帶回房間');
      },
    );

    test('a fresh database stores and reads the note', () async {
      final env = await createTestEnv();
      addTearDown(env.dispose);
      await env.services.storage.saveRecord(
        _record(noteTags: ['left_early', 'extra_or_shared'], note: '家屬帶菜'),
      );
      final saved = (await env.services.storage.getRecord('r1'))!;
      expect(saved.noteTags, ['left_early', 'extra_or_shared']);
      expect(saved.note, '家屬帶菜');
    });
  });

  group('upload', () {
    late TestEnv env;
    late _RecordingApi api;

    setUp(() async {
      api = _RecordingApi();
      env = await createTestEnv(api: api, prefs: configuredPrefs);
      await pairWithMock(env);
      await env.services.sync.start();
      await env.services.sync.refreshCache(force: true);
    });

    tearDown(() => env.dispose());

    String png() {
      final path = '${env.tempDir.path}/meal_${nowUnix()}_${api.hashCode}.png';
      File(path)
          .writeAsBytesSync(img.encodePng(img.Image(width: 640, height: 480)));
      return path;
    }

    test('uploadFor puts the note in edge_result and omits empty keys', () {
      final records = env.services.records;
      final withNote = records.uploadFor(
        _record(noteTags: ['spilled'], note: '湯灑了一半'),
        'dev',
      );
      expect(withNote.edgeResult!['note_tags'], ['spilled']);
      expect(withNote.edgeResult!['note'], '湯灑了一半');
      // multipart 欄位與離線佇列的 JSON 都帶得到
      final field =
          jsonDecode(withNote.fields['edge_result']!) as Map<String, Object?>;
      expect(field['note_tags'], ['spilled']);
      expect(field['note'], '湯灑了一半');
      final restored = MealRecordUpload.fromJson(
        jsonDecode(jsonEncode(withNote.toJson())) as Map<String, Object?>,
      );
      expect(restored.edgeResult!['note_tags'], ['spilled']);
      expect(restored.edgeResult!['note'], '湯灑了一半');

      final tagsOnly = records.uploadFor(_record(noteTags: ['unwell']), 'dev');
      expect(tagsOnly.edgeResult!['note_tags'], ['unwell']);
      expect(tagsOnly.edgeResult!.containsKey('note'), isFalse);

      final plain = records.uploadFor(_record(), 'dev').edgeResult!;
      expect(plain.containsKey('note_tags'), isFalse);
      expect(plain.containsKey('note'), isFalse);
      expect(plain.keys, containsAll(['weight_source', 'depth_attached']));
    });

    Future<UploadOutcome> create({
      List<String> noteTags = const [],
      String? note,
      bool withMenu = true,
    }) async {
      final state = RecordState(env.services);
      addTearDown(state.dispose);
      await state.loadAll();
      final room = state.rooms.first;
      final bed = state
          .bedsFor(room.roomId)
          .firstWhere((b) => b.patientId != null);
      return env.services.records.createAndUpload(
        bed: bed,
        roomBeds: state.bedsFor(room.roomId),
        meal: withMenu ? state.meals.first : null,
        meals: state.meals,
        timeSlot: state.timeSlots.first,
        phase: MealPhase.after,
        imagePath: png(),
        deviceId: 'dev',
        noteTags: noteTags,
        note: note,
      );
    }

    test('online upload carries the note; blank text is dropped', () async {
      final outcome = await create(noteTags: ['hard_to_chew'], note: '   ');
      expect(outcome.status, UploadOutcomeStatus.synced);
      expect(outcome.record.note, isNull);
      final edge = api.uploads.single.edgeResult!;
      expect(edge['note_tags'], ['hard_to_chew']);
      expect(edge.containsKey('note'), isFalse);
      // 上傳成功後 (copyWith) 備註還在本機紀錄上
      final saved = (await env.services.storage.getRecord(
        outcome.record.localId,
      ))!;
      expect(saved.syncStatus, SyncStatus.synced);
      expect(saved.noteTags, ['hard_to_chew']);
    });

    test('note survives the offline queue', () async {
      env.connectivity.online = false;
      await pumpEventQueue();
      final outcome = await create(noteTags: ['takeaway'], note: ' 帶回房間 ');
      expect(outcome.status, UploadOutcomeStatus.queued);
      expect(api.uploads, isEmpty);

      // 連線恢復 → 同步服務自己處理佇列,上傳內容由佇列項目還原
      env.connectivity.online = true;
      await pumpEventQueue(times: 50);
      final edge = api.uploads.single.edgeResult!;
      expect(edge['note_tags'], ['takeaway']);
      expect(edge['note'], '帶回房間');
      expect(api.uploads.single.clientRecordId, outcome.record.localId);
    });

    test('offline record without a menu still omits meal_id on sync', () async {
      env.connectivity.online = false;
      await pumpEventQueue();
      final outcome = await create(withMenu: false);
      expect(outcome.status, UploadOutcomeStatus.queued);
      final storage = env.services.storage;
      final item = await storage.findQueueItemForRecord(outcome.record.localId);
      expect(item, isNotNull);
      expect(item!.requestData.containsKey('meal_id'), isFalse);
      expect(api.uploads, isEmpty);

      env.connectivity.online = true;
      await pumpEventQueue(times: 50);
      final upload = api.uploads.single;
      expect(upload.fields.containsKey('meal_id'), isFalse);
      expect(upload.clientRecordId, outcome.record.localId);
      final saved = await storage.getRecord(upload.clientRecordId);
      expect(saved?.syncStatus, SyncStatus.synced);
    });

    test(
      'retry() and reconcileQueue rebuild the upload with the note',
      () async {
        final storage = env.services.storage;
        final path = png();
        // 失敗、佇列項目已不在的紀錄 → retry 由本機紀錄重建上傳內容
        await storage.saveRecord(
          _record(
            id: 'failed',
            noteTags: ['spilled'],
            note: '打翻湯',
            imagePath: path,
          ).copyWith(syncStatus: SyncStatus.failed),
        );
        await env.services.records.retry(
          (await storage.getRecord('failed'))!,
          'dev',
        );
        var item = (await storage.findQueueItemForRecord('failed'))!;
        var edge = item.requestData['edge_result']! as Map;
        expect(edge['note_tags'], ['spilled']);
        expect(edge['note'], '打翻湯');

        // pending 卻沒有佇列項目的紀錄 → 啟動對帳時重建
        await storage.saveRecord(
          _record(id: 'orphan', noteTags: ['unwell'], imagePath: path),
        );
        await env.services.records.reconcileQueue('dev');
        item = (await storage.findQueueItemForRecord('orphan'))!;
        edge = item.requestData['edge_result']! as Map;
        expect(edge['note_tags'], ['unwell']);
        expect(edge.containsKey('note'), isFalse);
      },
    );
  });
}
