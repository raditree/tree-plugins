import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:window_manager/window_manager.dart';

/// 外壳形态：悬浮球 ↔ 配置窗。
enum ShellMode { ball, config }

/// 悬浮球 / 配置窗的窗口几何与切换。
///
/// **一条不变式**（这是修"球会跑"那条 bug 的地基）：
/// 悬浮球的屏幕矩形 = **窗口右下角那颗 56×56 的方块**，两种形态都一样。
/// 球在小窗里就贴着右下角；展开时配置窗就地**向左上**长出来，球仍然画在
/// 配置窗的右下角（像一颗叠在面板上的 FAB），所以展开/收起**根本不需要
/// 移动球**，球的位置也就无从漂移。
///
/// 由此还有一条纪律：定位一律**从球的右下角算窗口**，绝不反过来"读配置窗的
/// 位置去改球"。旧实现每次切换都 `getBounds()` 再按"当前右下角"重算一遍，
/// 一旦窗口被系统改过——双击触发过 `maximize()`、拖动球走了 OS 的
/// HTCAPTION 拖动、贴边被系统收拢——球就被带到新位置并固化下来，表现就是
/// "关掉页面后悬浮球位置变了"。
class ShellController extends ChangeNotifier {
  ShellController({this.applyWindow = true});

  /// 测试里设 false：只算几何，不真的动窗口。
  final bool applyWindow;

  /// 悬浮球边长（逻辑像素）。
  static const Size ballSize = Size(56, 56);

  /// 展开尺寸：比旧版宽 20 / 高 40 —— 胶囊导航（92px）与卡片留白都要地方，
  /// 420×560 在 125% 缩放下内容会挤。
  static const Size configSize = Size(440, 600);

  /// 配置窗与屏幕上/左边沿的最小留白（屏幕放不下时先缩窗口，别顶出屏幕）。
  static const double edgeGap = 8;

  /// 再挤也至少留这么大：小于这个尺寸面板已经不能用，但也不退化成 0。
  static const Size minConfigSize = Size(300, 320);

  ShellMode _mode = ShellMode.ball;
  ShellMode get mode => _mode;
  bool get isConfig => _mode == ShellMode.config;

  /// 球的屏幕矩形（= 球形态下窗口的矩形 = 两种形态下窗口的右下角）。
  Rect _ballRect = Rect.zero;
  Rect get ballRect => _ballRect;

  /// 屏幕逻辑尺寸：用来把配置窗收进屏幕。null = 未知（不夹取）。
  Size? screen;

  /// 切换进行中：挡住连点（第二次点击不再叠一次 setBounds）。
  bool _switching = false;

  /// 按"球在右下角"算展开后的窗口矩形；屏幕放不下就往小里收，但不越过左上角。
  static Rect configRectFor(Rect ball, Size? screen) {
    double width = configSize.width;
    double height = configSize.height;
    if (screen != null) {
      final double roomW = ball.right - edgeGap;
      final double roomH = ball.bottom - edgeGap;
      width = math.min(width, math.max(minConfigSize.width, roomW));
      height = math.min(height, math.max(minConfigSize.height, roomH));
    }
    return Rect.fromLTWH(
      ball.right - width,
      ball.bottom - height,
      width,
      height,
    );
  }

  /// 当前的展开矩形（读球的位置，不读窗口）。
  Rect get configRect => configRectFor(_ballRect, screen);

  /// 把球夹在屏幕内（屏幕尺寸未知时原样返回）。
  Rect clampBall(Rect ball) {
    final Size? size = screen;
    if (size == null) return ball;
    final double maxX = math.max(0, size.width - ball.width);
    final double maxY = math.max(0, size.height - ball.height);
    return Rect.fromLTWH(
      ball.left.clamp(0.0, maxX),
      ball.top.clamp(0.0, maxY),
      ball.width,
      ball.height,
    );
  }

  /// 按"窗口右下角就是球"校准球位置。
  ///
  /// 两种形态都成立：球形态下窗口本身就是球；展开态下球画在窗口右下角。
  /// 所以拖动窗口（拖球 / 拖标题栏）之后调它一次，球的位置就跟上了。
  void syncBallFromWindow(Rect window) {
    _ballRect = Rect.fromLTWH(
      window.right - ballSize.width,
      window.bottom - ballSize.height,
      ballSize.width,
      ballSize.height,
    );
  }

  /// 启动时认下现成的窗口位置（原生启动器已经把它放到工作区右下角）。
  ///
  /// 顺手做一次**自愈**：万一启动位置真的落在屏幕外（DPI 换算、多屏、系统改了
  /// 缩放都可能），把球夹回屏幕内 —— 现场那条"找不到悬浮球"就是这么丢的。
  Future<void> attach() async {
    if (!applyWindow) return;
    syncBallFromWindow(await windowManager.getBounds());
    final Rect clamped = clampBall(_ballRect);
    if (clamped == _ballRect) return;
    _ballRect = clamped;
    await _applyWindowBounds(clamped);
  }

  Future<Rect> _windowBoundsOrBall() async {
    if (!applyWindow) return _ballRect;
    final Rect window = await windowManager.getBounds();
    syncBallFromWindow(window);
    return _ballRect;
  }

  /// 把窗口摆成 [target]，并保证**右下角**落在 target 的右下角。
  ///
  /// 最后一步是自愈：系统未必肯给这么大（Windows 的"最小跟踪尺寸"给宽度一个
  /// 下限，且它是**保左上角、往右下长**），那右下角就会一轮一轮往右漂——现场
  /// "每开/关一次球就往右挪"正是这么来的。设完读回真实矩形，右/下不齐就把
  /// 左上角回推一次；球按窗口右下角画，位置照样对。
  Future<void> _applyWindowBounds(Rect target) async {
    await windowManager.setBounds(target);
    final Rect actual = await windowManager.getBounds();
    if ((actual.right - target.right).abs() < 0.5 &&
        (actual.bottom - target.bottom).abs() < 0.5) {
      // 位置已经对了，只补一次置顶（改几何时 z 序/置顶状态在个别环境会被刷掉，
      // 球一旦掉到普通窗口下面，用户看到的就是"球不见了"）。
      await windowManager.setAlwaysOnTop(true);
      return;
    }
    await windowManager.setBounds(
      Rect.fromLTWH(
        target.right - actual.width,
        target.bottom - actual.height,
        actual.width,
        actual.height,
      ),
    );
    await windowManager.setAlwaysOnTop(true);
  }

  /// 展开：球不动，窗口按球的右下角向左上长大。
  Future<void> expand() async {
    if (_mode == ShellMode.config || _switching) return;
    _switching = true;
    try {
      if (applyWindow) {
        final Rect ball = await _windowBoundsOrBall();
        // 先改窗口尺寸，再切界面：面板不会先被挤进 56×56 那一帧里。
        await _applyWindowBounds(configRectFor(ball, screen));
        await windowManager.show();
        await windowManager.focus();
      }
      _mode = ShellMode.config;
      notifyListeners();
    } finally {
      _switching = false;
    }
  }

  /// 收起：窗口缩回的矩形就是球的矩形（右下角对齐），球一步都不挪。
  Future<void> collapse() async {
    if (_mode == ShellMode.ball || _switching) return;
    _switching = true;
    try {
      final Rect ball = await _windowBoundsOrBall();
      _mode = ShellMode.ball;
      notifyListeners();
      if (applyWindow) await _applyWindowBounds(ball);
    } finally {
      _switching = false;
    }
  }

  /// 点悬浮球：展开 ↔ 收起（同一个入口，两态都能用球关掉页面）。
  Future<void> toggle() => _mode == ShellMode.ball ? expand() : collapse();
}
