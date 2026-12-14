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
/// - [measureHeight] 用各块 renderer 的 `measure` **预排**（只算不画）算出这段正文
///   在某个宽度下的高度，结果按 `(指纹, 宽度, 样式键)` 缓存 —— 布局**之前**就能知道高度。
///
/// 与渲染的一致性靠一条纪律：**每种块的 `build` 与 `measure` 写在同一个 renderer 里**
/// （P6a / W-9 起，`registry.dart` + `block_*.dart`）。以前两边是同文件的两份 switch，
/// 靠"人记得同步"维持；现在它们物理上在一起，改一处不会漏另一处。
///
/// **已知限制**：**公式块**的高度无法预排（`LatexView` 的排版跟 `TextPainter`
/// 不是一套），标尺只能把公式体当纯文本估个高度；含块级公式的消息，补白可能与实测
/// 差几 px。折叠块的高度按**当前展开态**算（展开态读 `RowExpandStore`），
/// 所以展开 / 收起会让同一段文本的预排高度变化——这是对的，但**指纹不变**
/// （指纹只描述结构），所以高度缓存键里必须带展开态，见 [_foldStateKey]。
library;


import '../../metrics/expand_store.dart';
import '../../services/file_kind.dart';
import 'ast.dart';
import 'block_fold.dart';
import 'block_parser.dart';
import 'embed_card.dart';
import 'registry.dart';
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
  /// 表格的列数×行数 / 折叠块的子块数）。
  ///
  /// 与宽度、主题无关 ⇒ 同一段文本恒等。行高缓存用它当键：
  /// 文本一变（增量、编辑、换消息）指纹就变，不会拿旧高度套新内容。
  final String structureKey;

  /// 块数（含折叠块与"未配对"提示）。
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
  /// 列表缩进 / 表格单元格内边距全部在 renderer 里与 `build` 成对实现。
  double measureHeight(double width, MdStyles styles) {
    if (width <= 0) return 0;
    // 折叠块的展开态会改高度，但**不进结构指纹**（指纹只描述结构）：
    // 键里必须带上它，否则收起之后会命中展开时算的高度（补白偏大、被顶出视口）。
    final String key =
        '$structureKey@${width.round()}@${styles.key}@${_foldStateKey(doc.blocks, width, styles)}';
    final double? hit = _heightCache[key];
    if (hit != null) return hit;
    final double height = measureMdBlocks(doc.blocks, styles, width);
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

/// 文档里所有折叠块的展开态，拼成一个稳定的串（进高度缓存键）。
///
/// 只走**当前文档**里的折叠块（不整表扫 `RowExpandStore`）：键必须只反映"这段文本
/// 会不会因此变高"，与别的消息的展开态无关——否则别处点一下折叠，这里的高度缓存
/// 全部作废，滚动时逐条重排。
String _foldStateKey(List<MdBlock> blocks, double width, MdStyles styles) {
  final StringBuffer out = StringBuffer();
  void walk(List<MdBlock> list) {
    for (final MdBlock block in list) {
      switch (block) {
        case MdFold(:final String title, :final List<MdBlock> blocks, :final int depth):
          final String key =
              foldExpandKey(title: title, blockCount: blocks.length, depth: depth);
          final bool expanded = RowExpandStore.instance.isExpanded(
            key,
            fallback: foldDefaultExpanded(blocks.length),
          );
          out.write(expanded ? '1' : '0');
          if (expanded) walk(blocks);
        case MdQuote(:final List<MdBlock> blocks):
          walk(blocks);
        case MdList(:final List<MdListItem> items):
          for (final MdListItem item in items) {
            walk(item.blocks);
          }
        default:
          break;
      }
    }
  }

  walk(blocks);
  return out.toString();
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
          // **P5：内嵌卡必须进结构指纹**。段落原本只记字符数，而
          // `[](docs/a.md)`（3 行卡）与 `[](docs/README)`（2 行紧凑卡）的
          // 字符数都是 0 ⇒ 指纹同为 `p0.` ⇒ 高度缓存碰撞，第二条拿到第一条的高度
          // （实测 43.4 vs 65.1，正是这条用例抓出来的）。
          // 卡的高度由**档位**决定，所以档位进键；href 不进（同档位的不同文件高度相同，
          // 进键只会让缓存命中率白掉）。
          final String embedKey = _embedKeyOf(inlines);
          key.write('p${_chars(inlines)}$embedKey.');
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
          proseChars += _cellsChars(header) +
              rows.fold<int>(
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
        case MdFold(:final String title, :final List<MdBlock> blocks, :final int depth):
          // 折叠块：子块照样进统计（它们**在文档里**，收起只是不画），但指纹要带
          // "标题长度 + 层 + 子块数"——标题决定头行文字宽度，层决定缩进，子块数决定
          // 「N 块」，三者任一变了预排高度就会变。
          key.write('f${title.length}@$depth/${blocks.length}(');
          walk(blocks);
          key.write(').');
        case MdFoldNote():
          // 一行灰字，宽度无关（不折行）
          hardLines += 1;
          key.write('n.');
      }
    }
  }

  /// 段落的**内嵌卡指纹**：没有卡就是空串，有卡时按"每张卡的档位"拼。
  ///
  /// 为什么必须进结构指纹（而不是只进高度缓存键的宽度部分）：`structureKey` 是
  /// **行高缓存的键**，两条内容不同、指纹相同的文本会拿到彼此的预排高度。
  /// 卡的高度只由档位决定（2/3/4 行），所以档位足以表达差异。
  static String _embedKeyOf(List<MdInline> inlines) {
    if (!inlines.any((MdInline i) => i is MdEmbed)) return '';
    final StringBuffer out = StringBuffer('[');
    for (final MdInline inline in inlines) {
      if (inline is! MdEmbed) continue;
      out.write(
        switch (embedTierOf(fileKindOf(inline.href), image: inline.image)) {
          MdEmbedTier.compact => 'c',
          MdEmbedTier.standard => 's',
          MdEmbedTier.media => 'm',
        },
      );
    }
    out.write(']');
    return out.toString();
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
        case MdEmbed(:final String label):
          // 嵌入卡显示的可见文字是 label（空 label 时卡片只显示文件名，
          // 那个名字来自 href——但它是"文件名"不是"正文"，不计入折行字符数：
          // 卡片本身是一块固定高度的东西，不参与正文折行估算）。
          n += label.length;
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

/// 一段块序列的高度（块间补 [MdStyles.blockSpacing]）。
///
/// **公开**（P6a）：折叠块等容器块的 `measure` 要递归量自己的子块，
/// 所以它必须能被 renderer 调用——放在这里是"一份算式两处用"。
double measureMdBlocks(
  List<MdBlock> blocks,
  MdStyles styles,
  double width, {
  int depth = 0,
}) {
  double total = 0;
  for (int i = 0; i < blocks.length; i++) {
    if (i > 0) total += styles.blockSpacing;
    // 量不准的块按 0 算（见文件头：宁可少算，不给必然错的数字）
    total += measureMdBlock(blocks[i], styles, width, depth: depth) ?? 0;
  }
  return total;
}

/// 单个块的高度：**查注册表**（与渲染同一个 renderer 的 `measure`）。
///
/// 返回 null = **这个块量不准**（renderer 明确说不知道，例如流程图 / HTML /
/// 媒体卡这类"画了才知道多高"的）。调用方据此决定：
/// - 行高标尺按 0 算（宁可少算，不给一个必然错的数字——见文件头）；
/// - 懒渲染**放弃窗口化**（用占位高度会在进入窗口时位移，用户看到"跳一下"）。
///
/// 公开（P6a）：`lazy.dart` 要用它算窗口，`block_build` 之外**只此一处**量高度。
double? measureMdBlock(
  MdBlock block,
  MdStyles styles,
  double width, {
  int depth = 0,
}) {
  final MdMeasureContext context = MdMeasureContext(
    styles: styles,
    width: width,
    depth: depth,
    measureBlocks: measureMdBlocks,
    codeBlockHeight: null,
  );

  // 围栏特殊化器优先（**与 `block_build.dart` 同一个优先级**）：围栏块的画法由
  // info 决定，`MdCodeBlockRenderer` 只是它的降级形态。特殊化器返回 null 时
  // 继续往下按注册表量——代码块 renderer 给的就是"代码块高度"，那正是降级形态。
  if (block is MdCodeBlock) {
    final MdFenceSpecializer? fence =
        MdRendererRegistry.instance.fenceFor(block.info);
    if (fence != null) {
      final double? special = fence.measure(context, block);
      if (special != null) return special;
    }
  }

  final MdBlockRenderer? renderer =
      MdRendererRegistry.instance.rendererFor(block);
  return renderer?.measure(context, block);
}

/// 这个块的高度**是否量得准**（懒渲染用它决定"能不能窗口化"）。
///
/// 与 [measureMdBlock] 的区别：那里量不准时会**退回代码块高度**（围栏块的降级形态，
/// 行高标尺要的就是这个"至少不错得离谱"的值）；这里回答的是**另一个问题**——
/// "画出来真的就是这个高度吗"。围栏块（流程图 / HTML）画成图或页面之后，高度由
/// 内容决定、与代码块无关，所以这里必须是 false：拿它当占位会让内容在进入窗口时
/// 整体位移（用户看到"滚动时跳一下"）。
bool mdBlockMeasureIsExact(MdBlock block, MdStyles styles, double width) {
  if (block is MdCodeBlock) {
    final MdFenceSpecializer? fence =
        MdRendererRegistry.instance.fenceFor(block.info);
    if (fence != null) {
      final MdMeasureContext context = MdMeasureContext(
        styles: styles,
        width: width,
        depth: 0,
        measureBlocks: measureMdBlocks,
        codeBlockHeight: null,
      );
      if (fence.measure(context, block) == null) return false;
    }
  }
  return true;
}
