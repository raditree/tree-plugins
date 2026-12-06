import 'package:flutter/material.dart';

import '../metrics/row_metrics.dart';

/// 时间线竖线的颜色：**连接轨**（[TimelineSpine]）与「下一级」缩进（[TimelineIndent]）共用。
///
/// 口径：用 `outline`（不是更淡的 `outlineVariant`）——用户 2026-12-06 看图：
/// 「连接轨色太浅了，「下一级」的竖线也太浅了」。这条线负责"把相邻行连起来 / 标出归属"，
/// 淡到看不见就等于没画；但它仍只是结构线，不能深到抢正文，所以再压一档透明度。
Color timelineRailColor(BuildContext context) =>
    Theme.of(context).colorScheme.outline.withValues(alpha: 0.85);

/// 时间线一行当前该有多强调（纯文本口径：全部落在**文字颜色**上，不画底色）。
enum RowEmphasis {
  /// 常态
  normal,

  /// 鼠标停在这一行上
  hover,

  /// 右栏详情正看着这一条
  selected,
}

/// 一行文字的取色器：把 [RowEmphasis] 翻成具体的几种墨色。
///
/// 为什么不再有"背景高亮"：卡片去掉之后，剩下的那层整行薄涂仍然读起来像一块底片
/// （用户 2026-12-05：「工具由卡片改成纯文本」「文本高亮，非背景」）。所以强调
/// 只走文字——常态是次级灰、悬停提亮到正文墨色、选中换成主题色，行首图标照旧
/// 全彩（那是"这是什么工具"的唯一标识，必须留）。
class RowInk {
  const RowInk._(this.emphasis, this.cs);

  /// 按当前主题与强调档位取墨色。
  factory RowInk.of(BuildContext context, RowEmphasis emphasis) =>
      RowInk._(emphasis, Theme.of(context).colorScheme);

  final RowEmphasis emphasis;
  final ColorScheme cs;

  /// 行首中文短名（`运行命令` / `思考` / `读取`…）。
  Color get label => switch (emphasis) {
    RowEmphasis.normal => cs.onSurfaceVariant,
    RowEmphasis.hover => cs.onSurface,
    RowEmphasis.selected => cs.primary,
  };

  /// 行内正文（路径 / 命令 / 摘要）。[muted] = 常态用次级色（思考摘要这类陪衬文字）。
  Color value({bool muted = false}) => switch (emphasis) {
    RowEmphasis.normal => muted ? cs.onSurfaceVariant : cs.onSurface,
    RowEmphasis.hover => cs.onSurface,
    RowEmphasis.selected => cs.primary,
  };

  /// 行尾标记 `>`（`V` 由调用方自己按展开态取色）。
  Color get marker => switch (emphasis) {
    RowEmphasis.normal => cs.outline,
    RowEmphasis.hover => cs.primary,
    RowEmphasis.selected => cs.primary,
  };
}

/// 时间线的**竖向连接线**：相邻时间线行之间的一条 1px 竖线，穿过行间留白，
/// 从上一行图标的正下方连到下一行图标的正上方。
///
/// 为什么是"连接线"而不是"缩进"（用户 2026-12-06 的定稿）：
/// ```
/// (I) 思考  ›
///  │
/// [>] 命令已执行  Re-run the flaky message machine test alone
///  │
/// (I) 思考  ›
/// ```
/// 行与行之间那点留白如果只是空白，读起来就是"硬切开的间隔"；一条竖线把它连起来，
/// 间隔就变成了节奏。竖线**不是层级缩进**——两端的行是同级兄弟，所以线既不包围
/// 任何一方，也不改变它们的横向位置（线走在行首图标的中线上）。
///
/// 画法：整行 + 下方 [gap] 都算进本 widget 的高度，竖线按"图标中线"分成上下两段，
/// 图标本体那一小段跳过（免得一条线从图标中间穿过去）。
class TimelineSpine extends StatelessWidget {
  const TimelineSpine({
    super.key,
    required this.child,
    this.gap = 0,
    this.iconSize = RowStyle.rowIconSize,
    this.up = true,
    this.down = true,
  });

  /// 这一行的内容（[TimelineRow]）。
  final Widget child;

  /// 这一行下方的留白：竖线要穿过它，把下一行接上。
  final double gap;

  /// 行首图标尺寸（决定竖线在图标那一段跳过多少）。
  final double iconSize;

  /// 上面那一行也是时间线行 ⇒ 从本行顶端起画（否则上面是正文/用户气泡，留空）。
  final bool up;

  /// 下面那一行也是时间线行 ⇒ 画穿留白（否则这是这条链的最后一格，留空）。
  final bool down;

  /// 竖线的横坐标：行首图标的中线（[TimelineRow] 左右不留内边距，图标从 0 起）。
  static const double lineCenterX = RowStyle.rowIconSize / 2;

  @override
  Widget build(BuildContext context) {
    final Color line = timelineRailColor(context);
    return CustomPaint(
      painter: _SpinePainter(
        color: line,
        iconSize: iconSize,
        gap: gap,
        up: up,
        down: down,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          child,
          if (gap > 0) SizedBox(height: gap),
        ],
      ),
    );
  }
}

class _SpinePainter extends CustomPainter {
  const _SpinePainter({
    required this.color,
    required this.iconSize,
    required this.gap,
    required this.up,
    required this.down,
  });

  final Color color;
  final double iconSize;

  /// 本行下方的留白（从总高里扣掉它，剩下的才是这一行本体）。
  final double gap;
  final bool up;
  final bool down;

  @override
  void paint(Canvas canvas, Size size) {
    final double rowHeight = size.height - gap;
    final double centerY = rowHeight / 2;
    // 上下两段：图标本体那一截（iconSize + 两端各 spineInset）留空
    const double half = RowStyle.spineInset;
    final double topEnd = centerY - iconSize / 2 - half;
    final double bottomStart = centerY + iconSize / 2 + half;
    final Paint paint = Paint()
      ..color = color
      ..strokeWidth = RowStyle.spineWidth;
    final double x = TimelineSpine.lineCenterX + RowStyle.spineWidth / 2;
    if (up && topEnd > 0) {
      canvas.drawLine(Offset(x, 0), Offset(x, topEnd), paint);
    }
    if (down && size.height > bottomStart) {
      canvas.drawLine(Offset(x, bottomStart), Offset(x, size.height), paint);
    }
  }

  @override
  bool shouldRepaint(_SpinePainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.iconSize != iconSize ||
      oldDelegate.gap != gap ||
      oldDelegate.up != up ||
      oldDelegate.down != down;
}

/// 时间线上的**一行**（工具行 / 思考行 / 折叠控制条共用）——纯文本口径。
///
/// 为什么不再用 `Material + InkWell`：那是**卡片**的壳（Material 抬高一层 +
/// 圆角 + 左右内边距），一行行叠起来看仍是一堆盒子。RENDER 之后中栏是
/// **纯文本时间线**（用户 2026-11-26 的目标形态）：
/// - 常态：无底色、无描边、无圆角、**无左右内边距**，只有行距；
/// - 悬停 / 选中：**只有文字换色**（见 [RowEmphasis] / [RowInk]），不铺任何底色；
/// - 点击：整行可点（工具 / 思考 → 右栏详情），点一下选中、再点一下取消。
///
/// 两种用法：
/// - [child]：行的内容自己管配色（提问块 / 系统提示头这类自带强调色的块）。
///   为了保住"这里可以点"的呼应，这种用法仍然铺一层极薄的悬停底（它们不是
///   高频堆叠的时间线行，没有"一堆底片"的问题）；
/// - [builder]：**纯文本模式**——不铺任何底色，把 [RowEmphasis] 交给行内去换文字色。
///   工具行 / 思考行 / 折叠控制条走这条。
///
/// 行高**恒定**：hover 进出 / 选中切换都不改高度（消息列表是窗口化懒加载的，
/// 行高一变就牵动滚动补偿）。
class TimelineRow extends StatefulWidget {
  const TimelineRow({
    super.key,
    this.child,
    this.builder,
    this.onTap,
    this.selected = false,
    this.onHoverChanged,
    this.padding = const EdgeInsets.symmetric(vertical: RowStyle.rowPadV),
  }) : assert(
         child != null || builder != null,
         'TimelineRow 需要 child 或 builder 之一',
       );

  /// 行的内容（自己管配色；悬停/选中由本行铺薄底呼应）。
  final Widget? child;

  /// 纯文本模式的内容构造器：不铺底色，按强调档位给文字换色。
  final Widget Function(BuildContext context, RowEmphasis emphasis)? builder;

  /// 点整行（null = 不可点：折叠控制条自己带 onTap 时仍走它）。
  final VoidCallback? onTap;

  /// 选中态（= 右栏详情正看着这一条）。
  final bool selected;

  /// 悬停状态变化（行内图标 / 行尾标记据此提亮）。
  final ValueChanged<bool>? onHoverChanged;

  /// 行内边距：**只有纵向**（横向留白由时间线的容器统一给，
  /// 这样工具行 / 思考行 / 折叠条的左边缘严格对齐）。
  final EdgeInsetsGeometry padding;

  @override
  State<TimelineRow> createState() => _TimelineRowState();
}

/// 时间线的**层级缩进**：左边一条竖线 + 一段留白（不是 markdown 引用）。
///
/// 三处共用：折叠组展开后的组员、系统提示块的子内容、提问块的题/选项。
/// `depth` 可以叠（`│ │ 选项` 就是 depth: 2）。
class TimelineIndent extends StatelessWidget {
  const TimelineIndent({
    super.key,
    required this.child,
    this.depth = 1,
    this.color,
  });

  final Widget child;

  /// 缩进层数（1 = 一条竖线）。
  final int depth;

  /// 竖线颜色（null = [timelineRailColor]，与连接轨同一档）。
  final Color? color;

  /// 一条竖线的缩进宽度：竖线贴左 9px，线右侧留 11px。
  static const double lineLeft = 9;
  static const double contentLeft = 11;

  @override
  Widget build(BuildContext context) {
    final Color line = color ?? timelineRailColor(context);
    Widget out = child;
    for (int i = 0; i < depth; i++) {
      out = Container(
        margin: EdgeInsets.only(left: i == 0 ? lineLeft : 0),
        padding: const EdgeInsets.only(left: contentLeft),
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: line, width: 1)),
        ),
        child: out,
      );
    }
    return out;
  }
}

class _TimelineRowState extends State<TimelineRow> {
  bool _hover = false;

  void _setHover(bool value) {
    if (_hover == value) return;
    setState(() => _hover = value);
    widget.onHoverChanged?.call(value);
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final RowEmphasis emphasis = widget.selected
        ? RowEmphasis.selected
        : (_hover ? RowEmphasis.hover : RowEmphasis.normal);
    final Widget Function(BuildContext, RowEmphasis)? builder = widget.builder;
    final Widget body;
    if (builder != null) {
      // 纯文本模式：整行没有底、没有壳，强调只在字上（见 [RowInk]）
      body = Padding(padding: widget.padding, child: builder(context, emphasis));
    } else {
      final Color? background = widget.selected
          ? cs.primary.withValues(alpha: 0.12)
          : (_hover ? cs.primary.withValues(alpha: 0.06) : null);
      body = AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        // 只改颜色，不改盒子：悬停不进出让行高保持恒定
        color: background ?? Colors.transparent,
        padding: widget.padding,
        child: widget.child,
      );
    }
    return MouseRegion(
      onEnter: (_) => _setHover(true),
      onExit: (_) => _setHover(false),
      cursor: widget.onTap == null
          ? MouseCursor.defer
          : SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: body,
      ),
    );
  }
}
