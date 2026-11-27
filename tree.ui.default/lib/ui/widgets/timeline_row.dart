import 'package:flutter/material.dart';

import '../metrics/row_metrics.dart';

/// 时间线上的**一行**（工具行 / 思考行 / 折叠控制条共用）——纯文本口径。
///
/// 为什么不再用 `Material + InkWell`：那是**卡片**的壳（Material 抬高一层 +
/// 圆角 + 左右内边距），一行行叠起来看仍是一堆盒子。RENDER 之后中栏是
/// **纯文本时间线**（用户 2026-11-26 的目标形态）：
/// - 常态：无底色、无描边、无圆角、**无左右内边距**，只有行距；
/// - 悬停 / 选中：整行一层极薄的主题色薄涂（"悬停整行高亮，不加底色/边框"）；
/// - 点击：整行可点（工具 / 思考 → 右栏详情），点一下选中、再点一下取消。
///
/// 行高**恒定**：只有颜色在 120ms 里过渡，hover 进出 / 选中切换都不改高度
/// （消息列表是窗口化懒加载的，行高一变就牵动滚动补偿）。
class TimelineRow extends StatefulWidget {
  const TimelineRow({
    super.key,
    required this.child,
    this.onTap,
    this.selected = false,
    this.onHoverChanged,
    this.padding = const EdgeInsets.symmetric(vertical: RowStyle.rowPadV),
  });

  final Widget child;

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

  /// 竖线颜色（null = 主题 `outlineVariant`）。
  final Color? color;

  /// 一条竖线的缩进宽度：竖线贴左 9px，线右侧留 11px。
  static const double lineLeft = 9;
  static const double contentLeft = 11;

  @override
  Widget build(BuildContext context) {
    final Color line = color ?? Theme.of(context).colorScheme.outlineVariant;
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
    final Color? background = widget.selected
        ? cs.primary.withValues(alpha: 0.12)
        : (_hover ? cs.primary.withValues(alpha: 0.06) : null);
    final Widget body = AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOut,
      // 只改颜色，不改盒子：悬停不进出让行高保持恒定
      color: background ?? Colors.transparent,
      padding: widget.padding,
      child: widget.child,
    );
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
