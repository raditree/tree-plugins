/// 自研 Markdown 渲染样式（RENDER M1）。
///
/// 口径沿用旧 `flutter_markdown_plus` 那一套排版（标题层级 / 段落间距 / 引用 /
/// 列表 / 代码块），但**只维护一份**并且按主题缓存：消息流每帧重建，`styleSheet`
/// 那种"每次 new 一份"的做法会把重排版钉在每一帧上（计划 §4.3 红线 1 的同一条理由）。
///
/// 缓存键 = `(ThemeData 实例, 字号/行距/字重/颜色/紧凑)`：`ThemeData` 换一份就等于
/// 换肤，整份样式重算一次；同一主题下滚动 / 流式帧全部命中。
library;

import 'package:flutter/material.dart';

import '../../app_radius.dart';
import '../../services/editor_settings.dart';

/// 等宽字体回退栈：Consolas 覆盖英文/数字，汉字依次回退到系统中文（与右栏详情同口径）。
const List<String> _monoFallback = <String>[
  'Cascadia Mono',
  'Microsoft YaHei',
  'PingFang SC',
  'Noto Sans CJK SC',
  'monospace',
];

/// 一份主题下解析好的 Markdown 样式。
final class MdStyles {
  MdStyles._({
    required this.body,
    required this.strong,
    required this.em,
    required this.del,
    required this.code,
    required this.link,
    required this.quote,
    required this.bullet,
    required this.headings,
    required this.mono,
    required this.codeLabel,
    required this.codeBackground,
    required this.quoteLine,
    required this.dividerColor,
    required this.blockSpacing,
    required this.headingSpacing,
    required this.listIndent,
    required this.compact,
    required this.key,
    required this.quotePadding,
    required this.dividerSpacing,
    required this.codePadding,
    required this.codeLabelTop,
    required this.codeLabelRowHeight,
    required this.tableHeader,
    required this.tableHeaderBackground,
    required this.tableBorder,
    required this.tableCellPadding,
    required this.embedBackground,
    required this.embedBorder,
    required this.embedThumbBackground,
    required this.embedTitle,
    required this.embedMeta,
    required this.foldHeader,
    required this.foldMeta,
    required this.foldNote,
    required this.foldMarkerColor,
    required this.foldHeaderPadding,
    required this.foldMarkerWidth,
    required this.foldMarkerSize,
    required this.foldIndent,
    required this.foldBodyIndent,
    required this.foldBodyTop,
  });

  /// 正文
  final TextStyle body;

  /// 粗体 / 斜体 / 删除线
  final TextStyle strong;
  final TextStyle em;
  final TextStyle del;

  /// 行内代码
  final TextStyle code;

  /// 链接文字（弱色；M4 起可点，hover 时加下划线）
  final TextStyle link;

  /// 引用正文（弱化色）
  final TextStyle quote;

  /// 列表标记（`•` / `1.`）
  final TextStyle bullet;

  /// 六级标题
  final List<TextStyle> headings;

  /// 代码块正文（等宽）
  final TextStyle mono;

  /// 代码块语言标签
  final TextStyle codeLabel;

  final Color codeBackground;
  final Color quoteLine;
  final Color dividerColor;

  /// 块与块之间的间距
  final double blockSpacing;

  /// 标题上间距
  final double headingSpacing;

  /// 列表每层缩进
  final double listIndent;

  final bool compact;

  /// 这份样式的**稳定键**（字号/行距/字重/颜色/紧凑），行高标尺的缓存键要用它。
  final String key;

  /// 引用块的内边距（左竖线 + 内容留白）——渲染与[标尺](metrics.dart)共用。
  final EdgeInsets quotePadding;

  /// 分隔线上下各留的空（渲染与标尺共用）。
  final double dividerSpacing;

  /// 代码块正文的内边距（左右 / 上下）——渲染与标尺共用。
  final EdgeInsets codePadding;

  /// 代码块语言标签上方的留白。
  final double codeLabelTop;

  /// 代码块**标签行**的高度（含右侧复制键）：渲染用它包 `SizedBox`、`MdMetrics`
  /// 也用它算高度——否则加了复制键之后标尺会跟实测漂。
  final double codeLabelRowHeight;

  /// 表格表头文字（正文同一档字号，字重 w600）。
  final TextStyle tableHeader;

  /// 表格表头底色（`surfaceContainerHighest` 半透明）。
  final Color tableHeaderBackground;

  /// 表格边框色（1px，`outlineVariant`）。
  final Color tableBorder;

  /// 表格单元格内边距（横向 10 / 纵向 6）——渲染与[标尺](metrics.dart)共用。
  final EdgeInsets tableCellPadding;

  /// 单元格文字的最大宽度（超出就折行）。
  ///
  /// 为什么要有上限：列宽由**内容**决定（`IntrinsicColumnWidth`），不封顶的话
  /// 一个长单元格就能把表格撑到好几千像素；封顶之后"长格子折行、整表横向滚动"。
  ///
  /// 这个常量同时是[标尺](metrics.dart)算折行的依据：单元格的可用宽度恰好等于
  /// `min(内容固有宽度, 本值)`（列宽由最宽的那个格子决定），所以标尺按本值预排
  /// 出来的行高与实测一致（`test/markdown_table_test.dart` 有 ≤2px 断言）。
  static const double tableCellMaxWidth = 360;

  // ── 内嵌卡（P5）：三档高度 + 相邻留白 ──────────────────────────────
  //
  // 用户 2026-12-07：「视情况行高二至五倍」。落地成**按文件种类**取档，而不是
  // 按"元信息拿到了没有"取档 —— 后者是异步的，卡会在信息到达的瞬间变高
  // （中栏是反向列表 + 补白模型，一行变高就会把视界顶走，见
  // docs/scroll-jitter-fix-plan.md）。所以档位是 `FileKind` 的**纯函数**：
  //
  // | 档 | 行数 | 触发 |
  // | --- | --- | --- |
  // | 紧凑 | 2 | 种类未知（`FileKind.unknown`：无扩展名 / 点开头的隐藏文件） |
  // | 标准 | 3 | 其余文件卡（`[](路径)`） |
  // | 媒体 | 4 | `![](路径)` 且种类是图片 / 视频 / 音频（16:9 缩略图或封面） |
  //
  // 与分册 E §2 的口径唯一的偏差写在 `docs/tmarkdown/F-phasing.md` 的 P5 落地记录里。

  /// 正文一行的像素高（字号 × 行距）：三档高度都以它为倍数。
  double get embedLineHeight => (body.fontSize ?? 14) * (body.height ?? 1.55);

  /// 相邻两块内容（文字运行 / 卡）之间的留白：渲染与标尺共用。
  double get embedGap => compact ? 4 : 6;

  /// 内嵌卡的圆角（与控件档统一）。
  static BorderRadius get embedRadius => BorderRadius.circular(AppRadius.sm);

  /// 内嵌卡的内边距（渲染与标尺共用；标尺算文字可用宽度时也要减它）。
  EdgeInsets get embedPadding => const EdgeInsets.symmetric(horizontal: 10);

  /// 缩略图 / 封面在卡内占据的关系（宽高比 16:9）：高度 = 卡高 − 上下内边距。
  static const double embedThumbAspect = 16 / 9;

  /// 内嵌卡的底色 / 描边 / 缩略图占位底色（**与主题走**，不写死色板）。
  final Color embedBackground;
  final Color embedBorder;
  final Color embedThumbBackground;

  /// 内嵌卡的文件名 / 元信息文字（元信息比正文压一档，与树里的行同样口径）。
  final TextStyle embedTitle;
  final TextStyle embedMeta;

  // ── 折叠块（P6a / T4-2）─────────────────────────────────────────
  //
  // 用户 2026-12-07 拍板 B10：「`<|TreeFoldStart|>` 后面同行带标题」。
  // 下面这些常量**渲染与标尺共用**（`block_fold.dart` 两处引用同一份），
  // 否则收起 / 展开时补白会与实测漂几像素，表现成滚动条抖。

  /// 折叠块的标题文字（与正文同档、加粗一档便于在正文里认出"这是一组"）。
  final TextStyle foldHeader;

  /// 标题右侧的「N 块」计数（比标题压一档，弱化）。
  final TextStyle foldMeta;

  /// 「折标记未配对」的灰字提示（只读，不阻断）。
  final TextStyle foldNote;

  /// 箭头颜色（弱化；hover 不变色——箭头是控件不是链接）。
  final Color foldMarkerColor;

  /// 头行的内边距（上 / 下 / 右；左侧留给箭头列）。
  final EdgeInsets foldHeaderPadding;

  /// 箭头列的宽度与图标尺寸。
  final double foldMarkerWidth;
  final double foldMarkerSize;

  /// 头行的**行高定值**（渲染用它包 `SizedBox`、[标尺](metrics.dart) 按它算高度）。
  ///
  /// 为什么由 [foldHeader] 派生而不是"量出来"：`Text` 在 `SizedBox` 里被限成这个高度
  /// ⇒ **渲染服从标尺**，两边永远相等。反过来（标尺去猜 `Text` 实际占多高）会差
  /// 1~2.5px（`height` 倍数 × 字体度量的取整差），两个折叠块叠加就能把
  /// "标尺 vs 实测"顶到 2.3px——`markdown_fold_test` 抓到的就是这个。
  double get foldHeaderRowHeight =>
      (foldHeader.fontSize ?? 13) * (foldHeader.height ?? 1.3);

  /// 每层缩进步长（只缩前三层，见 `block_fold.dart` 的口径 5）。
  final double foldIndent;

  /// 展开后正文的左侧缩进（让竖线 / 箭头与正文形成层级）与上间距。
  final double foldBodyIndent;
  final double foldBodyTop;

  /// 折叠块头行的圆角（hover 高亮用，与控件档统一）。
  static BorderRadius get foldRadius => BorderRadius.circular(AppRadius.sm);

  /// 表格一行的**文字部分**高度：纵向内边距 + 单元格文字折行后的高度。
  ///
  /// 渲染侧（`Table` 的一行 = 单元格内边距 + 文字）与标尺侧共用这个算式，
  /// 两边只有"怎么排文字"的差别（`TextPainter` 预排 vs 真排版）。
  double tableRowHeight(double textHeight) => tableCellPadding.vertical + textHeight;

  /// 等宽字的一行高度（字号 × 行距）：代码块按"行数 × 行高"算，不折行。
  double get monoLineHeight => (mono.fontSize ?? 12) * (mono.height ?? 1.5);

  /// 引用内部：正文整体换成弱化色的同一套样式（懒算，一份样式只会建一次）。
  late final MdStyles onQuote = _tone(quote.color ?? const Color(0xFF000000));

  /// 取（并缓存）这份主题下的样式。
  ///
  /// **链接（含可点的工作区路径）取「文件名高亮」色**（`EditorSettings.fileNameColor`，
  /// 出厂 `#6FB8F1`）而不是 `colorScheme.primary`：用户 2026-12-06「markdown 渲染的路径
  /// 发现还是走的绿色那条路（包括对话页与右侧的「文件」的 markdown 渲染）」——
  /// 路径 / 文件名这一类的强调色已经单列成一项设置，markdown 里也得跟它一致。
  /// 颜色进缓存键：设置一改就是另一份样式，不会拿旧缓存画。
  static MdStyles of(
    BuildContext context, {
    required double fontSize,
    required double height,
    FontWeight? weight,
    Color? color,
    bool compact = false,
  }) {
    final ThemeData theme = Theme.of(context);
    final Color linkColor = EditorSettings.instance.fileNameColor;
    final String key = <String>[
      fontSize.toString(),
      height.toString(),
      weight?.value.toString() ?? 'inherit',
      color?.toARGB32().toString() ?? 'default',
      compact ? 'compact' : 'normal',
      linkColor.toARGB32().toString(),
    ].join('|');
    final Map<String, MdStyles> byKey =
        _cache[theme] ??= <String, MdStyles>{};
    return byKey.putIfAbsent(
      key,
      () => _build(
        theme,
        key: key,
        fontSize: fontSize,
        height: height,
        weight: weight,
        color: color,
        compact: compact,
        linkColor: linkColor,
      ),
    );
  }

  /// 把整套样式换成另一个正文色（引用块用）。
  MdStyles _tone(Color color) {
    TextStyle recolor(TextStyle style) => style.copyWith(
      color: color,
      decorationColor: color,
    );
    return MdStyles._(
      body: recolor(body),
      strong: recolor(strong),
      em: recolor(em),
      del: recolor(del),
      code: recolor(code),
      link: recolor(link),
      quote: recolor(quote),
      bullet: recolor(bullet),
      headings: <TextStyle>[for (final TextStyle h in headings) recolor(h)],
      mono: recolor(mono),
      codeLabel: recolor(codeLabel),
      codeBackground: codeBackground,
      quoteLine: quoteLine,
      dividerColor: dividerColor,
      blockSpacing: blockSpacing,
      headingSpacing: headingSpacing,
      listIndent: listIndent,
      compact: compact,
      key: key,
      quotePadding: quotePadding,
      dividerSpacing: dividerSpacing,
      codePadding: codePadding,
      codeLabelTop: codeLabelTop,
      codeLabelRowHeight: codeLabelRowHeight,
      // 表格：引用内也要能看清表格，所以表头文字跟着换色；底色/边框是中性色，原样保留
      tableHeader: recolor(tableHeader),
      tableHeaderBackground: tableHeaderBackground,
      tableBorder: tableBorder,
      tableCellPadding: tableCellPadding,
      // 内嵌卡：底色 / 描边 / 占位底色都是中性表面色（引用内也照用），
      // 文字跟着换色（引用里也要看得清）
      embedBackground: embedBackground,
      embedBorder: embedBorder,
      embedThumbBackground: embedThumbBackground,
      embedTitle: recolor(embedTitle),
      embedMeta: recolor(embedMeta),
      // 折叠块：标题 / 计数 / 提示都跟着换色（引用里的折叠块也要看得清）；
      // 箭头色与三个间距是"中性 / 结构"常量，原样保留。
      foldHeader: recolor(foldHeader),
      foldMeta: recolor(foldMeta),
      foldNote: recolor(foldNote),
      foldMarkerColor: foldMarkerColor,
      foldHeaderPadding: foldHeaderPadding,
      foldMarkerWidth: foldMarkerWidth,
      foldMarkerSize: foldMarkerSize,
      foldIndent: foldIndent,
      foldBodyIndent: foldBodyIndent,
      foldBodyTop: foldBodyTop,
    );
  }

  static MdStyles _build(
    ThemeData theme, {
    required String key,
    required double fontSize,
    required double height,
    required FontWeight? weight,
    required Color? color,
    required bool compact,
    required Color linkColor,
  }) {
    final ColorScheme cs = theme.colorScheme;
    final Color bodyColor = color ?? cs.onSurface;
    final TextStyle base = theme.textTheme.bodyMedium ?? const TextStyle();
    final double codeFontSize = (fontSize - 1.5).clamp(10, 20);

    TextStyle text(
      double size, {
      FontWeight? fontWeight,
      Color? textColor,
      double? lineHeight,
      FontStyle? fontStyle,
      TextDecoration? decoration,
    }) {
      return base.copyWith(
        fontSize: size,
        height: lineHeight ?? height,
        color: textColor ?? bodyColor,
        fontWeight: fontWeight,
        fontStyle: fontStyle,
        decoration: decoration,
        decorationColor: textColor ?? bodyColor,
      );
    }

    final TextStyle monoBase = TextStyle(
      fontFamily: 'Consolas',
      fontFamilyFallback: _monoFallback,
      fontSize: fontSize - 1,
      height: 1.5,
      color: bodyColor,
    );

    return MdStyles._(
      body: text(fontSize, fontWeight: weight),
      strong: text(fontSize, fontWeight: FontWeight.w700),
      em: text(fontSize, fontStyle: FontStyle.italic),
      del: text(fontSize, decoration: TextDecoration.lineThrough),
      code: TextStyle(
        fontFamily: 'Consolas',
        fontFamilyFallback: _monoFallback,
        fontSize: codeFontSize,
        height: 1.45,
        color: bodyColor,
        backgroundColor: cs.surfaceContainerHighest.withValues(alpha: 0.55),
      ),
      link: text(fontSize, textColor: linkColor),
      quote: text(fontSize, textColor: cs.onSurfaceVariant),
      bullet: text(fontSize, textColor: cs.onSurfaceVariant),
      headings: <TextStyle>[
        text(fontSize + 6, fontWeight: FontWeight.w700),
        text(fontSize + 3, fontWeight: FontWeight.w700),
        text(fontSize + 1.5, fontWeight: FontWeight.w600),
        text(fontSize + 1, fontWeight: FontWeight.w600),
        text(fontSize, fontWeight: FontWeight.w600),
        text(fontSize - 0.5,
            fontWeight: FontWeight.w600, textColor: cs.onSurfaceVariant),
      ],
      mono: monoBase,
      codeLabel: TextStyle(
        fontSize: 11,
        height: 1.2,
        color: cs.onSurfaceVariant,
        fontWeight: FontWeight.w500,
      ),
      codeBackground: cs.surfaceContainerHighest.withValues(alpha: 0.45),
      quoteLine: cs.primary.withValues(alpha: 0.7),
      dividerColor: cs.outlineVariant,
      blockSpacing: compact ? 6 : 10,
      headingSpacing: compact ? 8 : 14,
      listIndent: 20,
      compact: compact,
      key: key,
      // 下面四个是**渲染与行高标尺共用**的间距常量：改这里两边一起变，
      // 标尺不会跟实测漂（`metrics.dart` 直接读它们算高度）。
      quotePadding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
      dividerSpacing: 8,
      codePadding: const EdgeInsets.fromLTRB(12, 5, 12, 8),
      codeLabelTop: 6,
      codeLabelRowHeight: 22,
      // 表格（RENDER M4）：表头一档浅底 + w600，1px outlineVariant 网格，
      // 单元格 10/6 内边距。三个都是**渲染与标尺共用**的常量。
      tableHeader: text(fontSize, fontWeight: FontWeight.w600),
      tableHeaderBackground: cs.surfaceContainerHighest.withValues(alpha: 0.55),
      tableBorder: cs.outlineVariant,
      tableCellPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      // 内嵌卡（P5）：与代码块 / 表格同一套"轻表面"口径（半透明 surface + 1px 描边），
      // 三档高度见上方常量区的说明。标题字号比正文小一档（卡是**附带信息**，
      // 不该压过正文），元信息再小一档并压色。
      embedBackground: cs.surfaceContainerHighest.withValues(alpha: 0.45),
      embedBorder: cs.outlineVariant,
      embedThumbBackground: cs.surfaceContainerHighest.withValues(alpha: 0.7),
      embedTitle: text(fontSize - 0.5, fontWeight: FontWeight.w600),
      embedMeta: text(fontSize - 2, textColor: cs.onSurfaceVariant),
      // 折叠块（P6a）：标题与正文同档、加粗一档（"这是一组"要一眼认出来）；
      // 计数压一档并弱化；提示再小一档（它是脚注性质的一句话）。
      foldHeader: text(fontSize, fontWeight: FontWeight.w600),
      foldMeta: text(fontSize - 2, textColor: cs.onSurfaceVariant),
      foldNote: text(fontSize - 2.5, textColor: cs.onSurfaceVariant),
      foldMarkerColor: cs.onSurfaceVariant,
      // 头行内边距：上 2 / 下 2 是"贴着上下块也不挤"的最小值，
      // 右侧 4 让「N 块」不顶到内容边缘。
      foldHeaderPadding: const EdgeInsets.fromLTRB(0, 2, 4, 2),
      foldMarkerWidth: 18,
      foldMarkerSize: 16,
      foldIndent: 14,
      // 展开后的正文缩进 18（箭头列 18 + 0，让正文与标题左对齐）
      foldBodyIndent: 18,
      foldBodyTop: 2,
    );
  }

  /// 代码块圆角（与容器档统一）
  static BorderRadius get codeRadius => BorderRadius.circular(AppRadius.sm);
}

/// 每份 `ThemeData` 一套样式表（与 [MdStyles.of] 配合）。
final Expando<Map<String, MdStyles>> _cache =
    Expando<Map<String, MdStyles>>('markdown-styles-v1');
