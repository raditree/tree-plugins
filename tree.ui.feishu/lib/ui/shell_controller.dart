import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:window_manager/window_manager.dart';

/// 外壳形态：悬浮球 ↔ 配置窗。
enum ShellMode { ball, config }

/// 悬浮球与配置窗的尺寸 / 位置切换。
///
/// **右下角锚定**：两种形态共用同一个右下角，展开时向左上生长、收起时缩回。
/// 这样不依赖屏幕尺寸查询（window_manager 不提供），球永远贴着用户最初放的位置。
class ShellController extends ChangeNotifier {
  ShellController({this.applyWindow = true});

  /// 测试里设 false：只算几何，不真的动窗口。
  final bool applyWindow;

  static const Size ballSize = Size(56, 56);

  /// 展开尺寸：比旧版宽 20 / 高 40 —— 胶囊导航（92px）与卡片留白都要地方，
  /// 420×560 在 125% 缩放下内容会挤。
  static const Size configSize = Size(440, 600);

  ShellMode _mode = ShellMode.ball;
  ShellMode get mode => _mode;

  /// 展开后的窗口矩形（保持当前右下角）。
  static Rect expandedBounds(Rect current) => Rect.fromLTWH(
    current.right - configSize.width,
    current.bottom - configSize.height,
    configSize.width,
    configSize.height,
  );

  /// 收起后的窗口矩形（保持当前右下角）。
  static Rect collapsedBounds(Rect current) => Rect.fromLTWH(
    current.right - ballSize.width,
    current.bottom - ballSize.height,
    ballSize.width,
    ballSize.height,
  );

  Future<void> expand() async {
    if (_mode == ShellMode.config) return;
    _mode = ShellMode.config;
    notifyListeners();
    if (!applyWindow) return;
    final Rect current = await windowManager.getBounds();
    await windowManager.setBounds(expandedBounds(current));
    await windowManager.show();
    await windowManager.focus();
  }

  Future<void> collapse() async {
    if (_mode == ShellMode.ball) return;
    _mode = ShellMode.ball;
    notifyListeners();
    if (!applyWindow) return;
    final Rect current = await windowManager.getBounds();
    await windowManager.setBounds(collapsedBounds(current));
  }

  Future<void> toggle() =>
      _mode == ShellMode.ball ? expand() : collapse();
}
