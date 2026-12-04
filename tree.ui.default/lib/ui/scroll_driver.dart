import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// 消息列表的**目标制滚动推进器**（SCROLL-FIX S4）。
///
/// 为什么需要它：旧实现里"谁想动视口"就直接写 `position.pixels`——滚轮每一格一跳、
/// 跳底/定位一次性甩过去、滑块 seek 再补 3 次校正。探针实测的症状就是**台阶**
/// （TC-SC-10：连续滚轮 20 格出现台阶；TC-SC-09：贴底插入单帧位移远超 8px）。
///
/// 这一层把"位移"变成**目标 + 过程**：
/// - 所有入口只交一个**目标像素**（或一个增量），由本类逐帧逼近；
/// - 多个事件自然合并（滚轮连发 = 目标不断累加，掉帧变成"追得更快"而不是跳一级）；
/// - **没有目标就绝不占帧**（收敛即停表，与气泡 reveal 同一纪律）；
/// - 用户一动手（拖拽 / 滚轮反向）就 [stop] 认输，绝不和用户抢。
///
/// 唯一例外是 [jumpTo]：滑块拖拽、定位重锚这类"必须一次到位"的动作用它
/// （不进动画、直接夹取），但它们也**只经由本类**改 `pixels`。
class ScrollDriver {
  ScrollDriver({
    required TickerProvider vsync,
    required ScrollController controller,
  }) {
    _controller = controller;
    _ticker = vsync.createTicker(_onTick);
  }

  late final ScrollController _controller;
  late final Ticker _ticker;

  /// 当前目标（null = 空闲）。
  double? _target;

  /// 本次逼近的起点与计划时长。
  double _start = 0;
  Duration _duration = const Duration(milliseconds: 180);

  /// 上一拍的 ticker 读数（ticker 的 elapsed 是累计值；**null = 还没打第一拍**）。
  ///
  /// 不能用 `Duration.zero` 当哨兵：`Ticker` 的第一拍 `elapsed` 恰好就是 0，
  /// 那样每帧都会被判成"还没建立基准"而原地踏步（真实会话实测：阻尼用例位移恒为 0）。
  Duration? _last;

  /// 收敛后的回调（跳底到达后清"脱离跟随"标记等）。
  VoidCallback? _onSettled;

  /// 单帧位移上限（px）：滚轮连发时目标会累加，必须按帧夹住才是连续追赶。
  double? _maxStep;

  bool get isRunning => _ticker.isActive;

  /// 当前目标（测试与探针用；null = 空闲）。
  double? get target => _target;

  /// 交一个**绝对目标**（会夹到可滚范围内）。
  ///
  /// [duration] 是这一程的计划时长：跳底用 220~260ms，滑块 seek 用 120ms，
  /// 用户滚轮用 140ms（事件连发时目标不断前移，视觉上是连续追赶）。
  void setTarget(
    double pixels, {
    Duration duration = const Duration(milliseconds: 180),
    double? maxStep,
    VoidCallback? onSettled,
  }) {
    if (!_controller.hasClients) return;
    final ScrollPosition pos = _controller.position;
    final double clamped = pixels.clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if ((clamped - pos.pixels).abs() < 0.5) {
      // 已经到位：直接结算（不排帧）
      _target = null;
      _ticker.stop();
      onSettled?.call();
      return;
    }
    // 已经在跑（滚轮连发）时**不要重置基准**：`_last` 一清零，下一帧又会被当成
    // "第一拍只建基准"而原地踏步（真实会话实测：连滚 400 格 pixels 一点没动）。
    final bool running = _ticker.isActive;
    _target = clamped;
    if (!running) {
      _start = pos.pixels;
      _last = null;
    }
    _duration = duration;
    _maxStep = maxStep;
    _onSettled = onSettled;
    if (!running) _ticker.start();
  }

  /// 追一个**增量**（滚轮 / 触控板）。多事件自动合并：目标在上一次目标上累加。
  ///
  /// [delta] 是**目标 pixels 的增量**（正值 = 向更旧的方向前进）；
  /// 调用方负责把 `ScrollPosition.pointerScroll` 的符号翻过来。
  void addTarget(
    double delta, {
    Duration duration = const Duration(milliseconds: 40),
    double? maxStep = 8,
  }) {
    if (!_controller.hasClients || delta == 0) return;
    final ScrollPosition pos = _controller.position;
    final double base = _target ?? pos.pixels;
    setTarget(base + delta, duration: duration, maxStep: maxStep);
  }

  /// 立即到位（滑块拖拽 / 定位重锚 / 初始化）：不进动画，直接夹取。
  void jumpTo(double pixels) {
    _target = null;
    _onSettled = null;
    if (_ticker.isActive) _ticker.stop();
    if (!_controller.hasClients) return;
    final ScrollPosition pos = _controller.position;
    final double clamped = pixels.clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if ((clamped - pos.pixels).abs() < 0.01) return;
    _controller.jumpTo(clamped);
  }

  /// 用户接手（拖拽 / 反向滚动）：认输并清目标。
  void stop() {
    _target = null;
    _onSettled = null;
    if (_ticker.isActive) _ticker.stop();
  }

  /// 视口尺寸变了（换宽度 / 换会话）：目标作废，别把旧目标套到新内容上。
  void cancelForLayoutChange() => stop();

  void dispose() {
    _ticker.dispose();
  }

  void _onTick(Duration elapsed) {
    final double? target = _target;
    if (target == null || !_controller.hasClients) {
      _ticker.stop();
      return;
    }
    final Duration? last = _last;
    if (last == null) {
      _last = elapsed;
      return; // 第一拍只建立基准
    }
    final double dt = (elapsed - last).inMicroseconds / 1e6;
    _last = elapsed;
    if (dt <= 0) return;
    final ScrollPosition pos = _controller.position;
    final double span = target - _start;
    final double total = _duration.inMicroseconds / 1e6;
    // easeOutCubic：起步快、收尾稳（用户 2026-11-22 的"阻尼"口径）
    final double t = total <= 0 ? 1 : (elapsed.inMicroseconds / 1e6) / total;
    final double eased = 1 - _pow3(1 - t.clamp(0, 1));
    double next = _start + span * eased;
    // 单帧位移封顶：滚轮连发时目标可能一次拉很远，一帧走太多就是"台阶"
    final double? cap = _maxStep;
    if (cap != null) {
      // **自适应封顶**（用户 2026-11-28 拍板）：轻滚保持 8px/帧的顺滑；
      // 连发时欠账变大，就按欠账的一半放大追赶（最多 48px/帧），
      // 既不会"滚一格等半天"，也让阻尼系数（0.8 vs 1.5）在位移总量上真的可感。
      final double backlog = (target - pos.pixels).abs();
      final double allowed = math.max(cap, math.min(backlog * 0.5, 48));
      if ((next - pos.pixels).abs() > allowed) {
        next = pos.pixels + allowed * (next - pos.pixels).sign;
      }
    }
    final bool done = _reached(next, target, pos);
    final double clamped = next.clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if ((clamped - pos.pixels).abs() > 0.01) pos.jumpTo(clamped);
    if (done) {
      _target = null;
      _ticker.stop();
      final VoidCallback? settled = _onSettled;
      _onSettled = null;
      settled?.call();
    }
  }

  /// 这一程是否该收手。
  ///
  /// **到达目标才算完成**（S4 / Task 5.1）：计划时长用完时若还欠着距离
  /// （滚轮连发被单帧步长夹住），继续跑直到 `|target - pixels| ≤ 0.5`，
  /// 不再"时长一到就丢欠账"。
  ///
  /// 只有"到边界、再也走不动"才提前收手（内容变短 / 目标被夹掉），
  /// 否则会空转排帧。
  bool _reached(double next, double target, ScrollPosition pos) {
    final double clamped = next.clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if ((clamped - target).abs() < 0.5) return true;
    return (clamped - pos.pixels).abs() <= 0.01;
  }

  static double _pow3(double v) => v * v * v;
}
