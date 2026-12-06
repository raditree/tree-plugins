import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Color;
import 'package:shared_preferences/shared_preferences.dart';

import '../theme_service.dart';

/// 编辑器的客户端偏好（落 SharedPreferences，与托盘设置同一套做法）。
///
/// 自动保存**没有定时**：定时器会在人正打到一半时写盘，而真正会丢内容的时刻是
/// 「切走 / 关掉这个文件」——所以自动保存的形态定成**失焦与离开时保存**
/// （2026-10-02 用户定夺）。手动保存始终可用：标题栏的保存键或 Ctrl+S。
///
/// 另外挂着一项**文本高亮颜色**（[textHighlightColor]）：中栏点开一条工具 / 思考行时
/// 那些字的高亮色（以及工具行里的文件名、「打开 <文件名>」按钮）。按用户的说法
/// 放在「设置 → 编辑器」里，不再跟主题色走。
class EditorSettings extends ChangeNotifier {
  EditorSettings._();

  /// 全局单例（与 ThemeService / TrayService 同形态）
  static final EditorSettings instance = EditorSettings._();

  static const String _kSaveOnBlur = 'editor_save_on_blur';
  static const String _kHighlight = 'editor_highlight';
  static const String _kTextHighlightColor = 'editor_text_highlight_color';

  /// 文本高亮色的**出厂值**：淡蓝 `#6FB8F1`（用户 2026-12-06 指定）。
  ///
  /// 为什么单独成一个色（而不是借主题色）：主题色默认荧光绿、还能被换成豆沙绿 /
  /// 薄荷绿，而"点开详情时那几行字"的高亮本来就不想跟着变——用户原话：
  /// 「点击工具查看详情后文本变绿不是很好看」。高亮色与"全局主题色"因此是两件事。
  static const String kDefaultTextHighlightHex = '6FB8F1';

  bool _saveOnBlur = true;
  bool _highlight = true;
  Color _textHighlightColor = const Color(0xFF6FB8F1);

  /// 失焦 / 关闭窗格 / 换文件时自动保存（默认开）
  bool get saveOnBlur => _saveOnBlur;

  /// 源码模式按语言着色（默认开；大文件无论如何都不着色，见 kHighlightMaxChars）
  bool get highlight => _highlight;

  /// 文本高亮颜色（工具 / 思考行选中后的文字、工具行里的文件名、详情页的打开按钮）
  Color get textHighlightColor => _textHighlightColor;

  /// 文本高亮色的十六进制（`RRGGBB`，大写、不带 `#`）——设置页的输入框回填它
  String get textHighlightHex =>
      _textHighlightColor.toARGB32().toRadixString(16).substring(2).toUpperCase();

  /// 启动时装载（main.dart 调用；测试里不调，用默认值）
  Future<void> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    _saveOnBlur = prefs.getBool(_kSaveOnBlur) ?? true;
    _highlight = prefs.getBool(_kHighlight) ?? true;
    _textHighlightColor = ThemeService.parseUserHex(
          prefs.getString(_kTextHighlightColor) ?? kDefaultTextHighlightHex,
        ) ??
        _defaultTextHighlightColor;
    notifyListeners();
  }

  Future<void> setSaveOnBlur(bool value) async {
    if (_saveOnBlur == value) return;
    _saveOnBlur = value;
    notifyListeners();
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kSaveOnBlur, value);
  }

  Future<void> setHighlight(bool value) async {
    if (_highlight == value) return;
    _highlight = value;
    notifyListeners();
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kHighlight, value);
  }

  /// 改文本高亮色：非法十六进制**不生效**（返回 false），界面据此报错。
  Future<bool> setTextHighlightHex(String hex) async {
    final Color? parsed = ThemeService.parseUserHex(hex);
    if (parsed == null) return false;
    final String normalized = parsed
        .toARGB32()
        .toRadixString(16)
        .substring(2)
        .toUpperCase();
    if (parsed != _textHighlightColor) {
      _textHighlightColor = parsed;
      notifyListeners();
    }
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kTextHighlightColor, normalized);
    return true;
  }

  /// 恢复出厂文本高亮色（#6FB8F1）
  Future<void> resetTextHighlightColor() =>
      setTextHighlightHex(kDefaultTextHighlightHex);

  static const Color _defaultTextHighlightColor = Color(0xFF6FB8F1);
}
