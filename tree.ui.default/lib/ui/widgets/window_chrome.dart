import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

/// 窗口外壳（自绘标题栏，用户 2026-12-05）。
///
/// 用户的原始诉求两件事：
/// 1. **上下不切开**：顶部不再是「系统标题栏 + 功能栏」两条色带，功能按钮直接
///    坐在统一的一块底色上；
/// 2. **最顶上那条自定义**：按 macOS 标准画红黄绿三颗窗口键。
///
/// 因此系统标题栏已经在 `windows/runner/win32_window.cpp` 里摘掉（只去掉
/// `WS_CAPTION`，保留 `WS_THICKFRAME` —— 缩放边框、DWM 阴影、圆角、Aero Snap
/// 都还在），红黄绿与拖动由这里的两个 widget 负责：
/// - [WindowTrafficLights]：三颗圆点，坐在活动栏顶部（窗口最左上角）；
/// - [WindowDragArea]：把标题文字区变成拖动区（双击 = 最大化 / 还原）。
///
/// 测试环境（`flutter test`）里没有窗口插件：所有 `windowManager` 调用都吞掉
/// 平台异常——交通灯要能画出来，不能因为"没有窗口"把整棵界面带崩。

/// macOS 标准三色（未聚焦时统一压成中性灰）。
const Color _kCloseRed = Color(0xFFFF5F57);
const Color _kMinimizeYellow = Color(0xFFFEBC2E);
const Color _kZoomGreen = Color(0xFF28C840);
const Color _kInactiveGray = Color(0xFF4A4A4A);

/// 红黄绿三颗窗口键。
///
/// 尺寸（10px 圆点 + 4px 间距）是为了塞进 48px 宽的活动栏：三颗 + 两段间距
/// = 38px，左右各留 5px，正好居中且不挤压活动栏里的图标。
class WindowTrafficLights extends StatefulWidget {
  const WindowTrafficLights({super.key});

  /// 单颗直径（逻辑像素）
  static const double dot = 10;

  /// 两颗之间的间距
  static const double gap = 4;

  /// 整组宽度（给活动栏布局用）
  static const double width = dot * 3 + gap * 2;

  /// 整组高度（活动栏顶部让位用）
  static const double height = 28;

  @override
  State<WindowTrafficLights> createState() => _WindowTrafficLightsState();
}

class _WindowTrafficLightsState extends State<WindowTrafficLights>
    with WindowListener {
  bool _maximized = false;
  bool _hovered = false;
  bool _focused = true;

  @override
  void initState() {
    super.initState();
    try {
      windowManager.addListener(this);
    } catch (_) {
      // 非窗口环境（单测）：没有窗口可监听，三颗键仍然照常绘制。
    }
    _syncMaximized();
  }

  @override
  void dispose() {
    try {
      windowManager.removeListener(this);
    } catch (_) {
      // 同上。
    }
    super.dispose();
  }

  Future<void> _syncMaximized() async {
    try {
      final bool value = await windowManager.isMaximized();
      _apply(() => _maximized = value);
    } catch (_) {
      // 非窗口环境：保持"未最大化"。
    }
  }

  void _apply(VoidCallback change) {
    if (!mounted) return;
    setState(change);
  }

  @override
  void onWindowMaximize() => _apply(() => _maximized = true);

  @override
  void onWindowUnmaximize() => _apply(() => _maximized = false);

  @override
  void onWindowFocus() => _apply(() => _focused = true);

  @override
  void onWindowBlur() => _apply(() => _focused = false);

  Future<void> _close() async {
    try {
      // 走系统的 WM_CLOSE：这样「关闭只隐藏到托盘」的拦截（setPreventClose）
      // 与真退出两条既有路径都按原样生效，不在这里另造一套关窗语义。
      await windowManager.close();
    } catch (_) {
      // 非窗口环境：无窗口可关。
    }
  }

  Future<void> _minimize() async {
    try {
      await windowManager.minimize();
    } catch (_) {}
  }

  Future<void> _toggleZoom() async {
    try {
      if (await windowManager.isMaximized()) {
        await windowManager.unmaximize();
      } else {
        await windowManager.maximize();
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final bool active = _focused;
    return MouseRegion(
      onEnter: (_) => _apply(() => _hovered = true),
      onExit: (_) => _apply(() => _hovered = false),
      child: SizedBox(
        width: WindowTrafficLights.width,
        height: WindowTrafficLights.height,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: <Widget>[
            _dot(
              key: const ValueKey<String>('window-close'),
              color: active ? _kCloseRed : _kInactiveGray,
              symbol: _DotSymbol.close,
              tooltip: '关闭',
              onTap: _close,
            ),
            _dot(
              key: const ValueKey<String>('window-minimize'),
              color: active ? _kMinimizeYellow : _kInactiveGray,
              symbol: _DotSymbol.minimize,
              tooltip: '最小化',
              onTap: _minimize,
            ),
            _dot(
              key: const ValueKey<String>('window-zoom'),
              color: active ? _kZoomGreen : _kInactiveGray,
              symbol: _maximized ? _DotSymbol.restore : _DotSymbol.zoom,
              tooltip: _maximized ? '还原' : '最大化',
              onTap: _toggleZoom,
            ),
          ],
        ),
      ),
    );
  }

  Widget _dot({
    required Key key,
    required Color color,
    required _DotSymbol symbol,
    required String tooltip,
    required Future<void> Function() onTap,
  }) {
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 600),
      child: GestureDetector(
        key: key,
        behavior: HitTestBehavior.opaque,
        onTap: () => onTap(),
        child: Container(
          width: WindowTrafficLights.dot,
          height: WindowTrafficLights.dot,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          // 只在这一组被悬停时才浮出符号（macOS 口径）；未悬停是纯色圆点。
          child: _hovered
              ? CustomPaint(
                  painter: _DotSymbolPainter(symbol),
                )
              : null,
        ),
      ),
    );
  }
}

/// 圆点里的符号（悬停时显示）。
enum _DotSymbol { close, minimize, zoom, restore }

class _DotSymbolPainter extends CustomPainter {
  _DotSymbolPainter(this.symbol);

  final _DotSymbol symbol;

  @override
  void paint(Canvas canvas, Size size) {
    // 深色符号压在三色圆点上：与 macOS 的观感一致（浅底圆点 + 深色笔画）。
    final Paint stroke = Paint()
      ..color = const Color(0x66000000)
      ..strokeWidth = 1.1
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final Paint fill = Paint()..color = const Color(0x66000000);
    final double w = size.width;
    final double h = size.height;
    final double pad = w * 0.28;
    switch (symbol) {
      case _DotSymbol.close:
        canvas.drawLine(Offset(pad, pad), Offset(w - pad, h - pad), stroke);
        canvas.drawLine(Offset(w - pad, pad), Offset(pad, h - pad), stroke);
        break;
      case _DotSymbol.minimize:
        canvas.drawLine(
          Offset(pad, h / 2),
          Offset(w - pad, h / 2),
          stroke,
        );
        break;
      case _DotSymbol.zoom:
        // 两个三角：左上 + 右下（macOS 的"展开"符号）
        final Path left = Path()
          ..moveTo(pad, h / 2)
          ..lineTo(w / 2, pad)
          ..lineTo(w / 2, h / 2)
          ..close();
        final Path right = Path()
          ..moveTo(w - pad, h / 2)
          ..lineTo(w / 2, h - pad)
          ..lineTo(w / 2, h / 2)
          ..close();
        canvas.drawPath(left, fill);
        canvas.drawPath(right, fill);
        break;
      case _DotSymbol.restore:
        final Path a = Path()
          ..moveTo(pad, pad)
          ..lineTo(w / 2, pad)
          ..lineTo(pad, h / 2)
          ..close();
        final Path b = Path()
          ..moveTo(w - pad, h - pad)
          ..lineTo(w / 2, h - pad)
          ..lineTo(w - pad, h / 2)
          ..close();
        canvas.drawPath(a, fill);
        canvas.drawPath(b, fill);
        break;
    }
  }

  @override
  bool shouldRepaint(_DotSymbolPainter oldDelegate) =>
      oldDelegate.symbol != symbol;
}

/// 贯穿窗口的通栏顶栏（用户 2026-12-06）。
///
/// 一条横跨全宽的带子，底色与分隔线一致：最左端是红黄绿窗口键（从活动栏
/// 顶部移上来），中间是当前会话 / 项目名。中间的文字区兼作窗口拖动区
/// （拖 = 移动窗口，双击 = 最大化）。它的存在让三栏上沿有一个统一、明确的
/// "顶"——分隔线因此从顶栏下沿才开始，不再从窗口最顶端一路切到底。
class WindowChromeBar extends StatelessWidget {
  const WindowChromeBar({super.key, required this.title});

  /// 中间显示的标题（当前会话 / 项目名）。
  final String title;

  /// 顶栏高度（与各栏标题行 44 对齐）。
  static const double height = 44;

  /// 左侧红黄绿那块占据的总宽（给右侧对称补偿，让标题真正居中）。
  static const double _leadingWidth = 12 + WindowTrafficLights.width + 8;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Container(
      height: height,
      color: theme.dividerColor,
      child: Row(
        children: <Widget>[
          const Padding(
            padding: EdgeInsets.only(left: 12, right: 8),
            child: WindowTrafficLights(),
          ),
          Expanded(
            child: WindowDragArea(
              child: Center(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: _leadingWidth),
        ],
      ),
    );
  }
}

/// 把一块区域变成"窗口拖动区"：拖 = 移动窗口，双击 = 最大化 / 还原。
///
/// 为什么不用 runner 里的 `WM_NCHITTEST`：Flutter 的内容是独立子窗口，鼠标
/// 消息先被子窗口吃掉，顶层窗口的 hit-test 根本轮不到；所以拖动只能由 Dart
/// 侧发起（`windowManager.startDragging` → `WM_SYSCOMMAND SC_MOVE`），系统
/// 的移动循环与贴边吸附仍然生效。
class WindowDragArea extends StatelessWidget {
  const WindowDragArea({super.key, required this.child, this.onTap});

  final Widget child;

  /// 单击（不是拖、也不是双击）时做什么。
  ///
  /// 需要它是因为手势不能分两层：外面这层的 `onDoubleTap` 会把里层 `InkWell`
  /// 的单击一直压到双击超时才判定，里层单击就永远等不到（2026-12-05 现场：
  /// 点 Agent 名没反应）。所以单击也提到这一层来，与双击共用同一个竞技场。
  final VoidCallback? onTap;

  Future<void> _startDragging() async {
    try {
      await windowManager.startDragging();
    } catch (_) {
      // 非窗口环境：拖不动就当普通区域。
    }
  }

  Future<void> _toggleMaximize() async {
    try {
      if (await windowManager.isMaximized()) {
        await windowManager.unmaximize();
      } else {
        await windowManager.maximize();
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanStart: (_) => _startDragging(),
      onDoubleTap: _toggleMaximize,
      onTap: onTap,
      child: child,
    );
  }
}

/// 窗口四边 / 四角的缩放手势层。
///
/// 背景（用户 2026-12-05：「鼠标移到边界处不变成拉大 / 缩小的那样」）：
/// 自绘标题栏之后客户区铺满整个窗口（见 `windows/runner/win32_window.cpp`），
/// 而 Flutter 的内容是一个**独立子窗口**——它把边框那圈鼠标消息全吃了，
/// 系统收不到 non-client 命中，`WS_THICKFRAME` 的缩放边框等于失效。
///
/// Flutter 做不到 Electron 那种"同一个 HWND 里处理 `WM_NCHITTEST`"，所以只能
/// 在 Dart 侧补一圈薄热区：鼠标进去换成对应方向的缩放光标，按下拖动就
/// `windowManager.startResizing` 交给系统的 `SC_SIZE` 循环——贴边吸附、
/// 最大化 / 还原等语义仍然是系统自己的行为，不在这里另造一套。
///
/// 最大化时窗口没有可拖的边框，热区不装。
class WindowResizeEdge extends StatefulWidget {
  const WindowResizeEdge({super.key, required this.child});

  final Widget child;

  /// 边缘热区厚度（逻辑像素）。与 Windows 自带边框的抓取宽度接近：
  /// 太薄不好点，太厚会盖住内容边缘的按钮。
  static const double thickness = 6;

  @override
  State<WindowResizeEdge> createState() => _WindowResizeEdgeState();
}

class _WindowResizeEdgeState extends State<WindowResizeEdge>
    with WindowListener {
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    try {
      windowManager.addListener(this);
    } catch (_) {
      // 非窗口环境（单测）：没有窗口可监听，热区照常画（但点了也不会缩）。
    }
    _syncMaximized();
  }

  @override
  void dispose() {
    try {
      windowManager.removeListener(this);
    } catch (_) {}
    super.dispose();
  }

  Future<void> _syncMaximized() async {
    try {
      final bool value = await windowManager.isMaximized();
      if (!mounted) return;
      setState(() => _maximized = value);
    } catch (_) {
      // 非窗口环境：保持"未最大化"。
    }
  }

  @override
  void onWindowMaximize() {
    if (mounted) setState(() => _maximized = true);
  }

  @override
  void onWindowUnmaximize() {
    if (mounted) setState(() => _maximized = false);
  }

  Future<void> _begin(ResizeEdge edge) async {
    try {
      await windowManager.startResizing(edge);
    } catch (_) {
      // 非窗口环境：拖不动就当普通区域。
    }
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: <Widget>[
        Positioned.fill(child: widget.child),
        if (!_maximized) ..._handles(),
      ],
    );
  }

  List<Widget> _handles() {
    const double t = WindowResizeEdge.thickness;
    Widget handle(
      ResizeEdge edge,
      MouseCursor cursor, {
      double? left,
      double? top,
      double? right,
      double? bottom,
      double? width,
      double? height,
    }) {
      return Positioned(
        left: left,
        top: top,
        right: right,
        bottom: bottom,
        width: width,
        height: height,
        child: MouseRegion(
          cursor: cursor,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) => _begin(edge),
          ),
        ),
      );
    }

    return <Widget>[
      // 四条边：首尾各让出厚度，四角由下面四个方块独占（避免重叠区抢手势）
      handle(
        ResizeEdge.left,
        SystemMouseCursors.resizeLeftRight,
        left: 0,
        top: t,
        bottom: t,
        width: t,
      ),
      handle(
        ResizeEdge.right,
        SystemMouseCursors.resizeLeftRight,
        right: 0,
        top: t,
        bottom: t,
        width: t,
      ),
      handle(
        ResizeEdge.top,
        SystemMouseCursors.resizeUpDown,
        top: 0,
        left: t,
        right: t,
        height: t,
      ),
      handle(
        ResizeEdge.bottom,
        SystemMouseCursors.resizeUpDown,
        bottom: 0,
        left: t,
        right: t,
        height: t,
      ),
      // 四角
      handle(
        ResizeEdge.topLeft,
        SystemMouseCursors.resizeUpLeftDownRight,
        left: 0,
        top: 0,
        width: t * 2,
        height: t * 2,
      ),
      handle(
        ResizeEdge.topRight,
        SystemMouseCursors.resizeUpRightDownLeft,
        right: 0,
        top: 0,
        width: t * 2,
        height: t * 2,
      ),
      handle(
        ResizeEdge.bottomLeft,
        SystemMouseCursors.resizeUpRightDownLeft,
        left: 0,
        bottom: 0,
        width: t * 2,
        height: t * 2,
      ),
      handle(
        ResizeEdge.bottomRight,
        SystemMouseCursors.resizeUpLeftDownRight,
        right: 0,
        bottom: 0,
        width: t * 2,
        height: t * 2,
      ),
    ];
  }
}
