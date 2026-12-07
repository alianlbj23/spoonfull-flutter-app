import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/app.dart';
import 'package:spoonfull_flutter_app/core/utils/time_utils.dart';
import 'package:spoonfull_flutter_app/data/models/auth_token.dart';
import 'package:spoonfull_flutter_app/l10n/date_format.dart';
import 'package:spoonfull_flutter_app/l10n/l10n.dart';
import 'package:spoonfull_flutter_app/l10n/translations.g.dart';
import 'package:spoonfull_flutter_app/services/hardware/camera_service.dart';
import 'package:spoonfull_flutter_app/services/update_service.dart';
import 'package:spoonfull_flutter_app/ui/screens/record_detail_dialog.dart';
import 'package:spoonfull_flutter_app/ui/screens/startup_failed_screen.dart';

import '../helpers/test_services.dart';

Future<TestEnv> _pairedEnv({Map<String, Object> prefs = const {}}) async {
  final env = await createTestEnv(
    prefs: {...configuredPrefs, 'device_config.paired': true, ...prefs},
    camera: const MockCameraService(width: 640, height: 480, withDepth: true),
  );
  await env.tokens.write(
    AuthToken(deviceToken: 'mock-token', tokenAcquiredAt: nowUnix()),
  );
  // 開機校正另外在 startup_calibration_test.dart 測;這裡當作已經做過。
  env.services.calibration.markCalibratedThisSession();
  return env;
}

Future<void> _pumpApp(WidgetTester tester, TestEnv env) async {
  useDesignViewport(tester);
  await tester.pumpWidget(SpoonfullApp(services: env.services));
  await tester.pumpAndSettle();
}

Future<void> _teardown(WidgetTester tester, TestEnv env) async {
  await tester.pumpWidget(const SizedBox());
  await tester.runAsync(env.dispose);
}

Future<void> _openDrawer(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('side-rail')));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String key) =>
    tester.tap(find.byKey(Key(key)));

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  for (var frame = 0; frame < 400 && finder.evaluate().isEmpty; frame++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(finder, findsOneWidget);
}

void main() {
  // 介面語言是全域狀態,每個測試結束都改回中文,不影響其他測試。
  tearDown(() => L10n.language.value = AppLanguage.zhTW);

  test('every language has a translation table of the same size', () {
    final sizes = {
      for (final l in AppLanguage.values)
        if (l != AppLanguage.zhTW) l.code: translations[l.code]?.length ?? 0,
    };
    expect(sizes.values.toSet(), hasLength(1), reason: '$sizes');
    expect(sizes.values.first, greaterThan(400));
  });

  test('l10n/<語言>.json cover every tr() string with matching placeholders', () {
    final result = Process.runSync('python3', ['tools/l10n.py', 'check']);
    expect(result.exitCode, 0, reason: '${result.stdout}');
  }, skip: Platform.isWindows ? 'needs python3' : null);

  test('tr falls back to Chinese and fills placeholders', () {
    expect(tr('重拍'), '重拍');
    L10n.language.value = AppLanguage.en;
    expect(tr('重拍'), isNot('重拍'));
    expect(tr('這句沒有翻譯 {n}', {'n': 3}), '這句沒有翻譯 3');
    expect(tr('語言'), 'Language');
  });

  testWidgets('choosing a language retranslates open screens and is saved', (
    tester,
  ) async {
    final env = await _pairedEnv();
    await _pumpApp(tester, env);
    await tester.tap(find.byKey(const Key('start-button')));
    await tester.pumpAndSettle();

    await _openDrawer(tester);
    expect(find.text('拍攝首頁'), findsOneWidget);
    // 選單項目顯示目前語言自己的名稱。
    expect(find.text('繁體中文'), findsOneWidget);
    await tester.tap(find.byKey(const Key('menu-language')));
    await tester.pumpAndSettle();
    for (final l in AppLanguage.values) {
      expect(find.text(l.nativeName), findsOneWidget);
    }
    await tester.tap(find.byKey(const Key('language-en')));
    await tester.pumpAndSettle();

    expect(L10n.current, AppLanguage.en);
    expect(env.services.storage.language, AppLanguage.en);
    await _openDrawer(tester);
    expect(find.text('拍攝首頁'), findsNothing);
    expect(find.text(tr('拍攝首頁')), findsOneWidget);
    expect(find.text('English'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _teardown(tester, env);
  });

  testWidgets('saved language is applied at startup', (tester) async {
    final env = await _pairedEnv(prefs: {'app.language': 'vi'});
    expect(L10n.current, AppLanguage.vi);
    await _pumpApp(tester, env);
    expect(
      Localizations.localeOf(
        tester.element(find.byKey(const Key('start-button'))),
      ),
      const Locale('vi'),
    );
    await _teardown(tester, env);
  });

  test('display dates follow the language and preserve Chinese formats', () {
    final day = DateTime(2026, 11, 25, 15, 42);
    expect(formatAppDateTime(day), '2026/11/25 15:42');
    expect(formatAppDateTime(day, chineseHyphens: true), '2026-11-25 15:42');
    expect(formatAppMonthDay(day), '11/25');
    L10n.language.value = AppLanguage.en;
    expect(formatAppMonthDay(day), '11/25');
    expect(formatAppDateTime(day), '11/25/2026 15:42');
    L10n.language.value = AppLanguage.vi;
    expect(formatAppMonthDay(day), '25/11');
    expect(formatAppDateTime(day), contains('25/11/2026'));
    for (final language in AppLanguage.values) {
      L10n.language.value = language;
      expect(
        formatAppDateTime(day),
        contains(language == AppLanguage.id ? '15.42' : '15:42'),
      );
    }
  });

  for (final language in AppLanguage.values) {
    testWidgets('main screens lay out without overflow in ${language.code}', (
      tester,
    ) async {
      final env = await _pairedEnv(prefs: {'app.language': language.code});
      await _pumpApp(tester, env);
      expect(tester.takeException(), isNull, reason: 'welcome');

      await tester.tap(find.byKey(const Key('start-button')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'room list');

      await tester.tap(find.byKey(const Key('room-R101')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'bed list');

      await _openDrawer(tester);
      expect(tester.takeException(), isNull, reason: 'drawer');
      await tester.tap(find.byKey(const Key('menu-language')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'language dialog');
      await tester.tap(find.byKey(Key('language-${language.code}')));
      await tester.pumpAndSettle();

      await _tap(tester, 'bed-R101-B1');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'meal phase');
      await _tap(tester, 'phase-before');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'place meal dialog');
      await _tap(tester, 'next-step');
      await _waitFor(tester, find.byKey(const Key('preview-frame')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'camera preview');
      await _tap(tester, 'shutter');
      await _waitFor(tester, find.byKey(const Key('upload')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'photo confirmation');
      await _tap(tester, 'note-button');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'meal note');
      await _tap(tester, 'note-cancel');
      await tester.pumpAndSettle();
      await _tap(tester, 'upload');
      final result = find.byKey(const Key('upload-result-message'));
      await _waitFor(tester, result);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(result).data, tr('上傳成功'));
      expect(tester.takeException(), isNull, reason: 'upload result');
      await _tap(tester, 'upload-done');
      await tester.pumpAndSettle();

      await _openDrawer(tester);
      await _tap(tester, 'menu-records');
      await tester.pumpAndSettle();
      await _tap(tester, 'room-R101');
      await tester.pumpAndSettle();
      await _tap(tester, 'bed-R101-B1');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'record tickets');
      final today = DateUtils.dateOnly(DateTime.now());
      final tomorrow = DateUtils.addDaysToDate(today, 1);
      final records = await tester.runAsync(
        () => env.services.storage.getRecordsForBed(
          'R101-B1',
          from: toUnix(today),
          to: toUnix(tomorrow),
        ),
      );
      final ticket = find.byKey(
        Key('ticket-${records!.single.mealTimeSlot}-before'),
      );
      await tester.scrollUntilVisible(
        ticket,
        200,
        scrollable: find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.tap(ticket);
      await tester.pumpAndSettle();
      expect(find.byType(RecordDetailDialog), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'record details');
      Navigator.of(tester.element(find.byType(RecordDetailDialog))).pop();
      await tester.pumpAndSettle();

      await _openDrawer(tester);
      await tester.tap(find.byKey(const Key('menu-settings')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'server settings');
      await _tap(tester, 'system-status');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'system status');
      Navigator.of(tester.element(find.byKey(const Key('action-refresh'))))
          .pop();
      await tester.pumpAndSettle();
      await _tap(tester, 'hardware-settings');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'hardware settings');
      await _tap(tester, 'open-calibration');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'empty plate calibration');
      await _tap(tester, 'calib-back');
      await tester.pumpAndSettle();
      await _tap(tester, 'open-daily-check');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'daily check');

      await _teardown(tester, env);
    });

    testWidgets('pairing and startup messages fit in ${language.code}', (
      tester,
    ) async {
      final env = await createTestEnv(
        prefs: {...configuredPrefs, 'app.language': language.code},
      );
      await _pumpApp(tester, env);
      final pairingCode = find.byKey(const Key('pairing-code'));
      await _waitFor(tester, pairingCode);
      final hint = find.byKey(const Key('pairing-hint'));
      expect(
        tester.getBottomLeft(hint).dy,
        lessThan(tester.getTopLeft(pairingCode).dy),
      );
      expect(tester.takeException(), isNull, reason: 'pairing');
      await _teardown(tester, env);

      final status = ValueNotifier(UpdateStatus.idle);
      await tester.pumpWidget(
        StartupFailedApp(updateStatus: status, onRetry: () async {}),
      );
      await tester.pumpAndSettle();
      expect(find.text(tr('系統啟動失敗')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'startup failed');
      status.value = UpdateStatus.installing;
      await tester.pump();
      expect(find.byKey(const Key('update-overlay')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'update overlay');
      await tester.pumpWidget(const SizedBox());
      status.dispose();
    });
  }
}
