import 'package:shared_preferences/shared_preferences.dart';
import 'package:tree_ui_default/ui/personalization_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// 既有三栏布局用例的**共同前置**：把个性化里那些会改布局的开关全部关掉。
///
/// 为什么必须显式关：五个开关的出厂值是**全开**（用户 2026-12-13 拍板），其中
/// 「启动默认折叠右栏」「闲时自动折叠左栏」会改变 MainPage 的初始形态——那些用例
/// 钉的是"展开态下的宽度规则"，被启动折叠影响就测不到它们本来要测的东西了。
///
/// 用法：在 `setUp` 里 `await resetPersonalizationForLayoutTests();`
Future<void> resetPersonalizationForLayoutTests() async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final PersonalizationSettings prefs = PersonalizationSettings.instance;
  await prefs.setFileWiden(false);
  await prefs.setCenterWiden(false);
  await prefs.setCollapseLeftWhenIdle(false);
  await prefs.setCollapseRightOnStart(false);
  await prefs.setAutostart(false);
}
