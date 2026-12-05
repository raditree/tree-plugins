import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/widgets/app_toast.dart';

/// 右下角轻提示（用户 2026-12-04：「SnackBar 用起来让人不舒服」）。
///
/// 这里钉的是**行为**不是像素：能弹、会自动走、重复消息原地计数、
/// 最多三条、点 × 立刻关、鼠标悬停不消失。
void main() {
  /// 一个最小宿主：一个按钮，点一下就用给定回调弹提示。
  Widget host(void Function(BuildContext context) onTap) {
    return MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) => Center(
            child: TextButton(
              onPressed: () => onTap(context),
              child: const Text('触发'),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('弹出后能找到卡片，1.6 秒后自己消失', (WidgetTester tester) async {
    await tester.pumpWidget(host((BuildContext c) => AppToast.info(c, '已粘贴')));
    await tester.tap(find.text('触发'));
    await tester.pumpAndSettle();

    expect(find.byType(AppToastCard), findsOneWidget);
    expect(find.text('已粘贴'), findsOneWidget);

    // 缺省 info 档 1600ms：还没到就不该消失
    await tester.pump(const Duration(milliseconds: 1200));
    expect(find.byType(AppToastCard), findsOneWidget);

    // 过了时长 + 退出动画（160ms）
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(find.byType(AppToastCard), findsNothing);
  });

  testWidgets('同一条消息重复触发：只留一条，计数变成 ×2', (WidgetTester tester) async {
    await tester.pumpWidget(host((BuildContext c) => AppToast.info(c, '已粘贴')));
    await tester.tap(find.text('触发'));
    await tester.pump();
    await tester.tap(find.text('触发'));
    await tester.pumpAndSettle();

    expect(find.byType(AppToastCard), findsOneWidget,
        reason: '同一条不该排队成两条（这正是 SnackBar 的毛病）');
    expect(find.text('×2'), findsOneWidget);
  });

  testWidgets('最多同时 3 条，第 4 条挤掉最旧的', (WidgetTester tester) async {
    await tester.pumpWidget(host((BuildContext c) {
      for (final String m in <String>['一', '二', '三', '四']) {
        AppToast.info(c, m);
      }
    }));
    await tester.tap(find.text('触发'));
    await tester.pumpAndSettle();

    expect(find.byType(AppToastCard), findsNWidgets(AppToast.maxVisible));
    expect(find.text('一'), findsNothing, reason: '最旧的一条该被挤掉');
    expect(find.text('四'), findsOneWidget);
  });

  testWidgets('点 × 立刻消失', (WidgetTester tester) async {
    await tester.pumpWidget(host((BuildContext c) => AppToast.success(c, '已保存')));
    await tester.tap(find.text('触发'));
    await tester.pumpAndSettle();

    expect(find.byType(AppToastCard), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.byType(AppToastCard), findsNothing);
  });

  testWidgets('鼠标悬停时暂停倒计时，移开后继续走', (WidgetTester tester) async {
    await tester.pumpWidget(host((BuildContext c) => AppToast.info(c, '已复制 3 行')));
    await tester.tap(find.text('触发'));
    await tester.pumpAndSettle();

    final TestGesture mouse =
        await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.byType(AppToastCard)));
    await tester.pump();

    // 远超 1.6s：悬停期间不该消失
    await tester.pump(const Duration(seconds: 4));
    expect(find.byType(AppToastCard), findsOneWidget,
        reason: '鼠标停在上面时不该自己走掉');

    // 移开后，剩余时长走完才消失
    await mouse.moveTo(const Offset(5, 5));
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.byType(AppToastCard), findsNothing);
  });

  testWidgets('错误档停留更久，且语义色走 error', (WidgetTester tester) async {
    await tester.pumpWidget(host((BuildContext c) => AppToast.error(c, '保存失败')));
    await tester.tap(find.text('触发'));
    await tester.pumpAndSettle();

    final AppToastCard card =
        tester.widget<AppToastCard>(find.byType(AppToastCard));
    expect(card.item.kind, AppToastKind.error);

    await tester.pump(const Duration(seconds: 3));
    expect(find.byType(AppToastCard), findsOneWidget,
        reason: '错误档缺省 4.5s，3 秒时还该在');

    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.byType(AppToastCard), findsNothing);
  });

  group('迁移用分档推断（AppToast.inferKind）', () {
    test('失败类落 error，即使文案里含"保存"', () {
      expect(AppToast.inferKind('保存失败：磁盘已满'), AppToastKind.error);
      expect(AppToast.inferKind('无法在文件管理器中定位'), AppToastKind.error);
      expect(AppToast.inferKind('该提问所属 Agent 不存在或已删除'),
          AppToastKind.error);
    });

    test('确认类落 success', () {
      expect(AppToast.inferKind('已保存'), AppToastKind.success);
      expect(AppToast.inferKind('已粘贴（括号粘贴）'), AppToastKind.success);
      expect(AppToast.inferKind('MCP 服务「x」注册成功'), AppToastKind.success);
      expect(AppToast.inferKind('已复制相对路径：a/b'), AppToastKind.success);
    });

    test('劝阻类落 warning', () {
      expect(AppToast.inferKind('请填写服务名称'), AppToastKind.warning);
      expect(AppToast.inferKind('移动端暂不支持保存到本地文件系统'),
          AppToastKind.warning);
    });

    test('无法归类时落 info（不硬凑档位）', () {
      expect(AppToast.inferKind('正在打包 a.zip ...'), AppToastKind.info);
    });
  });
}
