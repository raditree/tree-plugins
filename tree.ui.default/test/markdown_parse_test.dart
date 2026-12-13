import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/text/markdown/ast.dart';
import 'package:tree_ui_default/ui/text/markdown/block_parser.dart';
import 'package:tree_ui_default/ui/text/markdown/inline_parser.dart';

/// 自研 Markdown 引擎的解析口径（RENDER M1，计划 §4.2）。
///
/// 这里只测**纯函数**（块扫描 / 行内扫描 / 记忆化），渲染形态在
/// `message_render_test.dart` 里按 widget 断言。
void main() {
  group('块解析', () {
    test('首批九项：代码块 / 标题 / 段落 / 无序 / 有序 / 引用 / 分隔线', () {
      final MdDocument doc = parseMarkdown(<String>[
        '# 标题',
        '',
        '第一段里先来两个段落，中间空一行。',
        '',
        '```dart',
        'void main() {',
        '  run();',
        '}',
        '```',
        '',
        '- 甲',
        '- 乙',
        '  - 乙一',
        '',
        '1. 一',
        '2. 二',
        '',
        '> 引用一节',
        '',
        '---',
      ].join('\n'));

      expect(doc.blocks.length, 7, reason: '七个块，顺序与原文一致');
      expect(doc.blocks[0], isA<MdHeading>());
      expect((doc.blocks[0] as MdHeading).level, 1);
      expect(doc.blocks[1], isA<MdParagraph>());

      final MdCodeBlock code = doc.blocks[2] as MdCodeBlock;
      expect(code.info, 'dart');
      expect(code.code, 'void main() {\n  run();\n}',
          reason: '围栏行不进正文；行间保留换行');

      final MdList bullets = doc.blocks[3] as MdList;
      expect(bullets.ordered, isFalse);
      expect(bullets.items.length, 2);
      // 第二项里嵌一个列表（缩进 2 格 = 一层嵌套）
      final List<MdBlock> second = bullets.items[1].blocks;
      expect(second.whereType<MdList>(), hasLength(1),
          reason: '缩进的 `- 乙一` 是第二项里的子列表');

      final MdList ordered = doc.blocks[4] as MdList;
      expect(ordered.ordered, isTrue);
      expect(ordered.start, 1);
      expect(ordered.items.length, 2);

      final MdQuote quote = doc.blocks[5] as MdQuote;
      expect(quote.blocks.single, isA<MdParagraph>());
      expect(doc.blocks[6], isA<MdDivider>());
    });

    test('边界：空文本、纯空行、围栏未闭合、单行 `#hashtag`', () {
      expect(parseMarkdown('').blocks, isEmpty);
      expect(parseMarkdown('\n\n  \n').blocks, isEmpty);

      final MdDocument unclosed = parseMarkdown('```\nabc');
      expect(unclosed.blocks.single, isA<MdCodeBlock>());
      expect((unclosed.blocks.single as MdCodeBlock).code, 'abc',
          reason: '围栏没闭合也要把余下内容当代码，不能把它掉回正文');

      final MdDocument hashtag = parseMarkdown('#话题不是标题');
      expect(hashtag.blocks.single, isA<MdParagraph>(),
          reason: '`#` 后面没有空格不算标题');
    });

    test('有序列表的起始序号按原文（`3.` 开头就是 3）', () {
      final MdList list = parseMarkdown('3. 三\n4. 四').blocks.single as MdList;
      expect(list.start, 3);
      expect(list.items.length, 2);
    });
  });

  group('行内解析', () {
    /// 把行内序列压成可读串，便于一次断言整行结构。
    String describeOne(MdInline inline) {
      switch (inline) {
        case MdText(:final String text):
          return 'text($text)';
        case MdCodeSpan(:final String code):
          return 'code($code)';
        case MdStrong(:final List<MdInline> children):
          return 'strong(${children.map(describeOne).join()})';
        case MdEm(:final List<MdInline> children):
          return 'em(${children.map(describeOne).join()})';
        case MdDel(:final List<MdInline> children):
          return 'del(${children.map(describeOne).join()})';
        case MdEmbed(:final String href, :final String label, :final bool image):
          // P5：`[](p)` / `![](p)` 是独立节点（出内嵌卡）
          return '${image ? "img" : "embed"}($label|$href)';
        case MdLink(
            :final List<MdInline> children,
            :final String href,
            :final bool image
          ):
          return '${image ? 'image' : 'link'}'
              '(${children.map(describeOne).join()} -> $href)';
        case MdLatex(:final String source):
          return 'latex($source)';
      }
    }

    String describe(List<MdInline> inlines) =>
        inlines.map(describeOne).join('|');

    test('行内：code / strong / em / del / 链接 / 图片 / 转义', () {
      // **P5 行为变更**：`![图](a.png)` 曾经只显示 alt 文本（`MdLink(image: true)`），
      // 现在是 `MdEmbed(image: true)` —— 工作区路径的图片会**内嵌预览缩略图**。
      // 外部 URL（`![](https://…)`）仍是老形态，见 `markdown_embed_test.dart`。
      expect(
        describe(parseInlines(
          r'a `x+y` **粗** *斜* ~~删~~ [文](docs/a.md) ![图](a.png) \*星号\*',
        )),
        'text(a )|code(x+y)|text( )|strong(text(粗))|text( )|em(text(斜))|'
        'text( )|del(text(删))|text( )|link(text(文) -> docs/a.md)|text( )|'
        'img(图|a.png)|text( *星号*)',
      );
    });

    test('下划线不做词内强调：`file_name_x` 原样输出', () {
      expect(describe(parseInlines('file_name_x')), 'text(file_name_x)');
      expect(describe(parseInlines('_斜体_')),
          'em(text(斜体))');
    });

    test('不成对的标记保持字面量（星号 / 反引号不许被吞）', () {
      expect(describe(parseInlines('2 * 3 = 6')), 'text(2 * 3 = 6)');
      expect(describe(parseInlines('一个 ` 反引号')), 'text(一个 ` 反引号)');
      expect(describe(parseInlines(r'$HOME 与 $1')), 'text(\$HOME 与 \$1)',
          reason: 'M1 不解析行内公式，美元符必须原样留着');
    });
  });

  group('记忆化（红线 1：不许每帧全文解析）', () {
    test('同一段原文只解析一次', () {
      clearMarkdownMemo();
      const String text = '# 标题\n\n正文一段。';
      final MdDocument first = parseMarkdownMemo(text);
      final MdDocument second = parseMarkdownMemo(text);
      expect(identical(first, second), isTrue, reason: '命中缓存返回同一个对象');
      expect(markdownMemoSize, 1, reason: '不同原文才新增条目');
      expect(identical(parseMarkdown(text), parseMarkdown(text)), isFalse,
          reason: '非记忆化入口每次都给新对象（证明缓存来自 memo）');
    });

    test('缓存有条数上限（长会话不会无限吃内存）', () {
      clearMarkdownMemo();
      for (int i = 0; i < kMarkdownMemoLimit + 10; i++) {
        parseMarkdownMemo('第 $i 段');
      }
      expect(markdownMemoSize, kMarkdownMemoLimit);
    });
  });

  test('200KB 文本的解析耗时基线（只记录，不设门禁）', () {
    final StringBuffer buffer = StringBuffer();
    while (buffer.length < 200 * 1024) {
      buffer
        ..writeln('## 小节')
        ..writeln()
        ..writeln('一段中文正文，带 `行内代码` 与 **粗体**，还有 [链接](docs/a.md)。')
        ..writeln()
        ..writeln('- 甲')
        ..writeln('- 乙')
        ..writeln();
    }
    final String big = buffer.toString();
    final Stopwatch watch = Stopwatch()..start();
    final MdDocument doc = parseMarkdown(big);
    watch.stop();
    // ignore: avoid_print
    print('markdown parse: ${big.length} chars → ${doc.blocks.length} blocks '
        'in ${watch.elapsedMilliseconds}ms');
    expect(doc.blocks, isNotEmpty);
  });
}
