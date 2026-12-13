import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/widgets/markdown_view.dart';

/// 选区右键工具条：**不许铺满全屏**（用户 2026-12-13：「文本层右键后弹出的工具
/// 覆盖全屏」）。
///
/// 根因（SDK 侧）：`SelectableRegion` 把 `contextMenuBuilder` 的返回值塞进一个
/// **铺满窗口**的 Overlay 条目（`_SelectionToolbarWrapper` 只负责 offset，
/// 不给内容定尺寸）。只有 `TextSelectionToolbar` 会按 `contextMenuAnchors` 把内容
/// 挤到鼠标那个角、再夹进安全区。所以本仓的自绘工具条**必须**通过它来定位，
/// 否则裸 `Material` 就把整个 Overlay 撑满了。
///
/// 这条用例的判据是**几何**的：右键之后，工具条那块的实际尺寸必须远小于窗口，
/// 且落在鼠标附近——不是"控件存在"（存在但铺满正是 bug 的样子）。
void main() {
  const String oneParagraph = '这一段文字用来选出右键菜单。\n';

  Widget host() => MaterialApp(
    theme: AppTheme.light(const Color(0xFF00FF8C)),
    home: Scaffold(
      body: SizedBox(
        width: 900,
        height: 600,
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: MarkdownView(data: oneParagraph),
        ),
      ),
    ),
  );

  setUp(() {
    // 选区工具条会读剪贴板状态（能不能粘贴），给个空实现免得抛
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (
          MethodCall call,
        ) async {
          if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{'text': ''};
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets('选中文本后右键：工具条只有一小块，不覆盖全屏', (WidgetTester tester) async {
    await tester.pumpWidget(host());
    await tester.pumpAndSettle();

    // 先在文本上拖选出一段（Windows 下必须先有选区，右键才弹工具条——
    // SDK `_handleRightClickDown` 里右键落在选区外会**折叠选区**而不是弹菜单）
    final Finder textFinder = find.textContaining('这一段文字');
    final Offset textCenter = tester.getCenter(textFinder);
    final Rect textRect = tester.getRect(textFinder);
    final TestGesture drag = await tester.startGesture(
      Offset(textRect.left + 8, textCenter.dy),
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveTo(Offset(textRect.right - 8, textCenter.dy));
    await drag.up();
    await tester.pumpAndSettle();

    // 在选区上右键（桌面端选区右键 = 弹工具条）
    final TestGesture right = await tester.startGesture(
      textCenter,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await right.up();
    await tester.pumpAndSettle();
    // 工具条的淡入要推进完，否则量到的是未布局的一帧
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();

    // 工具条那块（按"弹出层里的按钮文案"找它）。
    //
    // 测试环境里用 `TestGesture` 拖选**产不出真实选区**（SelectableRegion 的拖选走的
    // 是长按拖拽识别器，合成事件到不了那一步），所以右键时按钮列表只有「全选」。
    // 这不影响这条用例的判据——它守的是**几何**（工具条有没有铺满全屏），
    // 与按钮有几颗无关。
    final Finder anyButton = find.text('复制').evaluate().isNotEmpty
        ? find.text('复制')
        : find.text('全选');
    expect(anyButton, findsOneWidget, reason: '右键应当弹出选区工具条');

    final Finder toolbarSurface = find
        .ancestor(of: anyButton, matching: find.byType(Material))
        .first;
    final Size toolbarSize = tester.getSize(toolbarSurface);
    final Size windowSize = tester.getSize(find.byType(Scaffold));
    expect(
      toolbarSize.width < windowSize.width * 0.5,
      isTrue,
      reason: '工具条宽度必须远小于窗口（实测 ${toolbarSize.width} vs ${windowSize.width}）'
          '——铺满窗口正是"覆盖全屏"这个 bug 的形状',
    );
    expect(
      toolbarSize.height < windowSize.height * 0.5,
      isTrue,
      reason: '工具条高度必须远小于窗口（实测 ${toolbarSize.height} vs ${windowSize.height}）',
    );

    // 而且它得落在鼠标附近（不是钉在屏幕左上角 / 瘫在中间）
    final Rect toolbarRect = tester.getRect(toolbarSurface);
    expect(
      (toolbarRect.center - textCenter).distance < 400,
      isTrue,
      reason: '工具条应当贴着右键位置（工具条 $toolbarRect / 鼠标 $textCenter）',
    );
  });
}
