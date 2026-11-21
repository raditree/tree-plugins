import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/widgets/markdown_view.dart';

/// 一条消息里的 Markdown **应当是一次可选的整体**（用户 2026-11-21：
/// 「同一个 markdown 渲染块被割裂开了」——拖一次只高亮其中一块、复制也只拿到半截）。
///
/// 原因：`MarkdownBody(selectable: true)` 是**每块一个 `SelectableText`**（段落一块、
/// 标题一块、代码块一块），跨块拖选天然做不到。这里改成外层一个 `SelectionArea`，
/// 断言换成"一次拖拽能跨段选中并整段复制"。
void main() {
  const String twoParagraphs =
      '第一段说的是缺省一块 64 KiB，要更多自己递进 offset。\n'
      '\n'
      '第二段说的是按魔数判断，而不是看扩展名。\n';

  Widget host(String data) => MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: SizedBox(width: 420, child: MarkdownView(data: data)),
          ),
        ),
      );

  String? clipboard;

  setUp(() {
    clipboard = null;
  });

  void installClipboardMock(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard =
              ((call.arguments as Map<dynamic, dynamic>)['text']) as String?;
        }
        return null;
      },
    );
  }

  testWidgets('一次拖拽跨两段：Ctrl+C 拿到的是两段的文字', (WidgetTester tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      installClipboardMock(tester);
      await tester.pumpWidget(host(twoParagraphs));
      await tester.pumpAndSettle();

      final Rect first = tester.getRect(find.textContaining('第一段').first);
      final Rect second = tester.getRect(find.textContaining('第二段').first);

      // 从第一段**首行**首字拖到第二段末尾（段落在 420 宽下会折行，
      // 取垂直中点会落到第二行 → 只能选中后半句，别这么写）
      final Offset start = first.topLeft + const Offset(2, 6);
      final Offset end = second.topRight + Offset(-4, second.height / 2);
      final TestGesture g = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 40));
      const int steps = 40;
      for (int i = 1; i <= steps; i++) {
        await g.moveTo(Offset.lerp(start, end, i / steps)!);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await tester.pumpAndSettle();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();

      expect(clipboard, isNotNull, reason: '拖选后 Ctrl+C 应有内容');
      expect(
        clipboard,
        contains('第一段'),
        reason: '起点那一段要在选区里',
      );
      expect(
        clipboard,
        contains('第二段'),
        reason: '一次拖拽必须能跨段——每块一个 SelectableText 时这里只剩第一段',
      );
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
