import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import 'app_state.dart';
import 'config_window.dart';
import 'shell_controller.dart';
import 'tree_mark.dart';

/// 应用根：**一颗球 + 一块面板**。
///
/// 布局口径（2026-11-28）：
/// * 球永远画在窗口的**右下角**（`ShellController` 的不变式），所以两种形态
///   下它的屏幕位置完全一样 —— 展开时面板向左上长，球就叠在面板右下角，
///   **不会被页面遮掉**；点它即可收起（点同一个地方展开 / 收起）。
/// * 面板没有球形态时的"空窗"：面板未展开时 `SizedBox.shrink()` 占位，球
///   的 element 位置不变（呼吸动画不会被重启）。
///
/// 视觉口径（2026-11-26 Tree 品牌化）：这是 **Tree 的插件**，主色是品牌绿；
/// 悬浮球是一颗深色"夜玻璃"圆珠，球心是 RaddiTree 品牌标（[TreeMark]）；
/// 飞书蓝只保留给"飞书链路"状态点。
///
/// 2026-11-28 用户口径订正：**去掉球外围那圈扩散的绿光晕**（呼吸光环的
/// `boxShadow`）—— 它在深色桌面上糊成一片；工作状态改由角标数字 + 品牌标
/// 中心节点表达。同时球的内部按 56×56 定尺寸，窗口再怎么被系统改，圆珠也
/// 不会拉成矩形、角标与状态点也不会飞到窗口角上。
class FloatingBallApp extends StatelessWidget {
  const FloatingBallApp({
    super.key,
    required this.state,
    required this.shell,
  });

  final AppState state;
  final ShellController shell;

  /// 强调色：Tree 品牌绿（raditree logo 主环中段亮度）。
  static const Color kAccent = Color(0xFF00D06C);

  /// 飞书品牌蓝：只用于"飞书在线"这类链路状态，不做全局主题色。
  static const Color kFeishuBlue = Color(0xFF3370FF);

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = ColorScheme.fromSeed(
      seedColor: kAccent,
      brightness: Brightness.light,
    );
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Tree 飞书远程控制',
      theme: ThemeData(
        colorScheme: scheme,
        useMaterial3: true,
        // 面板里到处是 8~12px 的小圆角：统一成 12/16 两档，观感更"整"。
        cardTheme: CardThemeData(
          elevation: 0,
          margin: EdgeInsets.zero,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: scheme.outlineVariant),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          isDense: true,
          filled: true,
          fillColor: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 12,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: scheme.outlineVariant),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: scheme.outlineVariant),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: scheme.primary, width: 1.4),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
            side: BorderSide(color: scheme.outlineVariant),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          ),
        ),
        dividerTheme: DividerThemeData(
          color: scheme.outlineVariant,
          thickness: 1,
          space: 1,
        ),
        textTheme: const TextTheme(
          titleMedium: TextStyle(fontWeight: FontWeight.w600, letterSpacing: 0.1),
          titleSmall: TextStyle(fontWeight: FontWeight.w600, letterSpacing: 0.1),
          bodySmall: TextStyle(height: 1.5),
        ),
      ),
      home: Scaffold(
        backgroundColor: Colors.transparent,
        body: AnimatedBuilder(
          animation: shell,
          builder: (BuildContext context, _) => Stack(
            children: <Widget>[
              // 面板占满窗口；未展开时留一个空位（保持球的 element 位置稳定）。
              Positioned.fill(
                child: shell.isConfig
                    ? ConfigWindow(state: state, shell: shell)
                    : const SizedBox.shrink(),
              ),
              // 球：窗口右下角，两种形态同一个屏幕位置，永远盖在最上层。
              Positioned(
                right: 0,
                bottom: 0,
                width: ShellController.ballSize.width,
                height: ShellController.ballSize.height,
                child: FloatingBall(shell: shell, state: state),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 悬浮球：深色玻璃珠 + Tree 品牌标 + 状态点 / 轮次角标。
///
/// * 单击 [ShellController.toggle]：展开面板 / 收起面板（同一颗球，两个方向）。
/// * 拖动走系统窗口拖动（HTCAPTION），球跟着窗口走，所以拖完球要重新校准
///   （`ShellController` 在每次切换时按窗口右下角自校准，不依赖拖动事件）。
///
/// **不用** `window_manager` 的 `DragToMoveArea`：它顺手挂了
/// `onDoubleTap → maximize()`，连点两下球就会把窗口放大 —— 这正是球被拉成
/// 一个矩形、红色角标和绿色状态点飞到窗口边角上的原因。
class FloatingBall extends StatefulWidget {
  const FloatingBall({super.key, required this.shell, required this.state});

  final ShellController shell;
  final AppState state;

  @override
  State<FloatingBall> createState() => _FloatingBallState();
}

class _FloatingBallState extends State<FloatingBall>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );

  bool _hovering = false;

  @override
  void initState() {
    super.initState();
    // 工作中才呼吸：这个动画只表达"后台有活"，空闲时不打扰。
    widget.state.remote?.addListener(_syncPulse);
    _syncPulse();
  }

  @override
  void dispose() {
    widget.state.remote?.removeListener(_syncPulse);
    _pulse.dispose();
    super.dispose();
  }

  void _syncPulse() {
    final bool busy = (widget.state.remote?.activeCount ?? 0) > 0;
    if (busy && !_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    } else if (!busy && _pulse.isAnimating) {
      _pulse
        ..stop()
        ..value = 0;
    }
    if (mounted) setState(() {});
  }

  /// 按下点（窗口内坐标）与"这一下已经被判定为拖动"的标记。
  ///
  /// 为什么不用 `GestureDetector` 的 `onTap` + `onPanStart`：鼠标是**精确指针**，
  /// Flutter 的起拖阈值只有 1px —— 手一抖 2px，pan 就把 tap 从手势竞技场里挤掉：
  /// 于是"点一下"既没开也没关，还顺手把窗口拖歪几像素（现场就是"每开/关一次
  /// 球往右挪一点"）。这里改成自己判：位移 < [_dragSlop] 一律当点击，超过才交给
  /// 系统去拖窗口。
  Offset? _downAt;
  bool _dragging = false;

  static const double _dragSlop = 6;

  void _onPointerDown(PointerDownEvent event) {
    _downAt = event.position;
    _dragging = false;
  }

  void _onPointerMove(PointerMoveEvent event) {
    final Offset? down = _downAt;
    if (down == null || _dragging) return;
    // 起拖前窗口没动过，比较的就是真实位移。
    if ((event.position - down).distance < _dragSlop) return;
    _dragging = true;
    unawaited(windowManager.startDragging());
  }

  void _onPointerUp(PointerUpEvent event) {
    final bool dragged = _dragging;
    _downAt = null;
    if (dragged) return;
    unawaited(widget.shell.toggle());
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool expanded = widget.shell.isConfig;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _onPointerDown,
        onPointerMove: _onPointerMove,
        onPointerUp: _onPointerUp,
        onPointerCancel: (_) {
          _downAt = null;
          _dragging = false;
        },
        child: Semantics(
          button: true,
          label: expanded ? '收起飞书配置窗' : '展开飞书配置窗',
          onTap: () => unawaited(widget.shell.toggle()),
          child: SizedBox(
            // 定尺寸：窗口无论被谁改大，圆珠也只在右下角这个 56×56 里画。
            width: ShellController.ballSize.width,
            height: ShellController.ballSize.height,
            child: AnimatedBuilder(
              animation: _pulse,
              builder: (BuildContext context, _) {
                final bool busy = (widget.state.remote?.activeCount ?? 0) > 0;
                return Stack(
                  alignment: Alignment.center,
                  clipBehavior: Clip.none,
                  children: <Widget>[
                    // 球体：深色"夜玻璃"——近黑绿底 + 一圈发丝绿边 + 顶部微光。
                    // 玻璃珠外面**不再画扩散光晕**（旧版 boxShadow 会在桌面上糊
                    // 成一团绿雾）；保留的只有球内的一点点体积感。
                    // 尺寸写死 48（56 减去 4 的边距）：不受父级约束影响，圆珠
                    // 永远不会被父窗口尺寸拉成椭圆 / 矩形。
                    Center(
                      child: Container(
                        width: ShellController.ballSize.width - 8,
                        height: ShellController.ballSize.height - 8,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: const RadialGradient(
                            center: Alignment(-0.3, -0.5),
                            radius: 1.1,
                            colors: <Color>[
                              Color(0xFF0C1D12),
                              Color(0xFF010302),
                            ],
                          ),
                          border: Border.all(
                            color: const Color(0xFF00E67C).withValues(
                              alpha: _hovering ? 0.85 : 0.42,
                            ),
                            width: 1,
                          ),
                          boxShadow: <BoxShadow>[
                            // 贴着球缘的一圈硬阴影（不是大扩散）：只把球从浅色
                            // 桌面上"切"出来。
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.42),
                              blurRadius: 6,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Stack(
                          alignment: Alignment.center,
                          children: <Widget>[
                            // 顶部微光：很淡的一条弧面反光，压住"死黑"。
                            Positioned(
                              top: 5,
                              child: Container(
                                width: 22,
                                height: 9,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(20),
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: <Color>[
                                      Colors.white.withValues(
                                        alpha: _hovering ? 0.12 : 0.07,
                                      ),
                                      Colors.white.withValues(alpha: 0),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            // 球心：RaddiTree 品牌标，工作时中心节点随呼吸点亮。
                            TreeMark(
                              size: 32,
                              glow: busy ? _pulse.value : 0,
                            ),
                          ],
                        ),
                      ),
                    ),
                    // 连接状态点（**贴着球缘**的右下）：绿=核心在、琥珀=断开；
                    // 深色描边把它从球边上"切"出来，任何背景都读得出来。
                    Positioned(
                      right: 5,
                      bottom: 5,
                      child: ListenableBuilder(
                        listenable: widget.state.ws,
                        builder: (BuildContext context, _) => Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: widget.state.ws.connected
                                ? const Color(0xFF34C759)
                                : const Color(0xFFFFC53D),
                            border: Border.all(
                              color: const Color(0xFF010302),
                              width: 2,
                            ),
                          ),
                        ),
                      ),
                    ),
                    // 进行中的轮次数（>0 才出现）：贴在球的上右缘。
                    if (busy)
                      Positioned(
                        right: 3,
                        top: 3,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.error,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: const Color(0xFF010302),
                              width: 1.5,
                            ),
                          ),
                          child: Text(
                            '${widget.state.remote!.activeCount}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 9,
                              height: 1.3,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

