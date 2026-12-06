import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 展开的折叠组组员区**窗口高度**——「设置 → 外观 → 工具组展开窗口」里的那个数
/// （用户 2026-12-06：「查看改成滑动窗口（固定高度，高度可在设置页外观中配置）」）。
///
/// 口径只有一个：展开一组工具/思考之后，组员不再按「展开更多（20/22）」一页页
/// 往下摊，而是落在一块**固定高度**的窗口里，窗口内自己滚（详见
/// [ui/widgets/message_list.dart](widgets/message_list.dart) 的
/// `_RunMemberWindow`）：
/// - 组员总高比窗口矮 ⇒ 窗口缩到内容高（几行的小组不会留一块空白）；
/// - 组员总高比窗口高 ⇒ 窗口停在 [height]，里面滚。
///
/// 与 [ScrollDampingService] / [RailStyleService] 同形态：单例 + shared_preferences +
/// `ChangeNotifier`，拖滑杆即时生效（窗口高度每帧现读）。
class RunWindowService extends ChangeNotifier {
  RunWindowService._();

  /// 全局单例（与 TextScaleService / FontService / ScrollDampingService 同形态）
  static final RunWindowService instance = RunWindowService._();

  /// shared_preferences 存储键（跨版本用户数据契约，别改名）
  static const String key = 'ui_run_window_height';

  /// 允许区间（含，单位逻辑像素）
  static const double minHeight = 200;
  static const double maxHeight = 800;

  /// 滑条步进（设置页给 200 / 220 / … / 800 共 31 档）
  static const double step = 20;

  /// 出厂高度：约 13 行工具行（400 / 30），一屏里既看得清一组、又不至于吃掉
  /// 整个中栏（用户 2026-12-06 拍板）
  static const double defaultHeight = 400;

  double _height = defaultHeight;

  /// 当前窗口高度（逻辑像素）
  double get height => _height;

  /// 启动时装载（区间外 / 非步进的值一律夹回并归到最近档，绝不抛）
  Future<void> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    _height = _normalize(prefs.getDouble(key) ?? defaultHeight);
    notifyListeners();
  }

  /// 设置并持久化（滑杆拖动会高频调用：先更新内存 + 通知，再异步写盘）
  void setHeight(double value) {
    final double next = _normalize(value);
    if (_height == next) return;
    _height = next;
    notifyListeners();
    _persist(next);
  }

  /// 夹进区间并归到最近的步进档（410 → 400，425 → 420）
  static double _normalize(double value) {
    final double clamped = value.clamp(minHeight, maxHeight).toDouble();
    final double snapped = (clamped / step).round() * step;
    return snapped.clamp(minHeight, maxHeight).toDouble();
  }

  Future<void> _persist(double value) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(key, value);
  }
}
