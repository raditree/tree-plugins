import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_radius.dart';
import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/widgets/markdown_view.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';

import 'support/message_feed_test_utils.dart';

/// 消息气泡的现代外观口径（用户 2026-11-21 的截图「这个看上去好老啊」）：
/// 复制键浮在正文右上角、把第一行字压掉，选区又是一整块不透明的高饱和青。
///
/// 这里锁住四件事：
/// 1. 复制键在正文**下方**的动作行里，不与任何正文重叠；
/// 2. 动作行**恒定占位**：悬停进出、复制反馈都不改气泡高度（消息列表是窗口化
///    懒加载的，一格高度变化会牵动滚动补偿）；
/// 3. 用户气泡右下角收一档（聊天气泡的收角），模型卡片带一层极浅投影；
/// 4. 文字选区是**半透明**的主题色薄涂（不吃掉正文，见 theme_neutral_test）。
void main() {
  const Color accent = Color(0xFF00FF8C);
  const String longContent =
      '审完了。后端 / 前端 / 门禁都绿（1031 / 110 / compileall / vue-tsc / build），'
      'L1/L2/L8/L9 的代码、文档、测试都能对得上。\n\n'
      '但有 3 处实打实的偏差和 3 处措辞 / 口径问题。';

  String? clipboardText;

  setUp(() {
    clipboardText = null;
  });

  /// 拦截剪贴板写入（真实通道在测试里没有实现，不接管的话复制动作会抛
  /// MissingPluginException，"已复制"永远不出现）
  void installClipboardMock(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          clipboardText =
              ((call.arguments as Map<dynamic, dynamic>)['text']) as String?;
        }
        return null;
      },
    );
  }

  Widget listOf(List<ChatMessage> messages) => MaterialApp(
        theme: AppTheme.light(accent),
        home: Scaffold(body: MessageList(feed: feedOf(messages), revision: 0)),
      );

  ChatMessage agentMsg(String content, {bool streaming = false}) => ChatMessage(
        id: 'a1',
        role: 'agent',
        content: content,
        timestamp: DateTime(2026, 11, 21, 14, 32),
        isStreaming: streaming,
      );

  ChatMessage userMsg(String content) => ChatMessage(
        id: 'u1',
        role: 'user',
        content: content,
        timestamp: DateTime(2026, 11, 21, 14, 30),
      );

  /// 模型卡片 = 唯一带投影的 Container（投影是这一版给卡片加的"抬一层"）；
  /// 不用"MarkdownView 的祖先"——流式那一格不画 markdown（见 _buildContent）。
  Finder cardFinder() => find
      .byWidgetPredicate((Widget w) =>
          w is Container &&
          w.decoration is BoxDecoration &&
          ((w.decoration! as BoxDecoration).boxShadow?.isNotEmpty ?? false))
      .first;

  BoxDecoration cardDecoration(WidgetTester tester) =>
      tester.widget<Container>(cardFinder()).decoration! as BoxDecoration;

  /// 鼠标悬停到目标组件上（桌面平台才有 hover）
  Future<TestGesture> hoverOn(WidgetTester tester, Finder target) async {
    final TestGesture g =
        await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: Offset.zero);
    await tester.pump();
    await g.moveTo(tester.getCenter(target));
    await tester.pumpAndSettle();
    return g;
  }

  testWidgets('复制键在正文下方：不压住任何一行字', (WidgetTester tester) async {
    await tester.pumpWidget(listOf(<ChatMessage>[agentMsg(longContent)]));
    await tester.pumpAndSettle();

    final TestGesture g = await hoverOn(tester, cardFinder());
    expect(find.text('复制'), findsOneWidget, reason: '悬停后键才出现');

    final Rect body = tester.getRect(find.byType(MarkdownView).first);
    final Rect chip = tester.getRect(find.text('复制'));
    expect(
      chip.top,
      greaterThanOrEqualTo(body.bottom - 0.5),
      reason: '复制键压到正文了：body=$body chip=$chip'
          '（旧实现 `Positioned(top: -8, right: -8)` 就压在第一行字上）',
    );

    await g.removePointer();
    await tester.pumpAndSettle();
  });

  testWidgets('动作行恒定占位：悬停进出、复制反馈都不改气泡高度',
      (WidgetTester tester) async {
    installClipboardMock(tester);
    await tester.pumpWidget(listOf(<ChatMessage>[agentMsg(longContent)]));
    await tester.pumpAndSettle();

    final double idle = tester.getSize(cardFinder()).height;

    final TestGesture g = await hoverOn(tester, cardFinder());
    expect(
      tester.getSize(cardFinder()).height,
      idle,
      reason: '悬停让气泡长高了 ⇒ 消息流会跟着跳（动作行必须常驻占位）',
    );

    await tester.tap(find.text('复制'));
    await tester.pumpAndSettle();
    expect(clipboardText, longContent, reason: '复制的是整条 markdown 原文');
    expect(find.text('已复制'), findsOneWidget, reason: '反馈就在键上（不弹 SnackBar）');
    expect(
      tester.getSize(cardFinder()).height,
      idle,
      reason: '「复制」→「已复制」换了图标与字，但行高不能被撑开',
    );

    // 复位计时器走完，别把定时器留到下一个用例
    await tester.pump(const Duration(milliseconds: 1600));
    expect(find.text('复制'), findsOneWidget, reason: '复位后又能再复制一次');

    await g.removePointer();
    await tester.pumpAndSettle();
    expect(
      tester.getSize(cardFinder()).height,
      idle,
      reason: '移开鼠标又把高度还回去了 ⇒ 进出不对称',
    );
  });

  testWidgets('流式输出中动作行仍是占位（悬停也不出复制键）', (WidgetTester tester) async {
    await tester.pumpWidget(
      listOf(<ChatMessage>[agentMsg(longContent, streaming: true)]),
    );
    await tester.pump();

    final double streaming = tester.getSize(cardFinder()).height;
    final TestGesture g = await hoverOn(tester, cardFinder());
    expect(find.text('复制'), findsNothing, reason: '内容还在变，不给复制入口');

    await g.removePointer();
    await tester.pump();
    expect(
      tester.getSize(cardFinder()).height,
      streaming,
      reason: '悬停进出不该改高度（流式封口也一样：行是常驻的）',
    );
  });

  testWidgets('卡片有极浅投影；用户气泡右下角收一档（聊天气泡收角）',
      (WidgetTester tester) async {
    await tester.pumpWidget(listOf(<ChatMessage>[
      userMsg('这是我说的'),
      agentMsg(longContent),
    ]));
    await tester.pumpAndSettle();

    final BoxDecoration card = cardDecoration(tester);
    expect(card.boxShadow, isNotNull, reason: '模型卡片要有一层投影把卡片抬起来');
    expect(
      card.boxShadow!.single.blurRadius,
      greaterThanOrEqualTo(8),
      reason: '投影太硬就成了假描边',
    );
    expect(
      card.boxShadow!.single.color.a,
      lessThan(0.2),
      reason: '浅色下的投影必须是"几乎看不见的一层"，不能糊成黑边',
    );
    expect(
      card.borderRadius,
      BorderRadius.circular(AppRadius.md),
      reason: '模型卡片是整块卡片，四角同档',
    );

    BoxDecoration? userBubble;
    for (final Container c
        in tester.widgetList<Container>(find.byType(Container))) {
      final Decoration? d = c.decoration;
      if (d is BoxDecoration && d.color == AppTheme.userBubbleLight) {
        userBubble = d;
        break;
      }
    }
    expect(userBubble, isNotNull);
    expect(
      userBubble!.borderRadius,
      const BorderRadius.only(
        topLeft: Radius.circular(AppRadius.md),
        topRight: Radius.circular(AppRadius.md),
        bottomLeft: Radius.circular(AppRadius.md),
        bottomRight: Radius.circular(AppRadius.xs),
      ),
      reason: '用户气泡靠右对齐，右下角收一档才像"说话的气泡"',
    );
  });
}
