import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/io/ui_state.dart';
import 'package:tree_ui_default/ui/pages/main_page.dart';
import 'package:tree_ui_default/ui/personalization_service.dart';
import 'package:tree_ui_default/ui/services/active_file_store.dart';
import 'package:tree_ui_default/ui/widgets/message_panel.dart';

/// 设置 → 个性化 里那三个**布局开关**的实际效果（用户 2026-12-13）。
///
/// 口径（用户拍板，逐条对应下面的用例）：
/// 1. **右侧 = 左栏的右侧（中栏 + 右栏）**；两条「自动拉大」只放宽不缩窄，
///    保持到用户亲手拖分隔条为止；
/// 2. 「中栏自动拉大」：焦点落在中栏内任意位置 ⇒ 中栏拉到 0.66 × 窗口宽
///    （差额从左栏借）；
/// 3. 「文件查看自动拉大右栏」：右栏停在文件窗 + 真有文件开着 + 焦点在右栏内部
///    ⇒ 右栏拉到 0.60 × 窗口宽；
/// 4. 「闲时自动折叠左栏」：右侧变宽就折左栏；**启动那一刻不算闲时**，
///    且**中栏或右栏已折叠时不折**。
///
/// 测试窗口 2000×1000（与 main_page_sidebar_width_test.dart 同一口径）：
/// 活动栏 48、两个分隔条 2×6、左栏初始 260、右栏初始 340、中栏下限 360。
void main() {
  const Size desktop = Size(2000, 1000);

  setUp(() {
    ApiService.baseUrl = 'http://127.0.0.1:0';
    SharedPreferences.setMockInitialValues(<String, Object>{});
    ActiveFileStore.instance.resetForTest();
    UiStateRegistry.instance.reset();
  });

  /// 每个用例都从"五个开关全开、比值出厂"开始（单例跨用例存活）
  Future<void> resetPersonalization({
    bool fileWiden = true,
    bool centerWiden = true,
    bool collapseLeftWhenIdle = true,
    bool autostart = true,
    bool collapseRightOnStart = true,
  }) async {
    final PersonalizationSettings prefs = PersonalizationSettings.instance;
    await prefs.setFileWiden(fileWiden);
    await prefs.setCenterWiden(centerWiden);
    await prefs.setCollapseLeftWhenIdle(collapseLeftWhenIdle);
    await prefs.setAutostart(autostart);
    await prefs.setCollapseRightOnStart(collapseRightOnStart);
    await prefs.setFileWidenRatio(
      PersonalizationSettings.defaultFileWidenRatio,
    );
    await prefs.setCenterWidenRatio(
      PersonalizationSettings.defaultCenterWidenRatio,
    );
  }

  double paneWidth(WidgetTester tester, String which) => tester
      .getSize(find.byKey(ValueKey<String>('main-$which-sidebar')))
      .width;

  Future<void> pumpMainPage(WidgetTester tester, {Size size = desktop}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: MainPage()));
    await tester.pump();
  }

  /// 把焦点送进中栏（中栏按 Tooltip / 文本找不到固定锚点时，直接给 MessagePanel
  /// 里的 Focus 发一次请求）。这里用"点一下中栏正文区域"这条真实路径。
  Future<void> focusCenter(WidgetTester tester) async {
    final Finder panel = find.byType(MessagePanel);
    expect(panel, findsOneWidget);
    await tester.tapAt(tester.getCenter(panel));
    await tester.pump();
    await tester.pump();
  }

  group('启动默认折叠右栏', () {
    testWidgets('出厂开 ⇒ 冷启动右栏收成窄条，首屏左侧仍是三栏里的前两栏',
        (WidgetTester tester) async {
      await resetPersonalization();
      await pumpMainPage(tester);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(paneWidth(tester, 'right'), 40, reason: '启动默认把右栏收成窄条');
      expect(paneWidth(tester, 'left'), 260, reason: '左栏不动（首屏不是只剩中栏）');
    });

    testWidgets('关掉开关 ⇒ 冷启动仍是三栏展开', (WidgetTester tester) async {
      await resetPersonalization(collapseRightOnStart: false);
      await pumpMainPage(tester);
      await tester.pumpAndSettle();

      expect(paneWidth(tester, 'right'), 340);
      expect(paneWidth(tester, 'left'), 260);
    });

    testWidgets('热重启有快照 ⇒ 不覆盖用户当时的折叠态',
        (WidgetTester tester) async {
      await resetPersonalization(collapseRightOnStart: true);
      // 造一份"上一世右栏展开着"的续跑切片
      UiStateRegistry.instance.adopt(<String, dynamic>{
        'schema': UiStateRegistry.schema,
        'right_panel': <String, dynamic>{'collapsed': false},
      }, windowId: 'w1');
      expect(UiStateRegistry.instance.hasPending, isTrue);

      await pumpMainPage(tester);
      await tester.pumpAndSettle();

      expect(paneWidth(tester, 'right'), 340, reason: '快照说了算，默认值不覆盖');
    });
  });

  group('中栏自动拉大', () {
    testWidgets('焦点进中栏 ⇒ 中栏拉到约 0.66 × 窗口宽，宽度从左栏借',
        (WidgetTester tester) async {
      await resetPersonalization(collapseRightOnStart: false);
      await pumpMainPage(tester);
      await tester.pumpAndSettle();
      expect(paneWidth(tester, 'center'), closeTo(1340, 1),
          reason: '初始中栏宽度');

      await focusCenter(tester);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      // 目标：中栏 ≈ 0.66 × 2000 = 1320；初始 1340 已经更宽 ⇒ 不动
      expect(paneWidth(tester, 'center'), closeTo(1340, 1),
          reason: '只放宽不缩窄：已比目标宽就不动');
      expect(paneWidth(tester, 'right'), 340, reason: '不动右栏');
    });

    testWidgets('中栏比目标窄时（窗口更宽 / 右栏更宽）从左栏借到目标',
        (WidgetTester tester) async {
      // 关掉「闲时折左栏」：本用例只验证"拉大到 0.66"这一件事，
      // 折叠是下一条用例的对象（否则左栏被折走后中栏会更宽，量不出目标值）
      await resetPersonalization(
        collapseRightOnStart: false,
        collapseLeftWhenIdle: false,
      );
      // 1700 宽：中栏初始 = 1700 - 60 - 260 - 340 = 1040 < 0.66 × 1700 = 1122
      await pumpMainPage(tester, size: const Size(1700, 1000));
      await tester.pumpAndSettle();
      expect(paneWidth(tester, 'center'), closeTo(1040, 1));

      await focusCenter(tester);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      // 目标 1122，但左栏只能让 60px（260 → 下限 200）⇒ 停在预算允许的最大值 1100
      expect(paneWidth(tester, 'center'), closeTo(1100, 20),
          reason: '拉大到 0.66 倍窗宽，借不到的部分如实停手');
      expect(paneWidth(tester, 'right'), 340, reason: '只从左栏借，不动右栏');
      expect(paneWidth(tester, 'left'), 200, reason: '左栏让到自己的下限');
    });

    testWidgets('关掉开关 ⇒ 焦点进中栏不动宽度', (WidgetTester tester) async {
      await resetPersonalization(
        centerWiden: false,
        collapseRightOnStart: false,
      );
      await pumpMainPage(tester);
      await tester.pumpAndSettle();
      final double left = paneWidth(tester, 'left');
      final double center = paneWidth(tester, 'center');

      await focusCenter(tester);
      await tester.pumpAndSettle();

      expect(paneWidth(tester, 'left'), left);
      expect(paneWidth(tester, 'center'), center);
    });

    testWidgets('只放宽不缩窄：窗口变宽后不会被"拉大到 0.66"改小',
        (WidgetTester tester) async {
      await resetPersonalization(
        collapseRightOnStart: false,
        collapseLeftWhenIdle: false,
      );
      await pumpMainPage(tester, size: const Size(1700, 1000));
      await tester.pumpAndSettle();
      await focusCenter(tester);
      await tester.pumpAndSettle();
      final double widened = paneWidth(tester, 'center');
      expect(widened, closeTo(1100, 20));

      // 窗口变宽：中栏自然变宽，不该被"拉大到 0.66"改小
      tester.view.physicalSize = const Size(2400, 1000);
      await tester.pumpAndSettle();
      expect(
        paneWidth(tester, 'center'),
        greaterThan(widened),
        reason: '只放宽不缩窄：已比目标宽就不动',
      );
    });
  });

  group('文件查看自动拉大右栏', () {
    testWidgets('文件开着 + 焦点在右栏内部 ⇒ 右栏拉到约 0.60 × 窗口宽',
        (WidgetTester tester) async {
      await resetPersonalization(collapseRightOnStart: false);
      await pumpMainPage(tester);
      await tester.pumpAndSettle();
      expect(paneWidth(tester, 'right'), 340);

      // 模拟文件窗发布"我打开着 a.dart"（真机由 FilePanel._openFile 发布）
      ActiveFileStore.instance.publish(
        workspaceId: 'ws1',
        path: 'a.dart',
      );
      // 焦点送进右栏：点右栏文件窗的窗口 chip（真实路径，且会触发 onWindowActivated）
      await tester.tap(
        find.byKey(const ValueKey<String>('right-panel-chip-files')),
      );
      await tester.pumpAndSettle();

      expect(
        paneWidth(tester, 'right'),
        closeTo(1200, 40),
        reason: '0.60 × 2000 = 1200（受预算夹取后接近这个值）',
      );
      expect(tester.takeException(), isNull);
      expect(
        paneWidth(tester, 'center'),
        greaterThanOrEqualTo(360 - 1),
        reason: '中栏保底 360 不能被压破',
      );
    });

    testWidgets('没有打开文件 ⇒ 只切焦点不拉大',
        (WidgetTester tester) async {
      await resetPersonalization(collapseRightOnStart: false);
      await pumpMainPage(tester);
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('right-panel-chip-files')),
      );
      await tester.pumpAndSettle();

      expect(
        paneWidth(tester, 'right'),
        340,
        reason: '没打开文件就不该触发（判据是"选择到文件"）',
      );
    });

    testWidgets('关掉开关 ⇒ 有文件也不拉大', (WidgetTester tester) async {
      await resetPersonalization(
        fileWiden: false,
        collapseRightOnStart: false,
      );
      await pumpMainPage(tester);
      await tester.pumpAndSettle();

      ActiveFileStore.instance.publish(workspaceId: 'ws1', path: 'a.dart');
      await tester.tap(
        find.byKey(const ValueKey<String>('right-panel-chip-files')),
      );
      await tester.pumpAndSettle();

      expect(paneWidth(tester, 'right'), 340);
    });
  });

  group('闲时自动折叠左栏', () {
    testWidgets('启动那一刻不算闲时：首屏左栏不折',
        (WidgetTester tester) async {
      await resetPersonalization(collapseRightOnStart: false);
      await pumpMainPage(tester);
      await tester.pumpAndSettle();
      expect(paneWidth(tester, 'left'), 260, reason: '启动不算闲时');
    });

    testWidgets('右侧变宽（中栏自动拉大）⇒ 左栏自动折成窄条',
        (WidgetTester tester) async {
      await resetPersonalization(collapseRightOnStart: false);
      // 1700 宽：中栏初始 1040 < 目标的 1122 ⇒ 这一下真的会把右侧撑宽
      await pumpMainPage(tester, size: const Size(1700, 1000));
      await tester.pumpAndSettle();
      expect(paneWidth(tester, 'left'), 260);

      await focusCenter(tester);
      await tester.pumpAndSettle();

      expect(paneWidth(tester, 'left'), 40, reason: '右侧变宽后左栏收成窄条');
      expect(tester.takeException(), isNull);
    });

    testWidgets('关掉开关 ⇒ 右侧变宽也不折左栏', (WidgetTester tester) async {
      await resetPersonalization(
        collapseLeftWhenIdle: false,
        collapseRightOnStart: false,
      );
      await pumpMainPage(tester, size: const Size(1700, 1000));
      await tester.pumpAndSettle();

      await focusCenter(tester);
      await tester.pumpAndSettle();

      expect(paneWidth(tester, 'left'), lessThan(260), reason: '让了宽度但没收起');
      expect(paneWidth(tester, 'left'), greaterThan(100));
    });

    testWidgets('用户手动把右侧拖宽 ⇒ 也折左栏（用户口径：含手动拖分隔条）',
        (WidgetTester tester) async {
      await resetPersonalization(collapseRightOnStart: false);
      await pumpMainPage(tester);
      await tester.pumpAndSettle();
      expect(paneWidth(tester, 'left'), 260);
      expect(paneWidth(tester, 'right'), 340);

      // 拖右栏分隔条向左（右栏变宽 = 右侧变宽）
      final TestGesture g = await tester.startGesture(
        tester.getCenter(find.byType(DraggableDivider).at(1)),
      );
      await tester.pump(const Duration(milliseconds: 16));
      for (int i = 0; i < 12; i++) {
        await g.moveBy(const Offset(-20, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(paneWidth(tester, 'right'), greaterThan(340), reason: '右栏被拖宽');
      expect(paneWidth(tester, 'left'), 40, reason: '右侧变宽 ⇒ 折左栏');
    });

    testWidgets('中栏或右栏已折叠时不折左栏（左栏是唯一展开的侧栏）',
        (WidgetTester tester) async {
      await resetPersonalization(collapseRightOnStart: false);
      await pumpMainPage(tester);
      await tester.pumpAndSettle();

      // 先把中栏折起来（此时左栏与右栏都还展开着）
      await tester.tap(find.byTooltip('折叠中栏'));
      await tester.pumpAndSettle();
      expect(paneWidth(tester, 'center'), 40);

      // 再拖右栏分隔条把它拉宽（右栏展开着，但中栏已折叠）
      final TestGesture g = await tester.startGesture(
        tester.getCenter(find.byType(DraggableDivider).at(0)),
      );
      await tester.pump(const Duration(milliseconds: 16));
      for (int i = 0; i < 12; i++) {
        await g.moveBy(const Offset(-20, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await tester.pumpAndSettle();

      expect(
        paneWidth(tester, 'left'),
        greaterThan(40),
        reason: '中栏已折叠 ⇒ 不折左栏（否则整页只剩窄条）',
      );
    });
  });
}
