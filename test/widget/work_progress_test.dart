import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/ui/widgets/work_progress.dart';

double _bar(WidgetTester tester) => tester
    .widget<LinearProgressIndicator>(find.byKey(const Key('work-progress-bar')))
    .value!;

String _label(WidgetTester tester) => tester
    .widget<Text>(find.byKey(const Key('work-progress-label')))
    .data!;

Future<void> _pump(WidgetTester tester, Widget child) => tester.pumpWidget(
  MaterialApp(home: Scaffold(body: Center(child: child))),
);

void main() {
  testWidgets('capture then upload then waiting for the server', (
    tester,
  ) async {
    final progress = ValueNotifier<double?>(null);
    await _pump(
      tester,
      WorkProgress(
        captureEstimate: const Duration(seconds: 8),
        progress: progress,
      ),
    );
    expect(_bar(tester), 0);
    expect(_label(tester), '拍攝中…');

    // 拍攝段依預估時間前進,時間到了停在 30%。
    await tester.pump(const Duration(seconds: 4));
    expect(_bar(tester), closeTo(0.15, 0.01));
    await tester.pump(const Duration(seconds: 20));
    expect(_bar(tester), closeTo(0.3, 0.001));

    progress.value = 0;
    await tester.pump();
    expect(_bar(tester), closeTo(0.3, 0.001));
    expect(_label(tester), '上傳中 0%');
    progress.value = 0.5;
    await tester.pump();
    expect(_bar(tester), closeTo(0.625, 0.001));
    expect(_label(tester), '上傳中 50%');

    progress.value = 1;
    await tester.pump();
    expect(_bar(tester), closeTo(0.95, 0.001));
    expect(_label(tester), '等待伺服器回應…');
    // 上傳結束 (進度變回 null) 不會退回拍攝段。
    progress.value = null;
    await tester.pump();
    expect(_bar(tester), closeTo(0.95, 0.001));
  });

  testWidgets('upload only: starts at zero and follows the bytes sent', (
    tester,
  ) async {
    final progress = ValueNotifier<double?>(null);
    await _pump(tester, WorkProgress(progress: progress));
    expect(_bar(tester), 0);
    expect(_label(tester), '準備上傳…');
    progress.value = 0.4;
    await tester.pump();
    expect(_bar(tester), closeTo(0.38, 0.001));
    expect(_label(tester), '上傳中 40%');
  });
}
