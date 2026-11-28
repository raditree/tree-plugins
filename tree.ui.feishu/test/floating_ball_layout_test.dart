import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_feishu/io/config_store.dart';
import 'package:tree_ui_feishu/io/core_api.dart';
import 'package:tree_ui_feishu/io/core_ws.dart';
import 'package:tree_ui_feishu/ui/app_state.dart';
import 'package:tree_ui_feishu/ui/config_window.dart';
import 'package:tree_ui_feishu/ui/floating_ball_app.dart';
import 'package:tree_ui_feishu/ui/shell_controller.dart';

/// 布局契约（2026-11-28 用户报告的三条）：
/// 1. 展开的页面**不许遮掉悬浮球** —— 球一直画在窗口右下角、叠在面板之上；
/// 2. 球的尺寸固定 56×56 —— 窗口无论多大，圆珠都不会被拉成矩形；
/// 3. 点球能开也能关 —— 页面开着时点同一个位置就把页面收起来。
void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('ui_feishu_ball');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  AppState buildState() => AppState(
    store: ConfigStore(dir),
    // 只测布局：不去连真核心（请求在测试环境里由 mock HttpClient 直接回 400）。
    api: CoreApi(baseUrl: 'http://127.0.0.1:1', token: 'test'),
    ws: CoreWs(wsBaseUrl: 'ws://127.0.0.1:1', token: 'test'),
    config: FeishuConfig(),
    selfPluginId: 'tree.ui.feishu',
  );

  testWidgets('球固定 56×56；展开后仍叠在面板右下角，点它收起', (
    WidgetTester tester,
  ) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final ShellController shell = ShellController(applyWindow: false);
    // 启动时窗口就在工作区右下角（球=窗口）。
    shell.syncBallFromWindow(const Rect.fromLTWH(1800, 1000, 56, 56));
    final AppState state = buildState();

    // ── 球形态：窗口 56×56 ─────────────────────────────────────────
    await tester.binding.setSurfaceSize(ShellController.ballSize);
    await tester.pumpWidget(FloatingBallApp(state: state, shell: shell));
    await tester.pump();

    expect(find.byType(ConfigWindow), findsNothing);
    expect(
      tester.getRect(find.byType(FloatingBall)),
      const Rect.fromLTWH(0, 0, 56, 56),
    );

    // ── 展开：面板铺满窗口，球还画在右下角那 56×56 里 ──────────────
    await shell.expand();
    await tester.binding.setSurfaceSize(ShellController.configSize);
    await tester.pump();
    await tester.pump();

    expect(find.byType(ConfigWindow), findsOneWidget);
    final Rect ball = tester.getRect(find.byType(FloatingBall));
    expect(ball.width, ShellController.ballSize.width);
    expect(ball.height, ShellController.ballSize.height);
    expect(ball.right, ShellController.configSize.width);
    expect(ball.bottom, ShellController.configSize.height);

    // 球在面板之上（后绘制的那个）：点它应该收起，而且点中的是球不是面板。
    await tester.tap(find.byType(FloatingBall));
    await tester.pump();
    await tester.pump();
    expect(shell.mode, ShellMode.ball);
    expect(find.byType(ConfigWindow), findsNothing);
  });

  testWidgets('连点球不会把形态切乱（展开 / 收起各一次就够）', (
    WidgetTester tester,
  ) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final ShellController shell = ShellController(applyWindow: false);
    shell.syncBallFromWindow(const Rect.fromLTWH(1800, 1000, 56, 56));

    await tester.binding.setSurfaceSize(ShellController.ballSize);
    await tester.pumpWidget(
      FloatingBallApp(state: buildState(), shell: shell),
    );
    await tester.pump();

    await tester.tap(find.byType(FloatingBall));
    await tester.pump();
    await tester.pump();
    expect(shell.mode, ShellMode.config);

    await tester.tap(find.byType(FloatingBall));
    await tester.pump();
    await tester.pump();
    expect(shell.mode, ShellMode.ball);
  });

  testWidgets('手抖几像素仍算点击（不会被当成拖窗口）', (WidgetTester tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final ShellController shell = ShellController(applyWindow: false);
    shell.syncBallFromWindow(const Rect.fromLTWH(1800, 1000, 56, 56));

    await tester.binding.setSurfaceSize(ShellController.ballSize);
    await tester.pumpWidget(
      FloatingBallApp(state: buildState(), shell: shell),
    );
    await tester.pump();

    // 真实现场：鼠标是精确指针，1~5px 的抖动以前会被 pan 抢走 → 既不开也不关，
    // 还顺手把窗口拖歪几像素（"每开/关一次球就往右挪"）。这里锁住新口径。
    final TestGesture gesture = await tester.startGesture(
      tester.getCenter(find.byType(FloatingBall)),
    );
    await gesture.moveBy(const Offset(4, 1));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    await tester.pump();

    expect(shell.mode, ShellMode.config);
  });
}
