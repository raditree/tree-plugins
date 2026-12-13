/// 流程图**绘制**（`graph TD/LR` 子集）——纯 Dart 自绘（`CustomPaint`），零新依赖。
///
/// 与 `graph_parse.dart` 的分工：那边只产出"节点在第几层、边连谁"，
/// 这边只负责"摆在哪、怎么画"。分开的理由是**布局能单测、绘制不能**——
/// 布局错了（同层重叠、边穿过节点）是可以用坐标断言的，颜色错了不行。
///
/// 绘制口径：
/// - 层间距固定、层内节点等距均分；节点宽度按文字估宽（不引文本测量，保可预测）；
/// - 边画折线（同层直连、跨层先竖后横再竖），标签贴在折线中点；
/// - 高度由内容决定，**上限 [kGraphMaxHeight]**，超过就内部纵向滚动（不把消息撑爆）。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'block_view_bar.dart';
import 'graph_parse.dart';
import 'styles.dart';

/// 流程图最大高度（超过内部滚动）。
const double kGraphMaxHeight = 420;

/// 单个节点宽度上限 / 下限。
const double _kNodeMaxWidth = 200;
const double _kNodeMinWidth = 64;

/// 节点文字行高与内边距（决定节点高度）。
const double _kLineHeight = 18;
const double _kNodePadV = 10;
const double _kNodePadH = 12;

/// 层间距 / 同层间距。
const double _kLayerGap = 56;
const double _kSiblingGap = 28;

/// 画好的一张图：坐标已经算完，[GraphPainter] 只照着画。
class GraphLayout {
  GraphLayout({
    required this.size,
    required this.boxes,
    required this.lines,
    required this.style,
  });

  /// 整张图的画布尺寸。
  final Size size;

  /// 每个节点 id → 它的矩形（含形状与文字）。
  final Map<String, GraphNodeBox> boxes;

  /// 每条边的折线点集 + 标签位置。
  final List<GraphLine> lines;

  /// 绘制样式（来自当前主题，与 Markdown 正文同源）。
  final GraphPaintStyle style;

  /// 按可用宽度算布局。
  ///
  /// [maxWidth] 是外部给的宽度；图比它宽就靠外层横向滚动（与表格同口径：
  /// 宁可横着滚，也不把节点文字压成一列竖字）。
  static GraphLayout compute(
    GraphDiagram diagram, {
    required double maxWidth,
    required GraphPaintStyle style,
  }) {
    // 先算每个节点的尺寸（文字按 6.6px/字符估宽：中英混排的偏保守估计，
    // 偏窄一点只会让长标签多一点横向滚动，偏宽会让整张图空得厉害）。
    final Map<String, _NodeMetric> metrics = <String, _NodeMetric>{};
    for (final GraphNode node in diagram.nodes) {
      final int lines = _wrapLines(node.label, node.shape);
      final double textWidth = node.label.length * 6.6;
      final double width = (textWidth / (lines > 1 ? 2 : 1) + _kNodePadH * 2)
          .clamp(_kNodeMinWidth, _kNodeMaxWidth);
      final double height = lines * _kLineHeight + _kNodePadV * 2;
      metrics[node.id] =
          _NodeMetric(width: width, height: height, lines: lines);
    }

    // 每层：宽度之和 + 间距；画布宽取最宽那层与 maxWidth 的较大者。
    final List<List<GraphNode>> layers = <List<GraphNode>>[
      for (int i = 0; i < diagram.layerCount; i++) diagram.nodesInLayer(i),
    ];
    final bool vertical = diagram.direction == GraphDirection.topDown;

    double crossExtent = 0; // 与层方向垂直的那一维
    final List<double> layerThickness = <double>[];
    for (final List<GraphNode> layer in layers) {
      double thickness = 0; // 这一层"层方向"的厚度
      double spread = 0; // 这一层"横向"的宽度
      for (int i = 0; i < layer.length; i++) {
        final GraphNode node = layer[i];
        final _NodeMetric metric = metrics[node.id]!;
        if (vertical) {
          thickness = math.max(thickness, metric.height);
          spread += metric.width + (i == 0 ? 0 : _kSiblingGap);
        } else {
          thickness = math.max(thickness, metric.width);
          spread += metric.height + (i == 0 ? 0 : _kSiblingGap);
        }
      }
      layerThickness.add(thickness);
      crossExtent = math.max(crossExtent, spread);
    }

    final double contentCross = math.max(crossExtent, 80);
    final double totalThickness =
        layerThickness.fold<double>(0, (double a, double b) => a + b) +
            _kLayerGap * math.max(0, layers.length - 1);

    // 层方向是纵（TD）时，画布宽 = 横向；是横（LR）时，画布宽 = 层方向厚度。
    final double rawWidth = vertical ? contentCross : totalThickness;
    final double rawHeight = vertical ? totalThickness : contentCross;
    // 画布宽至少等于可用宽度：让短图居中，而不是挤在左边一小坨。
    final double canvasWidth = math.max(rawWidth, maxWidth);
    final double canvasHeight = math.max(rawHeight, 40);

    final Map<String, GraphNodeBox> boxes = <String, GraphNodeBox>{};

    double layerCursor = 0;
    for (int l = 0; l < layers.length; l++) {
      final List<GraphNode> layer = layers[l];
      double spread = 0;
      for (final GraphNode node in layer) {
        final _NodeMetric metric = metrics[node.id]!;
        spread += (vertical ? metric.width : metric.height) +
            (node.indexInLayer == 0 ? 0 : _kSiblingGap);
      }
      double cursor = (vertical
              ? (canvasWidth - spread) / 2
              : (canvasHeight - spread) / 2);

      for (final GraphNode node in layer) {
        final _NodeMetric metric = metrics[node.id]!;
        final Rect rect = vertical
            ? Rect.fromLTWH(
                cursor,
                layerCursor + (layerThickness[l] - metric.height) / 2,
                metric.width,
                metric.height,
              )
            : Rect.fromLTWH(
                layerCursor + (layerThickness[l] - metric.width) / 2,
                cursor,
                metric.width,
                metric.height,
              );
        boxes[node.id] = GraphNodeBox(
          node: node,
          rect: rect,
          lines: _splitLabel(node.label, metric.lines),
        );
        cursor += (vertical ? metric.width : metric.height) + _kSiblingGap;
      }
      layerCursor += layerThickness[l] + _kLayerGap;
    }

    // 边：从源节点朝目标方向的边中点出发，折一次到目标。
    final List<GraphLine> lines = <GraphLine>[];
    for (final GraphEdge edge in diagram.edges) {
      final GraphNodeBox? from = boxes[edge.from];
      final GraphNodeBox? to = boxes[edge.to];
      if (from == null || to == null) continue;
      final Offset start = vertical
          ? Offset(from.rect.center.dx, from.rect.bottom)
          : Offset(from.rect.right, from.rect.center.dy);
      final Offset end = vertical
          ? Offset(to.rect.center.dx, to.rect.top)
          : Offset(to.rect.left, to.rect.center.dy);
      // 折线：先走到中线，再横向平移到目标，最后落点。
      final List<Offset> points;
      if (vertical) {
        final double midY = (start.dy + end.dy) / 2;
        points = <Offset>[
          start,
          Offset(start.dx, midY),
          Offset(end.dx, midY),
          end,
        ];
      } else {
        final double midX = (start.dx + end.dx) / 2;
        points = <Offset>[
          start,
          Offset(midX, start.dy),
          Offset(midX, end.dy),
          end,
        ];
      }
      final Offset labelAt = vertical
          ? Offset((start.dx + end.dx) / 2, (start.dy + end.dy) / 2)
          : Offset((start.dx + end.dx) / 2, (start.dy + end.dy) / 2);
      lines.add(GraphLine(points: points, label: edge.label, labelAt: labelAt));
    }

    return GraphLayout(
      size: Size(canvasWidth, canvasHeight),
      boxes: boxes,
      lines: lines,
      style: style,
    );
  }

  /// 标签折成几行：宽标签折成两行（超过两行的按两行算，多出的截断）。
  static int _wrapLines(String label, GraphNodeShape shape) {
    final double raw = label.length * 6.6;
    if (raw <= _kNodeMaxWidth - _kNodePadH * 2) return 1;
    return 2;
  }

  /// 按行数均分文字（不做真实断行：自绘层的 `TextPainter` 会给准确折行，
  /// 这里只决定"画几行、画在哪"，见 [GraphPainter]）。
  static List<String> _splitLabel(String label, int lines) {
    if (lines <= 1) return <String>[label];
    final int half = (label.length / 2).ceil();
    if (half >= label.length) return <String>[label];
    return <String>[label.substring(0, half), label.substring(half)];
  }
}

/// 一个节点的度量（布局期用）。
class _NodeMetric {
  const _NodeMetric({
    required this.width,
    required this.height,
    required this.lines,
  });

  final double width;
  final double height;
  final int lines;
}

/// 一个节点摆好之后的样子。
class GraphNodeBox {
  const GraphNodeBox({
    required this.node,
    required this.rect,
    required this.lines,
  });

  final GraphNode node;
  final Rect rect;

  /// 文字按行切好（1~2 行）。
  final List<String> lines;
}

/// 一条摆好的边。
class GraphLine {
  const GraphLine({
    required this.points,
    required this.label,
    required this.labelAt,
  });

  final List<Offset> points;
  final String? label;
  final Offset labelAt;
}

/// 绘制用什么颜色 / 线宽（从 [MdStyles] 派生，保证与正文同主题）。
class GraphPaintStyle {
  const GraphPaintStyle({
    required this.nodeFill,
    required this.nodeStroke,
    required this.edgeColor,
    required this.textStyle,
    required this.labelStyle,
  });

  factory GraphPaintStyle.of(MdStyles styles) {
    final Color base = styles.body.color ?? const Color(0xFF1A1A1A);
    final bool dark = base.computeLuminance() > 0.5;
    return GraphPaintStyle(
      nodeFill: dark ? const Color(0xFF262626) : const Color(0xFFF7F7F7),
      nodeStroke: dark ? const Color(0xFF4A4A4A) : const Color(0xFFC9C9C9),
      edgeColor: dark ? const Color(0xFF6A6A6A) : const Color(0xFF9A9A9A),
      textStyle: TextStyle(
        fontSize: (styles.body.fontSize ?? 14) - 1,
        height: 1.3,
        color: base,
        fontFamilyFallback: styles.body.fontFamilyFallback,
      ),
      labelStyle: TextStyle(
        fontSize: (styles.body.fontSize ?? 14) - 3,
        height: 1.2,
        color: dark ? const Color(0xFFB0B0B0) : const Color(0xFF666666),
        fontFamilyFallback: styles.body.fontFamilyFallback,
      ),
    );
  }

  final Color nodeFill;
  final Color nodeStroke;
  final Color edgeColor;
  final TextStyle textStyle;
  final TextStyle labelStyle;
}

/// 流程图块：工具条 + 布局 + 滚动 + 绘制。
///
/// 为什么外面套横向滚动而不是缩放：流程图宽了就横向滚（与表格同口径），
/// 缩放会让小字号进一步糊掉。
class GraphView extends StatefulWidget {
  const GraphView({
    super.key,
    required this.diagram,
    required this.styles,
    this.source = '',
  });

  final GraphDiagram diagram;
  final MdStyles styles;

  /// mermaid 原文（「源码」态显示它；空串则源码按钮无意义，但仍可全屏看图）。
  final String source;

  @override
  State<GraphView> createState() => _GraphViewState();
}

class _GraphViewState extends State<GraphView> {
  /// 当前呈现方式（组件内状态，不跨渲染保留）。
  BlockViewMode _mode = BlockViewMode.preview;

  @override
  Widget build(BuildContext context) {
    final MdStyles styles = widget.styles;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        // 工具条常驻：切到源码后必须还有入口切回来（否则是死路）
        Padding(
          padding: EdgeInsets.fromLTRB(2, styles.codeLabelTop, 6, 0),
          child: BlockViewBar(
            styles: styles,
            mode: _mode,
            showModeSwitch: widget.source.trim().isNotEmpty,
            onModeChanged: (BlockViewMode next) =>
                setState(() => _mode = next),
            onFullscreen: () => BlockFullscreenViewer.open(
              context,
              title: '流程图',
              styles: styles,
              initialMode: _mode,
              showModeSwitch: widget.source.trim().isNotEmpty,
              builder: (BuildContext ctx, BlockViewMode mode) =>
                  _contentFor(ctx, mode, fullscreen: true),
            ),
          ),
        ),
        const SizedBox(height: 2),
        _contentFor(context, _mode),
      ],
    );
  }

  /// 按模式画内容（行内与全屏共用；[fullscreen] 只影响高度上限）。
  Widget _contentFor(
    BuildContext context,
    BlockViewMode mode, {
    bool fullscreen = false,
  }) {
    if (mode == BlockViewMode.source) {
      return BlockSourceView(
        code: widget.source,
        styles: widget.styles,
        background: widget.styles.codeBackground,
        maxHeight: fullscreen ? null : kGraphMaxHeight,
      );
    }
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final MdStyles styles = widget.styles;
        final double available =
            constraints.maxWidth.isFinite ? constraints.maxWidth : 520;
        final GraphLayout layout = GraphLayout.compute(
          widget.diagram,
          maxWidth: available,
          style: GraphPaintStyle.of(styles),
        );
        // 全屏不吃上限（那是行内为了不把消息撑爆设的）。
        final double height = fullscreen
            ? layout.size.height
            : math.min(layout.size.height, kGraphMaxHeight);

        final Widget canvas = CustomPaint(
          size: layout.size,
          painter: GraphPainter(layout),
        );

        // 两个方向都可能溢出：横向靠外层滚、纵向超出上限就内部滚。
        final Widget scrollable = SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: layout.size.width,
            height: layout.size.height,
            child: canvas,
          ),
        );
        return SizedBox(
          height: height,
          width: double.infinity,
          child: layout.size.height > height
              ? SingleChildScrollView(child: scrollable)
              : SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: layout.size.width,
                    height: height,
                    child: canvas,
                  ),
                ),
        );
      },
    );
  }
}

/// 实际画图：节点（三种形状）+ 边（折线 + 箭头）+ 边标签。
class GraphPainter extends CustomPainter {
  GraphPainter(this.layout);

  final GraphLayout layout;

  @override
  void paint(Canvas canvas, Size size) {
    final Paint stroke = Paint()
      ..color = layout.style.nodeStroke
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    final Paint fill = Paint()
      ..color = layout.style.nodeFill
      ..style = PaintingStyle.fill;
    final Paint edgePaint = Paint()
      ..color = layout.style.edgeColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;

    // 边先画：节点压在线上，箭头端才不会被节点边框切断。
    for (final GraphLine line in layout.lines) {
      final Path path = Path()..moveTo(line.points.first.dx, line.points.first.dy);
      for (int i = 1; i < line.points.length; i++) {
        path.lineTo(line.points[i].dx, line.points[i].dy);
      }
      canvas.drawPath(path, edgePaint);
      _drawArrow(canvas, line.points[line.points.length - 2],
          line.points.last, edgePaint);
      _drawLabel(canvas, line);
    }

    for (final GraphNodeBox box in layout.boxes.values) {
      final Rect rect = box.rect;
      switch (box.node.shape) {
        case GraphNodeShape.rect:
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect, const Radius.circular(3)),
            fill,
          );
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect, const Radius.circular(3)),
            stroke,
          );
        case GraphNodeShape.rounded:
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect, Radius.circular(rect.height / 2)),
            fill,
          );
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect, Radius.circular(rect.height / 2)),
            stroke,
          );
        case GraphNodeShape.diamond:
          final Path path = Path()
            ..moveTo(rect.center.dx, rect.top)
            ..lineTo(rect.right, rect.center.dy)
            ..lineTo(rect.center.dx, rect.bottom)
            ..lineTo(rect.left, rect.center.dy)
            ..close();
          canvas.drawPath(path, fill);
          canvas.drawPath(path, stroke);
      }
      _drawNodeText(canvas, box);
    }
  }

  void _drawNodeText(Canvas canvas, GraphNodeBox box) {
    final double lineHeight = _kLineHeight;
    final double totalHeight = box.lines.length * lineHeight;
    double y = box.rect.center.dy - totalHeight / 2;
    for (final String line in box.lines) {
      final TextPainter painter = TextPainter(
        text: TextSpan(text: line, style: layout.style.textStyle),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: box.rect.width - _kNodePadH);
      painter.paint(
        canvas,
        Offset(box.rect.center.dx - painter.width / 2, y + (lineHeight - painter.height) / 2),
      );
      painter.dispose();
      y += lineHeight;
    }
  }

  void _drawLabel(Canvas canvas, GraphLine line) {
    final String? label = line.label;
    if (label == null || label.isEmpty) return;
    final TextPainter painter = TextPainter(
      text: TextSpan(text: label, style: layout.style.labelStyle),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final Offset at = Offset(
      line.labelAt.dx - painter.width / 2,
      line.labelAt.dy - painter.height / 2,
    );
    // 标签底下垫一层底色，压在线上才看得清
    final Rect bg = Rect.fromLTWH(
      at.dx - 2,
      at.dy - 1,
      painter.width + 4,
      painter.height + 2,
    );
    canvas.drawRect(bg, Paint()..color = layout.style.nodeFill);
    painter.paint(canvas, at);
    painter.dispose();
  }

  void _drawArrow(Canvas canvas, Offset from, Offset to, Paint paint) {
    final double angle = math.atan2(to.dy - from.dy, to.dx - from.dx);
    const double len = 6;
    const double spread = 0.42;
    final Path path = Path()
      ..moveTo(to.dx, to.dy)
      ..lineTo(
        to.dx - len * math.cos(angle - spread),
        to.dy - len * math.sin(angle - spread),
      )
      ..lineTo(
        to.dx - len * math.cos(angle + spread),
        to.dy - len * math.sin(angle + spread),
      )
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..color = paint.color
        ..style = PaintingStyle.fill,
    );
  }

  @override
  bool shouldRepaint(GraphPainter oldDelegate) =>
      !identical(oldDelegate.layout, layout);
}
