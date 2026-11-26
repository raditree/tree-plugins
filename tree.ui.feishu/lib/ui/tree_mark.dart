import 'dart:math' as math;

import 'package:flutter/material.dart';

/// RaddiTree 品牌标（`raditree-logo-optimized.svg` 的小尺寸复刻）。
///
/// 原图是 512 视口里的"精密环"：主 C 环（两端亮、中间暗的绿色渐变，25%/75%
/// 两个梯形断口）+ 底部"背面"暗弧 + 刻度环 + 中心轴与菱形节点。512 口径的
/// 线宽放到 30~50px 会缩成亚像素，所以这里按同一设计语言**等比加粗**：
/// 断口改成留角隙的分段弧（不依赖背景色抠洞，透明窗口上也不会穿帮）。
class TreeMark extends StatelessWidget {
  const TreeMark({super.key, this.size = 34, this.glow = 0});

  final double size;

  /// 0~1：中心节点与高光的"点亮"程度（工作中可随呼吸动画抬升）。
  final double glow;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _TreeMarkPainter(glow: glow.clamp(0.0, 1.0)),
    );
  }
}

class _TreeMarkPainter extends CustomPainter {
  const _TreeMarkPainter({required this.glow});

  final double glow;

  // 设计空间 100 单位；环心略偏上，给底部弧留视觉重心。
  static const double _cx = 50;
  static const double _cy = 47;
  static const double _r = 33;

  static const Color _bright = Color(0xFF00FF8C);
  static const Color _mid = Color(0xFF00A850);
  static const Color _core = Color(0xFF008848);

  static double _deg(double d) => d * math.pi / 180;

  @override
  void paint(Canvas canvas, Size size) {
    final double u = size.width / 100;
    canvas.save();
    canvas.scale(u, u);

    final Rect ring = Rect.fromCircle(
      center: const Offset(_cx, _cy),
      radius: _r,
    );

    // 主 C 环：144° 经顶部到 36°（共 252°），在 25%/75%（207°/333°）留 6° 角隙。
    final Paint main = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.butt
      ..strokeWidth = 7.2
      ..shader = const LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        colors: <Color>[_bright, _mid, _core, _mid, _bright],
        stops: <double>[0, 0.25, 0.5, 0.75, 1],
      ).createShader(ring);
    canvas.drawArc(ring, _deg(144), _deg(60), false, main); // 144°→204°
    canvas.drawArc(ring, _deg(213), _deg(117), false, main); // 213°→330°
    canvas.drawArc(ring, _deg(339), _deg(57), false, main); // 339°→396°(=36°)

    // 底部"背面"暗弧：同圆经底部，两端收圆角，暗示环的厚度。
    final Paint back = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 4.4
      ..color = const Color(0xFF006E3C).withValues(alpha: 0.9);
    canvas.drawArc(ring, _deg(144), _deg(-108), false, back);

    // 精密环层：外细圆 + 刻度环 + 8 方位刻度线（淡，远观是"科技感纹理"）。
    final Paint hairline = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8
      ..color = const Color(0xFF00B864).withValues(alpha: 0.22);
    canvas.drawCircle(const Offset(_cx, _cy - 1), 46.5, hairline);
    canvas.drawCircle(const Offset(_cx, _cy - 1), 42.5, hairline);
    final Paint tick = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 0.9
      ..color = const Color(0xFF00B060).withValues(alpha: 0.28);
    for (int i = 0; i < 8; i++) {
      final double a = _deg(i * 45 - 90);
      canvas.drawLine(
        Offset(_cx, _cy - 1) + Offset(math.cos(a), math.sin(a)) * 41.2,
        Offset(_cx, _cy - 1) + Offset(math.cos(a), math.sin(a)) * 43.8,
        tick,
      );
    }

    // 顶部高光：主环内缘的一小段亮线。
    final Paint gloss = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 0.9
      ..color = const Color(0xFFC0FFE0).withValues(alpha: 0.55);
    canvas.drawArc(
      Rect.fromCircle(center: const Offset(_cx, _cy), radius: _r - 3.1),
      _deg(250),
      _deg(40),
      false,
      gloss,
    );

    // V 形指针 + 中心轴（原图是深色硬边，小尺寸下改淡绿描线）。
    final Paint stem = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.1
      ..color = const Color(0xFF00C46A).withValues(alpha: 0.4);
    canvas.drawLine(const Offset(50, 36.5), const Offset(31, 43.5), stem);
    canvas.drawLine(const Offset(50, 36.5), const Offset(69, 43.5), stem);
    canvas.drawLine(const Offset(50, 36.5), const Offset(50, 66), stem);

    // 中心菱形节点：暗底 + 亮绿描边 + 发光核（glow 抬亮核半径与透明度）。
    final Path diamond = Path()
      ..moveTo(50, 50.2)
      ..lineTo(53.4, 54.3)
      ..lineTo(50, 58.4)
      ..lineTo(46.6, 54.3)
      ..close();
    canvas.drawPath(diamond, Paint()..color = const Color(0xFF001810));
    canvas.drawPath(
      diamond,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 1.1
        ..color = const Color(0xFF00D072),
    );
    canvas.drawCircle(
      const Offset(50, 54.3),
      1.2 + 0.7 * glow,
      Paint()
        ..color = _bright.withValues(alpha: 0.75 + 0.25 * glow)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 0.6 + glow),
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(_TreeMarkPainter old) => old.glow != glow;
}
