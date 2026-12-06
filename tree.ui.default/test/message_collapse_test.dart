import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/metrics/row_metrics.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/thinking_card.dart';
import 'package:tree_ui_default/ui/widgets/tool_call_card.dart';

import 'support/message_feed_test_utils.dart';

/// F4 折叠组（规格 §3.2/§6 Q4「有就折叠」口径）。
///
/// TC-COLLAPSE-01（用户 2026-11-25 修订为 D4「钉住向下展开」）：100 条混杂消息滚到
/// 第 50 条处——展开后/收起后，**控制条的顶边固定**，组员摊在它**下面**（向下增量）；
/// 组上方（更旧）的内容**零位移**；收起后所有行回到原位。
/// 另钉一条：内容不足一屏时第一条消息贴顶、往下一条条长（不贴底）。
final DateTime _base = DateTime(2026, 11, 1, 10);

ChatMessage _text(int i, {bool user = false}) => ChatMessage(
  id: 'm$i',
  role: user ? 'user' : 'agent',
  content: '正文消息 $i',
  timestamp: _base.add(Duration(milliseconds: i)),
);

ChatMessage _tool(int i, String name, {bool running = false}) => ChatMessage(
  id: 'm$i',
  role: 'agent',
  content: '',
  timestamp: _base.add(Duration(milliseconds: i)),
  kind: 'tool',
  toolName: name,
  toolRunning: running,
  preview: '参数 $i',
);

ChatMessage _thinking(int i) => ChatMessage(
  id: 'm$i',
  role: 'agent',
  content: '思考内容 $i',
  timestamp: _base.add(Duration(milliseconds: i)),
  kind: 'thinking',
);

/// 渲染树采样：这一趟真被布局过的子项 → **屏上纵坐标**（越大越靠下）。
///
/// 反向列表里 `layoutOffset` 是"离最新端多远"，它随**下方**内容增长而整体变大，
/// 光看它分不清"屏幕上到底动没动"；减掉 `pixels` 之后才是屏上位置
/// （`pixels - (offset + 高度)`，差一个整屏常数，比较相对值足够）。
/// `pixels` 必须取 `ScrollPosition.pixels`：子 sliver 的 `constraints.scrollOffset`
/// 已经扣掉了列表内边距（`SliverPadding` 的 before padding），两种状态扣的不一样多。
Map<int, double> _screenTops(WidgetTester tester) {
  final RenderObject root = tester.renderObject(find.byType(ListView).first);
  RenderSliverList? found;
  void visit(RenderObject node) {
    if (found != null) return;
    if (node is RenderSliverList) {
      found = node;
      return;
    }
    node.visitChildren(visit);
  }

  if (root is RenderSliverList) {
    found = root;
  } else {
    root.visitChildren(visit);
  }
  final RenderSliverList list = found!;
  final double pixels =
      tester.state<ScrollableState>(find.byType(Scrollable).first).position.pixels;
  final Map<int, double> out = <int, double>{};
  RenderBox? item = list.firstChild;
  while (item != null) {
    final double? top = list.childScrollOffset(item);
    final ParentData? data = item.parentData;
    // 零高度行（折叠组里没展开的成员）不算"已渲染内容"，不能参与位移断言
    if (top != null &&
        item.size.height > 0.5 &&
        data is SliverMultiBoxAdaptorParentData &&
        data.index != null) {
      out[data.index!] = pixels - (top + item.size.height);
    }
    item = list.childAfter(item);
  }
  return out;
}

Widget _app(
  List<ChatMessage?> slots, {
  String? scrollTo,
  int scrollRev = 0,
  int revision = 1,
  bool working = false,
  bool Function(ChatMessage message)? visible,
}) {
  return MaterialApp(
    home: Scaffold(
      body: MessageList(
        feed: feedOf(slots),
        visible: visible,
        revision: revision,
        working: working,
        scrollToMessageId: scrollTo,
        scrollToRevision: scrollRev,
      ),
    ),
  );
}

void main() {
  // 展开态是进程内共享的单例（标尺要读它）：每个用例从干净状态开始
  setUp(RowExpandStore.instance.clear);

  testWidgets('TC-COLLAPSE-01（D4）：控制条钉住、组员向下展开、上方零位移', (
    WidgetTester tester,
  ) async {
    // 100 条混杂：文本/思考/工具交错；49-57 是目标 run（1 段思考 + 8 次工具调用）
    final List<ChatMessage?> slots = <ChatMessage?>[];
    slots.add(_text(0, user: true));
    for (int i = 1; i <= 47; i++) {
      switch (i % 5) {
        case 1:
          slots.add(_text(i));
        case 2:
          slots.add(_thinking(i));
        case 3:
          slots.add(_tool(i, 'read'));
        case 4:
          slots.add(_tool(i, 'grep'));
        default:
          slots.add(_text(i));
      }
    }
    slots.add(_text(48));
    slots.add(_thinking(49));
    slots.add(_tool(50, 'read'));
    slots.add(_tool(51, 'read'));
    slots.add(_tool(52, 'read'));
    slots.add(_tool(53, 'grep'));
    slots.add(_tool(54, 'grep'));
    slots.add(_tool(55, 'edit'));
    slots.add(_tool(56, 'edit'));
    slots.add(_tool(57, 'terminal'));
    slots.add(_text(58));
    slots.add(_text(59));
    slots.add(_text(60));
    for (int i = 61; i < 100; i++) {
      slots.add(i % 3 == 0 ? _thinking(i) : _tool(i, 'write'));
    }

    await tester.pumpWidget(_app(slots));
    await tester.pumpAndSettle();
    // 定位到 m60：控制条（挂在组尾）进视口可点，其上方（更旧）内容在视口里。
    await tester.pumpWidget(_app(slots, scrollTo: 'm60', scrollRev: 1));
    await tester.pumpAndSettle();

    final Finder collapseRow = find.byKey(
      const ValueKey<String>('collapsed-run-m57'),
    );
    expect(collapseRow, findsOneWidget);
    expect(
      find.text('读取×3 · 搜索×2 · 编辑×2 · 运行命令×1 · 思考×1'),
      findsOneWidget,
    );

    // 反向列表：全量 100 条时 local = 99 - global。组 m49..m57 的**组首**（最新端）
    // m57 落在 local 42、**组尾**（最旧端）m49 在 local 50。控制条挂在组尾那一格
    // ⇒ 屏上它就是整组的最上面一行（local 50 的格子顶边）。
    final Map<int, double> tops0 = _screenTops(tester);
    final double rowTop0 = tester.getTopLeft(collapseRow).dy;
    expect(tops0[50], isNotNull, reason: '控制条那一格要已布局');

    // ① 展开：控制条钉住、组员在它**下面**按时间摊开
    await tester.tap(collapseRow);
    await tester.pumpAndSettle();
    final Map<int, double> tops1 = _screenTops(tester);
    expect(
      (tester.getTopLeft(collapseRow).dy - rowTop0).abs(),
      lessThan(0.01),
      reason: '控制条顶边必须钉住（用户 2026-11-25：钉住向下展开）',
    );
    for (int i = 42; i <= 49; i++) {
      expect(tops1[i], isNotNull, reason: '展开后第 $i 行要摊开');
      expect(
        tops1[i]! - tops0[50]!,
        greaterThan(1),
        reason: '第 $i 行应摊在控制条**下面**（向下增量，不是往上顶）',
      );
    }
    expect(
      tops1[42]! - tops1[49]!,
      greaterThan(100),
      reason: '组首（最新）在最下面、组尾（最旧）紧贴控制条：组员从上往下按时间顺序',
    );
    // ② 组上方（更旧，local > 50）**零位移**（TC-COLLAPSE-01）
    final List<int> above = tops0.keys.where((int i) => i > 50).toList();
    expect(above.length, greaterThan(2), reason: '视口里要有几行"组上方"内容可比');
    for (final int i in above) {
      final double? later = tops1[i];
      if (later == null) continue;
      expect(
        (later - tops0[i]!).abs(),
        lessThan(0.01),
        reason: '组上方第 $i 行位移了：上方必须零位移',
      );
    }
    expect(find.text('V'), findsOneWidget);

    // ③ 收起：所有行回到展开前的位置（同一段内容零漂移）
    await tester.tap(collapseRow);
    await tester.pumpAndSettle();
    final Map<int, double> tops2 = _screenTops(tester);
    for (final int index in tops0.keys) {
      final double? later = tops2[index];
      if (later == null) continue;
      expect((later - tops0[index]!).abs(), lessThan(0.01),
          reason: '收起后第 $index 行没回到原位（累计漂移）');
    }
    expect(
      (tester.getTopLeft(collapseRow).dy - rowTop0).abs(),
      lessThan(0.01),
      reason: '收起后控制条也要回到原位',
    );
    expect(find.textContaining('读取×3'), findsOneWidget);
  });

  testWidgets('内容不足一屏：第一条消息钉在顶部、往下一条条长', (
    WidgetTester tester,
  ) async {
    final List<ChatMessage?> slots = <ChatMessage?>[_text(0, user: true)];
    await tester.pumpWidget(_app(slots));
    await tester.pumpAndSettle();

    final Rect panel = tester.getRect(find.byType(MessageList));
    final double firstTop = tester.getTopLeft(find.text('正文消息 0')).dy;
    // 反向列表默认贴底 ⇒ 只有一条消息时它会蹲在最下面；这里必须贴着顶部
    expect(firstTop - panel.top, lessThan(60),
        reason: '第一条消息要被钉在对话页顶部（用户 2026-11-25）');
    expect(panel.bottom - firstTop, greaterThan(200),
        reason: '空白留在下方，不许把内容推到页底');
    // S3（RENDER M2.1）之后补白落在 ListView 自己的 padding 里（不再缩外框）：
    // 视口高度恒定、外框仍是满高；这里锁"内容贴顶 + 视口恒定"，而不是旧机制的"外框变矮"。
    expect(tester.getRect(find.byType(ListView)).height,
        moreOrLessEquals(panel.height, epsilon: 0.5),
        reason: '补白在列表内边距里，外框不再为它缩高（视口恒定）');
    expect(
      tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position
          .maxScrollExtent,
      moreOrLessEquals(0, epsilon: 0.5),
      reason: '内容不足一屏 ⇒ 不该能滚（补白把内容顶到顶部）',
    );

    // 再来一条：第一条不位移，第二条长在它**下面**
    slots.add(_text(1));
    await tester.pumpWidget(_app(slots, revision: 2));
    await tester.pumpAndSettle();
    expect(
      (tester.getTopLeft(find.text('正文消息 0')).dy - firstTop).abs(),
      lessThan(0.01),
      reason: '已有内容不许被顶走（向下增量）',
    );
    expect(
      tester.getTopLeft(find.textContaining('正文消息 1', findRichText: true)).dy,
      greaterThan(firstTop),
      reason: '新消息要长在下面',
    );

    // 长到超过一屏后回到正常滚动：不再补空白
    for (int i = 2; i <= 30; i++) {
      slots.add(_text(i));
    }
    await tester.pumpWidget(_app(slots, revision: 3));
    await tester.pumpAndSettle();
    final ScrollableState scrollable =
        tester.state(find.byType(Scrollable).first);
    expect(scrollable.position.maxScrollExtent, greaterThan(0),
        reason: '内容够长 → 恢复可滚动');
    expect(tester.getRect(find.byType(ListView)).height,
        moreOrLessEquals(panel.height, epsilon: 0.5),
        reason: '够长之后不再补空白（列表回到满高）');
  });

  testWidgets('被过滤掉的行对折叠组透明：交错流也是一根条（SUB-FEED-OUT S4）',
      (WidgetTester tester) async {
    // 现场形态（docs/subagent-out-of-main-feed-plan.md §1）：主 agent 的工具/思考行
    // 与"不进主消息流"的行 1:1 交错。旧实现把隐藏行当**边界**⇒ 每条可见行各自成组，
    // 一屏十几根 `×1`；正确口径是**透明**：跳过隐藏行继续扩段，只数可见行。
    final List<ChatMessage?> slots = <ChatMessage?>[
      _text(0, user: true),
      _tool(1, 'terminal'),
      _text(2, user: true), // 隐藏行（模拟临时员工的消息）
      _thinking(3),
      _text(4, user: true), // 隐藏
      _tool(5, 'terminal'),
      _text(6, user: true), // 隐藏
      _thinking(7),
      _text(8),
    ];
    await tester.pumpWidget(
      _app(slots, visible: (ChatMessage m) => !m.content.contains('正文消息')),
    );
    await tester.pumpAndSettle();

    expect(find.byType(CollapsedRunRow), findsOneWidget,
        reason: '隐藏行切碎了折叠组：连续的工具/思考应当只有一根控制条');
    expect(find.text('运行命令×2 · 思考×2'), findsOneWidget,
        reason: '隐藏行不参与计数（组内容只算可见的那 4 条）');

    // 展开：只摊开**可见**的组员，隐藏行仍是零高度
    // （控制条挂在组尾、key 取组**最新**那条的 id：反向窗口里 head = m7）
    await tester.tap(find.byKey(const ValueKey<String>('collapsed-run-m7')));
    await tester.pumpAndSettle();
    expect(find.byType(ToolCallCard), findsNWidgets(2));
    expect(find.byType(ThinkingCard), findsNWidgets(2));
    expect(find.text('正文消息 2'), findsNothing, reason: '隐藏行永远不渲染');
  });

  testWidgets('跑着的工具不折叠；完成即折叠', (WidgetTester tester) async {
    final List<ChatMessage?> slots = <ChatMessage?>[
      _text(0, user: true),
      _tool(1, 'read', running: true),
      _text(2),
    ];
    await tester.pumpWidget(_app(slots));
    // 跑着的工具带转圈动画，pumpAndSettle 永不收敛：只推固定帧数
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(CollapsedRunRow), findsNothing);
    expect(find.byType(ToolCallCard), findsOneWidget);

    // 跑完（原地翻标志位 + revision）→ 折叠
    slots[1] = _tool(1, 'read');
    await tester.pumpWidget(_app(slots, revision: 2));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(CollapsedRunRow), findsOneWidget);
    expect(find.text('读取×1'), findsOneWidget);
  });

  testWidgets('纯思考组也折叠（「折叠 m 段思考」）', (WidgetTester tester) async {
    final List<ChatMessage?> slots = <ChatMessage?>[
      _text(0),
      _thinking(1),
      _thinking(2),
      _text(3),
    ];
    await tester.pumpWidget(_app(slots));
    await tester.pumpAndSettle();
    expect(find.text('思考×2'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('collapsed-run-m2')));
    await tester.pumpAndSettle();
    expect(find.byType(ThinkingCard), findsNWidgets(2));
  });

  testWidgets('展开组上报槽位区间：补页在组首之前接进成员，展开态不丢', (
    WidgetTester tester,
  ) async {
    // 用户 2026-11-15：展开一组长工具调用后滚动会突然往下跳。两个成因都在这里钉住：
    // ① 面板要拿到展开组的**槽位区间**并在淘汰时整段钉住（打洞会把组切碎）；
    // ② 组首变了（补页在组首之前接进更多工具）也不许把展开态判成折叠。
    final List<ChatMessage?> slots = <ChatMessage?>[
      _text(0),
      _tool(1, 'read'),
      _tool(2, 'read'),
      _tool(3, 'grep'),
      _tool(4, 'edit'),
      _text(5),
    ];
    List<MessageRange> reported = const <MessageRange>[];
    int revision = 1;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageList(
            feed: feedOf(slots),
            revision: revision,
            onExpandedRunsChanged: (List<MessageRange> ranges) =>
                reported = ranges,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(reported, isEmpty, reason: '默认没有展开组');

    await tester.tap(find.byKey(const ValueKey<String>('collapsed-run-m4')));
    await tester.pumpAndSettle();
    expect(reported, <MessageRange>[const MessageRange(1, 5)],
        reason: '展开后要把整组的槽位区间报给面板（面板据此在淘汰时钉住）');

    // 补页在组首之前接进一条工具（组首从 m1 换成 m0）：仍然是同一段展开组
    slots[0] = _tool(0, 'read');
    revision++;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageList(
            feed: feedOf(slots),
            revision: revision,
            onExpandedRunsChanged: (List<MessageRange> ranges) =>
                reported = ranges,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('V'), findsOneWidget,
        reason: '组首换人不能把展开组判成折叠（否则内容瞬间塌回一行）');
    expect(reported, <MessageRange>[const MessageRange(0, 5)],
        reason: '区间要跟着往左长');

    await tester.tap(find.byKey(const ValueKey<String>('collapsed-run-m4')));
    await tester.pumpAndSettle();
    expect(reported, isEmpty, reason: '收起后要通知面板解除钉住');
  });

  testWidgets('提问是分隔标志；全局至多展开两个组（超出收最早）', (
    WidgetTester tester,
  ) async {
    // 提问块现在默认展开（未作答），三组 + 两个提问比默认视口高 ⇒ 给一个更高的
    // 测试面，保证三组的控制条都在视口里（这条用例测的是分组与展开上限）。
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final List<ChatMessage?> slots = <ChatMessage?>[
      _tool(1, 'read'),
      ChatMessage(
        id: 'ask1',
        role: 'agent',
        content: '问题？',
        timestamp: _base,
        kind: 'ask_user_question',
      ),
      _tool(3, 'write'),
      ChatMessage(
        id: 'ask2',
        role: 'agent',
        content: '再问？',
        timestamp: _base,
        kind: 'ask_user_question',
      ),
      _tool(5, 'grep'),
    ];
    await tester.pumpWidget(_app(slots));
    await tester.pumpAndSettle();
    // 提问把两侧工具切成三个 run（各自「有就折叠」）
    expect(find.byType(CollapsedRunRow), findsNWidgets(3));

    int expandedRuns() => tester
        .widgetList<CollapsedRunRow>(find.byType(CollapsedRunRow))
        .where((CollapsedRunRow r) => r.expanded)
        .length;

    await tester.tap(find.byKey(const ValueKey<String>('collapsed-run-m1')));
    await tester.pumpAndSettle();
    expect(expandedRuns(), 1);

    // 点开第二组：两个同时展开（用户 2026-11-22：一个不够）
    await tester.tap(find.byKey(const ValueKey<String>('collapsed-run-m3')));
    await tester.pumpAndSettle();
    expect(expandedRuns(), 2);

    // 点开第三组：上限两个 ⇒ 最早展开的 m1 自动收起
    await tester.tap(find.byKey(const ValueKey<String>('collapsed-run-m5')));
    await tester.pumpAndSettle();
    expect(expandedRuns(), 2);
    expect(
      find.byKey(const ValueKey<String>('collapsed-run-m1')),
      findsOneWidget,
      reason: 'm1 控制条还在，但文案已回到「点击展开」',
    );
    expect(find.text('读取×1'), findsOneWidget);
  });

  testWidgets('工作期底部那组默认展开（替代原「底部 2 张豁免折叠」）', (
    WidgetTester tester,
  ) async {
    // 组展开后组员摊在控制条下方，视口要够高才看得全（这里只验形态，不验滚动）
    tester.view.physicalSize = const Size(1000, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final List<ChatMessage?> slots = <ChatMessage?>[
      _text(0),
      for (int i = 1; i <= 8; i++) _tool(i, 'read'),
      _text(9),
    ];
    await tester.pumpWidget(_app(slots));
    await tester.pumpAndSettle();
    // 不工作时：8 张全部进折叠组，组是收起的（「有就折叠」）
    expect(find.byType(CollapsedRunRow), findsOneWidget);
    expect(find.text('读取×8'), findsOneWidget);
    expect(find.byType(ToolCallCard), findsNothing);

    // 工作中：**不再豁免**（8 张全进同一组），但这组是最底下那组 ⇒ 默认展开，
    // 组员在固定高度的窗口里（用户 2026-12-06）
    await tester.pumpWidget(_app(slots, working: true, revision: 2));
    await tester.pumpAndSettle();
    expect(find.text('读取×8'), findsOneWidget);
    expect(find.byType(ToolCallCard), findsNWidgets(8),
        reason: '工作期底部那组默认展开，组员在窗口里摊开');

    // 用户亲手收掉 ⇒ 记住，下一帧不许自己弹回来
    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();
    expect(find.byType(ToolCallCard), findsNothing);
    await tester.pumpWidget(_app(slots, working: true, revision: 3));
    await tester.pumpAndSettle();
    expect(find.byType(ToolCallCard), findsNothing,
        reason: '收过一次就不再自动展开（推导态被用户意图压住）');

    // 收工：按「有就折叠」收回去
    await tester.pumpWidget(_app(slots, working: false, revision: 4));
    await tester.pumpAndSettle();
    expect(find.text('读取×8'), findsOneWidget);
    expect(find.byType(ToolCallCard), findsNothing);
  });
}
