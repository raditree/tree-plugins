// 设置页「Agent」分类里的**全局系统提示词**卡片（用户 2026-12-12 拍板 P5/P6/Q1）。
//
// 钉三件事：
//   ① 打开就展示前后两槽（而不是一整段）——因为环境信息要插在中间；
//   ② 保存把**两块分别**送出去（不是拼成一段再发，否则后端分不清边界）；
//   ③ 重置是破坏性操作：必须先有确认对话框，且取消就什么都不做。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/widgets/global_prompt_card.dart';

/// 假接口：记录调用，按脚本回包。
class _FakeApi implements GlobalPromptApi {
  _FakeApi({
    this.front = '',
    this.rear = '',
    this.split = true,
  });

  final String front;
  final String rear;

  /// 文件里有 `<!-- tree:env -->` 标记 = true（false 时界面要提示怎么写）。
  bool split;

  int loadCount = 0;
  final List<(String, String)> saved = <(String, String)>[];
  int resetCount = 0;

  /// 保存时人为拖住多久（测"保存中按钮禁用"用；null = 立刻返回）。
  Duration? saveDelay;

  /// 保存/重置回包（可换成功/失败）。
  GlobalPromptSaveResult result = const GlobalPromptSaveResult(
    ok: true,
    path: 'C:/data/Tree/config/system_prompt.md',
    backup: 'C:/data/Tree/config/system_prompt.md.bak.1',
  );

  @override
  Future<GlobalPromptSnapshot> load() async {
    loadCount++;
    return GlobalPromptSnapshot(
      front: front,
      rear: rear,
      path: 'C:/data/Tree/config/system_prompt.md',
      exists: true,
      isDefault: false,
      split: split,
    );
  }

  @override
  Future<GlobalPromptSaveResult> save({
    required String front,
    required String rear,
  }) async {
    if (saveDelay != null) await Future<void>.delayed(saveDelay!);
    saved.add((front, rear));
    return result;
  }

  @override
  Future<GlobalPromptSaveResult> reset() async {
    resetCount++;
    return result;
  }
}

void main() {
  Future<void> pump(WidgetTester tester, _FakeApi api) async {
    tester.view.physicalSize = const Size(1200, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: GlobalPromptCard(api: api),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// 取第 [index] 个多行编辑框（0 = 前槽，1 = 后槽）。
  TextField field(WidgetTester tester, int index) =>
      tester.widgetList<TextField>(find.byType(TextField)).elementAt(index);

  testWidgets('① 前后两槽分别展示（不是拼成一段）', (WidgetTester tester) async {
    final _FakeApi api = _FakeApi(
      front: '前槽：安全规则',
      rear: '后槽：回复格式',
    );
    await pump(tester, api);

    expect(api.loadCount, 1);
    expect(field(tester, 0).controller!.text, '前槽：安全规则');
    expect(field(tester, 1).controller!.text, '后槽：回复格式');
    expect(find.textContaining('前槽'), findsWidgets);
    expect(find.textContaining('后槽'), findsWidgets);
  });

  testWidgets('② 保存把两块分别送出去（不拼成一段）', (WidgetTester tester) async {
    final _FakeApi api = _FakeApi();
    await pump(tester, api);

    await tester.enterText(find.byType(TextField).at(0), '新前槽');
    await tester.enterText(find.byType(TextField).at(1), '新后槽');
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(api.saved.length, 1);
    expect(api.saved.single.$1, '新前槽', reason: '前槽要原样送出（别加标记、别拼接）');
    expect(api.saved.single.$2, '新后槽');
    expect(
      find.textContaining('.bak.1'),
      findsOneWidget,
      reason: '成功后要告诉用户旧版本备份在哪（这是"敢改"的前提）',
    );
  });

  testWidgets('③ 重置要先确认；取消则什么都不做', (WidgetTester tester) async {
    final _FakeApi api = _FakeApi(front: 'a', rear: 'b');
    await pump(tester, api);

    await tester.tap(find.text('重置为出厂'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget,
        reason: '破坏性操作必须先问一句');
    expect(find.textContaining('.bak'), findsWidgets,
        reason: '对话框里要说清"旧内容会先备份"');

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(api.resetCount, 0, reason: '取消 = 完全不动');
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('④ 确认后才真的重置，并重新拉一次内容', (WidgetTester tester) async {
    final _FakeApi api = _FakeApi(front: 'a', rear: 'b');
    await pump(tester, api);
    final int before = api.loadCount;

    await tester.tap(find.text('重置为出厂'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重置'));
    await tester.pumpAndSettle();

    expect(api.resetCount, 1);
    expect(api.loadCount, before + 1, reason: '重置后要拉回出厂内容填进编辑区');
  });

  testWidgets('⑤ 没有分隔标记时给出提示（环境段会退到最前）', (WidgetTester tester) async {
    await pump(tester, _FakeApi(front: '一整段', split: false));
    expect(find.textContaining('tree:env'), findsOneWidget,
        reason: '要告诉用户怎么写标记才能让环境段插在中间');
  });

  testWidgets('⑥ 有标记时不显示那条提示', (WidgetTester tester) async {
    await pump(tester, _FakeApi(front: 'a', rear: 'b', split: true));
    expect(find.textContaining('tree:env'), findsNothing);
  });

  testWidgets('⑦ 保存失败：显示可读原因，不假装成功', (WidgetTester tester) async {
    final _FakeApi api = _FakeApi()
      ..result = const GlobalPromptSaveResult(ok: false, error: '磁盘只读');
    await pump(tester, api);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.textContaining('磁盘只读'), findsOneWidget);
    expect(find.textContaining('.bak'), findsNothing,
        reason: '失败了就不能说"已保存"');
  });

  testWidgets('⑧ 保存中按钮禁用（防重复提交）', (WidgetTester tester) async {
    final _FakeApi api = _FakeApi()
      ..saveDelay = const Duration(milliseconds: 300);
    await pump(tester, api);

    await tester.tap(find.text('保存'));
    await tester.pump(); // 推一帧：_saving 已置真，后端还没回来

    final FilledButton button = tester.widget<FilledButton>(
      find.byType(FilledButton),
    );
    expect(button.onPressed, isNull, reason: '保存中不许再点（会重复备份、重复写）');
    await tester.pumpAndSettle();
    expect(api.saved.length, 1, reason: '收尾后确实只保存了一次');
  });
}
