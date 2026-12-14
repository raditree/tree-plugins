// UI 渲染能力清单（`render_syntax.dart`）的**真实性**校验。
//
// 用户 2026-12-12：UI 留接口、别把语法硬编码进 `tree.agent`。这份清单是
// `tree.agent` 拼系统提示词的唯一来源，所以它必须**真的**对应渲染器能力——
// 否则模型照着提示词写，界面却排不出来（或反过来，能排的没告诉模型）。
//
// 这里钉四件事：
// 1. **AST 全覆盖**：`MdBlock` / `MdInline` / `LatexNode` 的每个子类型都有对应条目
//    （编译器已在 `render_syntax.dart` 里用穷举 switch 挡住新增类型，这里再从
//    "条目数 / 内容"侧确认一遍，防止有人把 switch 写成空壳）；
// 2. **清单里的写法真能排**：每条块级写法喂给 `parseMarkdown` 都产出**对应类型**；
//    行内同理喂 `parseInlines`；
// 3. **代码语言标识真被认**：`kHighlightLanguageIds` 每个都过 `codeLanguageForInfo`；
// 4. **负面清单真的排不出来**：`latexUnsupported` 里点名的写法喂 `parseLatex` 得 null
//    （否则"别用"这条建议本身是错的）。
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/services/code_highlight.dart';
import 'package:tree_ui_default/ui/text/latex/latex_ast.dart';
import 'package:tree_ui_default/ui/text/latex/latex_parser.dart';
import 'package:tree_ui_default/ui/text/markdown/ast.dart';
import 'package:tree_ui_default/ui/text/markdown/block_parser.dart';
import 'package:tree_ui_default/ui/text/markdown/inline_parser.dart';
import 'package:tree_ui_default/ui/text/render_syntax.dart';

/// 环境的可读化：`[a|b; c|d]`（便于断言"格子里到底是什么"）。
String _plainTextEnvironment(List<List<List<LatexNode>>> rows) =>
    '[${rows.map(
      (List<List<LatexNode>> r) =>
          r.map((List<LatexNode> c) => c.map(_plainText).join()).join('|'),
    ).join(';')}]';

/// 语法树里是否还有"未知命令"节点（= 那一段会按命令名原文显示）。
///
/// 从 2026-12-13 起这是**断言"没有裸露"**的工具：认识的命令都进修复表了，
/// 只有真的不认识的写法才会是 `LatexUnknown`。
bool _hasUnknown(LatexNode node) => switch (node) {
  LatexUnknown() => true,
  LatexRow(:final List<LatexNode> children) ||
  LatexGroup(:final List<LatexNode> children) ||
  LatexDelimited(:final List<LatexNode> children) => children.any(_hasUnknown),
  LatexScript(
    :final LatexNode base,
    :final LatexNode? sup,
    :final LatexNode? sub,
  ) =>
    _hasUnknown(base) ||
        (sup != null && _hasUnknown(sup)) ||
        (sub != null && _hasUnknown(sub)),
  LatexFraction(:final LatexNode numerator, :final LatexNode denominator) =>
    _hasUnknown(numerator) || _hasUnknown(denominator),
  LatexSqrt(:final LatexNode radicand, :final LatexNode? index) =>
    _hasUnknown(radicand) || (index != null && _hasUnknown(index)),
  LatexBigOperator(:final LatexNode? lower, :final LatexNode? upper) =>
    (lower != null && _hasUnknown(lower)) ||
        (upper != null && _hasUnknown(upper)),
  LatexBinom(:final LatexNode upper, :final LatexNode lower) =>
    _hasUnknown(upper) || _hasUnknown(lower),
  LatexEnvironment(:final List<List<List<LatexNode>>> rows) => rows.any(
    (List<List<LatexNode>> r) =>
        r.any((List<LatexNode> cell) => cell.any(_hasUnknown)),
  ),
  LatexMulticolumn(:final LatexNode child) => _hasUnknown(child),
  LatexStyled(:final LatexNode child) => _hasUnknown(child),
  LatexAccent(:final LatexNode child) => _hasUnknown(child),
  LatexText() || LatexSpace() => false,
};

/// 把语法树拍平成"用户能看到的字面"（近似：忽略字号与位置）。
String _plainText(LatexNode node) => switch (node) {
  LatexText(:final String text) => text,
  LatexUnknown(:final String command) => command,
  LatexSpace() => ' ',
  LatexRow(:final List<LatexNode> children) ||
  LatexGroup(:final List<LatexNode> children) => children.map(_plainText).join(),
  LatexDelimited(
    :final String open,
    :final String close,
    :final List<LatexNode> children,
  ) =>
    '$open${children.map(_plainText).join()}$close',
  LatexScript(:final LatexNode base, :final LatexNode? sup, :final LatexNode? sub) =>
    _plainText(base) +
        (sup == null ? '' : '^${_plainText(sup)}') +
        (sub == null ? '' : '_${_plainText(sub)}'),
  LatexFraction(:final LatexNode numerator, :final LatexNode denominator) =>
    '${_plainText(numerator)}/${_plainText(denominator)}',
  LatexSqrt(:final LatexNode radicand, :final LatexNode? index) =>
    '√${_plainText(radicand)}',
  LatexBigOperator(
    :final String symbol,
    :final LatexNode? lower,
    :final LatexNode? upper,
  ) =>
    symbol +
        (upper == null ? '' : '^${_plainText(upper)}') +
        (lower == null ? '' : '_${_plainText(lower)}'),
  LatexBinom(:final LatexNode upper, :final LatexNode lower) =>
    '(${_plainText(upper)},${_plainText(lower)})',
  LatexEnvironment(:final List<List<List<LatexNode>>> rows) =>
    _plainTextEnvironment(rows),
  LatexMulticolumn(:final int span, :final LatexNode child) =>
    '{${_plainText(child)}}×$span',
  LatexStyled(:final LatexNode child) => _plainText(child),
  LatexAccent(:final LatexNode child) => _plainText(child),
};

void main() {
  UiRenderSyntax syntax() => currentRenderSyntax(
        pluginId: 'tree.ui.default',
        pluginVersion: '1.0.0-test',
        now: DateTime.utc(2026, 12, 12, 10),
      );

  group('清单完整性', () {
    test('块级：每个 MdBlock 子类型都有对应写法，且都能真解析出来', () {
      // 写法 → 解析后必须出现的类型。
      final Map<String, Type> cases = <String, Type>{
        '# 标题': MdHeading,
        '```dart\nvoid main() {}\n```': MdCodeBlock,
        '> 引用': MdQuote,
        '- 项': MdList,
        '1. 项': MdList,
        '| a | b |\n|---|---|\n| 1 | 2 |': MdTable,
        '---': MdDivider,
        r'$$x^2$$': MdParagraph,
        // P6a 折叠块：清单里写了就必须真能解析出来（这条同时钉住
        // "清单与解析器不许各说各话"）
        '<|TreeFoldStart|> 标题\n内容\n<|/TreeFoldEnd|>': MdFold,
      };
      for (final MapEntry<String, Type> entry in cases.entries) {
        final MdDocument doc = parseMarkdown(entry.key);
        expect(
          doc.blocks.any((MdBlock b) => b.runtimeType == entry.value),
          isTrue,
          reason: '清单说支持 `${entry.key}`（应产出 ${entry.value}），'
              '但 parseMarkdown 没给出该类型：${doc.blocks.map((MdBlock b) => b.runtimeType).toList()}',
        );
      }
      // 清单里块级条目数 ≥ 上面覆盖的写法数（少了说明有人删条目）。
      expect(syntax().blocks.length, greaterThanOrEqualTo(cases.length));
    });

    test('行内：每个 MdInline 子类型都有对应写法，且都能真解析出来', () {
      final Map<String, Type> cases = <String, Type>{
        '`code`': MdCodeSpan,
        '**粗**': MdStrong,
        '__粗__': MdStrong,
        '*斜*': MdEm,
        '_斜_': MdEm,
        '~~删~~': MdDel,
        '[文字](docs/a.md)': MdLink,
        // P5：`[](p)` 是内嵌文件卡、`![](p)` 是内嵌预览，两者同一个节点
        '[](docs/a.md)': MdEmbed,
        '![](a.png)': MdEmbed,
        r'$x^2$': MdLatex,
      };
      for (final MapEntry<String, Type> entry in cases.entries) {
        final List<MdInline> inlines = parseInlines(entry.key);
        expect(
          inlines.any((MdInline i) => i.runtimeType == entry.value),
          isTrue,
          reason: '清单说支持 `${entry.key}`（应产出 ${entry.value}），'
              '但 parseInlines 没给出该类型：${inlines.map((MdInline i) => i.runtimeType).toList()}',
        );
      }
      // 一条条目可以覆盖多种等价写法（`**粗**` 与 `__粗__` 是同一条），
      // 所以这里比"类型数"而不是"写法数"。
      expect(syntax().inlines.length, greaterThanOrEqualTo(6));
    });

    test('LaTeX：清单里的每条写法都能解析（不返回 null）', () {
      // 从清单里抽"可解析的样例"——只挑那些能独立成式的最小写法。
      const List<String> samples = <String>[
        r'x^2',
        r'a_1',
        r'\frac{a}{b}',
        r'\sqrt{x}',
        r'\sqrt[3]{x}',
        r'\left( x \right)',
        r'\sum_{i=1}^{n}',
        r'\int_a^b',
        r'\alpha',
        r'\Omega',
        r'\leq',
        r'\to',
        r'\in',
        r'\infty',
        r'\text{中文}',
        r'\log',
        r'\lim',
      ];
      for (final String source in samples) {
        expect(
          parseLatex(source),
          isNotNull,
          reason: '清单说支持 `$source`，但 parseLatex 判了 null（清单在骗模型）',
        );
      }
      expect(syntax().latex.length, greaterThanOrEqualTo(5));
    });

    test('代码语言标识：清单里每个都能被 codeLanguageForInfo 认出来', () {
      for (final String id in syntax().codeLanguages) {
        final CodeLanguage? language = codeLanguageForInfo(id);
        expect(
          language,
          isNotNull,
          reason: '清单列了代码语言 `$id`，但 codeLanguageForInfo 认不出'
              '（模型写了也不会着色）',
        );
        expect(
          identical(language, kPlainLanguage),
          isFalse,
          reason: '`$id` 退化成纯文本样式了，不该出现在"有着色"的清单里',
        );
      }
      expect(syntax().codeLanguages, isNotEmpty);
    });
  });

  group('负面清单必须真的排不出来', () {
    test(r'硬失败：缺 `\end` 的环境与裸 `\\` 换行都判 null（整段回退成源码）', () {
      // 2026-12-14 改了口径：**成对的环境已经支持**（见清单里的矩阵条目），
      // 所以"整段回退"的只剩两种情况 —— 环境缺收尾、以及不在环境里的裸 `\\`。
      const List<String> hardFail = <String>[
        r'\begin{matrix} a & b', // 缺 `\end`
        r'a \\ b', // 裸换行：不在环境里没有行可分
      ];
      for (final String source in hardFail) {
        expect(
          parseLatex(source),
          isNull,
          reason: '清单把 `$source` 列进"整段回退成源码"，但它其实能解析——'
              '那这条建议就是错的（会让模型白绕路）',
        );
      }
    });

    test(r'成对的环境**必须**能排（清单说支持就不能判 null）', () {
      const List<String> mustParse = <String>[
        r'\begin{pmatrix} a & b \\ c & d \end{pmatrix}',
        r'\begin{bmatrix} 1 & 0 \\ 0 & 1 \end{bmatrix}',
        r'\begin{vmatrix} a \end{vmatrix}',
        r'\begin{Vmatrix} a \end{Vmatrix}',
        r'\begin{matrix} a & b \end{matrix}',
        r'\begin{cases} 1 & x>0 \\ 0 & x\leq 0 \end{cases}',
        r'\begin{aligned} x &= 1 \\ y &= 2 \end{aligned}',
      ];
      for (final String source in mustParse) {
        expect(
          parseLatex(source),
          isNotNull,
          reason: '清单说支持环境，但 `$source` 排不出来（清单在骗模型）',
        );
      }
    });

    test(r'软失败：`\color` 不生效，但**不留命令名**（参数被吃掉、字形照常排）', () {
      // 2026-12-13 改了口径。之前这里断言"树里含 LatexUnknown"，而渲染层把
      // LatexUnknown 当普通文本画、花括号分组又不画符号 ⇒ 屏幕上是 `\colorred x`
      // 这种半渲染乱码。现在的约定是：**认识的命令永不裸露命令名**，
      // 做不到效果就干脆不产生节点。
      final LatexNode? parsed = parseLatex(r'\color{red} x');
      expect(parsed, isNotNull, reason: '不生效 ≠ 解析失败（后面的 x 还要照常排）');
      expect(
        _hasUnknown(parsed!),
        isFalse,
        reason: r'`\color` 已进修复表，不应再产出 LatexUnknown',
      );
      // 参数 `red` 被吃掉、`x` 保留。
      expect(_plainText(parsed).trim(), 'x');
    });

    test('负面清单不为空（写清"别用哪些"能省模型试错）', () {
      expect(syntax().latexUnsupported, isNotEmpty);
      expect(syntax().notes, isNotEmpty);
    });
  });

  group('序列化契约', () {
    test('toJson 的键与版本号稳定（agent 侧按它读）', () {
      final Map<String, dynamic> json = syntax().toJson();
      expect(json['version'], kUiRenderSyntaxVersion);
      expect(
        json.keys,
        containsAll(<String>[
          'version',
          'plugin_id',
          'plugin_version',
          'updated_at',
          'blocks',
          'inlines',
          'latex',
          'latex_unsupported',
          'code_languages',
          'notes',
        ]),
      );
      expect(json['plugin_id'], 'tree.ui.default');
      // 条目结构：syntax + meaning 两个键。
      final List<dynamic> blocks = json['blocks'] as List<dynamic>;
      expect(blocks, isNotEmpty);
      expect((blocks.first as Map)['syntax'], isA<String>());
      expect((blocks.first as Map)['meaning'], isA<String>());
    });

    test('同一输入 ⇒ 逐字节相同（agent 侧靠它判断"要不要重建快照"）', () {
      final UiRenderSyntax a = syntax();
      final UiRenderSyntax b = syntax();
      expect(a.encode(), b.encode());
      // 换日期（同一天内的时间不变）⇒ 只有 updated_at 那一行该变，其余一字不差。
      final UiRenderSyntax c = currentRenderSyntax(
        pluginId: 'tree.ui.default',
        pluginVersion: '1.0.0-test',
        now: DateTime.utc(2026, 12, 13, 10),
      );
      expect(
        c.encode().replaceFirst('2026-12-13T10', '2026-12-12T10'),
        a.encode(),
        reason: '除 updated_at 外，清单必须与时间无关（否则每次启动都让提示词快照失效）',
      );
    });
  });

  group('写文件', () {
    test('数据根为空 ⇒ 不写、返回 false（不猜路径）', () async {
      expect(
        await writeRenderSyntaxFile(dataRoot: '   ', syntax: syntax()),
        isFalse,
      );
    });
  });
}
