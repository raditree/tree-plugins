/// 自研公式排版的语法树（RENDER M3）。
///
/// 为什么自己写：用户拍板（R-D4）公式不引第三方库（`flutter_math_fork` 那类会把
/// 整棵公式树塞进一个 `WidgetSpan` 内部自绘，字号 / 行高 / 选区都脱离本仓的正文口径，
/// 而且行内公式一撑就是两行高）。这里只覆盖模型输出真正常用的那一小撮语法，排版交给
/// 纯 Widget 组合（见 `latex_view.dart`）。
///
/// 口径与 Markdown 引擎的 AST 一致：
/// - **不可变**：全部 `final` 字段 + `const` 构造，解析一次可以多帧复用；
/// - **与主题无关**：字体 / 颜色 / 字号都不进 AST ⇒ 解析结果可以按原文记忆化
///   （[parseLatexMemo]），换肤不必重解析。
///
/// 节点只表达"结构"，不表达"怎么画"：`LatexScript` 不区分上标/下标同体，
/// 上下标同体就是 `sup` 与 `sub` 都非空。
library;

/// 公式节点。
sealed class LatexNode {
  const LatexNode();
}

/// 纯文本（数字、字母、运算符号、希腊字母字形都在这里）。
final class LatexText extends LatexNode {
  const LatexText(this.text);

  /// 已转成可直接显示的字面量（`\alpha` 在这一步就是 `α`）。
  final String text;

  @override
  String toString() => 'LatexText(${text.isEmpty ? '""' : text})';
}

/// 水平序列：顶层多节点、以及 `{…}` 之外需要"一列并排"的地方都用它。
final class LatexRow extends LatexNode {
  const LatexRow(this.children);

  final List<LatexNode> children;

  @override
  String toString() => 'LatexRow(${children.length})';
}

/// `{…}` 分组：**只影响结合**，本身不画出任何符号（`x^{n+1}` 的花括号不可见）。
final class LatexGroup extends LatexNode {
  const LatexGroup(this.children);

  final List<LatexNode> children;

  @override
  String toString() => 'LatexGroup(${children.length})';
}

/// 上下标：`x^2` / `a_1` / `x_i^2` 都是它，`sup` 与 `sub` 同时非空即"上下标同体"。
///
/// `base` 可以是空文本（`^{14}C` 这种没有基底的写法），渲染时宽度为 0。
final class LatexScript extends LatexNode {
  const LatexScript({required this.base, this.sup, this.sub});

  final LatexNode base;
  final LatexNode? sup;
  final LatexNode? sub;

  /// 至少有一个标（构造后恒为 true，留着让渲染层少写一个判空）。
  bool get hasScripts => sup != null || sub != null;

  @override
  String toString() => 'LatexScript(sup: ${sup != null}, sub: ${sub != null})';
}

/// 分式（`\frac{a}{b}`）。
final class LatexFraction extends LatexNode {
  const LatexFraction({required this.numerator, required this.denominator});

  final LatexNode numerator;
  final LatexNode denominator;

  @override
  String toString() => 'LatexFraction';
}

/// 根号（`\sqrt{x}` / `\sqrt[3]{x}`）。
final class LatexSqrt extends LatexNode {
  const LatexSqrt({required this.radicand, this.index});

  /// 被开方式。
  final LatexNode radicand;

  /// 根指数（`[3]`）；平方根为 null。
  final LatexNode? index;

  @override
  String toString() => 'LatexSqrt(index: ${index != null})';
}

/// 大型算子：求和 / 连乘 / 积分（`\sum_{i=1}^{n}`、`\int_{a}^{b}`）。
///
/// 为什么单独一类而不是"文本 + 上下标"：它的极限有**两种**排法——块级排在字形
/// 上下（`Column`），行内排在右侧上下（否则一行变三行高）。`limits` 记录的是
/// 语法的默认约定（`\sum` 上下、`\int` 右侧），最终排法还要看是不是块级。
final class LatexBigOperator extends LatexNode {
  const LatexBigOperator(
    this.symbol, {
    this.lower,
    this.upper,
    this.limits = false,
  });

  /// 直接可画的字形（`∑` / `∏` / `∫`）。
  final String symbol;

  final LatexNode? lower;
  final LatexNode? upper;

  /// 语法上默认把极限排在字形上下（求和为 true，积分为 false）。
  final bool limits;

  @override
  String toString() => 'LatexBigOperator($symbol)';
}

/// 括号分组（`\left( … \right)`）：括号按内容高度画在两侧。
///
/// 与 [LatexGroup] 的区别：花括号分组是**不可见**的结合符号，这个是**要画出**的定界符。
final class LatexDelimited extends LatexNode {
  const LatexDelimited({
    required this.open,
    required this.close,
    required this.children,
  });

  /// 左定界符（`(` / `[` / `\{`…）；`\left.` 即空串。
  final String open;

  /// 右定界符；`\right.` 即空串。
  final String close;

  final List<LatexNode> children;

  @override
  String toString() => 'LatexDelimited($open…$close)';
}

/// 一段横向留白（`\quad` / `\qquad` / `\,` / `\;` 等间距命令）。
///
/// 为什么单独一类而不是"输出一个空格字符"：数学模式里的普通空格**不占宽度**
/// （见 `latex_parser.dart` 的 `skipSpaces`），所以间距命令必须给出**显式的**逻辑
/// 宽度，否则 `a \quad b` 会排成 `ab` —— 用户看到的字面直接黏在一起。
///
/// [widthEm] 以"当前字号"为单位（1.0 = 一个全角 em），渲染时乘上实际字号，
/// 保证行内 / 行间、大字号 / 小字号下的观感一致。与主题无关，可以进记忆化缓存。
final class LatexSpace extends LatexNode {
  const LatexSpace(this.widthEm);

  /// 以 em 为单位的宽度（`\quad` = 1.0，`\qquad` = 2.0，`\,` ≈ 0.167）。
  final double widthEm;

  @override
  String toString() => 'LatexSpace(${widthEm}em)';
}

/// 数学字母表的样式（`\mathbf` / `\mathbb` / `\mathcal` 等）。
///
/// 排版层只区分"能不能真画出想要的字形"：能就画对应字形，不能就退回普通字重 ——
/// 但**永远保留参数的文字本身**，绝不把命令名画给用户看。
enum LatexAlphabet {
  /// `\mathbf`：粗体。
  bold,

  /// `\mathrm` / `\text`：直立体（数学模式默认是斜体，这里显式直立）。
  roman,

  /// `\mathbb`：黑板体 / 双线体（`R` → `ℝ`）。
  blackboard,

  /// `\mathcal` / `\mathscr`：花体（`L` → `ℒ`）。
  script,

  /// `\mathfrak`：哥特体 / 德文尖角体（`A` → `𝔄`）。
  fraktur,

  /// `\mathit`：数学斜体（`x` → `𝑥`）。
  ///
  /// 与 [roman] 相反：数学模式**本来就**是斜体，`\mathit` 的意义是
  /// "在多字母标识符里强制每个字母都是数学斜体字母"（而不是把整串当单词排）。
  italic,

  /// `\mathsf`：无衬线（`A` → `𝖠`）。
  sansSerif,

  /// `\mathtt`：等宽（`A` → `𝙰`）。
  monospace,

  /// 没有专门字形、按普通字形画的样式（`\mathnormal` / `\textnormal` 等）。
  ///
  /// 单独留一个值而不是塞进 [bold]：AST 要如实记录作者写的是什么，
  /// 将来接了真字体只需改渲染层，不必回头重新解析。
  plain,
}

/// 字体样式包裹（`\mathbf{x}` / `\mathbb{R}` / `\mathcal{L}` …）。
///
/// 与 [LatexUnknown] 的关键区别：这里的命令是**认识的**，参数照常解析与排版，
/// 用户看到的是 `x` / `ℝ` / `ℒ`，而不是 `\mathbf` 这样的命令名。
final class LatexStyled extends LatexNode {
  const LatexStyled({required this.alphabet, required this.child});

  final LatexAlphabet alphabet;
  final LatexNode child;

  @override
  String toString() => 'LatexStyled($alphabet)';
}

/// 加在基底上的重音 / 上划线（`\hat{x}` / `\bar{x}` / `\vec{v}` / `\overline{AB}`）。
///
/// 排版方式：基底照常排，标记画在它的**上方**（不占额外布局高度时用 `Stack`，
/// 需要真占高度时（上划线）用上边框）。所以这里只记"什么标记"，
/// 具体排法由渲染层决定。
final class LatexAccent extends LatexNode {
  const LatexAccent({required this.mark, required this.child, this.stretch = false});

  /// 标记字形（`^` / `‾` / `→` / `~` / `˙` …）。
  final String mark;

  /// 被加标记的内容。
  final LatexNode child;

  /// true = 标记要**横跨整个基底宽度**（上划线 `\overline` / 下划线）；
  /// false = 标记只是基底上方居中的一个小字形（`\hat` / `\vec`）。
  final bool stretch;

  @override
  String toString() => 'LatexAccent($mark)';
}

/// 选纸 / 组合数（`\binom{n}{k}`）：上下两个参数，外面一对括号，**中间没有横线**。
///
/// 不复用 [LatexFraction]：分式要画横线、`\binom` 不画；拿 `display=false` 之类的
/// 开关去区分只会让两类各自的排版都被迫迁就对方。
final class LatexBinom extends LatexNode {
  const LatexBinom({required this.upper, required this.lower});

  final LatexNode upper;
  final LatexNode lower;

  @override
  String toString() => 'LatexBinom';
}

/// 环境外层的定界符样式（`\begin{pmatrix}` / `bmatrix` / `cases` …）。
///
/// 为什么用枚举而不是"左右各存一个字符串"：`cases` 的左侧是**单边**花括号
/// （右边不画），`aligned` 两边都不画 —— 这些差异是"样式"而不是"两个字符"，
/// 用枚举让渲染层一处 switch 讲清，也让"哪几种环境看起来一样"一眼可见。
enum LatexEnvFence {
  /// 不画定界符（`matrix` / `aligned` / `array`）。
  none,

  /// 圆括号（`pmatrix` → `( … )`）。
  paren,

  /// 方括号（`bmatrix` → `[ … ]`）。
  bracket,

  /// 竖线（`vmatrix` → `| … |`）。
  bar,

  /// 双竖线（`Vmatrix` → `‖ … ‖`）。
  doubleBar,

  /// 左花括号单边（`cases` / `dcases` → `{ …`，右侧不画）。
  leftBrace,
}

/// 多行环境：矩阵 / 分段函数 / 对齐（`\begin{pmatrix} … \end{pmatrix}` 等）。
///
/// 一个节点覆盖所有"按行按列排一片格子"的环境：
///
/// | 环境 | 行列 | [fence] | 备注 |
/// | --- | --- | --- | --- |
/// | `matrix` `array` | m×n | none | |
/// | `pmatrix` `bmatrix` `vmatrix` `Vmatrix` | m×n | paren/bracket/bar/doubleBar | |
/// | `cases` `dcases` | m×2 | leftBrace | 右侧不画 |
/// | `aligned` `align` `split` | m×n | none | `&` 是**对齐点**，见 [alignAtAmpersand] |
///
/// [rows] 是"行 → 该行的单元格"，每格是一个已解析好的节点列表 ——
/// 格子边界由 `&` 决定，行边界由 `\\` 决定。
///
/// **不做**：`\hline` 这类画线命令、单元格合并（`\multicolumn`）。
/// 它们在真实模型输出里极罕见，做了会让这张 AST 立刻复杂一倍。
final class LatexEnvironment extends LatexNode {
  const LatexEnvironment({
    required this.name,
    required this.rows,
    this.fence = LatexEnvFence.none,
    this.alignAtAmpersand = false,
    this.hlines = const <int>{},
  });

  /// 环境名（`pmatrix` / `cases` / `aligned` …），保留原样便于调试。
  final String name;

  /// 行 × 列 × 该格内容。空环境是空列表（渲染层画不出来就什么都不画）。
  ///
  /// 为什么每格是**节点列表**而不是单个节点：空白格必须能被表达
  /// （`\begin{pmatrix} a & \\ c & d \end{pmatrix}` 的右上角是空的），
  /// 而单个节点表达不了"什么都没有"；用空列表最直接。
  final List<List<List<LatexNode>>> rows;

  /// 外层定界符样式。
  final LatexEnvFence fence;

  /// `&` 是否表示"**对齐点**"而不是单纯的列分隔。
  ///
  /// `aligned` / `align` 的语义是"按 `&` 把每行劈成两半、右半段左对齐排成一列"，
  /// 与矩阵的"每格独立居中"不同。渲染层据此决定列宽怎么算。
  final bool alignAtAmpersand;

  /// 需要在**哪几条横线位置画分隔线**（`\hline`）。
  ///
  /// 值 = "画在第 i 行**上方**"（`0` = 表格最上方，`rows.length` = 最下方）。
  /// 用"位置"而不是"行号"是因为 `a \\ \hline b` 里的 `\hline` 属于
  /// **两行之间**，既不属于上一行也不属于下一行 —— 只有"第 i 条水平缝"能准确表达。
  final Set<int> hlines;

  @override
  String toString() =>
      'LatexEnvironment($name, $fence, ${rows.length} 行'
      '${hlines.isEmpty ? '' : ', ${hlines.length} 条线'})';
}

/// 跨列单元格（`\multicolumn{n}{对齐}{内容}`）。
///
/// 单独一个节点而不是给"格子"加个 span 字段：`\multicolumn` 是**单元格级**的
/// 语法糖，它自己还会带一个对齐参数，塞进 `List<LatexNode>` 里会让每个格子的
/// 类型都得改；用节点在渲染时识别并展开成"占 n 列"最省。
final class LatexMulticolumn extends LatexNode {
  const LatexMulticolumn({
    required this.span,
    required this.child,
    this.align = LatexColumnAlign.center,
  });

  /// 占几列（`\multicolumn{2}{c}{x}` 的 `2`）。
  final int span;

  /// 格内容。
  final LatexNode child;

  /// 该格的横向对齐（`\multicolumn{n}{c|l}{…}` 的 `c` / `l` / `r`）。
  final LatexColumnAlign align;

  @override
  String toString() => 'LatexMulticolumn($span×$align)';
}

/// 单元格横向对齐。
enum LatexColumnAlign {
  /// `c`：居中。
  center,

  /// `l`：左对齐。
  left,

  /// `r`：右对齐。
  right,
}

/// 未知命令（`\foo`）：**按原文显示**，绝不吞字、绝不抛异常。
///
/// 未知命令后面的 `{…}` 仍按正常分组解析并接在它后面 —— 于是 `\foo{x}` 显示成
/// `\foo` 与 `x`，比整段回退成原文更接近作者意图。
///
/// **注意**：能走到这里说明 `latex_fallback.dart` 也没认出这个命令。常见的
/// `\mathbf` / `\mathbb` / `\hat` / `\binom` 之类都已被 fallback 修掉，
/// 所以这个节点现在只承载真的不认识的写法。
final class LatexUnknown extends LatexNode {
  const LatexUnknown(this.command);

  /// 带反斜杠的命令原文（`\foo`）。
  final String command;

  @override
  String toString() => 'LatexUnknown($command)';
}
