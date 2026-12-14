/// Markdown **行内层**：行内节点 → `InlineSpan` / widget，以及链接的跨帧状态。
///
/// 为什么单独一个文件（P6a / W-9 的拆分）：块渲染拆成注册表之后，**三种块**
/// （段落 / 标题 / 表格单元格）都要画行内内容，而"链接可点"依赖一份**跨帧存活**的
/// 状态（[MdInlineDeps]）。这些东西留在 `render.dart` 里，注册表里的 renderer
/// 就得反向 import 那个大文件——拆表的意义（改一处不动大文件）立刻失效。
///
/// 口径（与拆分前逐字节相同，只是改了名字前缀 `md` 以避免各文件私有符号撞名）：
/// - 段落里出现内嵌卡时**必须**先 `splitEmbedRuns` 拆成"文字段 / 卡"再铺
///   （理由见 `embed_card.dart` 的 `MdFlowRun`：卡有 2~4 行高，进 `WidgetSpan`
///   会把行高、基线、跨行框选一起弄错）；
/// - 链接的点击识别器按 href **复用**并随宿主 `State` 释放；
/// - 纯文本化（[mdInlinePlain]）只服务"量高度"，不参与渲染。
library;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../services/file_open_request.dart';
import '../latex/latex_view.dart';
import 'ast.dart';
import 'embed_card.dart';
import 'styles.dart';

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
String? mdLinkPath(String href) {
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

/// 单个块的行内内容：只有一个纯文本节点时走 `Text`，否则 `Text.rich`。
Widget mdRichOrText(
  List<MdInline> inlines,
  TextStyle style,
  MdStyles styles,
  MdInlineDeps? deps,
) {
  if (inlines.length == 1 && inlines.first is MdText) {
    return Text((inlines.first as MdText).text, style: style);
  }
  return Text.rich(mdSpans(inlines, style, styles, deps));
}

/// 行内序列 → `TextSpan` 树。
TextSpan mdSpans(
  List<MdInline> inlines,
  TextStyle style,
  MdStyles styles,
  MdInlineDeps? deps,
) {
  return TextSpan(
    style: style,
    children: <InlineSpan>[
      for (final MdInline inline in inlines)
        mdInlineSpan(inline, style, styles, deps),
    ],
  );
}

/// 单个行内节点 → `InlineSpan`。
InlineSpan mdInlineSpan(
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
      return mdSpans(
        children,
        style.copyWith(fontWeight: FontWeight.w700),
        styles,
        deps,
      );

    case MdEm(:final List<MdInline> children):
      return mdSpans(
        children,
        style.copyWith(fontStyle: FontStyle.italic),
        styles,
        deps,
      );

    case MdDel(:final List<MdInline> children):
      return mdSpans(
        children,
        style.copyWith(decoration: TextDecoration.lineThrough),
        styles,
        deps,
      );

    case MdLink(:final List<MdInline> children, :final String href, :final bool image):
      final TextStyle linkStyle = style.copyWith(color: styles.link.color);
      // 图片（`![alt](src)`）只留 alt 文本；http(s) / 锚点 / 空 href 的链接
      // "不抢行为"——保持弱色文本，不挂识别器，不参与 hover。
      final String? path = image ? null : mdLinkPath(href);
      if (path == null || deps == null) {
        return mdSpans(children, linkStyle, styles, deps);
      }
      final bool hovered = deps.hoveredHref == href;
      final TextStyle hoverStyle = linkStyle.copyWith(
        decoration: hovered ? TextDecoration.underline : null,
        decorationColor: styles.link.color,
      );
      return mdWithLink(
        mdSpans(children, hoverStyle, styles, deps),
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
      // 所以段落渲染时先把卡**提出来**单独铺（见 [mdBuildFlow]），
      // 走到这里说明有人漏了那一步 —— 退化成一行的可点文本，绝不画半张卡。
      return mdSpans(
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
InlineSpan mdWithLink(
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
              mdWithLink(child, recognizer, onEnter, onExit),
          ],
  );
}

/// 「文字段 / 内嵌卡」交替铺出来的一段内容（P5）。
///
/// 每条运行之间补 [MdStyles.embedGap]：这是**唯一的**间距来源，标尺按同一个函数
/// 累加（段落 renderer 的 `measure` 走 `splitEmbedRuns` 同一条路径），
/// 所以不会出现"标尺说 90、实测 84"。
Widget mdBuildFlow(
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
        children.add(mdRichOrText(inlines, style, styles, deps));
      case MdEmbedRun(:final MdEmbed embed):
        children.add(mdEmbedOrText(embed, style, styles, deps));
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
Widget mdEmbedOrText(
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

/// 行内序列 → 纯文本（折行估算只看字符宽度，不看样式）。
///
/// 一处实现两处用：`metrics.dart` 的预排（[mdInlinePlain]）与"未注册块的兜底
/// 正文"（`render.dart`）。两处各写一份必然漂——本仓"三套扩展名表"的老教训。
String mdInlinePlain(List<MdInline> inlines) {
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
        case MdEmbed(:final String label):
          // 纯文本化时只留 label（空 label 就什么都不留）：卡片不是文字，
          // 折行估算只看它实际占的可见字数。
          out.write(label);
        case MdLatex(:final String source):
          out.write(source);
      }
    }
  }

  walk(inlines);
  return out.toString();
}

/// 整块 → 纯文本（只在"某类型没注册渲染器"的兜底路径上用，见 `render.dart`）。
///
/// 兜底必须**可见**：注册表查不到就画空白是绝对不允许的（分册 E 的降级契约）。
String mdBlockPlain(MdBlock block) {
  switch (block) {
    case MdParagraph(:final List<MdInline> inlines):
      return mdInlinePlain(inlines);
    case MdHeading(:final List<MdInline> inlines):
      return mdInlinePlain(inlines);
    case MdCodeBlock(:final String code):
      return code;
    case MdQuote(:final List<MdBlock> blocks):
      return blocks.map(mdBlockPlain).join('\n');
    case MdList(:final List<MdListItem> items):
      return items
          .map((MdListItem item) => item.blocks.map(mdBlockPlain).join('\n'))
          .join('\n');
    case MdTable(:final List<MdTableCell> header, :final List<List<MdTableCell>> rows):
      return <String>[
        header.map((MdTableCell c) => mdInlinePlain(c.inlines)).join(' | '),
        for (final List<MdTableCell> cells in rows)
          cells.map((MdTableCell c) => mdInlinePlain(c.inlines)).join(' | '),
      ].join('\n');
    case MdDivider():
      return '';
    case MdFold(:final String title, :final List<MdBlock> blocks):
      // 兜底里把折叠块**摊平**（连同标题一起）：收起态也不该让内容消失——
      // 走兜底说明渲染器没注册，此时"可见"比"好看"重要。
      return <String>[
        if (title.trim().isNotEmpty) title.trim(),
        blocks.map(mdBlockPlain).join('\n'),
      ].where((String s) => s.isNotEmpty).join('\n');
    case MdFoldNote(:final String text):
      return text;
  }
}

/// [mdBlockPlain] 的列表版（嵌套块用）。
/// 一段块序列 → 纯文本（兜底路径用）。
String mdBlocksPlain(List<MdBlock> blocks) => blocks.map(mdBlockPlain).join('\n');
