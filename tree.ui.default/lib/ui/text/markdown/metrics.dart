/// 自研 Markdown 的**内部计算标尺**（RENDER M1.1）。
///
/// 为什么自研渲染的真正价值在这里：旧链路（`flutter_markdown_plus`）的每一块都是
/// 包内部的私有 widget 树，上层只能"渲染完了量高度"（`item.size.height`）——量到
/// 的时候这一帧已经画完了，补白与锚点只能**帧后猜**（`docs/scroll-jitter-fix-plan.md`
/// §3-S3 的实施笔记：帧后测量必然滞后一帧，插一行就抖一行高）。
///
/// 自研之后这条链变成**纯函数**：
/// - [MdMetrics.of] 给出**与宽度无关**的结构指纹（块数 / 每块行数 / 字符数）——
///   同一段文本永远同一个指纹，可以直接当行高缓存的键（文本一变就换键，
///   不会拿旧高度套新内容）；
/// - [measureHeight] 用 `TextPainter` **预排**（只算不画）算出这段正文在某个宽度
///   下的高度，结果按 `(指纹, 宽度, 样式键)` 缓存 —— 布局**之前**就能知道高度。
///
/// 与渲染的一致性：所有间距（块间距 / 标题间距 / 引用内边距 / 代码块内边距 /
/// 列表缩进 / 表格单元格内边距与表头字重）都从 [MdStyles] 取同一份常量，渲染层也用
/// 它们——改一处两边一起变，标尺不会跟实测漂。表格的行高还额外要求"折行宽度同源"：
/// 列宽上限取 [MdStyles.tableCellMaxWidth]，见 `_measureBlock` 的表格分支。
///
/// **M1.1 只提供能力，不接线**：消费点在 S3（补白改成布局期一次算定）与 S7
/// （行高缓存 + 增量渲染）。接线时按 [structureKey] 做键即可。
///
/// 已知限制：**公式块**的高度无法预排（`LatexView` 的排版跟 `TextPainter` 不是一套），
/// 标尺只能把公式体当纯文本估个高度；含块级公式的消息，补白可能与实测差几 px。
library;

import 'package:flutter/painting.dart';

import 'ast.dart';
import 'block_parser.dart';
import 'styles.dart';

/// 一段 Markdown 的结构度量（纯函数结果，可缓存）。
final class MdMetrics {
  const MdMetrics._({
    required this.doc,
    required this.structureKey,
    required this.blockCount,
    required this.hardLineCount,
    required this.proseChars,
    required this.codeLineCount,
    required this.listItemCount,
  });

  /// 解析结果（parseMarkdownMemo 的同一个对象；渲染层也是用它）。
  final MdDocument doc;

  /// **结构指纹**：块数量 + 每块类型与"硬行数"（代码行 / 列表项 / 标题级别 /
  /// 表格的列数×行数）。
  ///
  /// 与宽度、主题无关 ⇒ 同一段文本恒等。行高缓存用它当键：
  /// 文本一变（增量、编辑、换消息）指纹就变，不会拿旧高度套新内容。
  final String structureKey;

  /// 块数（段落 / 标题 / 代码块 / 引用 / 列表 / 表格 / 分隔线的总数）。
  final int blockCount;

  /// **与宽度无关**的可数行数：代码块行数 + 分隔线 1 行 + 列表项数（每项至少一行）
  /// + 表格（表头 1 行 + 数据行数，整表不折行）。
  final int hardLineCount;

  /// 需要按宽度折行的正文字符数（段落 / 标题 / 引用 / 列表项 / 表格单元格内容）。
  final int proseChars;

  final int codeLineCount;
  final int listItemCount;

  /// 取（并缓存）一段文本的结构度量。
  static MdMetrics of(String text) {
    final MdDocument doc = parseMarkdownMemo(text);
    final MdMetrics? hit = _byDoc[doc];
    if (hit != null) return hit;
    final _Tally tally = _Tally();
    tally.walk(doc.blocks);
    final MdMetrics metrics = MdMetrics._(
      doc: doc,
      structureKey: tally.key.toString(),
      blockCount: tally.blocks,
      hardLineCount: tally.hardLines,
      proseChars: tally.proseChars,
      codeLineCount: tally.codeLines,
      listItemCount: tally.listItems,
    );
    _byDoc[doc] = metrics;
    return metrics;
  }

  /// 预排这段正文在 [width] 下的高度（只算不画），命中缓存即零成本。
  ///
  /// 口径与渲染一一对应：块间距 / 标题上间距 / 引用内边距 / 代码块内边距 /
  /// 列表缩进全部取 [MdStyles] 里的同一份常量。
  double measureHeight(double width, MdStyles styles) {
    if (width <= 0) return 0;
    final String key = '$structureKey@${width.round()}@${styles.key}';
    final double? hit = _heightCache[key];
    if (hit != null) return hit;
    final double height = _measureBlocks(doc.blocks, styles, width);
    if (_heightCache.length > _heightCacheLimit) _heightCache.clear();
    _heightCache[key] = height;
    return height;
  }

  /// 高度缓存条数上限（一屏历史消息 × 几档宽度足够；超了整清，不做 LRU）。
  static const int _heightCacheLimit = 512;

  static final Expando<MdMetrics> _byDoc = Expando<MdMetrics>('md-metrics-v1');
  static final Map<String, double> _heightCache = <String, double>{};


  /// 清空高度缓存（测试用 / 字号或主题整体变化时）。
  static void clearHeightCache() => _heightCache.clear();
}

// ───────────────────────── 统计 ─────────────────────────

/// 走一遍 AST，累计"与宽度无关"的那几个量，同时拼出结构指纹。
class _Tally {
  final StringBuffer key = StringBuffer();
  int blocks = 0;
  int hardLines = 0;
  int proseChars = 0;
  int codeLines = 0;
  int listItems = 0;

  void walk(List<MdBlock> list) {
    for (final MdBlock block in list) {
      blocks++;
      switch (block) {
        case MdParagraph(:final List<MdInline> inlines):
          key.write('p${_chars(inlines)}.');
          proseChars += _chars(inlines);
        case MdHeading(:final int level, :final List<MdInline> inlines):
          key.write('h$level-${_chars(inlines)}.');
          proseChars += _chars(inlines);
        case MdCodeBlock(:final String code):
          final int lines = code.isEmpty ? 1 : '\n'.allMatches(code).length + 1;
          codeLines += lines;
          hardLines += lines;
          key.write('c$lines.');
        case MdDivider():
          hardLines += 1;
          key.write('d.');
        case MdTable(:final List<MdTableCell> header, :final List<List<MdTableCell>> rows):
          // 表格是"硬行"：表头 1 行 + 数据行数，宽度再大也不折行（整表横向滚动）
          hardLines += rows.length + 1;
          proseChars += _cellsChars(header) + rows.fold<int>(
                0,
                (int sum, List<MdTableCell> cells) => sum + _cellsChars(cells),
              );
          // 指纹带上"列数 × 行数"：列数变了高度会变（每行高度取该行最高单元格），
          // 行数变了更会变，两者都必须进键。
          key.write('t${header.length}x${rows.length}.');
        case MdQuote(:final List<MdBlock> blocks):
          key.write('q(');
          walk(blocks);
          key.write(').');
        case MdList(:final bool ordered, :final List<MdListItem> items):
          listItems += items.length;
          hardLines += items.length;
          key.write('${ordered ? 'ol' : 'ul'}${items.length}(');
          for (final MdListItem item in items) {
            walk(item.blocks);
          }
          key.write(').');
      }
    }
  }

  static int _chars(List<MdInline> inlines) {
    int n = 0;
    for (final MdInline inline in inlines) {
      switch (inline) {
        case MdText(:final String text):
          n += text.length;
        case MdCodeSpan(:final String code):
          n += code.length;
        case MdStrong(:final List<MdInline> children):
        case MdEm(:final List<MdInline> children):
        case MdDel(:final List<MdInline> children):
        case MdLink(:final List<MdInline> children):
          n += _chars(children);
        case MdLatex(:final String source):
          n += source.length;
      }
    }
    return n;
  }

  /// 一行单元格的字符数（表格里的正文也算 proseChars：它确实占宽度）。
  static int _cellsChars(List<MdTableCell> cells) {
    int n = 0;
    for (final MdTableCell cell in cells) {
      n += _chars(cell.inlines);
    }
    return n;
  }
}

// ───────────────────────── 预排高度 ─────────────────────────

double _measureBlocks(List<MdBlock> blocks, MdStyles styles, double width,
    {int depth = 0}) {
  double total = 0;
  for (int i = 0; i < blocks.length; i++) {
    if (i > 0) total += styles.blockSpacing;
    total += _measureBlock(blocks[i], styles, width, depth: depth);
  }
  return total;
}

double _measureBlock(MdBlock block, MdStyles styles, double width,
    {int depth = 0}) {
  switch (block) {
    case MdParagraph(:final List<MdInline> inlines):
      // 块级公式（独占一行、居中、上下各留半个块间距）：与 render.dart 的
      // display 分支同源。公式**排版出来的高度**由 M3 的 `LatexView` 决定，这里只能
      // 按公式体当纯文本预排，是近似值（见文件头的已知限制）。
      if (inlines.length == 1 &&
          inlines.first is MdLatex &&
          (inlines.first as MdLatex).display) {
        return styles.blockSpacing +
            _textHeight(_plain(inlines), styles.body, width);
      }
      return _textHeight(_plain(inlines), styles.body, width);

    case MdHeading(:final int level, :final List<MdInline> inlines):
      final TextStyle style = styles.headings[(level - 1).clamp(0, 5)];
      return (level == 1 ? 2 : styles.headingSpacing) +
          _textHeight(_plain(inlines), style, width);

    case MdCodeBlock(:final String code):
      final int lines = code.isEmpty ? 1 : '\n'.allMatches(code).length + 1;
      // 代码块不折行（横向滚动），高度 = 标签行 + 行数 × 等宽行高 + 内边距
      // 标签行高按"整像素向上取整"算：Text 的行高会落成整数像素（实测 13.2 → 14）
      final double label = styles.codeLabelTop +
          ((styles.codeLabel.fontSize ?? 11) *
                  (styles.codeLabel.height ?? 1.2))
              .ceilToDouble();
      return label +
          styles.codePadding.vertical +
          lines * styles.monoLineHeight;

    case MdQuote(:final List<MdBlock> blocks):
      return styles.quotePadding.vertical +
          _measureBlocks(blocks, styles.onQuote, width, depth: depth);

    case MdList(:final bool ordered, :final List<MdListItem> items):
      // 与 render 的列表行严格对齐：左侧列表缩进 + 标记列 + 7px 间隔
      final double indent = depth == 0 ? 2 : styles.listIndent;
      final double marker = (ordered ? 26 : 18) + 7;
      double total = 0;
      for (int i = 0; i < items.length; i++) {
        if (i > 0) total += styles.compact ? 2 : 5;
        total += _measureBlocks(items[i].blocks, styles,
            width - indent - marker, depth: depth + 1);
      }
      return total;

    case MdDivider():
      return styles.dividerSpacing * 2 + 1;

    case MdTable(:final List<MdTableCell> header, :final List<List<MdTableCell>> rows):
      // 表格高度 = 表头行高 + 数据行数 × 行高 + 边框/内边距。
      // - 行高 = 单元格内边距（[MdStyles.tableCellPadding]，渲染与标尺同源）
      //   + 该行最高单元格的文字高度；
      // - 文字高度按 [MdStyles.tableCellMaxWidth] 预排：列宽由最宽的格子决定，
      //   而任何"超过上限"的格子拿到的可用宽度恰好就是上限（见该常量的注释），
      //   所以预排的折行位置与实测一致；
      // - `Table` 的 `TableBorder` 只画不占尺寸（RenderTable 的 size 不含边框），
      //   所以这里不加边框宽度。
      double height = styles.tableRowHeight(
        _cellsHeight(header, styles.tableHeader),
      );
      for (final List<MdTableCell> cells in rows) {
        height += styles.tableRowHeight(
          _cellsHeight(cells, styles.body),
        );
      }
      return height;
  }
}

/// 一行单元格的文字高度（取最高的那个，与 `Table` 的行高口径一致）。
double _cellsHeight(List<MdTableCell> cells, TextStyle style) {
  double height = 0;
  for (final MdTableCell cell in cells) {
    final double cellHeight = _textHeight(
      _plain(cell.inlines),
      style,
      MdStyles.tableCellMaxWidth,
    );
    if (cellHeight > height) height = cellHeight;
  }
  return height;
}

double _textHeight(String text, TextStyle style, double width) {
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

/// 行内序列 → 纯文本（折行只关心字符宽度，不关心样式）。
String _plain(List<MdInline> inlines) {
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
        case MdLatex(:final String source):
          out.write(source);
      }
    }
  }

  walk(inlines);
  return out.toString();
}
