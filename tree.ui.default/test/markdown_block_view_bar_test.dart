import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/text/markdown/block_view_bar.dart';
import 'package:tree_ui_default/ui/text/markdown/graph_parse.dart';
import 'package:tree_ui_default/ui/text/markdown/graph_view.dart';
import 'package:tree_ui_default/ui/text/markdown/html_block_view.dart';
import 'package:tree_ui_default/ui/text/markdown/registry.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/text/markdown/styles.dart';

/// 块右上角「预览 / 源码」切换与「全屏」（用户 2026-12-13 要求）。
///
/// 锁五件事：
/// 1. **三种块都有全屏**（HTML / 流程图 / 普通代码块）；
/// 2. **HTML 与流程图有预览/源码切换**，普通代码块**没有**（代码本来只有一种呈现）；
/// 3. **切到源码还能切回来**（工具条常驻——否则就是死路，这是最容易被忽略的可用性缺陷）；
/// 4. **全屏里带同款切换**，且与行内用同一个内容构建回调（两处长得一样）；
/// 5. **全屏不吃行内的高度上限**（行内 420/480 是为了不把消息撑爆，全屏不该继承）。
void main() {
  Widget host(String data, {double width = 520}) {
    return MaterialApp(
      theme: AppTheme.light(const Color(0xFF00FF8C)),
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(16),
          child: SizedBox(
            width: width,
            child: MarkdownText(data: data, fontSize: 14, height: 1.55),
          ),
        ),
      ),
    );
  }

  setUp(() {
    MdRendererRegistry.instance.ensureBuiltins();
    clearGraphMemo();
    // 单测不真去敲 WebView2 平台通道：明确按"不可用"走 HTML 的降级路径。
    setHtmlWebviewAvailableForTest(false);
  });

  tearDown(resetHtmlWebviewAvailability);

  group('普通代码块：只有全屏，没有预览/源码', () {
    testWidgets('有「全屏」按钮，没有「预览」「源码」', (WidgetTester tester) async {
      await tester.pumpWidget(host('```dart\nvoid main() {}\n```'));
      await tester.pumpAndSettle();

      expect(find.text('全屏'), findsOneWidget);
      expect(find.text('预览'), findsNothing, reason: '代码块只有一种呈现方式，给切换会误导');
      expect(find.text('源码'), findsNothing);
      expect(find.text('Dart'), findsOneWidget, reason: '语言标签照旧');
    });

    testWidgets('点全屏打开对话框，里面能看到完整代码', (WidgetTester tester) async {
      await tester.pumpWidget(host('```dart\nvoid main() {}\n```'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('全屏'));
      await tester.pumpAndSettle();

      expect(find.byType(Dialog), findsOneWidget);
      // 全屏里也有代码正文（行内一份 + 全屏一份）
      expect(find.textContaining('void main'), findsNWidgets(2));
      // 全屏里的关闭键
      expect(find.byIcon(Icons.close), findsOneWidget);
    });

    testWidgets('全屏可以关掉（Esc / 关闭键）', (WidgetTester tester) async {
      await tester.pumpWidget(host('```dart\nvoid main() {}\n```'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全屏'));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);

      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing, reason: '点关闭键必须退出全屏');
    });
  });

  group('流程图：预览 / 源码 + 全屏', () {
    const String source = 'graph TD\n  A[开始] --> B[结束]';

    testWidgets('默认预览出图；切源码显示 mermaid 原文；还能切回', (WidgetTester tester) async {
      await tester.pumpWidget(host('```mermaid\n$source\n```'));
      await tester.pumpAndSettle();

      // 预览态：画出来了，且有切换与全屏
      expect(find.byType(GraphView), findsOneWidget);
      expect(find.text('预览'), findsOneWidget);
      expect(find.text('源码'), findsOneWidget);
      expect(find.text('全屏'), findsOneWidget);

      // 切源码
      await tester.tap(find.text('源码'));
      await tester.pumpAndSettle();
      expect(find.textContaining('graph TD'), findsWidgets,
          reason: '源码态要显示 mermaid 原文');
      expect(
        find.text('预览'),
        findsOneWidget,
        reason: '**工具条必须常驻**：否则切到源码后没有入口切回来',
      );

      // 切回预览
      await tester.tap(find.text('预览'));
      await tester.pumpAndSettle();
      expect(find.textContaining('graph TD'), findsNothing,
          reason: '回到预览后不该再把原文本摊在正文里');
    });

    testWidgets('全屏里带同款切换，且切换真的生效', (WidgetTester tester) async {
      await tester.pumpWidget(host('```mermaid\n$source\n```'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('全屏'));
      await tester.pumpAndSettle();

      expect(find.byType(Dialog), findsOneWidget);
      // 切换控件在全屏里也有一份（行内那份仍在树上但被遮挡，所以是 2 份）
      expect(find.text('预览'), findsNWidgets(2));
      expect(find.text('源码'), findsNWidgets(2));

      // 在全屏自己那份切换上点「源码」（`.last` = 对话框里那个）
      await tester.tap(find.text('源码').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('graph TD'), findsWidgets,
          reason: '全屏里的切换必须生效（否则那个按钮就是假的）');
      // 关闭对话框后回到行内，行内仍是预览态（两处状态各自独立）
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      expect(find.byType(GraphView), findsOneWidget, reason: '行内回到预览');
    });

    testWidgets('退化（不认识语法）时不出图，也就没有切换按钮', (WidgetTester tester) async {
      await tester.pumpWidget(host('```mermaid\nsequenceDiagram\n  A->>B: 你好\n```'));
      await tester.pumpAndSettle();

      expect(find.byType(GraphView), findsNothing, reason: '不支持就退化');
      expect(find.byType(MdCodeBlockView), findsOneWidget,
          reason: '退化成代码块（原文可见）');
      expect(find.text('预览'), findsNothing,
          reason: '已经退化成代码块了，不该再冒出切换按钮');
    });
  });

  group('HTML：预览 / 源码 + 全屏', () {
    testWidgets('有预览/源码切换与全屏（无 WebView2 时预览退化成代码块）',
        (WidgetTester tester) async {
      await tester.pumpWidget(host('```html\n<p>你好</p>\n```'));
      await tester.pumpAndSettle();

      // 工具条在（即使 webview 不可用，也要能全屏 / 切源码）
      expect(find.text('预览'), findsOneWidget);
      expect(find.text('源码'), findsOneWidget);
      expect(find.text('全屏'), findsOneWidget);
      // 没有 WebView2 ⇒ 退化路径必须给出可见内容，不能空白
      expect(find.textContaining('HTML 未渲染'), findsOneWidget,
          reason: '无运行时时要说明原因，而不是留个空白框');
    });

    testWidgets('切到源码能看到 HTML 原文', (WidgetTester tester) async {
      await tester.pumpWidget(host('```html\n<p>你好</p>\n```'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('源码'));
      await tester.pumpAndSettle();
      expect(find.textContaining('<p>你好</p>'), findsWidgets,
          reason: '源码态要显示 HTML 原文');
    });
  });

  group('切换状态不跨渲染保留（用户 2026-12-13 口径）', () {
    testWidgets('换一份数据重建 ⇒ 回到「预览」', (WidgetTester tester) async {
      await tester.pumpWidget(host('```mermaid\ngraph TD\n  A --> B\n```'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('源码'));
      await tester.pumpAndSettle();
      expect(find.textContaining('graph TD'), findsWidgets);

      // 换一份源代码（State 会重建）⇒ 应回到预览
      await tester.pumpWidget(host('```mermaid\ngraph TD\n  C --> D\n```'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('graph TD'),
        findsNothing,
        reason: '切换态是组件内状态，不跨渲染保留',
      );
    });
  });

  group('工具条本身', () {
    testWidgets('高度取共用常量（标尺与实测同源，不写死数字）',
        (WidgetTester tester) async {
      await tester.pumpWidget(host('```mermaid\ngraph TD\n  A --> B\n```'));
      await tester.pumpAndSettle();

      final MdStyles styles = MdStyles.of(
        tester.element(find.byType(MarkdownText)),
        fontSize: 14,
        height: 1.55,
      );
      final Size size = tester.getSize(find.byType(BlockViewBar).first);
      expect(
        size.height,
        styles.codeLabelRowHeight,
        reason: '工具条高度必须是 MdStyles 里那个常量——'
            '写死数字会让标尺与实测漂（中栏是布局前算高度的模型）',
      );
    });
  });
}
