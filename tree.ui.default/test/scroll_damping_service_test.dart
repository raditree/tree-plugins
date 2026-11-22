import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tree_ui_default/ui/scroll_damping_service.dart';

/// 滚动阻尼设置（用户 2026-11-22：「滚动给的阻尼不够，设置页增加滚动阻尼设置」）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('默认 0.8；越界夹在区间内；写盘键名稳定', () async {
    final ScrollDampingService service = ScrollDampingService.instance;
    await service.load();
    expect(service.factor, ScrollDampingService.defaultFactor);

    service.setFactor(9);
    expect(service.factor, ScrollDampingService.maxFactor);
    service.setFactor(0);
    expect(service.factor, ScrollDampingService.minFactor);

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getDouble(ScrollDampingService.key),
      ScrollDampingService.minFactor,
    );

    // 重载：认区间内的新值
    service.setFactor(0.9);
    await service.load();
    expect(service.factor, 0.9);
  });
}
