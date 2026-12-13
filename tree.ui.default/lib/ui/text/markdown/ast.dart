/// 自研 Markdown 引擎的语法树（RENDER M1）。
///
/// 为什么自己写：`flutter_markdown_plus` 的 `MarkdownBody` 是"每块一个
/// `SelectableText`"，跨块框选天然断掉；它也没法把行内公式排成小字。用户
/// 2026-11-26 拍板：取消工具卡片与内容卡片，中栏改成纯文本 + 轻交互，Markdown 由
/// 本仓自持（计划见 `docs/message-render-plan.md` §4）。
///
/// 口径：
/// - **不可变**：解析一次、渲染多帧，节点字段全部 `final`；
/// - **与主题无关**：颜色 / 字号都在 `styles.dart` 里按主题解析，AST 只装文本与结构
///   ⇒ 解析结果可以按原文记忆化（见 `block_parser.dart` 的 `parseMarkdownMemo`）；
/// - 只覆盖模型输出真正常用的那一小撮语法（计划 §4.2 的 9 项 + strong/em/del/图片）。
library;

// ─────────────────────────────── 行内 ───────────────────────────────

/// 行内节点。
sealed class MdInline {
  const MdInline();
}

/// 纯文本。
final class MdText extends MdInline {
  const MdText(this.text);

  final String text;
}

/// 行内代码（`` `x` ``）。
final class MdCodeSpan extends MdInline {
  const MdCodeSpan(this.code);

  final String code;
}

/// 粗体（`**x**` / `__x__`）。
final class MdStrong extends MdInline {
  const MdStrong(this.children);

  final List<MdInline> children;
}

/// 斜体（`*x*` / `_x_`）。
final class MdEm extends MdInline {
  const MdEm(this.children);

  final List<MdInline> children;
}

/// 删除线（`~~x~~`）。
final class MdDel extends MdInline {
  const MdDel(this.children);

  final List<MdInline> children;
}

/// 链接（`[text](href)`；可点链接是 M4）。
///
/// **图片（`![alt](src)`）不再落在这里**：P5 起它由 [MdEmbed] 承载（内嵌预览），
/// 只有当 src 解析不成工作区文件时才**退化**成本节点的 `image: true` 形态
/// （行为与 P5 之前完全一致：只显示 alt 文本、不加载图片）。
///
/// 保留 `image` 字段而不是删掉：退化路径要能表达"这是一个图片语法但我不认它"，
/// 渲染侧据此决定"按文本显示"而不是"按链接显示"（链接有可点行为，图片退化没有）。
final class MdLink extends MdInline {
  const MdLink(this.children, this.href, {this.image = false});

  final List<MdInline> children;
  final String href;
  final bool image;
}

/// 内嵌文件 / 媒体（P5 的 T3-1：`[](路径)` 与 `![](路径)` 的 AST 侧）。
///
/// 两种来源合成一个节点，是因为它们在**渲染侧只差一个开关**（要不要出缩略图），
/// 而解析、路径解析、元信息查询、降级路径四条**完全相同**。分成两个节点会让这四条
/// 各写两遍 —— 本仓"三套扩展名表"的教训（见 `lib/README.md` 不变量 40）。
///
/// 口径：
/// - `[](路径)` ⇒ [image] = false：**文件卡**（左类型图标 / 文件名 / 大小·种类）；
/// - `![](路径)` ⇒ [image] = true：**内嵌预览**（图片缩略图 / 视频封面 / 音频时长），
///   拿不到媒体信息就退化成文件卡（**同一个控件**，见 `render.dart` 的 `MdEmbedCard`）；
/// - [label] 是语法里的方括号文字（`[这里](p)`），它同时是**文件名缺失时的兜底标题**；
/// - **只有工作区内的相对路径才产本节点**：外部 URL / 锚点 / 空 href 在解析侧就退回
///   [MdLink]（= 今天的行为），所以渲染侧不必再判一次"这是不是外链"。
/// - 路径**不在这里解析**成绝对路径：AST 与主题、工作区都无关（见文件头口径），
///   解析发生在渲染时（`FileOpenRequest.instance.resolve`），拿不到工作区时整卡退化成文本。
final class MdEmbed extends MdInline {
  const MdEmbed(this.href, {this.label = '', this.image = false});

  /// 语法里的原始路径（工作区相对路径；未做 `.`/`..` 折叠，渲染时再解析）。
  final String href;

  /// 方括号里的文字（可能为空）。
  final String label;

  /// `![](p)` 为 true（想内嵌预览）；`[](p)` 为 false（要文件卡）。
  final bool image;
}

/// 行内公式（`$…$`）与块级公式（独占一行的 `$$…$$`）。
///
/// `source` 是**不含**两侧 `$` 的公式体；排版由 M3 的 `LatexView` 负责，M4 只负责
/// 把它接进渲染（见 `render.dart` 的 `MdLatex` 分支）。
final class MdLatex extends MdInline {
  const MdLatex(this.source, {this.display = false});

  final String source;

  /// 块级公式（`$$…$$`）。M1 里块级公式也当普通段落里的一个行内节点。
  final bool display;
}

// ─────────────────────────────── 块 ───────────────────────────────

/// 块节点。
sealed class MdBlock {
  const MdBlock();
}

/// 段落。
final class MdParagraph extends MdBlock {
  const MdParagraph(this.inlines);

  final List<MdInline> inlines;
}

/// 标题（`#` ~ `######`）。
final class MdHeading extends MdBlock {
  const MdHeading(this.level, this.inlines);

  /// 1 ~ 6。
  final int level;
  final List<MdInline> inlines;
}

/// 围栏代码块（```` ```lang ````）。
final class MdCodeBlock extends MdBlock {
  const MdCodeBlock(this.code, this.info);

  /// 代码原文（不含围栏行；行间用 `\n`，末尾不带换行）。
  final String code;

  /// 围栏上的语言标识（`dart` / `bash` …）；没有则 null。
  final String? info;
}

/// 引用块（行首 `>`）。
final class MdQuote extends MdBlock {
  const MdQuote(this.blocks);

  /// 引用内部的块（已按引用内的相对缩进重新解析过）。
  final List<MdBlock> blocks;
}

/// 列表（`-` / `*` / `+` / `1.`）。
final class MdList extends MdBlock {
  const MdList({
    required this.ordered,
    required this.start,
    required this.items,
  });

  final bool ordered;

  /// 有序列表的起始序号（`3.` 开头 = 3）。
  final int start;
  final List<MdListItem> items;
}

/// 列表的一项：内容本身也是块序列（所以嵌套列表 / 项内代码块都不特殊处理）。
final class MdListItem {
  const MdListItem(this.blocks);

  final List<MdBlock> blocks;
}

/// 表格列对齐（由分隔行的 `:` 决定：`:---` 左 / `:---:` 中 / `---:` 右）。
///
/// 放在 AST 而不是样式里：对齐是**原文的一部分**（同一个主题下不同表格有不同对齐），
/// 与颜色/字号无关，所以跟着解析结果一起记忆化。
enum MdTableAlign { left, center, right }

/// 表格的一个单元格。
///
/// 内容走行内解析（`List<MdInline>`）而不是纯字符串：GFM 表格里的 `**粗**`、
/// `` `code` ``、`[链接](p)` 都要生效，复用同一套行内节点就不必在渲染层另写一遍。
final class MdTableCell {
  const MdTableCell(this.inlines);

  final List<MdInline> inlines;
}

/// 表格（GFM 管道表，RENDER M4）。
///
/// 口径：
/// - **列数取表头**（分隔行列数对不上就不认这张表，见 `block_parser.dart`）；
/// - [rows] 每行的长度都等于 [header] 的长度（短行补空单元格、长行截断）——
///   渲染层用 `Table`，它要求每行列数一致，补齐就省得渲染层再判一次越界；
/// - 表格块**整体横向滚动**、不折行（单元格文字自身可在上限宽度内折行）。
final class MdTable extends MdBlock {
  const MdTable({
    required this.header,
    required this.rows,
    required this.aligns,
  });

  /// 表头单元格（列数 = 表格列数）。
  final List<MdTableCell> header;

  /// 数据行（每行长度都等于 [header] 的长度）。
  final List<List<MdTableCell>> rows;

  /// 每列对齐（长度等于 [header] 的长度）。
  final List<MdTableAlign> aligns;
}

/// 分隔线（`---` / `***` / `___`）。
final class MdDivider extends MdBlock {
  const MdDivider();
}

/// 一份解析结果。
final class MdDocument {
  const MdDocument(this.blocks);

  final List<MdBlock> blocks;

  bool get isEmpty => blocks.isEmpty;
}
