/// 自研公式排版（RENDER M3）：[LatexNode] → Widget。
///
/// 硬约束（用户拍板 R-D4）：
/// 1. **不引第三方公式库**：排版全是 Widget 组合（`Stack` + `Transform.translate`
///    排上下标，`Column` + 1px 横线排分式，`√` 字形 + 上边框排根号）；
/// 2. **不自己再嵌 `WidgetSpan`**：行内公式由接线方把整个 [LatexView] 塞进一个
///    `WidgetSpan`，所以这里必须是一个"可被测量的小 Widget"——宽高由内容决定，
///    不给 `Expanded` / `double.infinity`；
/// 3. **尺寸自洽**：内部所有 `Text` 都锁死 `height: 1.15`（[kLatexLineHeight]），
///    单行公式的高度 = 字号 × 1.15，行内公式比正文小一档 ⇒ 塞进段落也不撑行高。
///
/// 为什么上下标不用 `RichText` 的 `baseline`：`TextStyle` 没有"基线偏移"能力，
/// 想在同一行里把角标抬上去只有两条路——`WidgetSpan`（会在正文里再嵌一层文本，
/// 行高/选区全脱离正文）或纯 Widget 的 `Transform.translate`。后者不动布局，
/// 只挪绘制位置，公式的盒子仍然是"一行高"。
library;

import 'package:flutter/material.dart';

import 'latex_ast.dart';
import 'latex_parser.dart';
import 'math_alphabet.dart';

/// 公式内部统一的文本行高倍数。
///
/// 显式写死（而不是继承正文的 1.55）：公式的盒子高度要是**可预测**的，
/// 布局之后才敢断言"行内公式 ≈ 一行文本高"。
const double kLatexLineHeight = 1.15;

/// 一段公式（行内 / 块级）。
///
/// ```dart
/// // 行内：整体塞进 WidgetSpan，跟着正文走
/// WidgetSpan(child: LatexView(source: 'x^2', style: styles.body))
/// // 块级：自己居中占一行
/// Padding(padding: EdgeInsets.symmetric(vertical: 6), child: LatexView(source: '…', style: styles.body, display: true))
/// ```
///
/// 解析不出来的源码**按原文显示**（绝不抛异常、绝不吞字）：公式排版是锦上添花，
/// 退回源代码比让整条消息炸掉好。
class LatexView extends StatelessWidget {
  const LatexView({
    super.key,
    required this.source,
    required this.style,
    this.display = false,
  });

  /// 公式体（**不含** `$` / `$$` 定界符）。
  final String source;

  /// 基样式：行内传正文样式，块级可以传更大的一档。
  final TextStyle style;

  /// true = 块级（独占一行、水平居中）。
  final bool display;

  @override
  Widget build(BuildContext context) {
    if (source.trim().isEmpty) return const SizedBox.shrink();

    final LatexNode? node = parseLatexMemo(source);
    final TextStyle base = style.copyWith(
      fontSize: _baseFontSize(),
      height: kLatexLineHeight,
    );

    final Widget body;
    if (node == null) {
      // 解析失败：按原文显示。`maxLines: 1` + 不折行，免得把一段代码当正文排版。
      body = Text(
        source,
        style: base,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.visible,
      );
    } else {
      body = _LatexComposer(
        display: display,
        lineColor: style.color ?? Theme.of(context).colorScheme.onSurface,
      ).build(node, base);
    }

    // 块级：独占一行 + 水平居中。用 `Align`（不是 `Center`）是因为测试与接线方
    // 都按 `Align` 找它，`Center` 是它的子类，`find.byType(Align)` 匹配不到。
    if (!display) return body;
    return Align(alignment: Alignment.center, child: body);
  }

  /// 公式的基准字号。
  ///
  /// 行内公式比正文**小一档**（-1，且不小于 8）：公式里的上下标还要再缩 0.66，
  /// 跟正文一样大就会显得角标很挤，也更容易把行撑高。块级公式用调用方给的字号，
  /// 由调用方决定"公式比正文大一点"。
  double _baseFontSize() {
    final double given = style.fontSize ?? 14;
    if (display) return given;
    final double inline = given - 1;
    return inline < 8 ? 8 : inline;
  }
}

/// 把语法树铺成 Widget（无状态、每次 build 现造，不持有任何缓存）。
///
/// 每层都传 `style` 下去：分式内部、上下标内部用的都是"上一层再缩一档"的样式，
/// 所以同一个节点在不同深度的排版自动不同。
final class _LatexComposer {
  const _LatexComposer({required this.display, required this.lineColor});

  /// 块级公式：算子极限排上下、分式用大字号。
  final bool display;

  /// 分式的横线、根号的上划线颜色。
  final Color lineColor;

  Widget build(LatexNode node, TextStyle style) {
    switch (node) {
      case LatexText(:final String text):
        return text.isEmpty ? const SizedBox.shrink() : _text(text, style);

      case LatexRow(:final List<LatexNode> children) ||
            LatexGroup(:final List<LatexNode> children):
        // 花括号分组本身不画东西：只把里面的节点并排放出来。
        return _sequence(<Widget>[
          for (final LatexNode child in children) build(child, style),
        ]);

      case LatexScript():
        // 角标用的是"上一层再缩一档"的样式：嵌套角标会逐层变小。
        final TextStyle scriptStyle = _scriptStyle(style);
        return _scripts(
          base: build(node.base, style),
          sup: node.sup == null ? null : build(node.sup!, scriptStyle),
          sub: node.sub == null ? null : build(node.sub!, scriptStyle),
          style: style,
          tallScripts: _tall(node.sup) || _tall(node.sub),
        );

      case LatexFraction():
        return _fraction(node, style);

      case LatexSqrt():
        return _sqrt(node, style);

      case LatexBigOperator():
        return _bigOperator(node, style);

      case LatexDelimited():
        return _delimited(node, style);

      case LatexSpace(:final double widthEm):
        // 显式留白：宽度 = em × 当前字号。用 `SizedBox` 而不是空格字符，
        // 因为宽度的来源是"命令的语义"，不是某个字体的空格宽度。
        final double width = _fontSize(style) * widthEm;
        // 负间距（`\!` / `\negthinspace`）在 `SizedBox` 里无意义且会触发断言，
        // 夹到 0 —— 少一点间距比抛异常好。
        return SizedBox(width: width > 0 ? width : 0);

      case LatexStyled():
        return _styled(node, style);

      case LatexAccent():
        return _accent(node, style);

      case LatexBinom():
        return _binom(node, style);

      case LatexEnvironment():
        return _environment(node, style);

      case LatexMulticolumn(:final LatexNode child):
        // 跨列节点只在环境里由 `_environment` 展开；走到这里说明有人漏了那一步
        // （例如它被放在环境之外）—— 直接画它的内容，绝不画半个合并。
        return build(child, style);

      case LatexUnknown(:final String command):
        // 未知命令按原样显示（`\foo`），后面的内容照常排在它右边。
        return _text(command, style);
    }
  }

  // ────────────────────── 环境（矩阵 / cases / aligned）──────────────────────

  /// 多行环境：按行 × 列铺成网格，外面按 [LatexEnvironment.fence] 画定界符。
  ///
  /// ## 为什么用 `Table` 而不是 `Row/Column` 手拼
  ///
  /// 矩阵的列宽必须**整列统一**（`pmatrix{a & bcd \\ e & f}` 的 `a` 与 `e` 要对齐），
  /// 手拼 `Row` 时每行各自算宽，列就会歪。`Table` 的列宽是按全表算的，
  /// 这正是矩阵需要的语义（`MdTable` 的渲染当初也是这个理由）。
  ///
  /// 但它有个副作用：`Table` 默认会把自己的宽度撑到可用宽度，导致矩阵被拉宽、
  /// 定界符跑到很远的两侧。所以外面套 `IntrinsicWidth` 收成内容宽度
  /// （与 [_fraction] 同一个理由：公式都很短，固有尺寸计算可以忽略）。
  ///
  /// ## 对齐口径
  ///
  /// - 矩阵 / cases：**每格居中**（数学排版惯例）；
  /// - `aligned`（[LatexEnvironment.alignAtAmpersand]）：第 0 列右对齐、
  ///   其后各列左对齐 —— 这样 `x &= 1` 与 `y+z &= 2` 的 `=` 会落在一起，
  ///   正是 `&` 作为"对齐点"的本意。
  Widget _environment(LatexEnvironment node, TextStyle style) {
    if (node.rows.isEmpty) return const SizedBox.shrink();

    // 单元格字号：与分式同档（块级 0.95、行内 0.68），矩阵里一格里塞一整条式子
    // 还能保持"整块和正文差不多高"。
    final TextStyle cellStyle = style.copyWith(
      fontSize: _fontSize(style) * (display ? 0.95 : 0.72),
      height: kLatexLineHeight,
    );

    final int columns = node.rows.fold<int>(
      0,
      (int widest, List<List<LatexNode>> row) =>
          row.length > widest ? row.length : widest,
    );

    /// 一格的横向对齐（`\multicolumn` 自带对齐，否则按环境口径）。
    Alignment cellAlign(int c, LatexColumnAlign? own) {
      if (own != null) {
        return switch (own) {
          LatexColumnAlign.left => Alignment.centerLeft,
          LatexColumnAlign.right => Alignment.centerRight,
          LatexColumnAlign.center => Alignment.center,
        };
      }
      return node.alignAtAmpersand
          ? (c == 0 ? Alignment.centerRight : Alignment.centerLeft)
          : Alignment.center;
    }

    /// 把一行的节点列表铺成格子。
    ///
    /// `\multicolumn{n}{…}` 会**吃掉 n 个列位**：它自己占一格 + 后面 (n-1) 个空格位。
    /// 这是 `Table` 表达"跨列"的唯一办法 —— `Table` 没有 colspan，
    /// 用"额外空单元格"把后面的列顶开，视觉上就等价于合并。
    List<Widget> buildCells(List<List<LatexNode>> row) {
      final List<Widget> out = <Widget>[];
      int used = 0;
      for (final List<LatexNode> cellNodes in row) {
        if (used >= columns) break;

        final LatexMulticolumn? span = cellNodes.length == 1 &&
                cellNodes.single is LatexMulticolumn
            ? cellNodes.single as LatexMulticolumn
            : null;
        final int width = span == null
            ? 1
            : (span.span > columns - used ? columns - used : span.span);

        out.add(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
            child: Align(
              alignment: cellAlign(used, span?.align),
              child: _sequence(<Widget>[
                for (final LatexNode n in cellNodes)
                  // 跨列节点自己不是"画出来的东西"，画它的内容。
                  if (n is LatexMulticolumn)
                    build(n.child, cellStyle)
                  else
                    build(n, cellStyle),
              ]),
            ),
          ),
        );
        used++;
        // 跨列时补齐剩余列位（空格子，被左邻"盖住"）。
        for (int k = 1; k < width; k++) {
          out.add(const SizedBox.shrink());
          used++;
        }
      }
      // 短行补空：`Table` 要求每行格子数一致。
      while (out.length < columns) {
        out.add(const SizedBox.shrink());
      }
      return out;
    }

    final List<TableRow> tableRows = <TableRow>[];
    for (int r = 0; r < node.rows.length; r++) {
      // `\hline`：这条横线画在本行**上方**时，用整行上边框表达。
      //
      // 为什么用边框而不是插一行：插一行会凭空多出一条行高（`Table` 每个
      // `TableRow` 都有内容高度），矩阵就会被撑开；而上边框不占任何布局高度。
      final bool lineAbove = node.hlines.contains(r);
      tableRows.add(
        TableRow(
          decoration: lineAbove
              ? BoxDecoration(
                  border: Border(
                    top: BorderSide(
                      color: style.color ?? lineColor,
                      width: 1,
                    ),
                  ),
                )
              : null,
          children: buildCells(node.rows[r]),
        ),
      );
    }
    // 最底部那条线（`\hline` 写在最后一行之后）。
    final bool lineBelow = node.hlines.contains(node.rows.length);

    final Widget grid = IntrinsicWidth(
      child: Container(
        decoration: lineBelow
            ? BoxDecoration(
                border: Border(
                  bottom: BorderSide(
                    color: style.color ?? lineColor,
                    width: 1,
                  ),
                ),
              )
            : null,
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          children: tableRows,
        ),
      ),
    );

    return _fenced(node.fence, grid, style);
  }

  /// 给网格套上定界符。
  ///
  /// 定界符**不拉伸**（与 `_delimited` 同一档：本仓没有"随内容高度画括号"的能力），
  /// 所以括号字号按行数放大一点点，让两三行的矩阵看起来像被"框住"——
  /// 但绝不按真实高度拉伸，那需要 `CustomPaint` 量高度，属于另一期的事。
  Widget _fenced(LatexEnvFence fence, Widget grid, TextStyle style) {
    if (fence == LatexEnvFence.none) return grid;

    final (String open, String close) = switch (fence) {
      LatexEnvFence.paren => ('(', ')'),
      LatexEnvFence.bracket => ('[', ']'),
      LatexEnvFence.bar => ('|', '|'),
      LatexEnvFence.doubleBar => ('‖', '‖'),
      // cases 的右侧**不画**：真实排版里它就是"左花括号 + 一列条件"。
      LatexEnvFence.leftBrace => ('{', ''),
      LatexEnvFence.none => ('', ''),
    };

    final TextStyle delimiter = style.copyWith(
      fontSize: _fontSize(style) * 1.05,
      height: kLatexLineHeight,
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        if (open.isNotEmpty) _text(open, delimiter),
        grid,
        if (close.isNotEmpty) _text(close, delimiter),
      ],
    );
  }

  // ─────────────────────── 字体样式 / 重音 / 选纸 ───────────────────────

  /// 字体样式（`\mathbf` / `\mathbb` / `\mathcal` / `\mathfrak` …）。
  ///
  /// 三种手段，按"能不能真出字形"逐级降级，**永远不把命令名画给用户看**：
  /// 1. 数学字母表有对应 Unicode 码位 → 换码位（`R` → `ℝ`、`A` → `𝔄`、`x` → `𝑥`）；
  /// 2. 该字母表靠"字重 / 直立"就能表达 → 换 `FontWeight` / `FontStyle`；
  /// 3. 都不行就保持原样排版（参数的文字仍在，只是"没换字体"）。
  ///
  /// 字形与码位的映射表在 `math_alphabet.dart`：只有它知道
  /// "哪个字母表在 Unicode 里留了空洞、空洞该用哪个现成字形补"。
  Widget _styled(LatexStyled node, TextStyle style) {
    switch (node.alphabet) {
      case LatexAlphabet.bold:
        // 粗体用字重而不是 U+1D400 区的粗体字母：字重在任何字体上都成立，
        // 而数学粗体字母要求字体真的带那批码位（换台机器就可能变方框）。
        return build(node.child, style.copyWith(fontWeight: FontWeight.w700));
      case LatexAlphabet.roman:
        return build(node.child, style.copyWith(fontStyle: FontStyle.normal));
      case LatexAlphabet.blackboard:
      case LatexAlphabet.script:
      case LatexAlphabet.fraktur:
      case LatexAlphabet.italic:
      case LatexAlphabet.sansSerif:
      case LatexAlphabet.monospace:
        return _alphabetRemap(node.child, style, node.alphabet);
      case LatexAlphabet.plain:
        return build(node.child, style);
    }
  }

  /// 把基底里的 ASCII 字母 / 数字逐个换成目标字母表的码位，再按原样排版。
  ///
  /// **只换 ASCII 字母数字**：中文、希腊字母、运算符原样保留 ——
  /// 它们本来就该用正文字体排，换码位只会变成别的字形或方框
  /// （判据见 `math_alphabet.dart` 的 `isMathLetterCandidate`）。
  ///
  /// 遇到结构性子节点（分式 / 角标 / 嵌套样式）时**原样递归**：
  /// 它们不是"一个字母"，没有对应码位，硬换只会破坏结构。
  Widget _alphabetRemap(
    LatexNode child,
    TextStyle style,
    LatexAlphabet alphabet,
  ) {
    switch (child) {
      case LatexText(:final String text):
        final StringBuffer out = StringBuffer();
        for (final int rune in text.runes) {
          final String ch = String.fromCharCode(rune);
          if (!isMathLetterCandidate(ch)) {
            out.write(ch);
            continue;
          }
          out.write(mathLetterFor(alphabet, ch) ?? ch);
        }
        final String mapped = out.toString();
        return mapped.isEmpty
            ? const SizedBox.shrink()
            : _text(mapped, _mathStyle(style));
      case LatexRow(:final List<LatexNode> children) ||
            LatexGroup(:final List<LatexNode> children):
        return _sequence(<Widget>[
          for (final LatexNode c in children)
            _alphabetRemap(c, style, alphabet),
        ]);
      default:
        // 结构性子节点（角标 / 分式…）：不换码位，照常排版。
        return build(child, style);
    }
  }

  /// 重音 / 上划线（`\hat` / `\vec` / `\overline` …）。
  ///
  /// [LatexAccent.stretch] 为 true（上划线 / 下划线 / 大括号）时用**边框**画：
  /// 线宽自然跟着基底宽度走，不需要测量。为 false 时用 `Transform` 把一个小字形
  /// 抬到基底上方 —— 与上下标同一套思路（只挪绘制，不加布局高度）。
  Widget _accent(LatexAccent node, TextStyle style) {
    final double fontSize = _fontSize(style);
    final Widget base = build(node.child, style);
    if (node.stretch) {
      return Container(
        padding: EdgeInsets.only(top: node.mark == '‾' ? 1 : 0),
        decoration: BoxDecoration(
          border: Border(
            top: node.mark == '‾'
                ? BorderSide(color: lineColor, width: 1)
                : BorderSide.none,
            bottom: node.mark == '_'
                ? BorderSide(color: lineColor, width: 1)
                : BorderSide.none,
          ),
        ),
        child: base,
      );
    }
    return Stack(
      clipBehavior: Clip.none,
      alignment: Alignment.topCenter,
      children: <Widget>[
        // 上面压一行给标记留位置（只加一点点，别把行撑高）。
        Padding(padding: EdgeInsets.only(top: fontSize * 0.12), child: base),
        Positioned(
          top: 0,
          child: _text(
            node.mark,
            style.copyWith(fontSize: fontSize * 0.8, height: 1.0),
          ),
        ),
      ],
    );
  }

  /// 选纸 / 组合数（`\binom{n}{k}`）：上下两块 + 外面一对**不拉伸**的圆括号。
  ///
  /// 括号用普通文本而不是 `\left( \right)` 那套：`\binom` 的括号高度在真实排版里
  /// 是"刚好包住内容"，本仓没有随内容拉伸的定界符（`_delimited` 也承认这点），
  /// 用逐层缩小的字号让上下两块自然贴合更稳。
  Widget _binom(LatexBinom node, TextStyle style) {
    final TextStyle part = style.copyWith(
      fontSize: _fontSize(style) * (display ? 0.95 : 0.68),
      height: kLatexLineHeight,
    );
    final Widget body = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        build(node.upper, part),
        build(node.lower, part),
      ],
    );
    final TextStyle paren = style.copyWith(
      fontSize: _fontSize(style) * 1.15,
      height: kLatexLineHeight,
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[_text('(', paren), body, _text(')', paren)],
    );
  }

  // ───────────────────────────── 上下标 ─────────────────────────────

  /// 上下标：基底原地不动，角标缩小后 `Transform.translate` 抬高 / 压低。
  ///
  /// `Transform` **不参与布局**，所以整个盒子的高度仍是基底那一行的
  /// [kLatexLineHeight]；画到行盒外的那几像素由外层行距吃掉（正文行距 1.55）。
  ///
  /// [tallScripts]：角标里有分式 / 根号这类"多行高"结构时，角标区要放宽到两行 ——
  /// 盒子高度是锁定的，硬塞一个分式进去 `Column` 会报 overflow。
  Widget _scripts({
    required Widget base,
    Widget? sup,
    Widget? sub,
    required TextStyle style,
    bool tallScripts = false,
  }) {
    if (sup == null && sub == null) return base;
    final double line = _lineHeight(style);
    final double boxHeight = tallScripts ? line * 2 : line;
    final List<Widget> stacked = <Widget>[
      if (sup != null)
        Transform.translate(offset: Offset(0, -line * 0.08), child: sup),
      if (sub != null)
        Transform.translate(offset: Offset(0, line * 0.52), child: sub),
    ];
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        base,
        // 高度锁在基线行：角标只改宽不改高（否则一个 `x^2` 就把行撑高）。
        SizedBox(
          height: boxHeight,
          child: Stack(
            alignment: Alignment.topLeft,
            // 角标会画到盒子外面一点点，绝不能让 Stack 裁掉。
            clipBehavior: Clip.none,
            children: stacked,
          ),
        ),
      ],
    );
  }

  // ───────────────────────────── 分式 ─────────────────────────────

  /// 分式：上下两块 + 中间 1px 横线。
  ///
  /// `IntrinsicWidth` 是为了让横线**跟最宽的那一半一样宽**（分子 `a`、分母 `bcd`
  /// 时横线要撑到 `bcd` 的宽度）；公式都很短，这一趟固有尺寸计算可以忽略。
  Widget _fraction(LatexFraction node, TextStyle style) {
    final TextStyle part = style.copyWith(
      fontSize: _fontSize(style) * (display ? 0.95 : 0.68),
      height: kLatexLineHeight,
    );
    return IntrinsicWidth(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Center(child: build(node.numerator, part)),
          Padding(
            // 上下各留半像素：行内分式本来就比一行高一点，横线两侧再留白就明显撑行了。
            padding: const EdgeInsets.symmetric(vertical: 0.5),
            child: SizedBox(height: 1, child: ColoredBox(color: lineColor)),
          ),
          Center(child: build(node.denominator, part)),
        ],
      ),
    );
  }

  // ───────────────────────────── 根号 ─────────────────────────────

  /// 根号：`√` 字形 + 上边框当作上划线（不画真正的根号折线，够用且不会错位）。
  Widget _sqrt(LatexSqrt node, TextStyle style) {
    final double fontSize = _fontSize(style);
    final List<Widget> children = <Widget>[
      if (node.index != null)
        // 根指数排在 `√` 左上角：同样靠 Transform 抬高，不占布局高度。
        Transform.translate(
          offset: Offset(0, -fontSize * 0.42),
          child: build(node.index!, _scriptStyle(style)),
        ),
      _text(
        '√',
        style.copyWith(fontSize: fontSize * 1.15, height: kLatexLineHeight),
      ),
      // 上划线由容器上边框实现：被开方式多宽，线就多宽。
      Container(
        padding: const EdgeInsets.only(left: 2, top: 1),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: lineColor, width: 1)),
        ),
        child: build(node.radicand, style),
      ),
    ];
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: children,
    );
  }

  // ────────────────────────── 求和 / 积分 ──────────────────────────

  /// 大型算子：块级把极限排在字形上下（`Column`），行内排在字形右侧。
  ///
  /// 行内为什么不能排上下：`∑` 上下各一行小字 = 三个字高，一条正文里蹦出这么高的
  /// 一行，行距会立刻被撑开（用户明确要求"行内不撑行高"）。
  Widget _bigOperator(LatexBigOperator node, TextStyle style) {
    final double fontSize = _fontSize(style);
    final Widget glyph = _text(
      node.symbol,
      style.copyWith(
        // 块级的 ∑ / ∫ 放大一点才像"大型算子"（行内保持正文字号）。
        fontSize: display ? fontSize * 1.7 : fontSize,
        height: kLatexLineHeight,
      ),
    );
    final Widget? lower =
        node.lower == null ? null : build(node.lower!, _scriptStyle(style));
    final Widget? upper =
        node.upper == null ? null : build(node.upper!, _scriptStyle(style));

    if (!display || !node.limits) {
      return _scripts(
        base: glyph,
        sup: upper,
        sub: lower,
        style: style,
        tallScripts: _tall(node.upper) || _tall(node.lower),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        ?upper,
        glyph,
        ?lower,
      ],
    );
  }

  // ─────────────────────────── 括号分组 ───────────────────────────

  /// `\left( … \right)`：括号按正文字号画在两侧（不做真实的"随内容拉伸"）。
  Widget _delimited(LatexDelimited node, TextStyle style) {
    final TextStyle delimiter = style.copyWith(
      fontSize: _fontSize(style) * 1.05,
      height: kLatexLineHeight,
    );
    return _sequence(<Widget>[
      if (node.open.isNotEmpty) _text(node.open, delimiter),
      for (final LatexNode child in node.children) build(child, style),
      if (node.close.isNotEmpty) _text(node.close, delimiter),
    ]);
  }

  // ───────────────────────────── 公共件 ─────────────────────────────

  /// 一段文本。
  ///
  /// `maxLines: 1` + `softWrap: false`：公式内部的文本永远不折行（折行的是整个
  /// 公式盒子，见 [_sequence]），这样"字号 × 行高"就是它的确定高度。
  Widget _text(String data, TextStyle style) => Text(
    data,
    style: style,
    maxLines: 1,
    softWrap: false,
    overflow: TextOverflow.visible,
  );

  /// 水平序列。
  ///
  /// 用 `Wrap` 而不是 `Row`：公式比可用宽度还长时它会自己折行，绝不会画一条
  /// 黄黑溢出条（`Row` 在受限宽度里只会硬溢）。宽度不受限时它就是一条 `Row`。
  Widget _sequence(List<Widget> children) {
    if (children.isEmpty) return const SizedBox.shrink();
    if (children.length == 1) return children.single;
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      alignment: WrapAlignment.start,
      clipBehavior: Clip.none,
      children: children,
    );
  }

  static double _fontSize(TextStyle style) => style.fontSize ?? 14;
  static double _lineHeight(TextStyle style) =>
      _fontSize(style) * (style.height ?? kLatexLineHeight);

  /// 给公式文本挂上数学字体族。
  ///
  /// 只影响**公式内部**的文本（正文样式由调用方给，本类从不回改外层）。
  /// `Cambria Math` 随 Windows 10/11 提供，完整覆盖 Unicode 数学字母表
  /// （实测其 cmap 4649 个码位，7 个字母表代表字符全部命中）；
  /// 找不到该字体时 Flutter 会回退到默认字体，那时数学字母表字符变成方框，
  /// 但普通字母仍然正常 —— 因为换码位之前已经判过"这个字符有没有对应字形"。
  static TextStyle _mathStyle(TextStyle style) =>
      style.fontFamily == null ? style.copyWith(fontFamily: kMathFontFamily) : style;

  /// 这段内容里有没有"多行高"的结构（分式 / 根号 / 算子）？
  ///
  /// 角标区的盒子高度是按行锁死的，里面塞一个分式就会被约束压到 `Column` 报
  /// overflow。这里只判"有没有"（不测量），有就把角标区放宽到两行——比任何
  /// 额外的测量都便宜，也不会判错。
  static bool _tall(LatexNode? node) {
    switch (node) {
      case null:
        return false;
      case LatexFraction() || LatexSqrt() || LatexBigOperator() || LatexBinom():
        return true;
      case LatexRow(:final List<LatexNode> children) ||
            LatexGroup(:final List<LatexNode> children) ||
            LatexDelimited(:final List<LatexNode> children):
        return children.any(_tall);
      case LatexScript(:final LatexNode base, :final LatexNode? sup, :final LatexNode? sub):
        return _tall(base) || _tall(sup) || _tall(sub);
      // 字体样式 / 重音 / 留白本身不是"多行高"结构，但要**往里看**：
      // `\mathbf{\frac{a}{b}}` 塞进角标里同样会 overflow。
      case LatexStyled(:final LatexNode child):
        return _tall(child);
      case LatexAccent(:final LatexNode child):
        return _tall(child);
      case LatexMulticolumn(:final LatexNode child):
        return _tall(child);
      case LatexText() || LatexUnknown() || LatexSpace():
        return false;
      case LatexEnvironment(:final List<List<List<LatexNode>>> rows):
        // 矩阵天然是多行高：塞进角标区必然要放宽。
        return rows.length > 1 ||
            rows.any(
              (List<List<LatexNode>> r) => r.any(
                (List<LatexNode> cell) => cell.any(_tall),
              ),
            );
    }
  }

  /// 角标样式：比上一层再小一档（块级稍大，行内更小）。
  TextStyle _scriptStyle(TextStyle style) => style.copyWith(
    fontSize: _fontSize(style) * (display ? 0.72 : 0.66),
    height: 1.1,
  );
}
