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

/// 链接 / 图片（M1 只显示文字，不响应点击；可点链接是 M4）。
///
/// `[text](href)` → `MdLink(text, href)`；`![alt](src)` → `MdLink(alt, src)`，
/// `image = true`（M1 不加载图片，只显示 alt 文本）。
final class MdLink extends MdInline {
  const MdLink(this.children, this.href, {this.image = false});

  final List<MdInline> children;
  final String href;
  final bool image;
}

/// 行内公式（`$…$`）。
///
/// M1 先按**原文**显示（`source` 含两侧 `$` 之外的公式体）；真正的排版是 M3。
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
