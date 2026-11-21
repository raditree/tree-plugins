import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_default/ui/services/file_open_request.dart';
import 'package:tree_ui_default/ui/widgets/markdown_view.dart';

/// 统一 Markdown 渲染：现代排版、代码块语言条 / 复制键、以及正文路径可点击。
void main() {
  Future<void> pumpMarkdown(
    WidgetTester tester,
    String data, {
    String? baseDir,
  }) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: MarkdownView(data: data, baseDir: baseDir),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  /// 遍历一棵 InlineSpan，收集带 TapGestureRecognizer 的片段。
  List<TextSpan> tappableSpans(WidgetTester tester) {
    final List<TextSpan> out = <TextSpan>[];
    void walk(InlineSpan span) {
      if (span is! TextSpan) return;
      if (span.recognizer is TapGestureRecognizer) out.add(span);
      for (final InlineSpan child in span.children ?? const <InlineSpan>[]) {
        walk(child);
      }
    }

    // 选择交给外层 SelectionArea 之后，块内文本是 `Text.rich` / `RichText`，
    // 不再是每块一个 SelectableText——两种都要收集（老形态留着不影响）。
    for (final SelectableText text in tester.widgetList<SelectableText>(
      find.byType(SelectableText),
    )) {
      final InlineSpan? span = text.textSpan;
      if (span != null) walk(span);
    }
    for (final Text text in tester.widgetList<Text>(find.byType(Text))) {
      final InlineSpan? span = text.textSpan;
      if (span != null) walk(span);
    }
    for (final RichText text in tester.widgetList<RichText>(
      find.byType(RichText),
    )) {
      walk(text.text);
    }
    return out;
  }

  setUp(() {
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws',
      workspaceRoot: r'E:\work\tree',
    );
  });

  testWidgets('代码块：语言条 + 复制键 + 按语言着色', (WidgetTester tester) async {
    await pumpMarkdown(
      tester,
      '```dart\nvoid main() {\n  print("hi");\n}\n```',
    );
    expect(find.text('Dart'), findsOneWidget);
    expect(find.text('复制'), findsOneWidget);
    // 着色后源码被切成多个 span，整段文本仍可被找到
    expect(find.textContaining('void main()', findRichText: true), findsOneWidget);
  });

  testWidgets('标题 / 表格 / 引用都能按 markdown 渲染', (WidgetTester tester) async {
    await pumpMarkdown(
      tester,
      '## 小标题\n\n| a | b |\n| --- | --- |\n| 1 | 2 |\n\n> 引用一行',
    );
    expect(find.text('小标题'), findsOneWidget);
    expect(find.byType(Table), findsOneWidget);
    expect(find.text('引用一行'), findsOneWidget);
  });

  testWidgets('路径链接化不改原文（MarkdownBody.data 仍是用户输入）',
      (WidgetTester tester) async {
    const String data = '看 `lib/ui/a.dart` 与 [文档](docs/a.md)\n\n普通段落';
    await pumpMarkdown(tester, data);
    final MarkdownBody body =
        tester.widget<MarkdownBody>(find.byType(MarkdownBody));
    expect(body.data, data);
  });

  testWidgets('行内代码里的路径点击 → FileOpenRequest', (WidgetTester tester) async {
    final int before = FileOpenRequest.instance.revision;
    await pumpMarkdown(tester, '打开 `lib/ui/widgets/a.dart:12` 看看');

    final List<TextSpan> tappable = tappableSpans(tester);
    expect(tappable, isNotEmpty, reason: '行内代码路径应带点击识别器');
    final TextSpan target = tappable.firstWhere(
      (TextSpan s) => s.toPlainText().contains('lib/ui/widgets/a.dart'),
    );
    (target.recognizer! as TapGestureRecognizer).onTap!();
    await tester.pump();

    expect(FileOpenRequest.instance.path, 'lib/ui/widgets/a.dart');
    expect(FileOpenRequest.instance.revision, before + 1);
  });

  testWidgets('正文裸路径也能点开；外部 URL 不会被当工作区路径', (WidgetTester tester) async {
    final int before = FileOpenRequest.instance.revision;
    final String beforePath = FileOpenRequest.instance.path;
    await pumpMarkdown(
      tester,
      '见 docs/pluginization/recon.md 与 https://example.com/a/b.md',
    );

    final List<TextSpan> tappable = tappableSpans(tester);
    // GFM 的自动链接也给 URL 挂了识别器；点它必须被忽略（带 scheme = 外部链接）
    final TextSpan url = tappable.firstWhere(
      (TextSpan s) => s.toPlainText().contains('example.com'),
    );
    (url.recognizer! as TapGestureRecognizer).onTap!();
    await tester.pump();
    expect(FileOpenRequest.instance.revision, before);
    expect(FileOpenRequest.instance.path, beforePath);

    final TextSpan target = tappable.firstWhere(
      (TextSpan s) => s.toPlainText().contains('docs/pluginization/recon.md'),
    );
    (target.recognizer! as TapGestureRecognizer).onTap!();
    await tester.pump();
    expect(FileOpenRequest.instance.path, 'docs/pluginization/recon.md');
    expect(FileOpenRequest.instance.revision, before + 1);
  });

  testWidgets('SelectionArea 里链接仍能真点开（不是直接调 recognizer）',
      (WidgetTester tester) async {
    final int before = FileOpenRequest.instance.revision;
    // 整段就是这一个链接：点组件中心必然落在链接上
    await pumpMarkdown(tester, '[work-log](work-log.md)', baseDir: 'docs');
    await tester.tap(find.text('work-log', findRichText: true));
    await tester.pumpAndSettle();
    expect(
      FileOpenRequest.instance.revision,
      before + 1,
      reason: 'SelectionArea 不能把链接的 tap 吃掉（点开文件是主流程）',
    );
    expect(FileOpenRequest.instance.path, 'docs/work-log.md');
  });

  testWidgets('Markdown 相对链接按基准目录解析', (WidgetTester tester) async {
    await pumpMarkdown(
      tester,
      '[work-log](work-log.md)',
      baseDir: 'docs/pluginization',
    );
    final List<TextSpan> tappable = tappableSpans(tester);
    final TextSpan target = tappable.firstWhere(
      (TextSpan s) => s.toPlainText().contains('work-log'),
    );
    (target.recognizer! as TapGestureRecognizer).onTap!();
    await tester.pump();
    expect(FileOpenRequest.instance.path, 'docs/pluginization/work-log.md');
  });
}
