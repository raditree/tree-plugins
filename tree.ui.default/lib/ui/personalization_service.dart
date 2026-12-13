import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 「个性化」偏好——设置页新增分类 [个性化] 背后那一份本地偏好
/// （用户 2026-12-13：「设置页增加「个性化」tab，首批包含五个开关」）。
///
/// 口径先对齐一次，因为它决定了主页面怎么接线：
///
/// **「右侧」= 左栏的右侧（中栏 + 右栏）**。用户原话：「右侧是指左栏右侧（即包含中栏）」。
/// 所以两个「自动拉大」一个作用在**中栏**、一个作用在**右栏**，而「闲时自动折叠左栏」
/// 的触发面是**这两者任一被拉大**。
///
/// 五个开关（出厂值按用户 2026-12-13 拍板：**五个默认全开**）：
/// 1. [fileWidenEnabled] 文件查看自动拉大右栏：右侧停「文件」窗且焦点在文件窗内部时，
///    把右栏拉到 [fileWidenRatio] × 窗口宽度（出厂 0.6）；
/// 2. [centerWidenEnabled] 中栏自动拉大：焦点落在中栏内任意位置时，把中栏拉到
///    [centerWidenRatio] × 窗口宽度（出厂 0.66）；
/// 3. [collapseLeftWhenIdle] 闲时自动折叠左栏：右侧（中栏 / 右栏）被拉大时顺手把左栏
///    收成窄条。**启动那一刻不算闲时**（首帧不折叠），且**中栏或右栏已折叠时不折叠**
///    （用户 2026-12-13 追加的两条判据，见主页面 `_maybeCollapseLeftWhenIdle`）；
/// 4. [autostartEnabled] 开机自启动：真源是 **Windows 注册表 Run 键里有没这一条**
///    （见 [io/autostart_service.dart]），本类只记住"用户表达过的意愿"；
/// 5. [collapseRightOnStart] 启动默认折叠右栏。
///
/// **拉大之后不自动缩回**（用户 2026-12-13 拍板 D2）：「只放宽不缩窄」，保持到用户
/// 亲手拖分隔条为止——来回缩会抖，而且用户刚放宽就自己缩回去等于没生效。
///
/// 与 [RunWindowService] / [RailStyleService] 同形态：单例 + shared_preferences +
/// `ChangeNotifier`，改完即时生效（主页面每帧现读这些值）。
class PersonalizationSettings extends ChangeNotifier {
  PersonalizationSettings._();

  /// 全局单例（与 ThemeService / RunWindowService 同形态）
  static final PersonalizationSettings instance = PersonalizationSettings._();

  // ── shared_preferences 键（跨版本用户数据契约，别改名） ──

  /// 文件查看自动拉大右栏（开关）
  static const String keyFileWiden = 'ui_personalize_file_widen';

  /// 文件查看拉大后的右栏宽度占比
  static const String keyFileWidenRatio = 'ui_personalize_file_widen_ratio';

  /// 中栏自动拉大（开关）
  static const String keyCenterWiden = 'ui_personalize_center_widen';

  /// 中栏拉大后的宽度占比
  static const String keyCenterWidenRatio = 'ui_personalize_center_widen_ratio';

  /// 闲时自动折叠左栏（开关）
  static const String keyCollapseLeftWhenIdle =
      'ui_personalize_collapse_left_idle';

  /// 开机自启动（**意愿**；真实状态问注册表）
  static const String keyAutostart = 'ui_personalize_autostart';

  /// 启动默认折叠右栏（开关）
  static const String keyCollapseRightOnStart =
      'ui_personalize_collapse_right_on_start';

  // ── 两个比值 ──

  /// 允许区间（含）：**3~9 折**（用户 2026-12-13 拍板）。
  ///
  /// 下限 0.30：再小就跟"没拉大"没区别；上限 0.90：再大另一侧就只剩一条缝，
  /// 而布局预算（中栏保底 360 / 左栏下限 200）本来也会把它夹回来——上下限只是
  /// 让**输入框**有个可读的合法区间，真正的夹取仍由布局预算兜底。
  static const double minRatio = 0.30;
  static const double maxRatio = 0.90;

  /// 输入精度：两位小数（0.60 / 0.66 这种口径）
  static const int ratioDecimals = 2;

  /// 文件窗拉大右栏的出厂占比（用户 2026-12-13 指定 0.6）
  static const double defaultFileWidenRatio = 0.60;

  /// 中栏拉大的出厂占比（用户 2026-12-13 指定 0.66）
  static const double defaultCenterWidenRatio = 0.66;

  bool _fileWiden = true;
  double _fileWidenRatio = defaultFileWidenRatio;
  bool _centerWiden = true;
  double _centerWidenRatio = defaultCenterWidenRatio;
  bool _collapseLeftWhenIdle = true;
  bool _autostart = true;
  bool _collapseRightOnStart = true;

  /// 文件查看自动拉大右栏（默认开）
  bool get fileWiden => _fileWiden;

  /// 文件窗拉大后的右栏宽度占比
  double get fileWidenRatio => _fileWidenRatio;

  /// 中栏自动拉大（默认开）
  bool get centerWiden => _centerWiden;

  /// 中栏拉大后的宽度占比
  double get centerWidenRatio => _centerWidenRatio;

  /// 闲时自动折叠左栏（默认开）
  bool get collapseLeftWhenIdle => _collapseLeftWhenIdle;

  /// 开机自启动（默认开；真实状态由 `AutostartService.enabled` 给）
  bool get autostart => _autostart;

  /// 启动默认折叠右栏（默认开）
  bool get collapseRightOnStart => _collapseRightOnStart;

  /// 启动时装载（`main.dart` 调用；测试里不调，用的就是出厂值）。
  ///
  /// 区间外 / 非法精度的存量值一律**夹回并归到两位小数**，绝不抛——老版本写进去的
  /// 怪值不该把界面卡在第一帧。
  Future<void> load() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      _fileWiden = prefs.getBool(keyFileWiden) ?? true;
      _fileWidenRatio = normalizeRatio(
        prefs.getDouble(keyFileWidenRatio) ?? defaultFileWidenRatio,
      );
      _centerWiden = prefs.getBool(keyCenterWiden) ?? true;
      _centerWidenRatio = normalizeRatio(
        prefs.getDouble(keyCenterWidenRatio) ?? defaultCenterWidenRatio,
      );
      _collapseLeftWhenIdle = prefs.getBool(keyCollapseLeftWhenIdle) ?? true;
      _autostart = prefs.getBool(keyAutostart) ?? true;
      _collapseRightOnStart = prefs.getBool(keyCollapseRightOnStart) ?? true;
    } catch (error) {
      // 读不到（无插件环境 / 存储异常）就用出厂值：个性化是增强，不是启动前置。
      debugPrint('个性化设置读取失败，使用出厂值：$error');
    }
    notifyListeners();
  }

  /// 存过没有（开机自启动要在"用户没表过态"时按出厂值应用一次）
  Future<bool> hasStoredAutostart() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      return prefs.containsKey(keyAutostart);
    } catch (_) {
      return false;
    }
  }

  Future<void> setFileWiden(bool value) async {
    if (_fileWiden == value) return;
    _fileWiden = value;
    notifyListeners();
    await _persistBool(keyFileWiden, value);
  }

  Future<void> setFileWidenRatio(double value) async {
    final double next = normalizeRatio(value);
    if (_fileWidenRatio == next) return;
    _fileWidenRatio = next;
    notifyListeners();
    await _persistDouble(keyFileWidenRatio, next);
  }

  Future<void> setCenterWiden(bool value) async {
    if (_centerWiden == value) return;
    _centerWiden = value;
    notifyListeners();
    await _persistBool(keyCenterWiden, value);
  }

  Future<void> setCenterWidenRatio(double value) async {
    final double next = normalizeRatio(value);
    if (_centerWidenRatio == next) return;
    _centerWidenRatio = next;
    notifyListeners();
    await _persistDouble(keyCenterWidenRatio, next);
  }

  Future<void> setCollapseLeftWhenIdle(bool value) async {
    if (_collapseLeftWhenIdle == value) return;
    _collapseLeftWhenIdle = value;
    notifyListeners();
    await _persistBool(keyCollapseLeftWhenIdle, value);
  }

  Future<void> setAutostart(bool value) async {
    if (_autostart == value) return;
    _autostart = value;
    notifyListeners();
    await _persistBool(keyAutostart, value);
  }

  Future<void> setCollapseRightOnStart(bool value) async {
    if (_collapseRightOnStart == value) return;
    _collapseRightOnStart = value;
    notifyListeners();
    await _persistBool(keyCollapseRightOnStart, value);
  }

  /// 夹进 [minRatio]~[maxRatio] 并归到两位小数（0.605 → 0.61，0.9666 → 0.90）。
  static double normalizeRatio(double value) {
    if (value.isNaN) return minRatio;
    final double clamped = value.clamp(minRatio, maxRatio).toDouble();
    final double factor = 100.0; // == 10^ratioDecimals
    return (clamped * factor).round() / factor;
  }

  /// 读写给用户看的两位小数字面量（`0.60` / `0.66`）
  static String formatRatio(double value) => normalizeRatio(value).toStringAsFixed(
    ratioDecimals,
  );

  /// 解析用户键入的比值文本（`0.6` / `.6` / `60%` 都认）；非法返回 null
  ///
  /// 认 `%` 是因为设置页的说明文字用的是百分比口径，用户很可能顺手把百分数敲进来。
  static double? parseRatioInput(String raw) {
    String text = raw.trim();
    if (text.isEmpty) return null;
    final bool percent = text.endsWith('%');
    if (percent) text = text.substring(0, text.length - 1).trim();
    final double? parsed = double.tryParse(text);
    if (parsed == null) return null;
    return normalizeRatio(percent ? parsed / 100 : parsed);
  }

  Future<void> _persistBool(String key, bool value) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setBool(key, value);
    } catch (error) {
      // 写盘失败不静默：本次仍按新值生效，但要说清"重启后会回到旧值"。
      debugPrint('个性化设置写入失败（本次仍按新值生效，重启后回到旧值）：$error');
    }
  }

  Future<void> _persistDouble(String key, double value) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(key, value);
    } catch (error) {
      debugPrint('个性化设置写入失败（本次仍按新值生效，重启后回到旧值）：$error');
    }
  }
}
