import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/thinking_card.dart';
import 'package:tree_ui_default/ui/widgets/tool_call_card.dart';

import 'support/message_feed_test_utils.dart';

/// F4 折叠组（规格 §3.2/§6 Q4「有就折叠」口径）。
///
/// TC-COLLAPSE-01（用户 2026-11-22 修订为 D3）：100 条混杂消息滚到第 50 条处——
/// 展开后/收起后，**被点行（控制条）的顶边固定**；组上方（更旧）的内容整体一致位移，
/// 不许出现零散抖动；收起后所有行回到原位。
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

/// 渲染树采样：这一趟真被布局过的子项 → 顶边（内容坐标）。
///
/// 与 message_list.dart 的 `_builtTopsFromRenderTree` 同一口径
/// （`SliverMultiBoxAdaptorParentData.layoutOffset` 实测值，不读 `.size`）。
/// **反向列表**里局部下标 0 = 最新；下标越大，`layoutOffset` 越大、屏幕上越靠上。
Map<int, double> _builtTops(WidgetTester tester) {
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
      out[data.index!] = top;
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
}) {
  return MaterialApp(
    home: Scaffold(
      body: MessageList(
        feed: feedOf(slots),
        revision: revision,
        working: working,
        scrollToMessageId: scrollTo,
        scrollToRevision: scrollRev,
      ),
    ),
  );
}

/// 断言：一组行在两次采样之间的位移**完全一致**（没有零散抖动）。
void _expectUniformShift(
  Map<int, double> before,
  Map<int, double> after,
  Iterable<int> indices,
  String what,
) {
  final List<double> deltas = <double>[];
  for (final int index in indices) {
    final double? top = before[index];
    final double? later = after[index];
    if (top == null || later == null) continue;
    deltas.add(later - top);
  }
  expect(deltas, isNotEmpty, reason: '$what：没有可比较的已渲染行');
  for (final double d in deltas) {
    expect((d - deltas.first).abs(), lessThan(0.01),
        reason: '$what 的位移不一致（$deltas）：这就是用户看到的"抖/跳"');
  }
}

void main() {
  testWidgets('TC-COLLAPSE-01（D3）：展开/收起后被点行顶边固定、上方整段一致位移', (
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
    // 定位到 m60：折叠行（组首 49）进视口可点，其上方内容在视口里。
    await tester.pumpWidget(_app(slots, scrollTo: 'm60', scrollRev: 1));
    await tester.pumpAndSettle();

    final Finder collapseRow = find.byKey(
      const ValueKey<String>('collapsed-run-m57'),
    );
    expect(collapseRow, findsOneWidget);
    expect(
      find.textContaining('折叠 8 次工具调用（读取×3 · 搜索×2 · 编辑×2 · 运行命令×1）· 含 1 段思考，点击展开 ›'),
      findsOneWidget,
    );

    // 反向列表：全量 100 条时 local = 99 - global。组 m49..m57 的**最新端** m57
    // 落在 local 42（控制条挂在那里），最旧端 m49 在 local 50。
    final Map<int, double> tops0 = _builtTops(tester);
    final double collapseTop = tops0[42]!;

    // ① 展开
    await tester.tap(collapseRow);
    await tester.pumpAndSettle();
    final Map<int, double> tops1 = _builtTops(tester);
    // D3（用户 2026-11-22）：被点行顶边固定
    expect((tops1[42]! - collapseTop).abs(), lessThan(0.01),
        reason: '被点行顶边必须钉住（用户 2026-11-22 D3）');
    // 反向列表里组员在控制条**上方**（更旧）：展开 = 向上摊开
    expect(tops1.containsKey(43) && tops1.containsKey(50), isTrue);
    expect((tops1[43]! - tops1[50]!).abs(), greaterThan(100),
        reason: '组员从零高度变成摊开：最旧端比最新端高出整组内容');
    // 更旧的那一段（组尾之后）整体上移**同一个量**；更旧的零散行不许各跳各的
    _expectUniformShift(
      tops0,
      tops1,
      tops0.keys.where((int i) => i > 50),
      '组上方',
    );
    final double aboveShift = tops1[tops0.keys.firstWhere((int i) => i > 50)]! -
        tops0[tops0.keys.firstWhere((int i) => i > 50)]!;
    expect(aboveShift, greaterThan(10),
        reason: 'layoutOffset 口径：向上展开 ⇒ 组上方整段一致增大（位移应一致且非零）');
    expect(find.textContaining('点击收起 ›'), findsOneWidget);

    // ② 收起：所有行回到展开前的位置（同一段内容零漂移）
    await tester.tap(collapseRow);
    await tester.pumpAndSettle();
    final Map<int, double> tops2 = _builtTops(tester);
    for (final int index in tops0.keys) {
      final double? later = tops2[index];
      if (later == null) continue;
      expect((later - tops0[index]!).abs(), lessThan(0.01),
          reason: '收起后第 $index 行没回到原位（累计漂移）');
    }
    expect(find.textContaining('折叠 8 次工具调用'), findsOneWidget);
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
    expect(find.textContaining('折叠 1 次工具调用（读取×1）'), findsOneWidget);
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
    expect(find.textContaining('折叠 2 段思考，点击展开 ›'), findsOneWidget);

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
    expect(find.textContaining('点击收起'), findsOneWidget,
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

    await tester.tap(find.byKey(const ValueKey<String>('collapsed-run-m1')));
    await tester.pumpAndSettle();
    expect(find.textContaining('点击收起 ›'), findsOneWidget);

    // 点开第二组：两个同时展开（用户 2026-11-22：一个不够）
    await tester.tap(find.byKey(const ValueKey<String>('collapsed-run-m3')));
    await tester.pumpAndSettle();
    expect(find.textContaining('点击收起 ›'), findsNWidgets(2));

    // 点开第三组：上限两个 ⇒ 最早展开的 m1 自动收起
    await tester.tap(find.byKey(const ValueKey<String>('collapsed-run-m5')));
    await tester.pumpAndSettle();
    expect(find.textContaining('点击收起 ›'), findsNWidgets(2));
    expect(
      find.byKey(const ValueKey<String>('collapsed-run-m1')),
      findsOneWidget,
      reason: 'm1 控制条还在，但文案已回到「点击展开」',
    );
    expect(find.textContaining('折叠 1 次工具调用'), findsOneWidget);
  });

  testWidgets('agent 工作期间底部 5 张工具/思考卡片豁免折叠', (
    WidgetTester tester,
  ) async {
    final List<ChatMessage?> slots = <ChatMessage?>[
      _text(0),
      for (int i = 1; i <= 8; i++) _tool(i, 'read'),
      _text(9),
    ];
    await tester.pumpWidget(_app(slots));
    await tester.pumpAndSettle();
    // 不工作时：8 张全部进折叠组
    expect(find.byType(CollapsedRunRow), findsOneWidget);
    expect(find.textContaining('折叠 8 次工具调用'), findsOneWidget);

    // 工作中：底部 5 张摊开，剩 3 张折叠
    await tester.pumpWidget(_app(slots, working: true, revision: 2));
    await tester.pumpAndSettle();
    expect(find.textContaining('折叠 3 次工具调用'), findsOneWidget);
    expect(find.byType(ToolCallCard), findsNWidgets(5));
  });
}
