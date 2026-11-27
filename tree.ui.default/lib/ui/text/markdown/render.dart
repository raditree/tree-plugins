/// 自研 Markdown 渲染（RENDER M1）：AST → Widget。
///
/// 两条硬约束（计划 §4.3）：
/// 1. **不新增 `SelectableText`**：每个块都是 `Text` / `Text.rich`，跨行框选靠外层
///    一个 `SelectionArea`（[MarkdownText] 默认自己包一层，与旧 `MarkdownView` 同口径）；
/// 2. **解析不在 `build` 里跑全文**：原文 → 文档走 `parseMarkdownMemo`（按原文记忆化）。
///
/// 代码块沿用旧的"浅底 + 等宽 + 语言标签 + 按语言着色"，只是**去掉复制键与卡片边框**
/// （R-D2：复制是卡片时代的装饰，正文本身就是可选中复制的）。
library;

import 'package:flutter/material.dart';

import '../../services/code_highlight.dart';
import '../../services/editor_settings.dart';
import 'ast.dart';
import 'block_parser.dart';
import 'styles.dart';

/// Markdown 正文（中栏消息 / 思考详情共用）。
///
/// 文件预览在 M1 仍走旧 [MarkdownView]（`flutter_markdown_plus`）：那边还要用
/// 路径点击与表格，切换排在 M4（R-D3）。
class MarkdownText extends StatelessWidget {
  const MarkdownText({
    super.key,
    required this.data,
    this.fontSize = 14,
    this.height = 1.55,
    this.weight,
    this.color,
    this.compact = false,
    this.selectable = true,
  });

  /// Markdown 原文。
  final String data;

  /// 正文字号（消息 14 / 思考详情 13）。
  final double fontSize;

  /// 正文行距（消息 1.55 / 思考详情 1.6）。
  final double height;

  /// 正文字重（null = 跟随主题）。
  final FontWeight? weight;

  /// 正文颜色（null = 主题 onSurface）。
  final Color? color;

  /// 紧凑口径（思考详情：块间距、标题间距收一档）。
  final bool compact;

  /// 是否自建一层 [SelectionArea]（同一条消息是一个连续选区）。
  final bool selectable;

  @override
  Widget build(BuildContext context) {
    if (data.trim().isEmpty) return const SizedBox.shrink();
    final MdStyles styles = MdStyles.of(
      context,
      fontSize: fontSize,
      height: height,
      weight: weight,
      color: color,
      compact: compact,
    );
    final MdDocument doc = parseMarkdownMemo(data);
    final Widget body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: buildMdBlocks(context, doc.blocks, styles),
    );
    return selectable ? SelectionArea(child: body) : body;
  }
}

/// 把块序列铺成 widget 序列（块间按样式补间距）。
List<Widget> buildMdBlocks(
  BuildContext context,
  List<MdBlock> blocks,
  MdStyles styles, {
  int depth = 0,
}) {
  final List<Widget> out = <Widget>[];
  for (int i = 0; i < blocks.length; i++) {
    if (i > 0) out.add(SizedBox(height: styles.blockSpacing));
    out.add(_buildBlock(context, blocks[i], styles, depth));
  }
  return out;
}

Widget _buildBlock(
  BuildContext context,
  MdBlock block,
  MdStyles styles,
  int depth,
) {
  switch (block) {
    case MdParagraph(:final List<MdInline> inlines):
      // 单段纯文本直接给 Text：省一层 span，也让 `find.text` / 平台无障碍读到的
      // 是同一份原文（历史测试与"复制整段"都依赖这个形态）。
      if (inlines.length == 1 && inlines.first is MdText) {
        return Text((inlines.first as MdText).text, style: styles.body);
      }
      return Text.rich(_spans(inlines, styles.body, styles));

    case MdHeading(:final int level, :final List<MdInline> inlines):
      final TextStyle style = styles.headings[(level - 1).clamp(0, 5)];
      return Padding(
        padding: EdgeInsets.only(top: level == 1 ? 2 : styles.headingSpacing),
        child: _richOrText(inlines, style, styles),
      );

    case MdCodeBlock():
      return _MdCodeBlockView(block: block, styles: styles);

    case MdQuote(:final List<MdBlock> blocks):
      return Container(
        padding: styles.quotePadding,
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(color: styles.quoteLine, width: 3),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: buildMdBlocks(context, blocks, styles.onQuote, depth: depth),
        ),
      );

    case MdList():
      return _buildList(context, block, styles, depth);

    case MdDivider():
      return Padding(
        padding: EdgeInsets.symmetric(vertical: styles.dividerSpacing),
        child: Container(height: 1, color: styles.dividerColor),
      );
  }
}

Widget _buildList(
  BuildContext context,
  MdList list,
  MdStyles styles,
  int depth,
) {
  return Padding(
    padding: EdgeInsets.only(left: depth == 0 ? 2 : styles.listIndent),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int i = 0; i < list.items.length; i++)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : (styles.compact ? 2 : 5)),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: list.ordered ? 26 : 18,
                  child: Text(
                    list.ordered ? '${list.start + i}.' : '•',
                    // 标记列很窄（18/26）：「1.」这类宽度贴着边界，不锁单行会折成两行
                    // （实测 44px 高 = 两行 ⇒ 整行被撑高一倍，标尺也会跟着算错）
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.clip,
                    textAlign: TextAlign.right,
                    style: styles.bullet,
                  ),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: buildMdBlocks(
                      context,
                      list.items[i].blocks,
                      styles,
                      depth: depth + 1,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    ),
  );
}

/// 单个块的行内内容：只有一个纯文本节点时走 `Text`，否则 `Text.rich`。
Widget _richOrText(List<MdInline> inlines, TextStyle style, MdStyles styles) {
  if (inlines.length == 1 && inlines.first is MdText) {
    return Text((inlines.first as MdText).text, style: style);
  }
  return Text.rich(_spans(inlines, style, styles));
}

TextSpan _spans(List<MdInline> inlines, TextStyle style, MdStyles styles) {
  return TextSpan(
    style: style,
    children: <InlineSpan>[
      for (final MdInline inline in inlines) _inlineSpan(inline, style, styles),
    ],
  );
}

InlineSpan _inlineSpan(MdInline inline, TextStyle style, MdStyles styles) {
  switch (inline) {
    case MdText(:final String text):
      return TextSpan(text: text, style: style);

    case MdCodeSpan(:final String code):
      return TextSpan(
        text: code,
        style: style.copyWith(
          fontFamily: 'Consolas',
          fontFamilyFallback: styles.code.fontFamilyFallback,
          fontSize: (style.fontSize ?? 14) - 1,
          backgroundColor: styles.code.backgroundColor,
        ),
      );

    case MdStrong(:final List<MdInline> children):
      return _spans(children, style.copyWith(fontWeight: FontWeight.w700), styles);

    case MdEm(:final List<MdInline> children):
      return _spans(children, style.copyWith(fontStyle: FontStyle.italic), styles);

    case MdDel(:final List<MdInline> children):
      return _spans(
        children,
        style.copyWith(decoration: TextDecoration.lineThrough),
        styles,
      );

    case MdLink(:final List<MdInline> children):
      // M1：只换弱色，不接点击（可点链接是 M4）
      return _spans(
        children,
        style.copyWith(color: styles.link.color),
        styles,
      );

    case MdLatex(:final String source, :final bool display):
      // M1 还没接公式排版（M3）：先按原文显示，别把字符吃掉
      final String fence = display ? r'$$' : r'$';
      return TextSpan(text: '$fence$source$fence', style: styles.code);
  }
}

/// 围栏代码块：浅底 + 等宽 + 语言标签，无复制键、无描边（R-D2）。
class _MdCodeBlockView extends StatefulWidget {
  const _MdCodeBlockView({required this.block, required this.styles});

  final MdCodeBlock block;
  final MdStyles styles;

  @override
  State<_MdCodeBlockView> createState() => _MdCodeBlockViewState();
}

class _MdCodeBlockViewState extends State<_MdCodeBlockView> {
  /// 代码块自己的横向滚动（不吃中栏纵向手势；不挂原生滚动条）。
  final ScrollController _hScroll = ScrollController();

  @override
  void dispose() {
    _hScroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final MdCodeBlock block = widget.block;
    final MdStyles styles = widget.styles;
    final CodeLanguage? language = codeLanguageForInfo(block.info);
    final String label = language?.label ??
        (block.info?.trim().isNotEmpty == true ? block.info!.trim() : '代码');
    final bool highlight = EditorSettings.instance.highlight &&
        block.code.length <= kHighlightMaxChars;
    final TextSpan span = highlight
        ? buildCodeTextSpan(
            text: block.code,
            language: language ?? kPlainLanguage,
            theme: CodeTheme.of(context),
            baseStyle: styles.mono,
          )
        : TextSpan(text: block.code, style: styles.mono);

    return Container(
      decoration: BoxDecoration(
        color: styles.codeBackground,
        borderRadius: MdStyles.codeRadius,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Padding(
            padding: EdgeInsets.fromLTRB(12, styles.codeLabelTop, 12, 0),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: styles.codeLabel,
            ),
          ),
          Scrollbar(
            controller: _hScroll,
            child: SingleChildScrollView(
              controller: _hScroll,
              scrollDirection: Axis.horizontal,
              padding: styles.codePadding,
              child: Text.rich(span),
            ),
          ),
        ],
      ),
    );
  }
}
