import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/services/message_feed.dart';

/// 反向窗口的**坐标与落点校正**（滑块几何 / 拖拽落点共用的纯逻辑）。
///
/// 旧模型里的 `pixelOffsetForIndex` 与 `splitGapAtViewportTop` 已随槽位表删除：
/// 新模型不再估算"占位区像素"，也不存在需要按视口顶切开的缺口。
void main() {
  group('MessageWindowCoordinate', () {
    test('未知坐标：视口条数为 0，不指任何下标', () {
      const MessageWindowCoordinate c = MessageWindowCoordinate.unknown;
      expect(c.known, isFalse);
      expect(c.visible, 0);
      expect(c.containsIndex(0), isFalse);
      expect(c.lastSeekable, 0);
    });

    test('可见条数与"能指到的最靠后下标"（看到末尾 = 贴底）', () {
      const MessageWindowCoordinate c = MessageWindowCoordinate(
        first: 90,
        last: 99,
        total: 100,
      );
      expect(c.visible, 10);
      expect(c.lastSeekable, 90, reason: 'total - 看得见的条数');
      expect(c.containsIndex(90), isTrue);
      expect(c.containsIndex(89), isFalse);
    });

    test('rendered 优先于下标跨度（折叠组整段只画一行）', () {
      const MessageWindowCoordinate c = MessageWindowCoordinate(
        first: 0,
        last: 99,
        total: 1000,
        rendered: 12,
      );
      expect(c.visible, 12);
      expect(c.lastSeekable, 988);
    });

    test('总条数比视口还小时：lastSeekable 夹在表内', () {
      const MessageWindowCoordinate c = MessageWindowCoordinate(
        first: 0,
        last: 3,
        total: 4,
      );
      expect(c.lastSeekable, 0);
    });

    test('相等性按四个字段（滚动方向不参与，去重上报靠它）', () {
      const MessageWindowCoordinate a = MessageWindowCoordinate(
        first: 1,
        last: 5,
        total: 10,
        scrollDirection: 1,
      );
      expect(
        a,
        const MessageWindowCoordinate(first: 1, last: 5, total: 10),
      );
      expect(
        a == const MessageWindowCoordinate(first: 1, last: 6, total: 10),
        isFalse,
      );
      expect(
        a ==
            const MessageWindowCoordinate(
              first: 1,
              last: 5,
              total: 10,
              rendered: 4,
            ),
        isFalse,
      );
    });
  });

  group('MessageSeekCorrection（落点反馈校正）', () {
    test('已经落在容差内：直接收工，不再跳', () {
      final MessageSeekCorrection c = MessageSeekCorrection(target: 500, step: 88);
      expect(c.observe(landed: 502, pixels: 44000), isNull);
      expect(c.finished, isTrue);
      expect(c.attempts, 0);
    });

    test('步长正确时：一次校正即到位', () {
      final MessageSeekCorrection c = MessageSeekCorrection(target: 500, step: 88);
      // 当前落在 460，目标 500 ⇒ 还差 40 条 = 3520px
      final double? next = c.observe(landed: 460, pixels: 40480);
      expect(next, 40480 + 40 * 88);
      // 按它跳过去之后落在目标上了
      expect(c.observe(landed: 500, pixels: next!), isNull);
      expect(c.finished, isTrue);
    });

    test('步长估错时：用两点反推真实步长（已加载区 ≈ 真实高度）', () {
      final MessageSeekCorrection c = MessageSeekCorrection(target: 500, step: 88);
      // 第一次：按 88/条 估，跳过去只落到 400（真实步长更大）
      final double? first = c.observe(landed: 400, pixels: 35200);
      expect(first, 35200 + 100 * 88);
      // 观测到"请求 44000 却落在 470" ⇒ 反推真实步长 (44000-35200)/(470-400) = 125.7
      final double? second = c.observe(landed: 470, pixels: 35200 + 100 * 88);
      expect(second, isNotNull);
      expect(c.step, closeTo((44000 - 35200) / 70, 0.001));
      // 第二次跳完落在 500（在第二次观测里给出来）
      expect(c.observe(landed: 500, pixels: second!), isNull);
      expect(c.finished, isTrue);
    });

    test('跳不动了（落点与像素都没变）：收手，不空转', () {
      final MessageSeekCorrection c = MessageSeekCorrection(target: 500, step: 88);
      expect(c.observe(landed: 300, pixels: 26400), isNotNull);
      expect(c.observe(landed: 300, pixels: 26400), isNull);
      expect(c.finished, isTrue);
    });

    test('最多校正 maxAttempts 次', () {
      final MessageSeekCorrection c = MessageSeekCorrection(
        target: 500,
        step: 88,
        maxAttempts: 2,
      );
      expect(c.observe(landed: 100, pixels: 8800), isNotNull);
      expect(c.observe(landed: 200, pixels: 26400), isNotNull);
      expect(c.observe(landed: 300, pixels: 44000), isNull, reason: '第三次不再跳');
      expect(c.attempts, 2);
      expect(c.finished, isTrue);
    });
  });
}
