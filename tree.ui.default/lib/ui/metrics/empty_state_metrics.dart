/// 中栏**空态**（欢迎标识 + 输入区 + 快捷指令）的版式比例（用户 2026-12-11）。
///
/// 空态过去是"一叠固定像素"：底部留白 212px、输入框最小高 64、限宽 900px、
/// 图标靠 `Spacer(3:1)` 落在消息区 3/4 处。窗口一矮就露馅——640 高时图标
/// **压到输入框上**（实测 markBottom 0.315 > inputTop 0.308），宽屏上又被 900px
/// 卡成一条窄盒。用户的原话是「调节时均通过比例调整确保伸缩不变形」。
///
/// 于是这里只放**比率**，几何一律现场按视口算（[composerWidth] 等纯函数）：
/// * 位置（图标在消息区里的上下留白比、输入组的抬升、与 chip 的间距）都是视口比例；
/// * 尺寸（输入框最小高、限宽）也从视口比例派生，只留一对**极窄/极矮时的兜底**，
///   兜底不是版式意图，只是"别缩到看不清"。
///
/// 单点定义的理由和 [RowStyle] 一样：图标在 `message_list` 里、输入组在
/// `message_panel` 里，两处各写一份比例必然走散——改一处两边一起变。
library;

import 'dart:math' as math;

class EmptyStateMetrics {
  const EmptyStateMetrics._();

  // ── 输入组（输入框 + 快捷指令）────────────────────────────────────────────

  /// 输入区宽度 = 中栏宽度 × 这个比例（用户 2026-12-11：「横向拉长一点」）。
  ///
  /// 全宽减一点是留白，不是限宽：**不再有 900px 上限**——上限会把宽屏上的输入框
  /// 卡成窄条（截图里 940 宽的中栏只用到 900，两侧多出来的留白反而不匀）。
  static const double composerWidthFraction = 0.96;

  /// 宽度兜底（中栏被拖到极窄时不至于挤成一列字）；不是版式意图。
  static const double composerWidthMin = 300;

  /// 输入组底部的抬升 = 视口高 × 这个比例（用户 2026-12-11：「输入框以及快捷输入
  /// 再往上贴」）。抬升越大，整组越靠中：与"图标往下贴"合起来把中段收拢。
  static const double composerRiseFraction = 0.28;

  /// 输入框与快捷指令之间的间距 = 视口高 × 这个比例。
  static const double chipGapFraction = 0.04;

  /// 空态输入框的**最小高度** = 视口高 × 这个比例（有消息后回落到输入框自己的常规值）。
  static const double fieldHeightFraction = 0.065;

  /// 输入框最小高的上下兜底（太矮会挤掉输入行，太高就不像输入框了）。
  static const double fieldHeightMin = 48;
  static const double fieldHeightMax = 96;

  // ── 欢迎标识 ─────────────────────────────────────────────────────────────

  /// 图标与**输入区上沿**之间的缝 = 视口高 × 这个比例（用户 2026-12-11：
  /// 「空态图标往下贴」）。
  ///
  /// 这是图标唯一的位置口径：图标贴着消息区底边放、底下留这么一条缝，于是
  /// "图标离输入框多远"在任何窗口高度下都是同一个占比——旧实现用
  /// `Spacer(3:1)`（消息区高度的比例）在 640 高的窗口里图标已经压到输入框上。
  static const double markGapFraction = 0.045;

  /// 欢迎标识的放大倍数（用户 2026-12-06 定的 1.5×）。
  ///
  /// 走 [Widget] 自己的尺寸（见 `WelcomeMark.scale`）而不是 `Transform.scale`：
  /// 后者只改绘制、布局还是原尺寸，按比例算出来的间距就会失真。
  static const double markScale = 1.5;

  // ── 派生几何（纯函数，测试直接拿它们算期望值）────────────────────────────

  /// 空态输入区的宽度（跟随中栏宽度，只受极窄兜底约束）。
  static double composerWidth(double viewportWidth) => math.max(
    viewportWidth * composerWidthFraction,
    math.min(composerWidthMin, viewportWidth),
  );

  /// 输入组底部留白（把整组从贴底位置抬起来）。
  static double composerRise(double viewportHeight) =>
      viewportHeight * composerRiseFraction;

  /// 输入框与快捷指令之间的间距。
  static double chipGap(double viewportHeight) =>
      viewportHeight * chipGapFraction;

  /// 空态输入框的最小高度。
  static double fieldHeight(double viewportHeight) =>
      (viewportHeight * fieldHeightFraction).clamp(
        fieldHeightMin,
        fieldHeightMax,
      );

  /// 欢迎标识与输入区上沿之间的缝（见 [markGapFraction]）。
  static double markGap(double viewportHeight) =>
      viewportHeight * markGapFraction;
}
