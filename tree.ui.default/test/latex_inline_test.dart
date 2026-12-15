import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/text/latex/latex_view.dart';
import 'package:tree_ui_default/ui/text/markdown/ast.dart';
import 'package:tree_ui_default/ui/text/markdown/block_parser.dart';
import 'package:tree_ui_default/ui/text/markdown/inline_parser.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';

/// RENDER M4：把 `$…$` / `$$…$$` 接进解析与渲染（排版由 M3 的 `LatexView` 负责）。
///
/// 重点不是"公式排得好不好看"（那是 M3），而是：
/// 1. `$…$` 能被认出来，且产出**不含 `$`** 的 `MdLatex(source)`；
/// 2. 独占一行的 `$$…$$` 是**块级**（`display: true`），不吃掉别的段落；
/// 3. **不许吞 shell 的美元符**：`$HOME` / `$1` / `${VAR}` / `$x$y` 都保持字面量；
/// 4. 代码段 / 代码块里的 `$` 一个都不解析。
void main() {
  /// 行内序列 → 纯文本（验证"字符一个都没丢"）。
  String plain(List<MdInline> inlines) {
    final StringBuffer out = StringBuffer();
    void walk(List<MdInline> list) {
      for (final MdInline inline in list) {
        switch (inline) {
          case MdText(:final String text):
            out.write(text);
          case MdCodeSpan(:final String code):
            out.write(code);
          case MdStrong(:final List<MdInline> children):
          case MdEm(:final List<MdInline> children):
          case MdDel(:final List<MdInline> children):
          case MdLink(:final List<MdInline> children):
            walk(children);
          case MdEmbed(:final String label):
            // P5 起 `[](p)` / `![](p)` 是独立节点；纯文本化只留 label
            // （空 label 的卡片显示文件名，但那是"卡"不是正文，不计入文字流）
            out.write(label);
          case MdLatex(:final String source):
            out.write(source);
        }
      }
    }

    walk(inlines);
    return out.toString();
  }

  group('行内公式', () {
    test(r'$x_1$ 产出一个 MdLatex（inline），source 不含 $', () {
      final List<MdInline> inlines = parseInlines(r'前 $x_1$ 后');
      final List<MdLatex> maths = inlines.whereType<MdLatex>().toList();
      expect(maths, hasLength(1));
      expect(maths.single.source, 'x_1');
      expect(maths.single.display, isFalse);
      expect(plain(inlines), '前 x_1 后', reason: r'两侧的 `$` 被吃掉，公式体保留');
    });

    test(r'$HOME / $1 / ${VAR} / $x$y 都不当公式（一个字符都不许丢）', () {
      const List<String> literals = <String>[
        r'$HOME',
        r'rm -rf $1',
        r'echo ${VAR} 与 $HOME/bin',
        r'a$b$c',
        r'price $5 to $10',
        r'echo $x$y',
      ];
      for (final String text in literals) {
        final List<MdInline> inlines = parseInlines(text);
        expect(inlines.whereType<MdLatex>(), isEmpty, reason: '不该被解析成公式：$text');
        expect(plain(inlines), text, reason: '美元符必须原样留着：$text');
      }
    });

    test(r'反斜杠转义 `\$` 也保持字面量', () {
      final List<MdInline> inlines = parseInlines(r'价格 \$5 起');
      expect(inlines.whereType<MdLatex>(), isEmpty);
      expect(plain(inlines), r'价格 $5 起', reason: '`\$` 是转义写法');
    });

    test(r'同一行里多个公式各自成节点', () {
      final List<MdLatex> maths =
          parseInlines(r'$a$ 与 $b^2$').whereType<MdLatex>().toList();
      expect(maths.map((MdLatex m) => m.source).toList(), <String>['a', 'b^2']);
    });
  });

  group('块级公式', () {
    test(r'跨行的 $$…$$ 是一个 display 公式块', () {
      final MdDocument doc =
          parseMarkdown(<String>[r'$$', r'\int_a^b f(x)\,dx', r'$$'].join('\n'));
      expect(doc.blocks, hasLength(1), reason: '整段只应剩一个块');

      final MdParagraph paragraph = doc.blocks.single as MdParagraph;
      final MdLatex latex = paragraph.inlines.single as MdLatex;
      expect(latex.display, isTrue);
      expect(latex.source, r'\int_a^b f(x)\,dx');
    });

    test(r'同一行闭合的 $$…$$ 也是块级', () {
      final MdLatex latex = (parseMarkdown(r'$$\frac{1}{2}$$').blocks.single
              as MdParagraph)
          .inlines
          .single as MdLatex;
      expect(latex.display, isTrue);
      expect(latex.source, r'\frac{1}{2}');
    });

    test(r'`$$x$$` 行尾还有字时不认成块级公式（宁可退回文本）', () {
      final MdDocument doc = parseMarkdown(r'$$x$$ 后面还有字');
      final MdParagraph paragraph = doc.blocks.single as MdParagraph;
      expect(paragraph.inlines.whereType<MdLatex>(), isEmpty);
      expect(plain(paragraph.inlines), r'$$x$$ 后面还有字',
          reason: '写歪的一行不许把半篇文章吃进公式');
    });

    test(r'块级公式前后还能有别的块', () {
      final MdDocument doc = parseMarkdown(<String>[
        '上面一段话。',
        '',
        r'$$a^2+b^2=c^2$$',
        '',
        '下面一段话。',
      ].join('\n'));
      expect(doc.blocks, hasLength(3));
      expect(doc.blocks[0], isA<MdParagraph>());
      expect(
        ((doc.blocks[1] as MdParagraph).inlines.single as MdLatex).display,
        isTrue,
      );
      expect(doc.blocks[2], isA<MdParagraph>());
    });

    // ── 2026-12-13 回归：未闭合的 `$$` 绝不许吞掉后续正文 ──────────────
    //
    // 旧实现"没闭合就吃到文末"（与未闭合代码块同口径）。后果不是"多认一个公式"，
    // 而是**后面的正文被塞进公式体**，再按"公式源码"绘制 —— 那些正文既不再解析
    // Markdown，也不能点链接，等于被吞掉。流式输出被截断时这是常态。
    test(r'未闭合的 $$ 不吞正文：后面每一行仍按正文解析', () {
      final MdDocument doc = parseMarkdown(<String>[
        '一段说明。',
        '',
        r'$$',
        r'x = 1',
        '',
        '这段正文本来应该正常显示。',
        '- 而且这一条还应当是个列表',
      ].join('\n'));

      final Iterable<MdLatex> displays = doc.blocks
          .whereType<MdParagraph>()
          .expand((MdParagraph p) => p.inlines)
          .whereType<MdLatex>()
          .where((MdLatex l) => l.display);
      expect(displays, isEmpty, reason: '未闭合 ⇒ 不是块级公式');

      // 关键断言：正文与列表都还在（没有被塞进公式体）。
      expect(
        doc.blocks.any(
          (MdBlock b) =>
              b is MdParagraph &&
              plain(b.inlines).contains('这段正文本来应该正常显示。'),
        ),
        isTrue,
        reason: '正文必须仍然是正文',
      );
      expect(
        doc.blocks.whereType<MdList>(),
        isNotEmpty,
        reason: '列表必须仍然被解析成列表（进了公式体就不再是列表了）',
      );
    });

    test(r'未闭合的 $$ 出现在文末（没有后续正文）也不抛异常', () {
      final MdDocument doc = parseMarkdown(<String>[
        '说明。',
        '',
        r'$$',
        r'x = 1',
      ].join('\n'));
      expect(doc.blocks, isNotEmpty);
      expect(
        doc.blocks
            .whereType<MdParagraph>()
            .expand((MdParagraph p) => p.inlines)
            .whereType<MdLatex>(),
        isEmpty,
      );
    });
  });

  group(r'代码里的 $ 不解析', () {
    test(r'行内代码段里的 `$x$` 原样留在代码段里', () {
      final List<MdInline> inlines = parseInlines(r'`$x$` 与 $y$');
      expect(inlines.whereType<MdCodeSpan>().single.code, r'$x$');
      final List<MdLatex> maths = inlines.whereType<MdLatex>().toList();
      expect(maths, hasLength(1),
          reason: r'只有代码段外面那个 `$y$` 是公式');
      expect(maths.single.source, 'y');
    });

    test(r'围栏代码块里的 `$` 一行都不解析', () {
      final MdDocument doc =
          parseMarkdown(<String>['```bash', r'echo $HOME 与 $x$', '```'].join('\n'));
      final MdCodeBlock code = doc.blocks.single as MdCodeBlock;
      expect(code.code, r'echo $HOME 与 $x$');
    });
  });

  group('渲染接线', () {
    Widget host(String data) => MaterialApp(
          theme: AppTheme.light(const Color(0xFF00FF8C)),
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(12),
              child: SizedBox(width: 460, child: MarkdownText(data: data)),
            ),
          ),
        );

    testWidgets(r'行内公式渲染成 LatexView（display: false）', (WidgetTester tester) async {
      await tester.pumpWidget(host(r'质能方程 $E=mc^2$ 收尾'));
      await tester.pumpAndSettle();

      final LatexView view = tester.widget<LatexView>(find.byType(LatexView));
      expect(view.source, r'E=mc^2');
      expect(view.display, isFalse);
      expect(find.textContaining('质能方程'), findsOneWidget,
          reason: '公式前后的正文还在');
    });

    testWidgets(r'块级公式独占一行并居中（display: true）', (WidgetTester tester) async {
      await tester.pumpWidget(host(r'$$\int_0^1 x\,dx$$'));
      await tester.pumpAndSettle();

      final LatexView view = tester.widget<LatexView>(find.byType(LatexView));
      expect(view.display, isTrue);
      expect(view.source, r'\int_0^1 x\,dx');
      expect(find.byType(Align), findsWidgets, reason: '块级公式居中');
    });

    // ── 2026-12-15 回归：屏幕上绝不许出现反斜杠 ────────────────────────
    //
    // 真实公式截图暴露过这个问题：`\big(` / `\logits` / `\boxed` 这类没被认识的
    // 命令**连反斜杠一起画了出来**，满屏 `\big` `\Big`，看起来像程序出错。
    // 现在的口径是：认识的命令照常排版，不认识的**只画命令名**（去掉反斜杠）。
    testWidgets(r'不认识的命令只显示名字，不显示反斜杠', (WidgetTester tester) async {
      await tester.pumpWidget(
        host(r'$$\logits = W h + \softmax(x) + \myop(y)$$'),
      );
      await tester.pumpAndSettle();

      // 渲染出来的所有文本里不许有反斜杠。
      final List<String> rendered = <String>[];
      for (final Text t in tester.widgetList<Text>(find.byType(Text))) {
        final String? data = t.data ?? t.textSpan?.toPlainText();
        if (data != null) rendered.add(data);
      }
      final List<String> withBackslash =
          rendered.where((String s) => s.contains(r'\')).toList();
      expect(
        withBackslash,
        isEmpty,
        reason: '屏幕上出现了反斜杠：$withBackslash（用户会以为程序出错）',
      );
      // 命令名本身要留着（不猜、不丢信息）。
      expect(find.textContaining('logits'), findsWidgets);
    });

    testWidgets(r'\big / \Big / \boxed 这些常见命令不再裸露', (WidgetTester tester) async {
      // 截图里出现过的原样写法。
      await tester.pumpWidget(
        host(r'$$\boxed{\Delta = clamp\Big(softplus\big(x\big)\Big)}$$'),
      );
      await tester.pumpAndSettle();

      final List<String> rendered = <String>[];
      for (final Text t in tester.widgetList<Text>(find.byType(Text))) {
        final String? data = t.data ?? t.textSpan?.toPlainText();
        if (data != null) rendered.add(data);
      }
      for (final String bad in <String>[r'\big', r'\Big', r'\boxed']) {
        expect(
          rendered.any((String s) => s.contains(bad)),
          isFalse,
          reason: '`$bad` 被画到屏幕上了',
        );
      }
      // 内容必须还在（`\boxed` 不画框，但里面的式子要排出来）。
      expect(find.textContaining('clamp'), findsWidgets);
    });
  });
}
