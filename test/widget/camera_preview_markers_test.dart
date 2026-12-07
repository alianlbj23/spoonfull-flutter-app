import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:spoonfull_flutter_app/core/theme/app_colors.dart';
import 'package:spoonfull_flutter_app/core/theme/app_theme.dart';
import 'package:spoonfull_flutter_app/services/hardware/camera_service.dart';
import 'package:spoonfull_flutter_app/state/record_state.dart';
import 'package:spoonfull_flutter_app/ui/screens/camera_preview_screen.dart';

import '../helpers/test_services.dart';

/// 模擬相機,留著最近開的預覽串流,測試用它送 ArUco 標記。
class _MarkerCamera extends MockCameraService {
  _MarkerCamera() : super(width: 640, height: 480);

  MockCameraPreview? preview;

  @override
  CameraPreview openPreview() => preview = MockCameraPreview(this);
}

void main() {
  const ok = Key('marker-hint-ok');
  const warning = Key('marker-hint-warning');

  Future<(TestEnv, RecordState, _MarkerCamera)> pumpPreview(
    WidgetTester tester,
  ) async {
    useDesignViewport(tester);
    final camera = _MarkerCamera();
    final env = await createTestEnv(camera: camera);
    final state = RecordState(env.services);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecordState>.value(
        value: state,
        child: MaterialApp(
          theme: AppTheme.light,
          home: const CameraPreviewScreen(),
        ),
      ),
    );
    // 模擬相機每 100 ms 送一張影格
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const Key('preview-frame')), findsOneWidget);
    return (env, state, camera);
  }

  Future<void> teardown(
    WidgetTester tester,
    TestEnv env,
    RecordState state,
  ) async {
    await tester.pumpWidget(const SizedBox());
    state.dispose();
    await tester.runAsync(env.dispose);
  }

  Future<void> send(
    WidgetTester tester,
    _MarkerCamera camera,
    List<int> ids,
  ) async {
    camera.preview!.sendMarkers(ids);
    await tester.pump();
    await tester.pump();
  }

  String text(WidgetTester tester, Key key) =>
      tester.widget<Text>(find.byKey(key)).data!;

  Color chipColor(WidgetTester tester, Key key) {
    final box = tester.widget<DecoratedBox>(
      find.ancestor(of: find.byKey(key), matching: find.byType(DecoratedBox)),
    );
    return (box.decoration as BoxDecoration).color!;
  }

  bool shutterEnabled(WidgetTester tester) =>
      tester.widget<ShutterButton>(find.byKey(const Key('shutter'))).enabled;

  testWidgets('no marker hint until the camera reports markers', (
    tester,
  ) async {
    final (env, state, _) = await pumpPreview(tester);
    await tester.pump(const Duration(seconds: 5));
    expect(find.byKey(ok), findsNothing);
    expect(find.byKey(warning), findsNothing);
    expect(shutterEnabled(tester), isTrue);
    await teardown(tester, env, state);
  });

  testWidgets('all four markers → neutral 標記 4/4; extra ids are ignored', (
    tester,
  ) async {
    final (env, state, camera) = await pumpPreview(tester);
    await send(tester, camera, [0, 1, 2, 3]);
    expect(text(tester, ok), '標記 4/4');
    expect(find.byKey(warning), findsNothing);
    expect(chipColor(tester, ok), Colors.black54);

    await send(tester, camera, [0, 1, 2, 3, 17]);
    expect(text(tester, ok), '標記 4/4');
    await teardown(tester, env, state);
  });

  testWidgets('missing markers → warning naming the positions, shutter stays '
      'enabled', (tester) async {
    final (env, state, camera) = await pumpPreview(tester);
    await send(tester, camera, [1, 3]);
    expect(text(tester, warning), '標記 2/4:ID 0、2 被擋住,請把手移開');
    expect(find.byKey(ok), findsNothing);
    expect(chipColor(tester, warning), AppColors.orangeText);
    expect(shutterEnabled(tester), isTrue);
    expect(find.text('放好餐盒後\n按下快門'), findsOneWidget);

    // ID 4 以上不算在 4 個裡面
    await send(tester, camera, [0, 1, 2, 9]);
    expect(text(tester, warning), '標記 3/4:ID 3 被擋住,請把手移開');

    await send(tester, camera, [3]);
    expect(text(tester, warning), '標記 1/4:ID 0、1、2 被擋住,請把手移開');

    await send(tester, camera, []);
    expect(text(tester, warning), '標記 0/4:都沒看到,請確認秤盤在畫面內、手已移開');
    expect(shutterEnabled(tester), isTrue);

    // 手移開 → 回到 4/4
    await send(tester, camera, [0, 1, 2, 3]);
    expect(text(tester, ok), '標記 4/4');
    expect(find.byKey(warning), findsNothing);
    await teardown(tester, env, state);
  });

  testWidgets('hint disappears when marker data goes stale (~3 s)', (
    tester,
  ) async {
    final (env, state, camera) = await pumpPreview(tester);
    await send(tester, camera, [0, 1]);
    expect(find.byKey(warning), findsOneWidget);

    // 持續有訊息 (就算內容一樣) 就一直顯示
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(seconds: 2));
      await send(tester, camera, [0, 1]);
    }
    expect(find.byKey(warning), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 2500));
    expect(find.byKey(warning), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(warning), findsNothing);
    expect(find.byKey(ok), findsNothing);
    expect(find.byKey(const Key('preview-frame')), findsOneWidget);

    // 再收到就再顯示
    await send(tester, camera, [0, 1, 2, 3]);
    expect(text(tester, ok), '標記 4/4');
    await teardown(tester, env, state);
  });

  testWidgets('hint is cleared when the stream ends', (tester) async {
    final (env, state, camera) = await pumpPreview(tester);
    await send(tester, camera, [0, 1, 2, 3]);
    expect(find.byKey(ok), findsOneWidget);

    await camera.preview!.close();
    await tester.pump();
    await tester.pump();
    expect(find.byKey(ok), findsNothing);
    expect(find.byKey(const Key('preview-retry')), findsOneWidget);
    await teardown(tester, env, state);
  });
}
