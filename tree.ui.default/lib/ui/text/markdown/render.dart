/// 自研 Markdown 渲染（RENDER M1，M4 补表格 / 可点链接 / 公式接线）。
///
/// 两条硬约束（计划 §4.3）：
/// 1. **不新增 `SelectableText`**：每个块都是 `Text` / `Text.rich`，跨行框选靠外层
///    一个 `SelectionArea`（[MarkdownText] 默认自己包一层，与旧 `MarkdownView` 同口径）；
/// 2. **解析不在 `build` 里跑全文**：原文 → 文档走 `parseMarkdownMemo`（按原文记忆化）。
///
/// 代码块沿用旧的"浅底 + 等宽 + 语言标签 + 按语言着色"，只是**去掉复制键与卡片边框**
/// （R-D2：复制是卡片时代的装饰，正文本身就是可选中复制的）。
///
/// M4 的三件事：
/// - **表格**用 `Table` 铺（不用自拼 `Row/Column`，理由见 [_MdTableView] 的注释）；
/// - **链接**可点：`TextSpan(recognizer:)` → [FileOpenRequest]，识别器按 href 复用并随
///   宿主 State 释放（见 [MdInlineDeps]）；
/// - **公式**接进渲染：行内 `WidgetSpan(LatexView)`、块级独占一行居中。
library;

import 'package:flutter/gestures.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/code_highlight.dart';
import '../../services/editor_settings.dart';
import '../../services/file_open_request.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/context_menu.dart';
// 依赖 latex 模块，见 lib/ui/text/latex（M3）
import '../latex/latex_view.dart';
import 'ast.dart';
import 'block_parser.dart';
import 'block_view_bar.dart';
import 'embed_card.dart';
import 'registry.dart';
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
    // 「文件名高亮」色参与样式（链接 / 路径）：设置一改就得重算，否则停在旧色上
    return ListenableBuilder(
      listenable: EditorSettings.instance,
      builder: (BuildContext context, Widget? child) => _buildContent(context),
    );
  }

  Widget _buildContent(BuildContext context) {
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
    // 块树交给一个 StatefulWidget：链接的点击识别器、hover 状态都要跨帧活着
    // （见 MdInlineDeps）；MarkdownText 本身保持无状态，重建只换数据。
    final Widget body = _MdBody(blocks: doc.blocks, styles: styles);    // 选区右键统一成 TREE 风格（与右键菜单同一套长相与中文文案）：
    // 默认的 Material 桌面工具栏是 150ms 淡入 + 左右各 20 内边距 + 48×48 按钮，
    // 在文件里是一种、在消息里又是另一种，用户会当成 bug。见 context_menu.dart。
    return selectable
        ? SelectionArea(contextMenuBuilder: buildTreeSelectionToolbar, child: body)
        : body;
  }
}

/// 正文块的宿主：持有"行内交互"的跨帧状态（链接识别器 / hover），并负责把
/// 链接点击落成 [FileOpenRequest]。
class _MdBody extends StatefulWidget {
  const _MdBody({required this.blocks, required this.styles});

  final List<MdBlock> blocks;
  final MdStyles styles;

  @override
  State<_MdBody> createState() => _MdBodyState();
}

class _MdBodyState extends State<_MdBody> {
  late final MdInlineDeps _deps = MdInlineDeps(
    onLinkTap: _openLink,
    onHoverChanged: () => setState(() {}),
  );

  @override
  void dispose() {
    _deps.dispose();
    super.dispose();
  }

  /// 打开链接：工作区文件 → 右栏文件窗（与旧 `MarkdownView._openLink` 同口径）。
  ///
  /// 中栏对话没有"当前文件"概念，相对路径按**工作区根**解析（[FileOpenRequest.open]
  /// 的 `baseDir` 传 null 就是这个意思）。
  void _openLink(String href) {
    final String? path = _linkPath(href);
    if (path == null) return;
    if (FileOpenRequest.instance.open(path)) return;
    if (!mounted) return;
    AppToast.auto(
      context,
      '无法在当前工作区打开：$path',
      duration: const Duration(seconds: 2),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: buildMdBlocks(
        context,
        widget.blocks,
        widget.styles,
        deps: _deps,
      ),
    );
  }
}

/// 行内渲染里需要**跨帧存活**的东西。
///
/// 为什么单独抽一个类：
/// - `GestureRecognizer` 的生命周期不归 [TextSpan] 管（它的文档明确要求调用方
///   `dispose`），所以必须挂在 State 上、随 State 一起释放；
/// - 识别器按 href **复用**：每帧 new 一个会让 `TextSpan.compareTo` 认为样式变了
///   （recognizer 参与比较），整段文字被反复重排版；
/// - hover 状态要能触发一帧重建（链接下划线），所以持有一个"变了请通知我"的回调。
class MdInlineDeps {
  MdInlineDeps({required this.onLinkTap, required this.onHoverChanged});

  /// 点击落地（宿主负责解析成工作区路径 + 失败提示）。
  final void Function(String href) onLinkTap;

  /// hover 进入 / 离开时回调（宿主 `setState` 一帧，把下划线画出来 / 收起来）。
  final VoidCallback onHoverChanged;

  final Map<String, TapGestureRecognizer> _recognizers =
      <String, TapGestureRecognizer>{};
  String? _hoveredHref;

  /// 当前鼠标停着的链接 href（null = 没有）。
  String? get hoveredHref => _hoveredHref;

  /// 取（必要时新建）[href] 的点击识别器。
  TapGestureRecognizer recognizerFor(String href) => _recognizers.putIfAbsent(
        href,
        () => TapGestureRecognizer()..onTap = () => onLinkTap(href),
      );

  /// 记下 hover 到哪个链接（同值不重建）。
  void setHovered(String? href) {
    if (_hoveredHref == href) return;
    _hoveredHref = href;
    onHoverChanged();
  }

  /// 释放全部识别器（只由宿主 State 调）。
  void dispose() {
    for (final TapGestureRecognizer recognizer in _recognizers.values) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }
}

/// 链接 href → 可以打开的工作区路径；返回 null 表示"不抢行为"（原样当文本）。
///
/// 不认的形态（与旧 `MarkdownView._openLink` 对齐）：
/// - 带 scheme 的外部链接（`http:` / `https:` / `mailto:` …）；
/// - 页内锚点（`#小节`）；
/// - 空 href。
///
/// 例外：Windows 盘符绝对路径（`E:\work\a.md`）在 `Uri` 眼里像 scheme `e:`，
/// 但它其实是路径（[FileOpenRequest] 支持工作区内的绝对路径），所以先认盘符。
String? _linkPath(String href) {
  final String raw = href.trim();
  if (raw.isEmpty || raw.startsWith('#')) return null;
  final bool windowsPath = raw.length >= 2 &&
      raw.codeUnitAt(1) == 0x3A &&
      ((raw.codeUnitAt(0) >= 0x41 && raw.codeUnitAt(0) <= 0x5A) ||
          (raw.codeUnitAt(0) >= 0x61 && raw.codeUnitAt(0) <= 0x7A));
  if (windowsPath) return raw;
  final Uri? uri = Uri.tryParse(raw);
  if (uri != null && uri.hasScheme) return null;
  // `docs/a.md#小节` / `docs/a.md?x=1`：只取路径部分
  final String path = (uri != null && uri.path.isNotEmpty) ? uri.path : raw;
  return path.isEmpty ? null : path;
}

/// 把块序列铺成 widget 序列（块间按样式补间距）。
List<Widget> buildMdBlocks(
  BuildContext context,
  List<MdBlock> blocks,
  MdStyles styles, {
  int depth = 0,
  MdInlineDeps? deps,
}) {
  final List<Widget> out = <Widget>[];
  for (int i = 0; i < blocks.length; i++) {
    if (i > 0) out.add(SizedBox(height: styles.blockSpacing));
    out.add(_buildBlock(context, blocks[i], styles, depth, deps));
  }
  return out;
}

/// 围栏块的渲染上下文（注册表用的那一套）。
///
/// 只在**确实是围栏块**时才建：普通块仍走内建 switch，不为一棵树多建一个对象
/// （消息流里每帧都会走这条路径，能省就省）。
MdRenderContext _renderContextFor(
  BuildContext context,
  MdStyles styles,
  int depth,
  MdInlineDeps? deps,
) {
  return MdRenderContext(
    styles: styles,
    depth: depth,
    deps: deps,
    buildBlocks: (
      List<MdBlock> children,
      MdStyles childStyles, {
      int depth = 0,
      MdInlineDeps? deps,
    }) =>
        buildMdBlocks(
      context,
      children,
      childStyles,
      depth: depth,
      deps: deps,
    ),
    // 降级落点：特殊化器画不出来 ⇒ 交回普通代码块（原文可见）
    onFallbackToCode: (MdCodeBlock codeBlock) =>
        MdCodeBlockView(block: codeBlock, styles: styles),
  );
}

Widget _buildBlock(
  BuildContext context,
  MdBlock block,
  MdStyles styles,
  int depth,
  MdInlineDeps? deps,
) {
  // ① 注册表先查（新能力走这里，加文件 + 注册一行即可）
  final MdBlockRenderer? registered =
      MdRendererRegistry.instance.rendererFor(block);
  if (registered != null) {
    return registered.build(
      _renderContextFor(context, styles, depth, deps),
      block,
    );
  }

  // ② 围栏块按语言标识分派（```html / ```mermaid）
  if (block is MdCodeBlock) {
    final MdFenceSpecializer? fence =
        MdRendererRegistry.instance.fenceFor(block.info);
    if (fence != null) {
      final Widget? special =
          fence.build(_renderContextFor(context, styles, depth, deps), block);
      // 返回 null = 这个特殊化器不管这块（语法不认识）⇒ 落到下面的内建代码块
      if (special != null) return special;
    }
  }

  // ③ 内建分支（P6a 会把它们搬成独立 renderer；现在保持原样，回归风险为零）
  switch (block) {
    case MdParagraph(:final List<MdInline> inlines):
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
      // 单段纯文本直接给 Text：省一层 span，也让 `find.text` / 平台无障碍读到的
      // 是同一份原文（历史测试与"复制整段"都依赖这个形态）。
      if (inlines.length == 1 && inlines.first is MdText) {
        return Text((inlines.first as MdText).text, style: styles.body);
      }
      // **P5：段落里有内嵌卡就按"文字段 / 卡"拆开铺**（理由见 `MdFlowRun` 的注释：
      // 卡有 2~4 行高，塞进 `WidgetSpan` 会把行高与选区一起弄错）。
      final List<MdFlowRun> runs = splitEmbedRuns(inlines);
      if (runs.length == 1 && runs.single is MdTextRun) {
        return Text.rich(
          _spans((runs.single as MdTextRun).inlines, styles.body, styles, deps),
        );
      }
      return _buildFlow(context, runs, styles.body, styles, deps);

    case MdHeading(:final int level, :final List<MdInline> inlines):
      final TextStyle style = styles.headings[(level - 1).clamp(0, 5)];
      return Padding(
        padding: EdgeInsets.only(top: level == 1 ? 2 : styles.headingSpacing),
        child: _richOrText(inlines, style, styles, deps),
      );

    case MdCodeBlock():
      return MdCodeBlockView(block: block, styles: styles);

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
          children: buildMdBlocks(
            context,
            blocks,
            styles.onQuote,
            depth: depth,
            deps: deps,
          ),
        ),
      );

    case MdTable():
      return _MdTableView(table: block, styles: styles, deps: deps);

    case MdList():
      return _buildList(context, block, styles, depth, deps);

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
  MdInlineDeps? deps,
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
                      deps: deps,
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
Widget _richOrText(
  List<MdInline> inlines,
  TextStyle style,
  MdStyles styles,
  MdInlineDeps? deps,
) {
  if (inlines.length == 1 && inlines.first is MdText) {
    return Text((inlines.first as MdText).text, style: style);
  }
  return Text.rich(_spans(inlines, style, styles, deps));
}

/// 「文字段 / 内嵌卡」交替铺出来的一段内容（P5）。
///
/// 每条运行之间补 [MdStyles.embedGap]：这是**唯一的**间距来源，标尺按同一个函数
/// 累加（`metrics.dart` 的 `_flowHeight`），所以不会出现"标尺说 90、实测 84"。
Widget _buildFlow(
  BuildContext context,
  List<MdFlowRun> runs,
  TextStyle style,
  MdStyles styles,
  MdInlineDeps? deps,
) {
  final List<Widget> children = <Widget>[];
  for (int i = 0; i < runs.length; i++) {
    final MdFlowRun run = runs[i];
    if (i > 0) {
      // 空文字段（段落首尾是卡时产生的）不占位置，也不能因此多出一个间距
      if (!_isBlankRun(run)) children.add(SizedBox(height: styles.embedGap));
    }
    switch (run) {
      case MdTextRun(:final List<MdInline> inlines):
        if (inlines.isEmpty) continue;
        children.add(_richOrText(inlines, style, styles, deps));
      case MdEmbedRun(:final MdEmbed embed):
        children.add(_embedOrText(embed, style, styles, deps));
    }
  }
  if (children.isEmpty) return const SizedBox.shrink();
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: children,
  );
}

bool _isBlankRun(MdFlowRun run) =>
    run is MdTextRun && run.inlines.isEmpty;

/// 一张内嵌卡；**路径解析不出就退化成一行可点文本**（与 P5 之前的 `[](p)` 完全一致）。
///
/// 两条降级路径（分册 E §2 的"三级降级"里的第 1 级）：
/// - `FileOpenRequest.resolve` 说这个路径在当前工作区不成立（越界 / 目录 / 没有工作区）
///   ⇒ 一行文本（带链接样式，但不挂识别器——挂上去点了也是失败，等于骗用户）；
/// - `MdEmbedTier` 无论哪档都**不可能是零高**（最少 2 行），所以不会出现"看不见的块"。
Widget _embedOrText(
  MdEmbed embed,
  TextStyle style,
  MdStyles styles,
  MdInlineDeps? deps,
) {
  final String? resolved = FileOpenRequest.instance.resolve(embed.href);
  if (resolved == null) {
    final String text = embed.label.trim().isNotEmpty
        ? embed.label.trim()
        : embed.href;
    return Text(
      text,
      style: style.copyWith(color: styles.link.color),
    );
  }
  return MdEmbedCard(
    path: resolved,
    label: embed.label,
    image: embed.image,
    styles: styles,
  );
}

TextSpan _spans(
  List<MdInline> inlines,
  TextStyle style,
  MdStyles styles,
  MdInlineDeps? deps,
) {
  return TextSpan(
    style: style,
    children: <InlineSpan>[
      for (final MdInline inline in inlines)
        _inlineSpan(inline, style, styles, deps),
    ],
  );
}

InlineSpan _inlineSpan(
  MdInline inline,
  TextStyle style,
  MdStyles styles,
  MdInlineDeps? deps,
) {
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
      return _spans(
        children,
        style.copyWith(fontWeight: FontWeight.w700),
        styles,
        deps,
      );

    case MdEm(:final List<MdInline> children):
      return _spans(
        children,
        style.copyWith(fontStyle: FontStyle.italic),
        styles,
        deps,
      );

    case MdDel(:final List<MdInline> children):
      return _spans(
        children,
        style.copyWith(decoration: TextDecoration.lineThrough),
        styles,
        deps,
      );

    case MdLink(:final List<MdInline> children, :final String href, :final bool image):
      final TextStyle linkStyle = style.copyWith(color: styles.link.color);
      // 图片（`![alt](src)`）只留 alt 文本；http(s) / 锚点 / 空 href 的链接
      // "不抢行为"——保持弱色文本，不挂识别器，不参与 hover。
      final String? path = image ? null : _linkPath(href);
      if (path == null || deps == null) {
        return _spans(children, linkStyle, styles, deps);
      }
      final bool hovered = deps.hoveredHref == href;
      final TextStyle hoverStyle = linkStyle.copyWith(
        decoration: hovered ? TextDecoration.underline : null,
        decorationColor: styles.link.color,
      );
      return _withLink(
        _spans(children, hoverStyle, styles, deps),
        deps.recognizerFor(href),
        // 鼠标光标在 span 上自己变手型（`TextSpan.mouseCursor` 默认就是 click），
        // 这里只负责把下划线打出来 / 收回去。
        (_) => deps.setHovered(href),
        (_) => deps.setHovered(null),
      );

    case MdLatex(:final String source, :final bool display):
      // 依赖 latex 模块，见 lib/ui/text/latex（M3）
      // 行内公式：`WidgetSpan` 会占据一个"占位字符"，跨行框选仍然连续（选区里是
      // 一个对象替换符）；字号比正文小一档，免得公式把整行行高顶起来。
      final double size = (style.fontSize ?? 14) - 1;
      return WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        baseline: TextBaseline.alphabetic,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: LatexView(
            source: source,
            style: display ? style : style.copyWith(fontSize: size),
            display: display,
          ),
        ),
      );

    case MdEmbed():
      // 内嵌卡**不进 `WidgetSpan`**：它比一行高（2~4 行），塞进文字流里会让
      // 「一个 span 内部高度 ≠ 行高」的假设失效（行高、补白、选区全跟着错）。
      // 所以段落渲染时先把卡**提出来**单独铺（见 [_splitEmbeds]），
      // 走到这里说明有人漏了那一步 —— 退化成一行的可点文本，绝不画半张卡。
      return _spans(
        <MdInline>[MdLink(<MdInline>[MdText(inline.label)], inline.href)],
        style.copyWith(color: styles.link.color),
        styles,
        deps,
      );
  }
}

/// 把链接的点击 / hover 摊到 [span] 树的**每个叶子文本 span** 上。
///
/// 为什么不能只挂在父 span 上：`InlineSpan.recognizer` 的文档写得很死——事件不会
/// 往子 span 冒泡，"a recognizer is only effective for events that directly hit the
/// text of that InlineSpan, not any of its children"。`[**粗**文档](a.md)` 这类链接
/// 的文字都在子 span 里，所以必须逐个叶子挂。
InlineSpan _withLink(
  InlineSpan span,
  GestureRecognizer recognizer,
  void Function(PointerEnterEvent event) onEnter,
  void Function(PointerExitEvent event) onExit,
) {
  if (span is! TextSpan) return span; // 公式（WidgetSpan）不参与链接点击
  final List<InlineSpan>? children = span.children;
  return TextSpan(
    text: span.text,
    style: span.style,
    semanticsLabel: span.semanticsLabel,
    recognizer: children == null && span.text == null ? null : recognizer,
    onEnter: onEnter,
    onExit: onExit,
    children: children == null
        ? null
        : <InlineSpan>[
            for (final InlineSpan child in children)
              _withLink(child, recognizer, onEnter, onExit),
          ],
  );
}

/// 表格视图（RENDER M4）。
///
/// **为什么用 `Table` 而不是自拼 `Row/Column`**：
/// 1. 表头底色要铺满整行——`TableRow.decoration` 就是干这个的（自拼要给每个单元格
///    自己铺底色，还得保证同一行里各列等高）；
/// 2. 1px 网格——`TableBorder.all` 一次画完外框与所有内线，自拼要拼 4 条边 × 每个
///    单元格，并且要处理"相邻单元格的双线"；
/// 3. 同一行里各列**天然等高**（高度取该行最高的单元格），自拼要靠 `IntrinsicHeight`
///    兜，代价更高；
/// 4. 列宽用 `IntrinsicColumnWidth`（由内容决定）⇒ 表格**不折行**、整体横向滚动；
///    单元格自身超过 [MdStyles.tableCellMaxWidth] 就在格子里折行（防一张表被一个长
///    单元格撑到几千像素）。
///
/// 代价：`IntrinsicColumnWidth` 需要额外量一遍每个单元格（Flutter 文档明确说贵），
/// 但表格通常只有几行几列，可接受；换成固定列宽就得先知道每列内容宽度，反而更贵。
class _MdTableView extends StatefulWidget {
  const _MdTableView({required this.table, required this.styles, this.deps});

  final MdTable table;
  final MdStyles styles;
  final MdInlineDeps? deps;

  @override
  State<_MdTableView> createState() => _MdTableViewState();
}

class _MdTableViewState extends State<_MdTableView> {
  /// 表格自己的横向滚动（不吃中栏纵向手势；不挂平台原生滚动条）。
  final ScrollController _hScroll = ScrollController();

  @override
  void dispose() {
    _hScroll.dispose();
    super.dispose();
  }

  /// 一个单元格：内边距 → 按列对齐 → 宽度上限内折行。
  ///
  /// `Align` 在这里不是装饰：列宽由最宽的格子决定，同一列里较窄的格子要让文字
  /// 按 `:---:` / `---:` 的规则贴到对侧（`Align` 会撑满单元格宽度再放子节点）。
  Widget _cell(
    List<MdInline> inlines,
    TextStyle style,
    MdTableAlign align,
  ) {
    final MdStyles styles = widget.styles;
    final Alignment alignment = switch (align) {
      MdTableAlign.left => Alignment.centerLeft,
      MdTableAlign.center => Alignment.center,
      MdTableAlign.right => Alignment.centerRight,
    };
    return Padding(
      padding: styles.tableCellPadding,
      child: Align(
        alignment: alignment,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: MdStyles.tableCellMaxWidth,
          ),
          child: _richOrText(inlines, style, styles, widget.deps),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final MdTable table = widget.table;
    final MdStyles styles = widget.styles;

    TableRow row(
      List<MdTableCell> cells,
      TextStyle style, {
      Color? background,
    }) {
      return TableRow(
        // 表头底色用行装饰铺满整行（不是每格各铺一块，边缘不会漏缝）
        decoration: background == null
            ? null
            : BoxDecoration(color: background),
        children: <Widget>[
          for (int c = 0; c < cells.length; c++)
            _cell(cells[c].inlines, style, table.aligns[c]),
        ],
      );
    }

    return Scrollbar(
      controller: _hScroll,
      child: SingleChildScrollView(
        controller: _hScroll,
        scrollDirection: Axis.horizontal,
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          border: TableBorder.all(color: styles.tableBorder, width: 1),
          defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          children: <TableRow>[
            row(table.header, styles.tableHeader,
                background: styles.tableHeaderBackground),
            for (final List<MdTableCell> cells in table.rows)
              row(cells, styles.body),
          ],
        ),
      ),
    );
  }
}

/// 围栏代码块：浅底 + 等宽 + 语言标签，无复制键、无描边（R-D2）。
///
/// **公开**（原 `_MdCodeBlockView`）：围栏特殊化器（HTML / 流程图）画不出来时要
/// 退化成它，所以注册表那一层也得能引用——这是"降级成代码块"这条契约的落点。
class MdCodeBlockView extends StatefulWidget {
  const MdCodeBlockView({super.key, required this.block, required this.styles});

  final MdCodeBlock block;
  final MdStyles styles;

  @override
  State<MdCodeBlockView> createState() => MdCodeBlockViewState();
}

class MdCodeBlockViewState extends State<MdCodeBlockView> {
  /// 代码块自己的横向滚动（不吃中栏纵向手势；不挂原生滚动条）。
  final ScrollController _hScroll = ScrollController();

  /// 刚复制过：按钮就地翻成「已复制」，1.2s 后自己复位（用户 2026-11-28 要求加回）。
  bool _copied = false;
  Timer? _copiedTimer;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.block.code));
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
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
            padding: EdgeInsets.fromLTRB(12, styles.codeLabelTop, 6, 0),
            child: SizedBox(
              height: styles.codeLabelRowHeight,
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: styles.codeLabel,
                    ),
                  ),
                  // 「复制」键（用户 2026-11-28 要求加回）：点完就地翻「已复制」，
                  // 不弹 AppToast；代码块本身仍可框选，两条路并存。
                  InkWell(
                    borderRadius: BorderRadius.circular(4),
                    onTap: _copy,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(
                            _copied ? Icons.check : Icons.copy,
                            size: 12,
                            color: styles.codeLabel.color,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            _copied ? '已复制' : '复制',
                            style: styles.codeLabel,
                          ),
                        ],
                      ),
                    ),
                  ),
                  // 「全屏」（用户 2026-12-13）：长代码在窄栏里读不动，铺满看。
                  // 代码块**没有**「预览 / 源码」切换——代码本来就只有一种呈现方式，
                  // 给个切换按钮只会让人以为点错了。
                  BlockFullscreenButton(
                    title: label,
                    styles: styles,
                    // 代码块没有两种模式：忽略 mode，永远给同一份高亮正文。
                    builder: (BuildContext ctx, BlockViewMode _) =>
                        _fullscreenBody(ctx, span),
                  ),
                ],
              ),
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

  /// 全屏里的正文：同一份高亮 span，只是不再限宽（横着滚）。
  Widget _fullscreenBody(BuildContext context, TextSpan span) {
    return Scrollbar(
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SingleChildScrollView(
          child: Text.rich(span, style: widget.styles.mono),
        ),
      ),
    );
  }
}
