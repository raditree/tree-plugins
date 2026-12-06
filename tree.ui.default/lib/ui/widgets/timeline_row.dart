import 'package:flutter/material.dart';

import '../metrics/row_metrics.dart';
import '../rail_style_service.dart';
import '../services/editor_settings.dart';

/// 时间线竖线的颜色：**连接轨**（[TimelineSpine]）与「下一级」缩进（[TimelineIndent]）共用。
///
/// 口径：以**次要文字色** `onSurfaceVariant` 为基准压一档透明度（0.55）。
///
/// 为什么不再用 `outline`：用户 2026-12-06 先后两次看图——先说「连接轨色太浅了」，
/// 提到 `outline`@0.85 之后仍是「分级线和连接轨太细太暗了」。根因在色阶本身：
/// 深色主题的 `outline`（#3C3C3C）与窗口底（#1E1E1E）只差一档灰，那条边是给
/// **输入框描边**用的，拿来当穿过留白的结构线，一叠透明度就等于没画。
/// 换成次要文字色（深色 #9E9E9E / 浅色 #616161）压到 0.55，落到一条读得出来的
/// 中灰，又不会去抢正文（正文深色下 #E6E6E6）。
Color timelineRailColor(BuildContext context) =>
    Theme.of(context).colorScheme.onSurfaceVariant.withValues(alpha: 0.55);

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
/// 只走文字——常态是次级灰、悬停提亮到正文墨色、选中换成**文本高亮色**，
/// 行首图标照旧全彩（那是"这是什么工具"的唯一标识，必须留）。
///
/// 高亮色为什么不是 `colorScheme.primary`（用户 2026-12-06）：「点击工具查看详情后
/// 文本变绿不是很好看」——主题色默认荧光绿，还随用户换色；文字的高亮因此单列成一项
/// 设置（[EditorSettings.textHighlightColor]「文本高亮」，出厂**白**；工具行里的文件名
/// 与详情页「打开 <文件名>」按钮另用 [EditorSettings.fileNameColor]「文件名高亮」= `#6FB8F1`）。
class RowInk {
  const RowInk._(this.emphasis, this.cs, this.highlight);

  /// 按当前主题与强调档位取墨色。
  ///
  /// [highlight] 就是「设置 → 编辑器 → 文本高亮颜色」，默认取当前设置值；测试可以
  /// 传一个显式颜色来钉取色口径，不必去动全局单例。
  factory RowInk.of(
    BuildContext context,
    RowEmphasis emphasis, {
    Color? highlight,
  }) => RowInk._(
    emphasis,
    Theme.of(context).colorScheme,
    highlight ?? EditorSettings.instance.textHighlightColor,
  );

  final RowEmphasis emphasis;
  final ColorScheme cs;

  /// 文本高亮色（选中态的墨色；悬停时行尾标记也用它）
  final Color highlight;

  /// 行首中文短名（`运行命令` / `思考` / `读取`…）。
  Color get label => switch (emphasis) {
    RowEmphasis.normal => cs.onSurfaceVariant,
    RowEmphasis.hover => cs.onSurface,
    RowEmphasis.selected => highlight,
  };

  /// 行内正文（路径 / 命令 / 摘要）。[muted] = 常态用次级色（思考摘要这类陪衬文字）。
  Color value({bool muted = false}) => switch (emphasis) {
    RowEmphasis.normal => muted ? cs.onSurfaceVariant : cs.onSurface,
    RowEmphasis.hover => cs.onSurface,
    RowEmphasis.selected => highlight,
  };

  /// 行尾标记 `>`（`V` 由调用方自己按展开态取色）。
  Color get marker => switch (emphasis) {
    RowEmphasis.normal => cs.outline,
    RowEmphasis.hover => highlight,
    RowEmphasis.selected => highlight,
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
    // 订阅外观设置：设置页拖动「时间线连接线」滑杆时，这条线当场变粗变细
    // （painter 的 width 已进 shouldRepaint，重建即重画）。
    return ListenableBuilder(
      listenable: RailStyleService.instance,
      builder: (BuildContext context, Widget? child) => CustomPaint(
        painter: TimelineSpinePainter(
          color: line,
          width: RowStyle.spineWidth,
          iconSize: iconSize,
          gap: gap,
          up: up,
          down: down,
        ),
        child: child,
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

/// [TimelineSpine] 的画笔：两段竖线（跳过行首图标本体），中间那条留白由 gap 撑开。
///
/// 公开（而不是 `_` 私有）只是为了**可被测试直接读到宽度**：线宽是外观设置
/// （[RowStyle.spineWidth]，与分级线 [RowStyle.indentWidth] 分开调），
/// 这条不变量得有一条能断言的用例守着。
class TimelineSpinePainter extends CustomPainter {
  const TimelineSpinePainter({
    required this.color,
    required this.width,
    required this.iconSize,
    required this.gap,
    required this.up,
    required this.down,
  });

  final Color color;

  /// 线宽（来自外观设置，见 [RowStyle.spineWidth]）；进 `shouldRepaint` 的比较，
  /// 否则在设置页拖动滑杆时这条线不会跟着变粗变细。
  final double width;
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
      ..strokeWidth = width;
    // drawLine 以横坐标为**线中心**向两侧各展开 strokeWidth/2：所以直接取图标中线，
    // 不再加半个线宽（那会让线整体偏右半格，细的时候看不出来，加粗后就看得出错位）。
    final double x = TimelineSpine.lineCenterX;
    if (up && topEnd > 0) {
      canvas.drawLine(Offset(x, 0), Offset(x, topEnd), paint);
    }
    if (down && size.height > bottomStart) {
      canvas.drawLine(Offset(x, bottomStart), Offset(x, size.height), paint);
    }
  }

  @override
  bool shouldRepaint(TimelineSpinePainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.width != width ||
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

  /// 一条竖线的缩进：竖线贴左 [lineLeft]，线右侧留出到内容的一截（[contentLeft]），
  /// 两者加上**线宽**正好是内容左缘 [contentOffset]。
  ///
  /// 线宽由 [RowStyle.indentWidth] 单独给（与连接轨分开设置：用户 2026-12-06
  /// 「分级线太粗了，两个改成分开设置」）；[contentLeft] 由 [contentOffset] 反推
  /// 出来，所以线加粗后内容位置**一动不动**——行宽可用量不变，正文折行口径
  /// （标尺里的 `width - 20`）也就不受影响。
  static const double lineLeft = 9;
  static const double contentOffset = 21;
  static double get contentLeft =>
      contentOffset - lineLeft - RowStyle.indentWidth;

  @override
  Widget build(BuildContext context) {
    final Color line = color ?? timelineRailColor(context);
    // 与连接轨同一个真源（外观设置），但是**分开的一档**：滑杆一动这条分级线
    // 当场变粗变细，且 [contentLeft] 同步反扣，内容左缘仍钉在 [contentOffset]。
    return ListenableBuilder(
      listenable: RailStyleService.instance,
      builder: (BuildContext context, Widget? _) {
        Widget out = child;
        for (int i = 0; i < depth; i++) {
          out = Container(
            margin: EdgeInsets.only(left: i == 0 ? lineLeft : 0),
            padding: EdgeInsets.only(left: contentLeft),
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(color: line, width: RowStyle.indentWidth),
              ),
            ),
            child: out,
          );
        }
        return out;
      },
    );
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
