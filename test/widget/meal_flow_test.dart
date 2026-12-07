import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:provider/provider.dart';
import 'package:spoonfull_flutter_app/app.dart';
import 'package:spoonfull_flutter_app/core/theme/app_theme.dart';
import 'package:spoonfull_flutter_app/core/utils/time_utils.dart';
import 'package:spoonfull_flutter_app/data/api/mock_api_repository.dart';
import 'package:spoonfull_flutter_app/data/models/api_models.dart';
import 'package:spoonfull_flutter_app/data/models/auth_token.dart';
import 'package:spoonfull_flutter_app/data/models/bed_data.dart';
import 'package:spoonfull_flutter_app/data/models/hardware_config.dart';
import 'package:spoonfull_flutter_app/data/models/image_quality.dart';
import 'package:spoonfull_flutter_app/data/models/local_meal_record.dart';
import 'package:spoonfull_flutter_app/data/models/meal_data.dart';
import 'package:spoonfull_flutter_app/data/models/room_data.dart';
import 'package:spoonfull_flutter_app/data/models/weight_reading.dart';
import 'package:spoonfull_flutter_app/services/hardware/hardware_service.dart';
import 'package:spoonfull_flutter_app/services/hardware/plane_drift.dart';
import 'package:spoonfull_flutter_app/services/hardware/scale_service.dart';
import 'package:spoonfull_flutter_app/state/record_state.dart';
import 'package:spoonfull_flutter_app/ui/screens/camera_preview_screen.dart';
import 'package:spoonfull_flutter_app/ui/screens/capture_flow.dart';
import 'package:spoonfull_flutter_app/ui/screens/meal_record_screen.dart';
import 'package:spoonfull_flutter_app/ui/screens/photo_confirm_screen.dart';
import 'package:spoonfull_flutter_app/ui/screens/record_detail_dialog.dart';

import '../helpers/test_services.dart';

/// 記下每次上傳內容的 Mock API。
class _RecordingApi extends MockApiRepository {
  _RecordingApi({required this.noMenu})
    : super(latency: Duration.zero, pendingPolls: 0);

  final bool noMenu;
  final List<MealRecordUpload> uploads = [];

  @override
  Future<MealsResponse> fetchMeals({String? placeId}) async {
    final result = await super.fetchMeals(placeId: placeId);
    return noMenu
        ? MealsResponse([], result.timeSlots, result.timestamp)
        : result;
  }

  @override
  Future<MealRecordResult> uploadMealRecord(MealRecordUpload upload) {
    uploads.add(upload);
    if (noMenu) {
      return Future.value(
        MealRecordResult(
          recordId: 'server-${upload.beforeAfter}',
          aiStatus: 'pending',
          menuStatus: 'pending',
        ),
      );
    }
    return super.uploadMealRecord(upload);
  }
}

/// 一個已配對、快取已同步的測試環境,加上要拍的床位。
class _Ctx {
  _Ctx(this.env, this.api, this.state, this.room, this.bed);

  final TestEnv env;
  final _RecordingApi api;
  final RecordState state;
  final RoomData room;
  final BedData bed;

  TimeSlot get slot => state.currentTimeSlot()!;
  MealData get meal => state.defaultMealFor(slot, patientId: bed.patientId)!;

  /// 同步寫一張合法尺寸的 PNG (FakeAsync 裡不能等真正的非同步 I/O)。
  CaptureResult capture({PlaneDrift planeDrift = PlaneDrift.unknown}) {
    final path =
        '${env.tempDir.path}${Platform.pathSeparator}'
        'shot_${DateTime.now().microsecondsSinceEpoch}.png';
    File(path)
        .writeAsBytesSync(img.encodePng(img.Image(width: 640, height: 480)));
    return CaptureResult(
      imagePath: path,
      width: 640,
      height: 480,
      quality: const ImageQualityReport(
        meanLuma: 120,
        darkRatio: 0,
        brightRatio: 0,
        blurScore: 500,
        trayScore: 1,
        trayScoreMethod: 'test',
        issues: [],
      ),
      weight: WeightReading(grams: 420, stable: true, at: DateTime.now()),
      weightSource: WeightSource.dummy,
      capturedAt: DateTime.now(),
      planeDrift: planeDrift,
    );
  }

  /// 直接在本機存一筆今天、目前時段與預設膳食的紀錄。
  LocalMealRecord record(MealPhase phase, {String id = 'existing'}) {
    final now = nowUnix();
    return LocalMealRecord(
      localId: id,
      bedId: bed.bedId,
      patientId: bed.patientId!,
      mealId: meal.mealId,
      mealTimeSlot: slot.timeSlotId,
      beforeAfter: phase,
      imagePath: '${env.tempDir.path}/none.png',
      captureTime: now,
      syncStatus: SyncStatus.synced,
      createdAt: now,
      updatedAt: now,
    );
  }
}

Future<_Ctx> _setup(
  WidgetTester tester, {
  bool online = true,
  bool noMenu = false,
}) async {
  useDesignViewport(tester);
  final api = _RecordingApi(noMenu: noMenu);
  final env = await createTestEnv(
    api: api,
    prefs: {...configuredPrefs, 'device_config.paired': true},
  );
  await env.tokens.write(
    AuthToken(deviceToken: 'mock-token', tokenAcquiredAt: nowUnix()),
  );
  final state = RecordState(env.services);
  // 同步與資料庫讀寫在真實的 async 環境跑 (見 app_flow_test 的 _teardown)。
  await tester.runAsync(() async {
    await env.services.sync.refreshCache(force: true);
    if (!online) env.connectivity.online = false;
    await env.services.sync.start();
    await state.loadAll();
  });
  final room = state.rooms.first;
  final bed = state.bedsFor(room.roomId).firstWhere((b) => b.patientId != null);
  return _Ctx(env, api, state, room, bed);
}

Future<void> _pumpScreen(WidgetTester tester, _Ctx c, Widget screen) async {
  await tester.pumpWidget(
    ChangeNotifierProvider<RecordState>.value(
      value: c.state,
      child: MaterialApp(theme: AppTheme.light, home: screen),
    ),
  );
  await _settle(tester);
}

Future<void> _pumpConfirm(WidgetTester tester, _Ctx c, MealPhase phase) =>
    _pumpScreen(
      tester,
      c,
      PhotoConfirmScreen(
        room: c.room,
        bed: c.bed,
        phase: phase,
        capture: c.capture(),
      ),
    );

/// 讓真實的檔案 / 資料庫 I/O 與 FakeAsync 的計時器都往前走一點。
Future<void> _settle(WidgetTester tester, [int rounds = 5]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 一直推進到 [finder] 出現 (上傳會讀照片檔,要真實的 I/O 完成)。
Future<void> _pumpUntil(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
    await _settle(tester, 1);
  }
  expect(finder, findsWidgets);
}

Future<void> _tap(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(Key(key)));
  // 對話框開關的動畫約 150 ms
  await _settle(tester, 8);
}

String _text(WidgetTester tester, String key) =>
    tester.widget<Text>(find.byKey(Key(key))).data!;

Future<void> _teardown(WidgetTester tester, _Ctx c) async {
  await tester.pumpWidget(const SizedBox());
  c.state.dispose();
  await tester.runAsync(c.env.dispose);
}

void main() {
  for (final phase in MealPhase.values) {
    testWidgets('no menu: ${phase.name} uploads and pending is synced', (
      tester,
    ) async {
      final c = await _setup(tester, noMenu: true);
      await _pumpConfirm(tester, c, phase);
      await tester.tap(find.byKey(const Key('upload')));
      await _pumpUntil(tester, find.byKey(const Key('upload-result-message')));
      expect(_text(tester, 'upload-result-message'), '上傳成功');
      final upload = c.api.uploads.single;
      expect(upload.beforeAfter, phase.name);
      expect(upload.fields.containsKey('meal_id'), isFalse);
      expect(upload.fields['meal_time_slot'], c.slot.timeSlotId);
      final saved = await tester.runAsync(
        () => c.env.services.storage.getRecord(upload.clientRecordId),
      );
      expect(saved?.syncStatus, SyncStatus.synced);
      expect(saved?.recordId, 'server-${phase.name}');
      await _teardown(tester, c);
    });
  }

  testWidgets(
    '備註: chips + text are shown, uploaded in edge_result and stored',
    (tester) async {
      final c = await _setup(tester);
      await _pumpConfirm(tester, c, MealPhase.before);
      expect(find.byKey(const Key('note-summary')), findsNothing);

      await _tap(tester, 'note-button');
      expect(find.byKey(const Key('note-dialog')), findsOneWidget);
      for (final t in MealNoteTag.values) {
        expect(find.text(t.label), findsOneWidget);
      }
      // 複選;點選順序不影響輸出順序
      await _tap(tester, 'note-chip-spilled');
      await _tap(tester, 'note-chip-hard_to_chew');
      await _tap(tester, 'note-chip-unwell');
      await _tap(tester, 'note-chip-unwell'); // 再點一次取消
      await tester.enterText(find.byKey(const Key('note-text')), ' 只喝了湯 ');
      await _tap(tester, 'note-ok');
      expect(find.byKey(const Key('note-dialog')), findsNothing);
      expect(_text(tester, 'note-summary'), '備註:咬不動、打翻或灑出;只喝了湯');

      await tester.tap(find.byKey(const Key('upload')));
      await _pumpUntil(tester, find.byKey(const Key('upload-result-message')));
      expect(_text(tester, 'upload-result-message'), '上傳成功');
      // 餐前不用提醒擦秤盤
      expect(find.byKey(const Key('spill-reminder')), findsNothing);

      expect(c.api.uploads, hasLength(1));
      // 有菜單也不選膳食:不帶 meal_id,由 server 依當天菜單判定。
      expect(find.text('膳食'), findsNothing);
      expect(c.api.uploads.single.fields.containsKey('meal_id'), isFalse);
      final edge = c.api.uploads.single.edgeResult!;
      expect(edge['note_tags'], ['hard_to_chew', 'spilled']);
      expect(edge['note'], '只喝了湯');
      expect(edge['weight_source'], 'dummy');

      final saved = await tester.runAsync(
        () => c.env.services.storage.getRecord(
          c.api.uploads.single.clientRecordId,
        ),
      );
      expect(saved!.noteTags, ['hard_to_chew', 'spilled']);
      expect(saved.note, '只喝了湯');
      await _teardown(tester, c);
    },
  );

  testWidgets('no 備註 → edge_result has no note keys; 清除 empties the note', (
    tester,
  ) async {
    final c = await _setup(tester);
    await _pumpConfirm(tester, c, MealPhase.before);

    await _tap(tester, 'note-button');
    await _tap(tester, 'note-chip-takeaway');
    await _tap(tester, 'note-ok');
    expect(_text(tester, 'note-summary'), '備註:帶走留著吃');
    await _tap(tester, 'note-button');
    await _tap(tester, 'note-clear');
    await _tap(tester, 'note-ok');
    expect(find.byKey(const Key('note-summary')), findsNothing);

    await tester.tap(find.byKey(const Key('upload')));
    await _pumpUntil(tester, find.byKey(const Key('upload-result-message')));
    final edge = c.api.uploads.single.edgeResult!;
    expect(edge.containsKey('note_tags'), isFalse);
    expect(edge.containsKey('note'), isFalse);
    await _teardown(tester, c);
  });

  testWidgets('餐後 success shows 上傳成功 and the spill reminder', (tester) async {
    final c = await _setup(tester);
    await _pumpConfirm(tester, c, MealPhase.after);

    await tester.tap(find.byKey(const Key('upload')));
    await _pumpUntil(tester, find.byKey(const Key('upload-result-message')));
    expect(_text(tester, 'upload-result-message'), '上傳成功');
    expect(_text(tester, 'spill-reminder'), '湯汁灑到秤盤請先擦乾,再進行下一位');
    expect(c.api.uploads.single.beforeAfter, 'after');
    await _teardown(tester, c);
  });

  testWidgets('plane moved since the calibration: warning on the confirm '
      'screen, upload still works', (tester) async {
    final c = await _setup(tester);
    const moved = PlaneDrift(
      verdict: PlaneVerdict.moved,
      compared: 4,
      maxDepthDiffMm: 12.3,
      maxShiftPx: 3,
    );
    await _pumpScreen(
      tester,
      c,
      PhotoConfirmScreen(
        room: c.room,
        bed: c.bed,
        phase: MealPhase.after,
        capture: c.capture(planeDrift: moved),
      ),
    );

    expect(
      _text(tester, 'plane-warning'),
      '相機或秤盤的位置和上次空秤校正時不同 (深度差 12.3 mm)。'
      '這張照樣可以上傳,請在這位之後清空秤盤重新校正。',
    );
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('upload-error')), findsNothing);

    // 不擋上傳,也不多問一次
    await tester.tap(find.byKey(const Key('upload')));
    await _pumpUntil(tester, find.byKey(const Key('upload-result-message')));
    expect(_text(tester, 'upload-result-message'), '上傳成功');
    expect(c.api.uploads, hasLength(1));
    await _teardown(tester, c);
  });

  testWidgets('no plane warning when the plane is the same or unknown', (
    tester,
  ) async {
    final c = await _setup(tester);
    await _pumpConfirm(tester, c, MealPhase.after);
    expect(find.byKey(const Key('plane-warning')), findsNothing);

    await _pumpScreen(
      tester,
      c,
      PhotoConfirmScreen(
        key: const Key('second'),
        room: c.room,
        bed: c.bed,
        phase: MealPhase.after,
        capture: c.capture(
          planeDrift: const PlaneDrift(
            verdict: PlaneVerdict.same,
            compared: 4,
            maxDepthDiffMm: 0.1,
            maxShiftPx: 0.1,
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('plane-warning')), findsNothing);
    await _teardown(tester, c);
  });

  testWidgets('offline 餐後: 已存在機台 wording, reminder, note kept in the queue', (
    tester,
  ) async {
    final c = await _setup(tester, online: false);
    await _pumpConfirm(tester, c, MealPhase.after);

    await _tap(tester, 'note-button');
    await _tap(tester, 'note-chip-left_early');
    await _tap(tester, 'note-ok');

    await tester.tap(find.byKey(const Key('upload')));
    await _pumpUntil(tester, find.byKey(const Key('upload-result-message')));
    expect(_text(tester, 'upload-result-message'), '已存在機台,連線後自動上傳');
    expect(find.text('上傳成功'), findsNothing);
    expect(find.byKey(const Key('upload-result-detail')), findsOneWidget);
    expect(find.byKey(const Key('spill-reminder')), findsOneWidget);
    expect(c.api.uploads, isEmpty);

    final items = await tester.runAsync(
      () => c.env.services.storage.getQueueItems(),
    );
    final edge = items!.single.requestData['edge_result']! as Map;
    expect(edge['note_tags'], ['left_early']);
    expect(edge.containsKey('note'), isFalse);
    await _teardown(tester, c);
  });

  testWidgets('餐前 after 餐後: asks first, then uploads and voids the 餐後', (
    tester,
  ) async {
    final c = await _setup(tester);
    await tester.runAsync(
      () => c.env.services.storage.saveRecord(c.record(MealPhase.after)),
    );
    await _pumpConfirm(tester, c, MealPhase.before);

    // 進畫面就先提醒 (不是錯誤,上傳鍵可以按)
    expect(find.byKey(const Key('before-voids-after')), findsOneWidget);
    expect(find.byKey(const Key('upload-error')), findsNothing);

    // 按上傳先問;取消就什麼都不動
    await _tap(tester, 'upload');
    expect(find.byKey(const Key('void-after-dialog')), findsOneWidget);
    await _tap(tester, 'void-after-cancel');
    expect(find.byKey(const Key('void-after-dialog')), findsNothing);
    expect(c.api.uploads, isEmpty);
    var saved = await tester.runAsync(
      () => c.state.recordsFor(c.bed.bedId, DateTime.now()),
    );
    expect(saved!.single.beforeAfter, MealPhase.after);

    // 確定 → 餐前上傳,原本的餐後從本機消失 (要重拍)
    await _tap(tester, 'upload');
    await _tap(tester, 'void-after-ok');
    await _pumpUntil(tester, find.byKey(const Key('upload-result-message')));
    expect(c.api.uploads.single.beforeAfter, 'before');
    saved = await tester.runAsync(
      () => c.state.recordsFor(c.bed.bedId, DateTime.now()),
    );
    expect(saved!.single.beforeAfter, MealPhase.before);
    await _teardown(tester, c);
  });

  testWidgets('餐前 after a queued 餐後: the queued 餐後 is never sent', (
    tester,
  ) async {
    final c = await _setup(tester, online: false);
    // 離線拍的餐後還在佇列裡,接著重拍餐前。
    await tester.runAsync(() async {
      final after = c.record(MealPhase.after);
      await c.env.services.queue.enqueueMealRecord(
        localId: after.localId,
        upload: c.env.services.records.uploadFor(after, 'dev'),
        record: after,
      );
    });
    expect(
      await tester.runAsync(c.env.services.storage.getQueueItems),
      hasLength(1),
    );

    await _pumpConfirm(tester, c, MealPhase.before);
    await _tap(tester, 'upload');
    await _tap(tester, 'void-after-ok');
    await _pumpUntil(tester, find.byKey(const Key('upload-result-message')));

    final queue = await tester.runAsync(c.env.services.storage.getQueueItems);
    expect(queue!.single.requestData['before_after'], 'before');
    final saved = await tester.runAsync(
      () => c.state.recordsFor(c.bed.bedId, DateTime.now()),
    );
    expect(saved!.single.beforeAfter, MealPhase.before);
    await _teardown(tester, c);
  });

  testWidgets('餐後 retake is not asked about and keeps the 餐前', (
    tester,
  ) async {
    final c = await _setup(tester);
    await tester.runAsync(
      () => c.env.services.storage.saveRecord(c.record(MealPhase.before)),
    );
    await _settle(tester);
    await tester.runAsync(
      () => c.env.services.storage.saveRecord(
        c.record(MealPhase.after, id: 'existing-after'),
      ),
    );
    await _settle(tester);
    await _pumpConfirm(tester, c, MealPhase.after);
    expect(find.byKey(const Key('before-voids-after')), findsNothing);
    await tester.tap(find.byKey(const Key('upload')));
    await _pumpUntil(tester, find.byKey(const Key('upload-result-message')));
    expect(find.byKey(const Key('void-after-dialog')), findsNothing);
    expect(c.api.uploads.single.beforeAfter, 'after');
    final saved = await tester.runAsync(
      () => c.state.recordsFor(c.bed.bedId, DateTime.now()),
    );
    // 舊的餐後留著 (server 以最新的為準),餐前也還在。
    expect(saved!.map((r) => r.beforeAfter.name).toList()..sort(), [
      'after',
      'after',
      'before',
    ]);
    await _teardown(tester, c);
  });

  testWidgets('retake: an existing 餐前 does not block shooting 餐前 again', (
    tester,
  ) async {
    final c = await _setup(tester);
    await tester.runAsync(
      () => c.env.services.storage.saveRecord(c.record(MealPhase.before)),
    );
    await _pumpConfirm(tester, c, MealPhase.before);
    expect(find.byKey(const Key('upload-error')), findsNothing);

    await tester.tap(find.byKey(const Key('upload')));
    await _pumpUntil(tester, find.byKey(const Key('upload-result-message')));
    expect(_text(tester, 'upload-result-message'), '上傳成功');
    // 重拍是一筆新的紀錄 (新的 client_record_id)
    expect(c.api.uploads.single.clientRecordId, isNot('existing'));
    final records = await tester.runAsync(
      () => c.state.recordsFor(c.bed.bedId, DateTime.now()),
    );
    expect(
      records!.where((r) => r.beforeAfter == MealPhase.before),
      hasLength(2),
    );
    await _teardown(tester, c);
  });

  testWidgets('phase screen labels 重拍 and warns that 餐前 voids the 餐後', (
    tester,
  ) async {
    final c = await _setup(tester);
    await _pumpScreen(tester, c, MealRecordScreen(room: c.room, bed: c.bed));
    expect(find.text('餐前'), findsOneWidget);
    expect(find.text('餐後'), findsOneWidget);

    await tester.runAsync(
      () => c.env.services.storage.saveRecord(c.record(MealPhase.before)),
    );
    await _settle(tester);
    expect(find.text('重拍餐前'), findsOneWidget);
    expect(find.text('餐後'), findsOneWidget);

    // 已拍過餐前:再按一次照常進入拍攝流程
    await _tap(tester, 'phase-before');
    expect(find.byKey(const Key('before-blocked')), findsNothing);
    expect(find.text('確認放入餐點後進行下一步'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('返回').last);
    await _settle(tester);

    await tester.runAsync(
      () => c.env.services.storage.saveRecord(
        c.record(MealPhase.after, id: 'existing-after'),
      ),
    );
    await _settle(tester);
    expect(find.text('重拍餐後'), findsOneWidget);

    // 已拍過餐後:按餐前先提醒餐後會作廢
    await _tap(tester, 'phase-before');
    expect(find.byKey(const Key('before-blocked')), findsOneWidget);
    expect(find.text('確認放入餐點後進行下一步'), findsNothing);
    await _tap(tester, 'before-blocked-back');
    expect(find.byKey(const Key('before-blocked')), findsNothing);
    expect(find.text('確認放入餐點後進行下一步'), findsNothing);

    // 餐後可以重拍
    await _tap(tester, 'phase-after');
    expect(find.text('確認放入餐點後進行下一步'), findsOneWidget);
    await _teardown(tester, c);
  });

  testWidgets('record detail shows the note only when there is one', (
    tester,
  ) async {
    final c = await _setup(tester);
    final plain = c.record(MealPhase.after);
    await _pumpScreen(
      tester,
      c,
      RecordDetailDialog(record: plain, title: '午餐後'),
    );
    expect(find.byKey(const Key('record-note')), findsNothing);

    final now = nowUnix();
    final noted = LocalMealRecord(
      localId: 'noted',
      bedId: plain.bedId,
      patientId: plain.patientId,
      mealId: plain.mealId,
      mealTimeSlot: plain.mealTimeSlot,
      beforeAfter: MealPhase.after,
      imagePath: plain.imagePath,
      captureTime: now,
      noteTags: const ['left_early', 'extra_or_shared'],
      note: '家屬帶菜',
      createdAt: now,
      updatedAt: now,
    );
    await _pumpScreen(
      tester,
      c,
      RecordDetailDialog(record: noted, title: '午餐後'),
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('record-note')),
        matching: find.text('提早離席、另外加菜或分給別人;家屬帶菜'),
      ),
      findsOneWidget,
    );
    await _teardown(tester, c);
  });

  testWidgets('shutter waits for the scale: status shown, shutter disabled', (
    tester,
  ) async {
    useDesignViewport(tester);
    // 每秒一筆、前 3 筆晃動 → 按下快門後要等幾秒才穩定
    final env = await createTestEnv(
      prefs: {...configuredPrefs, 'device_config.paired': true},
      scale: ScaleService(
        const MockScaleReader(
          grams: testScaleWeightG,
          interval: Duration(seconds: 1),
          unstableReadings: 3,
        ),
        settings: const ScaleSettings(
          kind: ScaleKind.mock,
          mockWeightG: testScaleWeightG,
        ),
      ),
    );
    await env.tokens.write(
      AuthToken(deviceToken: 'mock-token', tokenAcquiredAt: nowUnix()),
    );
    await tester.pumpWidget(SpoonfullApp(services: env.services));
    await tester.pumpAndSettle();
    for (final key in [
      'start-button',
      'room-R101',
      'bed-R101-B1',
      'phase-before',
    ]) {
      await tester.tap(find.byKey(Key(key)));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.byKey(const Key('next-step')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final shutter = find.byKey(const Key('shutter'));
    expect(tester.widget<ShutterButton>(shutter).enabled, isTrue);
    expect(find.byKey(const Key('capture-status')), findsNothing);

    await tester.tap(shutter);
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      _text(tester, 'capture-status'),
      CaptureProgressDialog.waitingForScale,
    );
    expect(_text(tester, 'capture-status'), '等待秤穩定…手請離開餐盤');
    expect(_text(tester, 'capture-status-detail'), '穩定後自動拍攝,請勿移動餐盒');
    expect(_text(tester, 'preview-hint'), contains('等待秤穩定'));
    expect(tester.widget<ShutterButton>(shutter).enabled, isFalse);

    // 還在等秤:畫面不變
    await tester.pump(const Duration(seconds: 2));
    expect(find.byKey(const Key('capture-status')), findsOneWidget);
    expect(tester.widget<ShutterButton>(shutter).enabled, isFalse);

    // 秤穩定 (或逾時) 後拍照,進入確認畫面
    await tester.pump(const Duration(seconds: 5));
    await _pumpUntil(tester, find.text('確認照片與餐別'));
    await _settle(tester, 10);
    expect(find.byKey(const Key('shutter')), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(env.dispose);
  });
}
