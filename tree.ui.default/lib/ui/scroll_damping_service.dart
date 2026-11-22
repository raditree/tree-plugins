import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 消息列表的滚动阻尼（用户 2026-11-22：「滚动给的阻尼不够，设置页增加滚动阻尼设置」）。
///
/// 口径只有一个：**鼠标滚轮/触控板每一格的位移乘以这个系数**。
/// - 1.0 = 不衰减（旧行为）；
/// - 越小 = 阻尼越强（每格走得越少、越好停在想停的位置）；
/// - 出厂默认 0.8：默认就比旧行为稳一点。
///
/// 只作用于消息列表（[MessageList] 的滚动位置），不影响右侧滑条拖动、
/// 文件树、终端等其它滚动区域。
class ScrollDampingService extends ChangeNotifier {
  ScrollDampingService._();

  /// 全局单例（与 TextScaleService / FontService 同形态）
  static final ScrollDampingService instance = ScrollDampingService._();

  /// shared_preferences 存储键（跨版本用户数据契约，别改名）
  static const String key = 'ui_scroll_damping';

  /// 允许区间（含）
  static const double minFactor = 0.3;
  static const double maxFactor = 1.5;

  /// 出厂默认
  static const double defaultFactor = 0.8;

  double _factor = defaultFactor;

  /// 当前滚动系数（1.0 = 不衰减）
  double get factor => _factor;

  /// 启动时装载（认出区间外的值一律夹回来，绝不抛）
  Future<void> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final double? value = prefs.getDouble(key);
    _factor = (value ?? defaultFactor).clamp(minFactor, maxFactor).toDouble();
    notifyListeners();
  }

  /// 设置并持久化（滑杆拖动会高频调用：先更新内存 + 通知，再异步写盘）
  void setFactor(double value) {
    final double next = value.clamp(minFactor, maxFactor).toDouble();
    if (_factor == next) return;
    _factor = next;
    notifyListeners();
    _persist(next);
  }

  Future<void> _persist(double value) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(key, value);
  }
}
