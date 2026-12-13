import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/text/markdown/ast.dart';
import 'package:tree_ui_default/ui/text/markdown/graph_parse.dart';
import 'package:tree_ui_default/ui/text/markdown/graph_view.dart';
import 'package:tree_ui_default/ui/text/markdown/html_block_view.dart';
import 'package:tree_ui_default/ui/text/markdown/registry.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';

/// 块渲染注册表（插座⑤ / W-9）与围栏特殊化（P6b）。
///
/// 锁四件事：
/// 1. **注册表真能被查到**：```` ```html ```` / ```` ```mermaid ```` 按语言标识分派；
/// 2. **围栏特殊化能真画出东西**：mermaid `graph TD` 出流程图、不认识就退化成代码块；
/// 3. **降级不许空白**：任何画不出来的情况都要有可见内容（代码块 / 说明文字）；
/// 4. **不越界**：普通代码块（```` ```dart ````）**完全不受影响**，仍是代码块。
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
    // 单测环境不该真去敲 WebView2 平台通道（既不稳，也会留下悬挂定时器）：
    // 明确按"不可用"走降级路径，这条路径正是要验的东西。
    setHtmlWebviewAvailableForTest(false);
  });

  tearDown(() {
    resetHtmlWebviewAvailability();
  });

  group('注册表本身', () {
    test('**不手动初始化**也能取到内建能力（生产路径不依赖调用方记得初始化）', () {
      // 这条用例专门钉一个真缺陷：注册表曾经只提供 `ensureBuiltins()`，却没有任何
      // 生产代码调用它 ⇒ 真机上注册表永远是空的、HTML 与流程图静默失效。
      // 而其它用例都在 setUp 里手动初始化，反而把这个缺陷盖住了。
      MdRendererRegistry.instance.resetForTest();
      expect(MdRendererRegistry.instance.builtinsRegistered, isFalse);

      // 直接走 render.dart 的取用路径（不带任何前置初始化）
      expect(
        MdRendererRegistry.instance.fenceFor('mermaid'),
        isA<MermaidFenceSpecializer>(),
        reason: '取用时就该自带初始化——否则真机上围栏分派永远返回 null',
      );
      expect(MdRendererRegistry.instance.builtinsRegistered, isTrue);
    });

    test('内建注册是幂等的，围栏 token 都已登记', () {
      final MdRendererRegistry registry = MdRendererRegistry.instance
        ..ensureBuiltins();
      registry.ensureBuiltins();
      expect(
        registry.registeredFenceTokens,
        containsAll(<String>['html', 'htm', 'mermaid', 'mmd']),
      );
    });

    test('按围栏 info 取特殊化器：大小写不敏感、忽略参数', () {
      final MdRendererRegistry registry = MdRendererRegistry.instance
        ..ensureBuiltins();
      expect(registry.fenceFor('html'), isA<HtmlFenceSpecializer>());
      expect(registry.fenceFor('HTML'), isA<HtmlFenceSpecializer>());
      expect(registry.fenceFor('mermaid'), isA<MermaidFenceSpecializer>());
      expect(
        registry.fenceFor('mermaid {theme=dark}'),
        isA<MermaidFenceSpecializer>(),
        reason: '围栏 info 带参数时取第一个词',
      );
    });

    test('没登记的语言返回 null（= 按普通代码块渲染）', () {
      final MdRendererRegistry registry = MdRendererRegistry.instance
        ..ensureBuiltins();
      expect(registry.fenceFor('dart'), isNull);
      expect(registry.fenceFor(''), isNull);
      expect(registry.fenceFor(null), isNull);
    });

    test('注册一个自定义特殊化器就能接管某个围栏（插座真的能插）', () {
      final MdRendererRegistry registry = MdRendererRegistry.instance
        ..ensureBuiltins();
      registry.registerFence(const _FakeSpecializer());
      addTearDown(() {
        // 清掉测试插入的登记，避免污染其它用例
        registry.resetForTest();
        registry.ensureBuiltins();
      });
      expect(registry.fenceFor('mygraph'), isA<_FakeSpecializer>());
    });
  });

  group('流程图的围栏渲染', () {
    testWidgets('```mermaid + graph TD 画出流程图（不是代码块）', (tester) async {
      await tester.pumpWidget(host('```mermaid\n'
          'graph TD\n'
          '  A[开始] --> B[结束]\n'
          '```'));
      await tester.pumpAndSettle();

      expect(
        find.byType(GraphView),
        findsOneWidget,
        reason: '认得的 mermaid 图必须真的画成图',
      );
      expect(
        find.byType(MdCodeBlockView),
        findsNothing,
        reason: '画成图之后不该再同时显示源码块',
      );
    });

    testWidgets('不认识的 mermaid（时序图）退化成代码块，原文可见', (tester) async {
      const String source = 'sequenceDiagram\n  A->>B: 你好';
      await tester.pumpWidget(host('```mermaid\n$source\n```'));
      await tester.pumpAndSettle();

      expect(find.byType(GraphView), findsNothing, reason: '画不出来就不许画');
      expect(
        find.byType(MdCodeBlockView),
        findsOneWidget,
        reason: '必须退化成代码块（原文可见），不能空白',
      );
      expect(find.textContaining('sequenceDiagram'), findsWidgets);
    });

    testWidgets('成环的图退化（不画半张错图）', (tester) async {
      await tester.pumpWidget(host('```mermaid\n'
          'graph TD\n  A --> B\n  B --> A\n'
          '```'));
      await tester.pumpAndSettle();
      expect(find.byType(GraphView), findsNothing);
      expect(find.byType(MdCodeBlockView), findsOneWidget);
    });
  });

  group('不越界：普通代码块完全不受影响', () {
    testWidgets('```dart 仍是代码块，没有被任何特殊化器接管', (tester) async {
      await tester.pumpWidget(host('```dart\nvoid main() {}\n```'));
      await tester.pumpAndSettle();

      expect(find.byType(MdCodeBlockView), findsOneWidget);
      expect(find.byType(GraphView), findsNothing);
      expect(find.text('Dart'), findsOneWidget, reason: '语言标签照旧显示（标签是 `Dart` 不是 `dart`）');
    });

    testWidgets('```html 交给 HTML 渲染器（不再是普通代码块）', (tester) async {
      await tester.pumpWidget(host('```html\n<p>你好</p>\n```'));
      await tester.pumpAndSettle();
      // 单测环境没有 WebView2 平台实现：必须走降级路径，且**不空白**
      expect(
        find.byType(MdCodeBlockView).evaluate().isNotEmpty ||
            find.textContaining('HTML').evaluate().isNotEmpty,
        isTrue,
        reason: '无 WebView2 时必须给出可见内容（代码块或说明），不许空白',
      );
    });

    testWidgets('含 <script> 的 html 围栏：不渲染，退化并说明原因', (tester) async {
      await tester.pumpWidget(host('```html\n<script>alert(1)</script>\n```'));
      await tester.pumpAndSettle();
      final bool hasNotice =
          find.textContaining('HTML 未渲染').evaluate().isNotEmpty;
      final bool hasCode =
          find.byType(MdCodeBlockView).evaluate().isNotEmpty;
      expect(hasNotice || hasCode, isTrue);
    });
  });
}

/// 测试用的假特殊化器：证明"注册一行就能接管一个围栏"。
class _FakeSpecializer extends MdFenceSpecializer {
  const _FakeSpecializer();

  @override
  Set<String> get infoTokens => const <String>{'mygraph'};

  @override
  Widget? build(MdRenderContext context, MdCodeBlock block) => const SizedBox(
        key: Key('fake-specializer'),
        height: 10,
      );
}
