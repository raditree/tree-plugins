/// 块渲染的**量高度**工具（预排，只算不画）。
///
/// 为什么单独抽出来：`build` 与 `measure` 必须**成对**放在同一个 renderer 里
/// （见 `renderer_api.dart`），但"文字折多高""内嵌卡怎么累加"这几条算式又被多个
/// renderer 共用（段落 / 标题 / 引用 / 列表 / 表格 / 折叠）。写在各 renderer 里就是
/// 几份会漂的副本——本仓「三套扩展名表」的老教训。
///
/// 口径（与 P6a 之前逐字节相同，只是搬了家）：
/// - 一律走 `TextPainter` **只算不画**；
/// - 内嵌卡的高度走 `splitEmbedRuns` + `embedTierHeight`（与渲染**同一份**拆法与
///   档位函数），所以"标尺说 90"与"排出来 84"这种漂不会出现；
/// - 空文本给一行的高度（用样式自身的字号 × 行距），不是 0——0 会让"空段落"在
///   标尺里消失，而它在渲染里仍占一行。
library;

import 'package:flutter/painting.dart';

import '../../services/file_kind.dart';
import 'ast.dart';
import 'embed_card.dart';
import 'inline_render.dart';
import 'styles.dart';

/// 一段文字在 [width] 下折行后的高度。
double mdTextHeight(String text, TextStyle style, double width) {
  if (text.isEmpty) return (style.fontSize ?? 14) * (style.height ?? 1.5);
  final TextPainter painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: TextDirection.ltr,
    maxLines: null,
  )..layout(maxWidth: width);
  final double height = painter.height;
  painter.dispose();
  return height;
}

/// 一行单元格的文字高度（取最高的那个，与 `Table` 的行高口径一致）。
double mdCellsHeight(List<MdTableCell> cells, TextStyle style) {
  double height = 0;
  for (final MdTableCell cell in cells) {
    final double cellHeight = mdTextHeight(
      mdInlinePlain(cell.inlines),
      style,
      MdStyles.tableCellMaxWidth,
    );
    if (cellHeight > height) height = cellHeight;
  }
  return height;
}

/// 段落里含内嵌卡时的高度（P5）：**与渲染同一条算式**。
///
/// 结构上等价于 `inline_render.dart` 的 `mdBuildFlow`：
/// - 文字段 ⇒ `TextPainter` 预排它自己的宽度（整宽）；
/// - 卡 ⇒ [embedTierHeight]（档位由 `embedTierOf` 决定，纯函数，不依赖异步元信息）；
/// - 相邻**非空**运行之间补一个 [MdStyles.embedGap]。
///
/// 卡的高度是**确定值**（档位 × 行高），不随后台元信息变化 —— 这一点是刻意的：
/// 中栏是反向列表 + 补白模型，一行变高会把视界顶走（见 `docs/scroll-jitter-fix-plan.md`）。
double mdFlowHeight(List<MdInline> inlines, MdStyles styles, double width) {
  final List<MdFlowRun> runs = splitEmbedRuns(inlines);
  double total = 0;
  bool hasContent = false;
  for (final MdFlowRun run in runs) {
    switch (run) {
      case MdTextRun(:final List<MdInline> inlines):
        if (inlines.isEmpty) continue;
        if (hasContent) total += styles.embedGap;
        total += mdTextHeight(mdInlinePlain(inlines), styles.body, width);
        hasContent = true;
      case MdEmbedRun(:final MdEmbed embed):
        if (hasContent) total += styles.embedGap;
        // 档位用的 `kind` 与渲染侧同一个来源：`fileKindOf(路径)`。
        // 渲染侧在拿到元信息后会改用 `meta.kind`，但那只在**极端情形**下与
        // `fileKindOf` 不同（同扩展名不同真实格式），差异也只是 2 行 vs 3 行，
        // 而标尺本来就有"公式块近似"这一档已知误差（见 `metrics.dart` 文件头）。
        // 为一致性优先，这里只用纯函数口径。
        total += embedTierHeight(
          embedTierOf(fileKindOf(embed.href), image: embed.image),
          styles,
        );
        hasContent = true;
    }
  }
  return total;
}

/// 代码块的高度（围栏特殊化器退化时也复用它）。
///
/// 代码块不折行（横向滚动），高度 = 标签行 + 行数 × 等宽行高 + 内边距。
/// 标签行高取 [MdStyles.codeLabelRowHeight]：它是渲染与标尺的**同源常量**
/// （含右侧复制 / 全屏键）。以前按字号 × 行高估算 ⇒ 加键之后就漂了。
double mdCodeBlockHeight(MdCodeBlock block, MdStyles styles) {
  final int lines = block.code.isEmpty ? 1 : '\n'.allMatches(block.code).length + 1;
  final double label = styles.codeLabelTop + styles.codeLabelRowHeight;
  return label + styles.codePadding.vertical + lines * styles.monoLineHeight;
}
