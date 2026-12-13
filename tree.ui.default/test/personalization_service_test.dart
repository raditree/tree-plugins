import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tree_ui_default/ui/personalization_service.dart';

/// 设置 → 个性化 的偏好服务（用户 2026-12-13：「设置页增加「个性化」tab，
/// 首批包含五个开关」）。
///
/// 断言四件事：
/// 1. 出厂值：**五个开关全开**，比值 0.60 / 0.66；
/// 2. 两个比值夹在 0.30~0.90 并归两位小数（0.9666 → 0.90、0.1 → 0.30）；
/// 3. 每个开关 / 比值都能落盘（重启后还在）；
/// 4. 输入解析认 `0.6` / `.6` / `60%`，非法一律 null（**不落盘**）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    // 每个用例从出厂值开始（单例跨用例存活）
    final PersonalizationSettings prefs = PersonalizationSettings.instance;
    await prefs.setFileWiden(true);
    await prefs.setCenterWiden(true);
    await prefs.setCollapseLeftWhenIdle(true);
    await prefs.setAutostart(true);
    await prefs.setCollapseRightOnStart(true);
    await prefs.setFileWidenRatio(
      PersonalizationSettings.defaultFileWidenRatio,
    );
    await prefs.setCenterWidenRatio(
      PersonalizationSettings.defaultCenterWidenRatio,
    );
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('出厂值：五个开关全开，比值 0.60 / 0.66', () async {
    await PersonalizationSettings.instance.load();
    final PersonalizationSettings prefs = PersonalizationSettings.instance;
    expect(prefs.fileWiden, isTrue);
    expect(prefs.centerWiden, isTrue);
    expect(prefs.collapseLeftWhenIdle, isTrue);
    expect(prefs.autostart, isTrue);
    expect(prefs.collapseRightOnStart, isTrue);
    expect(prefs.fileWidenRatio, 0.60);
    expect(prefs.centerWidenRatio, 0.66);
  });

  test('比值夹在 0.30~0.90 并归两位小数', () {
    expect(PersonalizationSettings.normalizeRatio(0.1), 0.30);
    expect(PersonalizationSettings.normalizeRatio(0.9666), 0.90);
    expect(PersonalizationSettings.normalizeRatio(0.605), 0.61);
    expect(PersonalizationSettings.normalizeRatio(0.66), 0.66);
    expect(PersonalizationSettings.normalizeRatio(double.nan), 0.30);
  });

  test('比值落盘；越界读回来夹回', () async {
    final PersonalizationSettings prefs = PersonalizationSettings.instance;
    await prefs.setFileWidenRatio(0.72);
    await prefs.setCenterWidenRatio(0.5);
    final SharedPreferences raw = await SharedPreferences.getInstance();
    expect(raw.getDouble(PersonalizationSettings.keyFileWidenRatio), 0.72);
    expect(raw.getDouble(PersonalizationSettings.keyCenterWidenRatio), 0.50);

    // 存量里的怪值：9999 / -1 都夹回区间
    SharedPreferences.setMockInitialValues(<String, Object>{
      PersonalizationSettings.keyFileWidenRatio: 9999.0,
      PersonalizationSettings.keyCenterWidenRatio: -1.0,
    });
    await prefs.load();
    expect(prefs.fileWidenRatio, PersonalizationSettings.maxRatio);
    expect(prefs.centerWidenRatio, PersonalizationSettings.minRatio);
  });

  test('五个开关各自的落盘键都在（重启后还在）', () async {
    final PersonalizationSettings prefs = PersonalizationSettings.instance;
    await prefs.setFileWiden(false);
    await prefs.setCenterWiden(false);
    await prefs.setCollapseLeftWhenIdle(false);
    await prefs.setAutostart(false);
    await prefs.setCollapseRightOnStart(false);
    final SharedPreferences raw = await SharedPreferences.getInstance();
    expect(raw.getBool(PersonalizationSettings.keyFileWiden), isFalse);
    expect(raw.getBool(PersonalizationSettings.keyCenterWiden), isFalse);
    expect(raw.getBool(PersonalizationSettings.keyCollapseLeftWhenIdle), isFalse);
    expect(raw.getBool(PersonalizationSettings.keyAutostart), isFalse);
    expect(raw.getBool(PersonalizationSettings.keyCollapseRightOnStart), isFalse);

    await prefs.load();
    expect(prefs.fileWiden, isFalse);
    expect(prefs.centerWiden, isFalse);
    expect(prefs.collapseLeftWhenIdle, isFalse);
    expect(prefs.autostart, isFalse);
    expect(prefs.collapseRightOnStart, isFalse);
  });

  test('输入解析：0.6 / .6 / 60% 都认，非法返回 null', () {
    expect(PersonalizationSettings.parseRatioInput('0.6'), 0.60);
    expect(PersonalizationSettings.parseRatioInput('.6'), 0.60);
    expect(PersonalizationSettings.parseRatioInput('60%'), 0.60);
    expect(PersonalizationSettings.parseRatioInput(' 0.75 '), 0.75);
    expect(PersonalizationSettings.parseRatioInput('0.9666'), 0.90);
    expect(PersonalizationSettings.parseRatioInput('abc'), isNull);
    expect(PersonalizationSettings.parseRatioInput(''), isNull);
    expect(PersonalizationSettings.parseRatioInput('%'), isNull);
  });

  test('hasStoredAutostart：没表过态时 false，表过态 true', () async {
    final PersonalizationSettings prefs = PersonalizationSettings.instance;
    expect(await prefs.hasStoredAutostart(), isFalse);
    await prefs.setAutostart(false);
    expect(await prefs.hasStoredAutostart(), isTrue);
  });

  test('格式化成两位小数（UI 回填口径）', () {
    expect(PersonalizationSettings.formatRatio(0.6), '0.60');
    expect(PersonalizationSettings.formatRatio(0.66), '0.66');
    expect(PersonalizationSettings.formatRatio(0.9666), '0.90');
  });
}
