import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/services/update_service.dart';
import 'package:spoonfull_flutter_app/ui/widgets/update_controls.dart';

String _message(WidgetTester tester) =>
    tester.widget<Text>(find.byKey(const Key('update-message'))).data!;

void main() {
  late ValueNotifier<int?> available;
  late ValueNotifier<UpdateStatus> status;
  late int installs;

  setUp(() {
    available = ValueNotifier(null);
    status = ValueNotifier(UpdateStatus.idle);
    installs = 0;
  });

  Future<void> pumpControls(
    WidgetTester tester, {
    required UpdateCheckResult check,
    UpdateInstallOutcome install = UpdateInstallOutcome.installed,
  }) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 620,
          child: UpdateControls(
            available: available,
            status: status,
            onCheck: () async {
              if (check.outcome == UpdateCheckOutcome.ready) {
                available.value = check.build;
              }
              return check;
            },
            onInstall: () async {
              installs++;
              return install;
            },
          ),
        ),
      ),
    ),
  );

  group('UpdateControls', () {
    testWidgets('check says up to date', (tester) async {
      await pumpControls(
        tester,
        check: const UpdateCheckResult(UpdateCheckOutcome.upToDate),
      );
      await tester.tap(find.byKey(const Key('action-check-update')));
      await tester.pump();
      expect(_message(tester), '已是最新版本');
      expect(find.byKey(const Key('action-update-now')), findsNothing);
    });

    testWidgets('check finds a new build and offers update now', (
      tester,
    ) async {
      await pumpControls(
        tester,
        check: const UpdateCheckResult(UpdateCheckOutcome.ready, build: 42),
      );
      await tester.tap(find.byKey(const Key('action-check-update')));
      await tester.pump();
      expect(_message(tester), '有新版本 build 42,可以立即更新');
      expect(find.byKey(const Key('action-check-update')), findsNothing);

      await tester.tap(find.byKey(const Key('action-update-now')));
      await tester.pump();
      expect(installs, 1);
    });

    testWidgets('network failure is explained', (tester) async {
      await pumpControls(
        tester,
        check: const UpdateCheckResult(
          UpdateCheckOutcome.failed,
          failure: UpdateFailure.network,
        ),
      );
      await tester.tap(find.byKey(const Key('action-check-update')));
      await tester.pump();
      expect(_message(tester), '連不到更新伺服器,請確認網路後再試');
    });

    testWidgets('update now while busy says to finish first', (tester) async {
      available.value = 42;
      await pumpControls(
        tester,
        check: const UpdateCheckResult(UpdateCheckOutcome.upToDate),
        install: UpdateInstallOutcome.busy,
      );
      await tester.tap(find.byKey(const Key('action-update-now')));
      await tester.pump();
      expect(_message(tester), '正在拍照或上傳,完成後再按「立即更新」');
    });

    testWidgets('update now says updating, not checking', (tester) async {
      available.value = 42;
      final done = Completer<UpdateInstallOutcome>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: UpdateControls(
              available: available,
              status: status,
              onCheck: () async =>
                  const UpdateCheckResult(UpdateCheckOutcome.upToDate),
              onInstall: () => done.future,
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('action-update-now')));
      await tester.pump();
      expect(_message(tester), '正在更新…');

      done.complete(UpdateInstallOutcome.failed);
      await tester.pump();
      expect(_message(tester), '更新失敗,已保留目前版本');
    });

    testWidgets('buttons are disabled while a download is running', (
      tester,
    ) async {
      status.value = UpdateStatus.downloading;
      await pumpControls(
        tester,
        check: const UpdateCheckResult(UpdateCheckOutcome.upToDate),
      );
      expect(_message(tester), '下載新版本中…');
      final button = tester.widget<ButtonStyleButton>(
        find.byKey(const Key('action-check-update')),
      );
      expect(button.onPressed, isNull);
    });
  });

  group('UpdateAvailableBanner', () {
    Future<void> pumpBanner(
      WidgetTester tester, {
      UpdateInstallOutcome install = UpdateInstallOutcome.installed,
    }) => tester.pumpWidget(
      MaterialApp(
        home: Stack(
          children: [
            const SizedBox.expand(),
            UpdateAvailableBanner(
              available: available,
              status: status,
              onInstall: () async {
                installs++;
                return install;
              },
            ),
          ],
        ),
      ),
    );

    testWidgets('appears only when a new build is downloaded', (tester) async {
      await pumpBanner(tester);
      expect(find.byKey(const Key('update-banner')), findsNothing);

      available.value = 42;
      await tester.pump();
      expect(find.byKey(const Key('update-banner')), findsOneWidget);
      expect(find.text('有新版本 (build 42)'), findsOneWidget);

      // 安裝中由全螢幕的 UpdateOverlay 顯示,提示收起
      status.value = UpdateStatus.installing;
      await tester.pump();
      expect(find.byKey(const Key('update-banner')), findsNothing);
    });

    testWidgets('update now while busy shows why, then hides the note', (
      tester,
    ) async {
      available.value = 42;
      await pumpBanner(tester, install: UpdateInstallOutcome.busy);
      await tester.tap(find.byKey(const Key('banner-update-now')));
      await tester.pump();
      expect(installs, 1);
      expect(find.text('正在拍照或上傳,完成後再按「立即更新」'), findsOneWidget);

      await tester.pump(const Duration(seconds: 9));
      expect(find.byKey(const Key('update-banner-message')), findsNothing);
      expect(find.byKey(const Key('update-banner')), findsOneWidget);
    });
  });

  test('every failure has a plain-language message', () {
    expect(
      updateCheckMessage(
        const UpdateCheckResult(
          UpdateCheckOutcome.failed,
          failure: UpdateFailure.checksum,
        ),
      ),
      '下載的檔案驗證失敗,請稍後再試',
    );
    expect(
      updateCheckMessage(
        const UpdateCheckResult(
          UpdateCheckOutcome.failed,
          failure: UpdateFailure.other,
        ),
      ),
      '檢查更新失敗,請稍後再試',
    );
    expect(updateInstallMessage(UpdateInstallOutcome.failed), '更新失敗,已保留目前版本');
    expect(updateInstallMessage(UpdateInstallOutcome.installed), isNull);
  });
}
