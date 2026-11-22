import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';

/// 回归测试：用户上滚进入阅读模式后，底部推送新工具卡片，
/// 视口内容必须保持稳定（不滚回最新端、也不发生任何漂移）。
///
/// 路线 2（用户 2026-11-22）：新消息在阅读期进 [MessageFeed] 的缓冲，
/// 列表根本看不到，因此这一条从"列表补偿正确"退化成"模型冻结正确"。
void main() {
  testWidgets('阅读模式推送工具卡片：视口内容位置不变', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key));
    await tester.pumpAndSettle();

    // 往上翻 = 看更旧内容 → 进入阅读模式（反向列表：pixels 增大）
    tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .jumpTo(420);
    await tester.pumpAndSettle();

    // 选择一条当前可见的历史消息作为锚点
    final Finder anchor = find.text('msg-20');
    expect(anchor, findsOneWidget);
    final double beforeDy = tester.getTopLeft(anchor).dy;

    // 推送一个工具调用卡片：末尾新增一条消息 + revision 递增
    key.currentState!.pushToolCard();
    await tester.pumpAndSettle();

    expect(key.currentState!.feed.bufferedCount, 1,
        reason: '阅读期新消息进缓冲（模型层冻结，列表不重建那一侧）');
    // 锚点消息仍在视口内，且屏幕位置不变（无被动下滚、无漂移）
    expect(anchor, findsOneWidget);
    final double afterDy = tester.getTopLeft(anchor).dy;
    expect(
      (afterDy - beforeDy).abs(),
      lessThan(1.0),
      reason: '推送工具卡片后视口内容发生偏移：before=$beforeDy after=$afterDy',
    );
  });
}

class _Harness extends StatefulWidget {
  const _Harness({super.key});

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  /// 30 条历史文本消息，内容唯一（user 角色：SelectableText 渲染，
  /// find.text 可直接匹配，且单行高度恒定）
  final List<ChatMessage> messages = <ChatMessage>[
    for (int i = 1; i <= 30; i++)
      ChatMessage(
        id: 'm$i',
        role: 'user',
        content: 'msg-$i',
        timestamp: DateTime(2026, 1, 1),
      ),
  ];

  final MessageFeed feed = MessageFeed();
  int revision = 0;

  @override
  void initState() {
    super.initState();
    feed.resetTail(offset: 0, total: messages.length, messages: messages);
  }

  /// 推送一个工具调用卡片：末尾新增一条消息 + revision 递增
  void pushToolCard() {
    final ChatMessage tool = ChatMessage(
      id: 'tool-1',
      role: 'agent',
      content: '',
      timestamp: DateTime(2026, 1, 1),
      kind: 'tool',
      toolName: 'read',
      toolArguments: <String, dynamic>{'path': 'lib/main.dart'},
    );
    setState(() {
      messages.add(tool);
      feed.appendTail(tool);
      revision++;
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 400,
          height: 600,
          child: MessageList(feed: feed, revision: revision),
        ),
      ),
    );
  }
}
