import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:provider/provider.dart';
import 'package:spoonfull_flutter_app/core/theme/app_theme.dart';
import 'package:spoonfull_flutter_app/core/utils/time_utils.dart';
import 'package:spoonfull_flutter_app/data/api/mock_api_repository.dart';
import 'package:spoonfull_flutter_app/data/models/api_models.dart';
import 'package:spoonfull_flutter_app/data/models/auth_token.dart';
import 'package:spoonfull_flutter_app/data/models/bed_data.dart';
import 'package:spoonfull_flutter_app/data/models/image_quality.dart';
import 'package:spoonfull_flutter_app/data/models/local_meal_record.dart';
import 'package:spoonfull_flutter_app/data/models/meal_data.dart';
import 'package:spoonfull_flutter_app/data/models/room_data.dart';
import 'package:spoonfull_flutter_app/data/models/weight_reading.dart';
import 'package:spoonfull_flutter_app/services/hardware/hardware_service.dart';
import 'package:spoonfull_flutter_app/state/record_state.dart';
import 'package:spoonfull_flutter_app/ui/screens/meal_record_screen.dart';
import 'package:spoonfull_flutter_app/ui/screens/photo_confirm_screen.dart';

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

/// 一個已配對、快取已同步的測試環境,加上要拍的床位 (同 meal_flow_test)。
class _Ctx {
  _Ctx(this.env, this.api, this.state, this.room, this.bed);

  final TestEnv env;
  final _RecordingApi api;
  final RecordState state;
  final RoomData room;
  final BedData bed;

  TimeSlot get slot => state.currentTimeSlot()!;
  MealData get meal => state.defaultMealFor(slot, patientId: bed.patientId)!;

  CaptureResult capture() {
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
    );
  }

  /// 今天、目前時段與預設膳食的一筆紀錄。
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

Future<_Ctx> _setup(WidgetTester tester) async {
  useDesignViewport(tester);
  final api = _RecordingApi();
  final env = await createTestEnv(
    api: api,
    prefs: {...configuredPrefs, 'device_config.paired': true},
  );
  await env.tokens.write(
    AuthToken(deviceToken: 'mock-token', tokenAcquiredAt: nowUnix()),
  );
  final state = RecordState(env.services);
  await tester.runAsync(() async {
    await env.services.sync.refreshCache(force: true);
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

/// 讓真實的資料庫 I/O 與 FakeAsync 的計時器都往前走一點。
Future<void> _settle(WidgetTester tester, [int rounds = 5]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _tap(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(Key(key)));
  await _settle(tester, 8);
}

Future<void> _teardown(WidgetTester tester, _Ctx c) async {
  await tester.pumpWidget(const SizedBox());
  c.state.dispose();
  await tester.runAsync(c.env.dispose);
}

void main() {
  testWidgets('標記缺餐後 → badge → 餐後 blocked → 取消缺餐後', (tester) async {
    final c = await _setup(tester);
    final slotId = c.slot.timeSlotId;
    final mealLabel = c.slot.inferredMealType.label;
    final markButton = find.byKey(Key('mark-missing-after-$slotId'));
    final badge = find.byKey(Key('missing-after-badge-$slotId'));
    final unmarkButton = find.byKey(Key('unmark-missing-after-$slotId'));
    Future<int> marks() async => (await tester.runAsync(
      () => c.state.missingAfterMarksFor(c.bed.bedId, DateTime.now()),
    ))!.length;

    await _pumpScreen(tester, c, MealRecordScreen(room: c.room, bed: c.bed));
    // 還沒拍餐前:沒有東西可以標記
    expect(markButton, findsNothing);
    expect(badge, findsNothing);

    await tester.runAsync(
      () => c.env.services.storage.saveRecord(c.record(MealPhase.before)),
    );
    await _settle(tester);
    expect(markButton, findsOneWidget);
    expect(find.text('$mealLabel 標記缺餐後'), findsOneWidget);

    // 確認對話框說明後果;按返回不會標記
    await tester.tap(markButton);
    await _settle(tester, 8);
    expect(find.byKey(const Key('missing-after-dialog')), findsOneWidget);
    expect(find.textContaining('不會再拍餐後'), findsOneWidget);
    expect(find.textContaining('不會納入分析'), findsOneWidget);
    await _tap(tester, 'missing-after-cancel');
    expect(find.byKey(const Key('missing-after-dialog')), findsNothing);
    expect(badge, findsNothing);
    expect(await marks(), 0);

    // 確定標記 → 顯示缺餐後與取消按鈕
    await tester.tap(markButton);
    await _settle(tester, 8);
    await _tap(tester, 'missing-after-confirm');
    expect(find.byKey(const Key('missing-after-dialog')), findsNothing);
    expect(badge, findsOneWidget);
    expect(find.text('$mealLabel 缺餐後'), findsOneWidget);
    expect(unmarkButton, findsOneWidget);
    expect(markButton, findsNothing);
    expect(find.text('今天$mealLabel已標記缺餐後,要拍請先取消'), findsOneWidget);
    expect(await marks(), 1);

    // 標記後按餐後:說明不能拍,要先取消
    await _tap(tester, 'phase-after');
    expect(find.byKey(const Key('after-blocked')), findsOneWidget);
    expect(find.textContaining('取消缺餐後'), findsWidgets);
    expect(find.text('確認放入餐點後進行下一步'), findsNothing);
    await _tap(tester, 'after-blocked-back');
    expect(find.byKey(const Key('after-blocked')), findsNothing);
    expect(find.text('確認放入餐點後進行下一步'), findsNothing);

    // 餐前照常可以重拍
    await _tap(tester, 'phase-before');
    expect(find.byKey(const Key('before-blocked')), findsNothing);
    expect(find.text('確認放入餐點後進行下一步'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('返回').last);
    await _settle(tester);

    // 取消缺餐後 → 回到可以標記、可以拍餐後
    await tester.tap(unmarkButton);
    await _settle(tester, 8);
    expect(badge, findsNothing);
    expect(unmarkButton, findsNothing);
    expect(markButton, findsOneWidget);
    expect(await marks(), 0);
    await _tap(tester, 'phase-after');
    expect(find.byKey(const Key('after-blocked')), findsNothing);
    expect(find.text('確認放入餐點後進行下一步'), findsOneWidget);
    await _teardown(tester, c);
  });

  testWidgets('no 標記缺餐後 once 餐後 exists', (tester) async {
    final c = await _setup(tester);
    // 一次 runAsync 只做一筆寫入:寫入觸發的後續讀取在 FakeAsync 裡,要 pump 才會放開資料庫。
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
    await _pumpScreen(tester, c, MealRecordScreen(room: c.room, bed: c.bed));
    expect(find.text('重拍餐後'), findsOneWidget);
    expect(
      find.byKey(Key('mark-missing-after-${c.slot.timeSlotId}')),
      findsNothing,
    );
    await _teardown(tester, c);
  });

  testWidgets('confirm screen refuses a 餐後 for a meal marked 缺餐後', (
    tester,
  ) async {
    const message = '這一餐已標記「缺餐後」,不能拍餐後;要拍請先回上一頁取消缺餐後';
    final c = await _setup(tester);
    final before = c.record(MealPhase.before);
    await tester.runAsync(() => c.env.services.storage.saveRecord(before));
    await _settle(tester);
    final mark = await tester.runAsync(() => c.state.markMissingAfter(before));
    await _settle(tester);
    await _pumpScreen(
      tester,
      c,
      PhotoConfirmScreen(
        room: c.room,
        bed: c.bed,
        phase: MealPhase.after,
        capture: c.capture(),
      ),
    );
    String? error() {
      final f = find.byKey(const Key('upload-error'));
      return f.evaluate().isEmpty ? null : tester.widget<Text>(f).data;
    }

    // 進畫面就看得到原因;按上傳也不會送出
    expect(error(), message);
    await _tap(tester, 'upload');
    await _settle(tester, 10);
    expect(find.byKey(const Key('upload-result-message')), findsNothing);
    expect(error(), message);
    expect(c.api.uploads, isEmpty);

    // 取消標記後,同一張餐後就可以上傳
    await tester.runAsync(() => c.state.unmarkMissingAfter(mark!));
    await _settle(tester);
    await tester.tap(find.byKey(const Key('upload')));
    final done = find.byKey(const Key('upload-result-message'));
    for (var i = 0; i < 400 && done.evaluate().isEmpty; i++) {
      await _settle(tester, 1);
    }
    expect(done, findsWidgets);
    expect(c.api.uploads.single.beforeAfter, 'after');
    await _teardown(tester, c);
  });
}
