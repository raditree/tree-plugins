// 中栏消息列表「长会话中段向上补页」的回归测试。
//
// 旧模型（槽位表 + maxScrollExtent 估算 + padAboveStamp/contentShiftStamp 补偿）
// 的抖动根源见 docs/scroll-model-rewrite-recon.md §2。路线 2（用户 2026-11-22）把
// 这两处从根上删掉：
//   · 列表 `reverse: true`，更旧的页只追加在窗口**末尾** ⇒ 已布局子项的
//     `scrollOffset` 不变，**不需要任何补偿**；
//   · 旧侧裁剪也只删窗口最旧的一端 ⇒ 视口那一侧的位置不变。
//
// 本文件用**长会话中段**（total = 3000，窗口只热 200 条）钉住这两条：
// 补页 / 裁剪前后视口像素与锚点屏幕位置都必须**严格**不动。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';

void main() {
  ScrollPosition positionOf(WidgetTester tester) => tester
      .state<ScrollableState>(find.byType(Scrollable).first)
      .position;

  String textOf(int index) => '消息 $index';

  /// 视口里第一条可用的锚点（屏幕 y 在列表中段）。
  ({String text, double dy})? anchor(WidgetTester tester, _HarnessState state) {
    for (final int index in state.globalFromOldestDescending()) {
      final Finder f = find.text(textOf(index));
      if (f.evaluate().isEmpty) continue;
      final double dy = tester.getTopLeft(f.first).dy;
      if (dy > 60 && dy < 520) return (text: textOf(index), dy: dy);
    }
    return null;
  }

  Future<GlobalKey<_HarnessState>> pumpMidList(WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key));
    await tester.pumpAndSettle();
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(600);
    await tester.pumpAndSettle();
    expect(key.currentState!.feed.rows.length, 200,
        reason: '测试前提：窗口只热长会话中段的一段');
    return key;
  }

  testWidgets('N1 向上补页：视口像素与锚点屏幕位置零位移', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpMidList(tester);
    final _HarnessState state = key.currentState!;
    final ScrollPosition pos = positionOf(tester);

    final ({String text, double dy})? probe = anchor(tester, state);
    expect(probe, isNotNull, reason: '测试前提：视口里有可用的锚点消息');
    final double pixelsBefore = pos.pixels;
    final int oldestBefore = state.feed.oldestIndex;

    state.loadOlder(51);
    await tester.pumpAndSettle();

    expect(state.feed.oldestIndex, oldestBefore - 51);
    expect(pos.pixels, closeTo(pixelsBefore, 0.5),
        reason: '反向列表里旧页只追加在末尾：不需要也不允许补偿滚动位置');
    final double after = tester.getTopLeft(find.text(probe!.text).first).dy;
    expect((after - probe.dy).abs(), lessThan(1.0),
        reason: '补页后视口被推走了：before=${probe.dy} after=$after');
  });

  testWidgets('N2 连续多帧「滚动 + 补页」：相邻帧不出现方向翻转', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpMidList(tester);
    final _HarnessState state = key.currentState!;
    final ScrollPosition pos = positionOf(tester);

    const double scrollStep = 120; // 反向列表：继续往上翻
    final List<double> samples = <double>[pos.pixels];
    for (int frame = 0; frame < 6; frame++) {
      pos.jumpTo(pos.pixels + scrollStep);
      await tester.pumpAndSettle();
      state.loadOlder(20);
      await tester.pumpAndSettle();
      samples.add(pos.pixels);
    }

    final List<double> deltas = <double>[
      for (int i = 1; i < samples.length; i++) samples[i] - samples[i - 1],
    ];
    for (final double d in deltas) {
      expect(d, closeTo(scrollStep, 0.5),
          reason: '每帧位移应只有用户滚动本身（+$scrollStep），没有任何补偿：$deltas');
    }
  });

  testWidgets('N3 补页前后：同一条消息不换元素身份、状态不串', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpMidList(tester);
    final _HarnessState state = key.currentState!;
    final ({String text, double dy})? probe = anchor(tester, state);
    expect(probe, isNotNull);

    final Element? before = _itemElement(tester, probe!.text);
    expect(before, isNotNull, reason: '测试前提：锚点消息带定位 key 的元素在视口里');
    final Key? keyBefore = (before!.widget as KeyedSubtree).key;

    state.loadOlder(51);
    await tester.pumpAndSettle();

    final Element? after = _itemElement(tester, probe.text);
    expect(after, isNotNull, reason: '补页后找不到锚点消息的元素');
    expect(identical(before, after), isTrue,
        reason: '同一条消息（id 不变、全局下标不变）的 Element 被重建了 ⇒ 状态会丢');
    expect(identical(keyBefore, (after!.widget as KeyedSubtree).key), isTrue,
        reason: '同一条消息的定位 key 被换成了新实例 ⇒ 定位 / 高亮会指错元素');
  });

  testWidgets('N7 旧侧裁剪：只删视口上方，锚点与像素都不动', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpMidList(tester);
    final _HarnessState state = key.currentState!;
    final ScrollPosition pos = positionOf(tester);

    final ({String text, double dy})? probe = anchor(tester, state);
    expect(probe, isNotNull);
    final double pixelsBefore = pos.pixels;

    // 只留最新 60 行：视口在 local ~12..24，裁掉的是更旧的一侧
    final int removed = state.trimOlder(60);
    expect(removed, greaterThan(0));
    await tester.pumpAndSettle();

    expect(pos.pixels, closeTo(pixelsBefore, 0.5),
        reason: '裁旧侧不改变任何剩余子项的 scrollOffset');
    final double after = tester.getTopLeft(find.text(probe!.text).first).dy;
    expect((after - probe.dy).abs(), lessThan(1.0),
        reason: '裁剪把用户正在读的那一段推走了：before=${probe.dy} after=$after');
  });
}

/// 取某条消息所在的槽位元素（`_buildMessageCard` 给每条消息挂 `KeyedSubtree(key: itemKey)`）
Element? _itemElement(WidgetTester tester, String text) {
  for (final Element element in find
      .ancestor(of: find.text(text), matching: find.byType(KeyedSubtree))
      .evaluate()) {
    final Widget widget = element.widget;
    if (widget is KeyedSubtree && widget.key is GlobalKey) return element;
  }
  return null;
}

/// 测试宿主：长会话中段，窗口只热一段，更旧的页按 51 条向上补。
class _Harness extends StatefulWidget {
  const _Harness({super.key});

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  final MessageFeed feed = MessageFeed();

  /// 整份会话多少条（真机：几千条）
  final int total = 3000;

  /// 窗口里最旧一条的全局下标
  int offset = 1500;

  final List<ChatMessage> messages = <ChatMessage>[];

  int revision = 0;

  @override
  void initState() {
    super.initState();
    messages.addAll(_page(offset, 200));
    feed.resetAround(offset: offset, total: total, messages: messages);
  }

  List<ChatMessage> _page(int from, int count) => <ChatMessage>[
        for (int i = 0; i < count; i++)
          ChatMessage(
            id: 'm${from + i}',
            role: 'agent',
            content: '消息 ${from + i}',
            timestamp: DateTime(2026, 1, 1, 12, (from + i) % 60),
          ),
      ];

  /// 从最新到最旧（用于挑锚点）。
  Iterable<int> globalFromOldestDescending() sync* {
    for (int i = messages.length - 1; i >= 0; i--) {
      yield offset + i;
    }
  }

  /// 面板向上补一页（51 条）。
  void loadOlder(int count) {
    final int newOffset = offset - count;
    final List<ChatMessage> page = _page(newOffset, count);
    final bool ok = feed.appendOlder(
      offset: newOffset,
      total: total,
      messages: page,
    );
    expect(ok, isTrue);
    setState(() {
      offset = newOffset;
      messages.insertAll(0, page);
      revision++;
    });
  }

  /// 旧侧裁剪：只留最新 [keepRows] 行。
  int trimOlder(int keepRows) {
    final int removed = feed.trimOlder(keepRows);
    if (removed > 0) {
      setState(() {
        revision++;
      });
    }
    return removed;
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        body: MessageList(feed: feed, revision: revision),
      ),
    );
  }
}
