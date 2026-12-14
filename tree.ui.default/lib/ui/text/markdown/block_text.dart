/// **文字类块**的渲染器：段落 / 标题 / 引用 / 列表 / 分隔线
/// （P6a / W-9：从 `render.dart` 的 8 分支 switch 搬出）。
///
/// 五个放同一个文件而不是各一个文件：它们**共用**同一批行内工具
/// （`mdRichOrText` / `mdSpans` / `mdBuildFlow`）与同一种"画 + 量"配对结构，
/// 拆成五个文件只会让每次改动都要在五个文件里找同一段注释。表格（`block_table.dart`）
/// 与代码块（`block_code.dart`）各自独立，因为它们有自己的 StatefulWidget。
///
/// 口径（逐条与搬迁前一致）：
/// - **单段纯文本直接给 `Text`**：省一层 span，也让 `find.text` / 平台无障碍读到的
///   是同一份原文（历史测试与"复制整段"都依赖这个形态）；
/// - 段落里有内嵌卡时先拆运行再铺（理由见 `embed_card.dart` 的 `MdFlowRun`）；
/// - 列表标记列宽 18 / 26 且**锁单行**（不锁会折成两行、整行被撑高一倍）；
/// - 块间距 / 标题间距 / 引用内边距 / 列表缩进全部取 [MdStyles]（标尺同源）。
library;

import 'package:flutter/material.dart';

import '../latex/latex_view.dart';
import 'ast.dart';
import 'embed_card.dart';
import 'inline_render.dart';
import 'measure_util.dart';
import 'renderer_api.dart';
import 'styles.dart';

/// 段落。
class MdParagraphRenderer extends MdBlockRenderer {
  const MdParagraphRenderer();

  @override
  Type get blockType => MdParagraph;

  @override
  Widget build(MdRenderContext context, MdBlock block) {
    final List<MdInline> inlines = (block as MdParagraph).inlines;
    final MdStyles styles = context.styles;

    // 块级公式：`block_parser` 把 `$$…$$` 解析成"只含一个 display 公式的段落"，
    // 这里把它铺成**独占一行、居中**的整块（行内 WidgetSpan 没法居中）。
    if (inlines.length == 1 &&
        inlines.first is MdLatex &&
        (inlines.first as MdLatex).display) {
      // 上下各留半个块间距：公式比正文"重"，贴住上一段会糊在一起。
      // 这个留白取 [MdStyles.blockSpacing]（与标尺同源），别在这里写死数字。
      return Padding(
        padding: EdgeInsets.symmetric(vertical: styles.blockSpacing / 2),
        child: Align(
          alignment: Alignment.center,
          child: LatexView(
            source: (inlines.first as MdLatex).source,
            style: styles.body,
            display: true,
          ),
        ),
      );
    }

    // 单段纯文本直接给 Text（见文件头口径）。
    if (inlines.length == 1 && inlines.first is MdText) {
      return Text((inlines.first as MdText).text, style: styles.body);
    }

    // **P5：段落里有内嵌卡就按"文字段 / 卡"拆开铺**（理由见 `MdFlowRun` 的注释：
    // 卡有 2~4 行高，塞进 `WidgetSpan` 会把行高与选区一起弄错）。
    final List<MdFlowRun> runs = splitEmbedRuns(inlines);
    if (runs.length == 1 && runs.single is MdTextRun) {
      return Text.rich(
        mdSpans((runs.single as MdTextRun).inlines, styles.body, styles, context.deps),
      );
    }
    return mdBuildFlow(runs, styles.body, styles, context.deps);
  }

  @override
  double? measure(MdMeasureContext context, MdBlock block) {
    final List<MdInline> inlines = (block as MdParagraph).inlines;
    final MdStyles styles = context.styles;
    // 块级公式：与渲染同源（上下各半个块间距 + 一段文字）。
    // **已知限制**：`LatexView` 的排版跟 `TextPainter` 不是一套，这里只能把公式体
    // 当纯文本预排，是近似值（`metrics.dart` 文件头的已知限制）。
    if (inlines.length == 1 &&
        inlines.first is MdLatex &&
        (inlines.first as MdLatex).display) {
      return styles.blockSpacing +
          mdTextHeight(mdInlinePlain(inlines), styles.body, context.width);
    }
    // **P5：段落里有内嵌卡 ⇒ 按与渲染同一个拆分函数累加**
    // （`splitEmbedRuns` 只有一份，见 embed_card.dart；这里是它的消费方）。
    if (inlines.any((MdInline i) => i is MdEmbed)) {
      return mdFlowHeight(inlines, styles, context.width);
    }
    return mdTextHeight(mdInlinePlain(inlines), styles.body, context.width);
  }
}

/// 标题（`#` ~ `######`）。
class MdHeadingRenderer extends MdBlockRenderer {
  const MdHeadingRenderer();

  @override
  Type get blockType => MdHeading;

  @override
  Widget build(MdRenderContext context, MdBlock block) {
    final MdHeading heading = block as MdHeading;
    final MdStyles styles = context.styles;
    final TextStyle style = styles.headings[(heading.level - 1).clamp(0, 5)];
    return Padding(
      // 一级标题上间距固定 2（与标尺同源，见 `measure`）
      padding: EdgeInsets.only(top: heading.level == 1 ? 2 : styles.headingSpacing),
      child: mdRichOrText(heading.inlines, style, styles, context.deps),
    );
  }

  @override
  double? measure(MdMeasureContext context, MdBlock block) {
    final MdHeading heading = block as MdHeading;
    final MdStyles styles = context.styles;
    final TextStyle style = styles.headings[(heading.level - 1).clamp(0, 5)];
    return (heading.level == 1 ? 2 : styles.headingSpacing) +
        mdTextHeight(mdInlinePlain(heading.inlines), style, context.width);
  }
}

/// 引用块（行首 `>`）：左侧 3px 竖线 + 内边距 + 内部块序列（整体弱化色）。
class MdQuoteRenderer extends MdBlockRenderer {
  const MdQuoteRenderer();

  @override
  Type get blockType => MdQuote;

  @override
  Widget build(MdRenderContext context, MdBlock block) {
    final MdStyles styles = context.styles;
    return Container(
      padding: styles.quotePadding,
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: styles.quoteLine, width: 3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: context.buildBlocks(
          (block as MdQuote).blocks,
          styles.onQuote,
          depth: context.depth,
          deps: context.deps,
        ),
      ),
    );
  }

  @override
  double? measure(MdMeasureContext context, MdBlock block) {
    final MdStyles styles = context.styles;
    return styles.quotePadding.vertical +
        context.measureBlocks(
          (block as MdQuote).blocks,
          styles.onQuote,
          context.width,
          depth: context.depth,
        );
  }
}

/// 列表（`-` / `*` / `+` / `1.`）。
class MdListRenderer extends MdBlockRenderer {
  const MdListRenderer();

  /// 标记列宽：无序 18 / 有序 26，后跟 7px 间隔（渲染与标尺同源）。
  static double markerWidth(bool ordered) => ordered ? 26 : 18;
  static const double markerGap = 7;

  @override
  Type get blockType => MdList;

  @override
  Widget build(MdRenderContext context, MdBlock block) {
    final MdList list = block as MdList;
    final MdStyles styles = context.styles;
    final int depth = context.depth;
    return Padding(
      padding: EdgeInsets.only(left: depth == 0 ? 2 : styles.listIndent),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (int i = 0; i < list.items.length; i++)
            Padding(
              padding: EdgeInsets.only(
                top: i == 0 ? 0 : (styles.compact ? 2 : 5),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  SizedBox(
                    width: markerWidth(list.ordered),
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
                  const SizedBox(width: markerGap),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: context.buildBlocks(
                        list.items[i].blocks,
                        styles,
                        depth: depth + 1,
                        deps: context.deps,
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

  @override
  double? measure(MdMeasureContext context, MdBlock block) {
    final MdList list = block as MdList;
    final MdStyles styles = context.styles;
    // 与 build 的列表行严格对齐：左侧列表缩进 + 标记列 + 7px 间隔
    final double indent = context.depth == 0 ? 2 : styles.listIndent;
    final double marker = markerWidth(list.ordered) + markerGap;
    double total = 0;
    for (int i = 0; i < list.items.length; i++) {
      if (i > 0) total += styles.compact ? 2 : 5;
      total += context.measureBlocks(
        list.items[i].blocks,
        styles,
        context.width - indent - marker,
        depth: context.depth + 1,
      );
    }
    return total;
  }
}

/// 分隔线（`---` / `***` / `___`）。
class MdDividerRenderer extends MdBlockRenderer {
  const MdDividerRenderer();

  @override
  Type get blockType => MdDivider;

  @override
  Widget build(MdRenderContext context, MdBlock block) {
    final MdStyles styles = context.styles;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: styles.dividerSpacing),
      child: Container(height: 1, color: styles.dividerColor),
    );
  }

  @override
  double? measure(MdMeasureContext context, MdBlock block) =>
      // 上下各一段留白 + 1px 线
      context.styles.dividerSpacing * 2 + 1;
}
