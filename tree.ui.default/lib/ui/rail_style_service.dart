import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 时间线**结构线的线宽**——「设置 → 外观 → 时间线连接线」里的两个数
/// （用户 2026-12-06：「分级线和连接轨太细太暗了」→「所有连接轨和分级线用同一个
/// 宽度常数，常数放设置的外观」→「分级线太粗了，两个改成分开设置」）。
///
/// 两根线各有一个宽度，**分开调**：
/// - **连接轨**（[TimelineSpine]）：相邻时间线行之间、穿过行间留白那条竖线；
///   `spineWidth`，出厂 1.5——1 逻辑像素在缩放过的 Windows 屏上会被抗锯齿打薄成
///   "半透明一根"（看起来就是"太细太暗"），1.5 在 100% 缩放下是"一实一虚"，
///   125% / 150% 下正好落成 2~3 个物理像素的实线；
/// - **分级线**（[TimelineIndent]）：折叠组组员 / 系统提示子块 / 提问块的左侧竖线；
///   `indentWidth`，出厂 1.0——它离正文更近、又是一整块区域的左边框，同宽会显得
///   比连接轨粗一档（用户 2026-12-06：「分级线太粗了」），所以默认回到细的一档。
///
/// 两根线的可调区间与步进相同（[minWidth]~[maxWidth]，步进 [step]），所以设置页
/// 给的是两个同款滑杆，只是各管一根线。
///
/// 与 [ScrollDampingService] / [TextScaleService] 同形态：单例 + shared_preferences +
/// `ChangeNotifier`，改完即时生效（画线的地方每帧读这个值，不用重启）。
class RailStyleService extends ChangeNotifier {
  RailStyleService._();

  /// 全局单例（与 TextScaleService / FontService / ScrollDampingService 同形态）
  static final RailStyleService instance = RailStyleService._();

  /// 连接轨宽度在 shared_preferences 里的键
  ///
  /// 沿用拆分前的旧键（那时两根线共用一个值）：老用户存下的宽度直接成为连接轨的
  /// 宽度，不丢设置——这是跨版本用户数据契约，别改名。
  static const String spineKey = 'ui_rail_width';

  /// 分级线宽度在 shared_preferences 里的键（拆分后新增）
  static const String indentKey = 'ui_rail_indent_width';

  /// 允许区间（含，两根线共用）
  static const double minWidth = 1;
  static const double maxWidth = 3;

  /// 滑条步进（设置页给 1 / 1.5 / 2 / 2.5 / 3 五档）
  static const double step = 0.5;

  /// 连接轨出厂宽度：见类注释（1px 会被打薄，1.5 才读得出来）
  static const double defaultSpineWidth = 1.5;

  /// 分级线出厂宽度：1（用户 2026-12-06「分级线太粗了，两个改成分开设置」）
  static const double defaultIndentWidth = 1;

  double _spineWidth = defaultSpineWidth;
  double _indentWidth = defaultIndentWidth;

  /// 连接轨宽度（相邻时间线行之间的竖线）
  double get spineWidth => _spineWidth;

  /// 分级线宽度（展开组员 / 系统提示 / 提问块的左侧竖线）
  double get indentWidth => _indentWidth;

  /// 启动时装载（区间外 / 非步进的值一律夹回并归到最近档，绝不抛）
  ///
  /// 两个值各自独立：存量里没有分级线（老版本只存过一个宽度）就取它的出厂值。
  Future<void> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    _spineWidth = _normalize(prefs.getDouble(spineKey) ?? defaultSpineWidth);
    _indentWidth = _normalize(prefs.getDouble(indentKey) ?? defaultIndentWidth);
    notifyListeners();
  }

  /// 设置连接轨宽度并持久化（滑杆拖动会高频调用：先更新内存 + 通知，再异步写盘）
  void setSpineWidth(double value) {
    final double next = _normalize(value);
    if (_spineWidth == next) return;
    _spineWidth = next;
    notifyListeners();
    _persist(spineKey, next);
  }

  /// 设置分级线宽度并持久化（同上）
  void setIndentWidth(double value) {
    final double next = _normalize(value);
    if (_indentWidth == next) return;
    _indentWidth = next;
    notifyListeners();
    _persist(indentKey, next);
  }

  /// 夹进区间并归到最近的步进档（1.2 → 1.0，1.4 → 1.5）
  static double _normalize(double value) {
    final double clamped = value.clamp(minWidth, maxWidth).toDouble();
    final double snapped = (clamped / step).round() * step;
    return snapped.clamp(minWidth, maxWidth).toDouble();
  }

  Future<void> _persist(String key, double value) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(key, value);
  }
}
