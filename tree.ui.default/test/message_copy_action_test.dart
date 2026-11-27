import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';

import 'support/message_feed_test_utils.dart';

/// 消息的"轻交互"口径（RENDER M1 之后：纯文本 + 悬停才出现的动作键）。
///
/// 这里锁三件事：
/// 1. 复制键在正文**下方**的动作行里，不与任何正文重叠；
/// 2. 动作行**恒定占位**：悬停进出、复制反馈都不改这一格的高度（消息列表是窗口化
///    懒加载的，一格高度变化会牵动滚动补偿）；
/// 3. 流式输出期间不给复制入口。
///
/// 卡片底 / 投影 / 描边随"取消卡片"一起没了，形状口径见 `message_render_test.dart`。
void main() {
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
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(body: MessageList(feed: feedOf(messages), revision: 0)),
      );

  ChatMessage agentMsg(String content, {bool streaming = false}) => ChatMessage(
        id: 'a1',
        role: 'agent',
        content: content,
        timestamp: DateTime(2026, 11, 21, 14, 32),
        isStreaming: streaming,
      );

  /// 正文（agent 消息现在的渲染体）
  Finder bodyFinder() => find.byType(MarkdownText).first;

  /// 悬停：桌面平台才有 hover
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

    final TestGesture g = await hoverOn(tester, bodyFinder());
    expect(find.text('复制'), findsOneWidget, reason: '悬停后键才出现');

    final Rect body = tester.getRect(bodyFinder());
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

  testWidgets('动作行恒定占位：悬停进出、复制反馈都不改这条消息的高度',
      (WidgetTester tester) async {
    installClipboardMock(tester);
    await tester.pumpWidget(listOf(<ChatMessage>[agentMsg(longContent)]));
    await tester.pumpAndSettle();

    // 反向列表里条目贴底布局：消息长高会让正文顶边往上移，所以正文顶边就是
    // 这条消息高度的探针（不需要再靠"卡片容器"取尺寸）。
    final double idle = tester.getTopLeft(bodyFinder()).dy;

    final TestGesture g = await hoverOn(tester, bodyFinder());
    expect(
      tester.getTopLeft(bodyFinder()).dy,
      idle,
      reason: '悬停让消息长高了 ⇒ 消息流会跟着跳（动作行必须常驻占位）',
    );

    await tester.tap(find.text('复制'));
    await tester.pumpAndSettle();
    expect(clipboardText, longContent, reason: '复制的是整条 markdown 原文');
    expect(find.text('已复制'), findsOneWidget, reason: '反馈就在键上（不弹 SnackBar）');
    expect(
      tester.getTopLeft(bodyFinder()).dy,
      idle,
      reason: '「复制」→「已复制」换了图标与字，但行高不能被撑开',
    );

    // 复位计时器走完，别把定时器留到下一个用例
    await tester.pump(const Duration(milliseconds: 1600));
    expect(find.text('复制'), findsOneWidget, reason: '复位后又能再复制一次');

    await g.removePointer();
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(bodyFinder()).dy,
      idle,
      reason: '移开鼠标又把高度还回去了 ⇒ 进出不对称',
    );
  });

  testWidgets('流式输出中动作行仍是占位（悬停也不出复制键）', (WidgetTester tester) async {
    await tester.pumpWidget(
      listOf(<ChatMessage>[agentMsg(longContent, streaming: true)]),
    );
    await tester.pump();

    // 流式期间正文是逐字揭示的纯文本（不排 markdown），探针取那段 RichText 的顶边
    final Finder streamingBody = find.byType(RichText).first;
    final double idle = tester.getTopLeft(streamingBody).dy;
    final TestGesture g = await hoverOn(tester, streamingBody);
    expect(find.text('复制'), findsNothing, reason: '内容还在变，不给复制入口');

    await g.removePointer();
    await tester.pump();
    expect(
      tester.getTopLeft(streamingBody).dy,
      idle,
      reason: '悬停进出不该改高度（流式封口也一样：行是常驻的）',
    );
  });
}
