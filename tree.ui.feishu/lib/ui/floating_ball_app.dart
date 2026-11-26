import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import 'app_state.dart';
import 'config_window.dart';
import 'shell_controller.dart';
import 'tree_mark.dart';

/// 应用根：按 [ShellMode] 在悬浮球与配置窗之间切换。
///
/// 视觉口径（2026-11-26 Tree 品牌化）：这是 **Tree 的插件**，主色换成品牌绿，
/// 悬浮球是一颗深色"夜玻璃"圆珠，球心是 RaddiTree 品牌标（[TreeMark]）；
/// 飞书蓝只保留给"飞书链路"状态点，不再当全局强调色。配置窗沿用同一套
/// 圆角/细分隔线语汇。两者都**不越出窗口边界**画阴影（悬浮球窗口只有
/// 56×56，越界的阴影会被裁掉，所以光晕画在容器内部）。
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
          builder: (BuildContext context, _) => shell.mode == ShellMode.ball
              ? FloatingBall(shell: shell, state: state)
              : ConfigWindow(state: state, shell: shell),
        ),
      ),
    );
  }
}

/// 悬浮球：深色玻璃珠 + Tree 品牌标 + 状态光环；悬停放大、工作中呼吸。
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

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return DragToMoveArea(
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.shell.expand,
          child: Semantics(
            button: true,
            label: 'Tree 飞书远程控制悬浮球，点击展开配置',
            child: AnimatedScale(
              scale: _hovering ? 1.06 : 1,
              duration: const Duration(milliseconds: 140),
              curve: Curves.easeOut,
              child: AnimatedBuilder(
                animation: _pulse,
                builder: (BuildContext context, _) {
                  final bool busy = (widget.state.remote?.activeCount ?? 0) > 0;
                  final double glow = 0.10 + 0.20 * _pulse.value;
                  return Stack(
                    alignment: Alignment.center,
                    children: <Widget>[
                      // 呼吸光环（画在窗口内部，不会被裁）：品牌绿辉光。
                      Container(
                        margin: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          boxShadow: <BoxShadow>[
                            BoxShadow(
                              color: FloatingBallApp.kAccent.withValues(
                                alpha: glow,
                              ),
                              blurRadius: 10 + 6 * _pulse.value,
                              spreadRadius: 1,
                            ),
                          ],
                        ),
                      ),
                      // 球体：深色"夜玻璃"——近黑绿底 + 一圈发丝绿边 + 顶部微光。
                      Container(
                        margin: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: const RadialGradient(
                            center: Alignment(-0.3, -0.5),
                            radius: 1.1,
                            colors: <Color>[Color(0xFF0C1D12), Color(0xFF010302)],
                          ),
                          border: Border.all(
                            color: const Color(0xFF00E67C).withValues(alpha: 0.5),
                            width: 1,
                          ),
                          boxShadow: <BoxShadow>[
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.35),
                              blurRadius: 8,
                              offset: const Offset(0, 3),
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
                                width: 24,
                                height: 10,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(20),
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: <Color>[
                                      Colors.white.withValues(alpha: 0.07),
                                      Colors.white.withValues(alpha: 0),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            // 球心：RaddiTree 品牌标，工作时中心节点随呼吸点亮。
                            TreeMark(
                              size: 34,
                              glow: busy ? _pulse.value : 0,
                            ),
                          ],
                        ),
                      ),
                      // 连接状态点（右下）：绿=核心在、琥珀=断开；深色描边
                      // 把它从球边上"切"出来，任何背景都读得出来。
                      Positioned(
                        right: 4,
                        bottom: 4,
                        child: ListenableBuilder(
                          listenable: widget.state.ws,
                          builder: (BuildContext context, _) => Container(
                            width: 11,
                            height: 11,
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
                      // 进行中的轮次数（>0 才出现）。
                      if (busy)
                        Positioned(
                          right: 2,
                          top: 2,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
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
      ),
    );
  }
}
