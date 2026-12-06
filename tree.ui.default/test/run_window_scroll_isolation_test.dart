import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';

/// 鼠标停在展开窗口里滚动的边界行为（用户 2026-12-06 定稿）：「滚动到底时往下滚
/// 空的滚一部分（弹性地滚），滚完用户就知道到底了，弹性复原后再滚就外层滚」。
///
/// 即撞边界第一发：窗口内容**弹性空滚一截**（forcePixels 越界 + Bouncing 弹簧回弹），
/// 外层中栏不动；弹回完成后再滚 ⇒ 放行给外层。窗口还能滚时照常只滚窗口。
///
/// Flutter 的滚轮是 PointerSignalEvent：沿命中路径分发给每个 Scrollable，谁能滚谁
/// 先向 [PointerSignalResolver] 报名（first wins）。窗口在窗口 Scrollable 的父层
/// 加了一个 Listener 卡在中间，配合 phase 状态机（0 正常 / 1 弹回中 / 2 已弹回）。
void main() {
  ChatMessage text(String id) => ChatMessage(
        id: id,
        role: 'agent',
        content: '正文 $id',
        timestamp: DateTime(2026, 1, 1),
      );

  ChatMessage tool(String id) => ChatMessage(
        id: id,
        role: 'agent',
        content: '',
        timestamp: DateTime(2026, 1, 1),
        kind: 'tool',
        toolName: 'read',
        preview: 'read $id',
      );

  /// 视口只有 600 高、窗口在其底部，hover 取窗口露在视口里的那条（y≈596）。
  Offset hoverPoint(WidgetTester tester, Finder window) =>
      Offset(tester.getRect(window).center.dx, 596);

  Future<({ScrollPosition outer, ScrollPosition inner, Finder window})> pumpApp(
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(900, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final RunSummary run = RunSummary(
      runId: 'run:0-59',
      fromSeq: 0,
      toSeq: 59,
      toolCount: 60,
      thinkingCount: 0,
      messageCount: 60,
      toolCountsByName: <String, int>{'read': 60},
      anchorId: 'a0',
    );
    run.members.addAll(<ChatMessage>[for (int i = 0; i < 60; i++) tool('t$i')]);
    run.membersLoaded = true;

    final MessageFeed feed = MessageFeed();
    // resetTailUnits 逐条插到最新端 ⇒ 最后传的排 feed.rows[0]（视口顶部）。
    // run 要在最前面才能一展开就看见，先传普通消息、最后传 run。
    feed.resetTailUnits(
      offset: 0,
      total: 101,
      units: <FeedRow>[
        for (int i = 1; i <= 100; i++)
          FeedRow(
            message: text('m$i'),
            globalIndex: i,
            unitId: 'msg:m$i',
          ),
        FeedRow(
          message: null,
          globalIndex: 0,
          run: run,
          unitId: run.runId,
          span: 60,
        ),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessageList(feed: feed))),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();

    final Finder window =
        find.byKey(const ValueKey<String>('run-window-list'));
    return (
      outer: tester
          .stateList<ScrollableState>(find.byType(Scrollable))
          .first
          .position,
      inner: tester
          .state<ScrollableState>(find.descendant(
            of: window,
            matching: find.byType(Scrollable),
          ))
          .position,
      window: window,
    );
  }

  testWidgets('窗口在顶边界：先弹性空滚一截再弹回，外层不动；弹回后再滚才放行', (
    WidgetTester tester,
  ) async {
    final ({ScrollPosition outer, ScrollPosition inner, Finder window}) app =
        await pumpApp(tester);
    expect(app.inner.maxScrollExtent, greaterThan(app.inner.viewportDimension),
        reason: '前提：窗口里有比窗口高的组员');
    expect(app.outer.maxScrollExtent, greaterThan(300),
        reason: '前提：外层列表也够长、能滚');

    app.inner.jumpTo(app.inner.maxScrollExtent);
    await tester.pumpAndSettle();
    final double before = app.outer.pixels;

    final TestPointer pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(
      pointer.hover(hoverPoint(tester, app.window)),
    );

    // 第一发撞顶：窗口弹性空滚一截（越界），外层不动
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -240)));
    await tester.pump();
    expect(app.inner.pixels, greaterThan(app.inner.maxScrollExtent),
        reason: '撞边界先弹性空滚一截（越过 max），用户看出到底了');
    expect(app.outer.pixels, closeTo(before, 0.5),
        reason: '空滚这一发不许带动外层中栏');

    // 弹簧回弹：最终回到边界内
    await tester.pumpAndSettle();
    expect(app.inner.outOfRange, isFalse,
        reason: '弹性复原');
    expect(app.outer.pixels, closeTo(before, 0.5),
        reason: '回弹期间外层也不动');

    // 弹回后再滚：放行给外层
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -240)));
    await tester.pumpAndSettle();
    expect(app.outer.pixels, greaterThan(before + 10),
        reason: '弹性复原后再滚 ⇒ 外层列表终于能滚');
  });

  testWidgets('窗口在底边界：先弹性空滚一截再弹回，外层不动；弹回后再滚才放行', (
    WidgetTester tester,
  ) async {
    final ({ScrollPosition outer, ScrollPosition inner, Finder window}) app =
        await pumpApp(tester);
    expect(app.inner.maxScrollExtent, greaterThan(app.inner.viewportDimension));

    app.inner.jumpTo(app.inner.minScrollExtent);
    await tester.pumpAndSettle();
    final double before = app.outer.pixels;

    final TestPointer pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(
      pointer.hover(hoverPoint(tester, app.window)),
    );

    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 240)));
    await tester.pump();
    expect(app.inner.pixels, lessThan(app.inner.minScrollExtent),
        reason: '底边界同样先弹性空滚一截（越过 min）');
    expect(app.outer.pixels, closeTo(before, 0.5), reason: '外层不动');

    await tester.pumpAndSettle();
    expect(app.inner.outOfRange, isFalse, reason: '弹性复原');

    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 240)));
    await tester.pumpAndSettle();
    // 外层是 reverse 列表：向下滚 = 往更新端 = pixels 减小
    expect(app.outer.pixels, lessThan(before - 10),
        reason: '弹性复原后再滚 ⇒ 外层放行');
  });

  testWidgets('窗口没到边界时，滚轮仍然只滚窗口、不滚外层', (
    WidgetTester tester,
  ) async {
    final ({ScrollPosition outer, ScrollPosition inner, Finder window}) app =
        await pumpApp(tester);
    final double before = app.outer.pixels;
    final double innerBefore = app.inner.pixels;

    final TestPointer pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(
      pointer.hover(hoverPoint(tester, app.window)),
    );
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -240)));
    await tester.pumpAndSettle();

    expect(app.inner.pixels, greaterThan(innerBefore + 10),
        reason: '没到边界时窗口自己要能滚');
    expect(app.outer.pixels, closeTo(before, 0.5),
        reason: '窗口能滚时也不该带动外层');
  });
}
