import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/services/editor_settings.dart';
import 'package:tree_ui_default/ui/services/file_open_request.dart';
import 'package:tree_ui_default/ui/text/markdown/ast.dart';
import 'package:tree_ui_default/ui/text/markdown/inline_parser.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/text/markdown/styles.dart';

/// RENDER M4：`[文本](path)` 可点——点到工作区文件就交给 [FileOpenRequest]，
/// 外部链接 / 锚点"不抢行为"。
///
/// 为什么用 span 级 `TapGestureRecognizer` 而不是 `WidgetSpan` 里塞按钮：`WidgetSpan`
/// 会在文字流里插一个"对象替换符"，跨行框选到它就会断（用户 2026-11-21 的原始诉求）。
void main() {
  setUp(() {
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws',
      workspaceRoot: r'E:\work\tree',
    );
  });

  Widget host(String data, {bool selectable = true}) => MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(12),
            child: SizedBox(
              width: 460,
              child: MarkdownText(data: data, selectable: selectable),
            ),
          ),
        ),
      );

  /// 点链接文字：段落是"撑满一行、文字左对齐"的，取整块中心会落到文字右边
  /// 的空白上（那里没有 span，自然也没有识别器），所以按左上角 + 一点偏移点。
  Future<void> tapLinkText(WidgetTester tester, String text) async {
    final Offset at = tester.getTopLeft(find.text(text)) + const Offset(8, 8);
    await tester.tapAt(at);
    await tester.pumpAndSettle();
  }

  /// 收集一棵 span 树里的叶子文本 span。
  List<TextSpan> leaves(InlineSpan span) {
    final List<TextSpan> out = <TextSpan>[];
    void walk(InlineSpan node) {
      if (node is! TextSpan) return;
      if (node.text != null) out.add(node);
      for (final InlineSpan child in node.children ?? const <InlineSpan>[]) {
        walk(child);
      }
    }

    walk(span);
    return out;
  }

  List<TextSpan> linkLeavesOf(WidgetTester tester, String text) {
    final Text widget = tester.widget<Text>(find.text(text));
    return leaves(widget.textSpan!).where((TextSpan s) => s.recognizer != null).toList();
  }

  testWidgets('点 `[文本](docs/a.md)` → FileOpenRequest 打开工作区文件',
      (WidgetTester tester) async {
    await tester.pumpWidget(host('[打开文档](docs/a.md)'));
    await tester.pumpAndSettle();

    final int before = FileOpenRequest.instance.revision;
    await tapLinkText(tester, '打开文档');

    expect(FileOpenRequest.instance.path, 'docs/a.md',
        reason: '中栏没有"当前文件"，相对路径按工作区根解析');
    expect(FileOpenRequest.instance.revision, before + 1,
        reason: '点击必须真的发出一次打开请求');
  });

  testWidgets('链接是可点的 span（有 recognizer），样式取 MdStyles.link',
      (WidgetTester tester) async {
    await tester.pumpWidget(host('[打开文档](docs/a.md)'));
    await tester.pumpAndSettle();

    final MdStyles styles =
        MdStyles.of(tester.element(find.byType(MarkdownText)), fontSize: 14, height: 1.55);
    final List<TextSpan> linkLeaves = linkLeavesOf(tester, '打开文档');
    expect(linkLeaves, isNotEmpty, reason: '叶子 span 上才挂得住识别器');
    expect(linkLeaves.first.style?.color, styles.link.color,
        reason: '链接用弱色（MdStyles.link）');
  });

  testWidgets('链接 / 工作区路径用「文件名高亮」（#6FB8F1），不走主题色那条路',
      (WidgetTester tester) async {
    // 用户 2026-12-06：「markdown 渲染的路径发现还是走的绿色那条路（包括对话页与右侧的
    // 「文件」的 markdown 渲染）」——路径/文件名这一类的强调色已单列成设置项
    await tester.pumpWidget(host('[打开文档](docs/a.md)'));
    await tester.pumpAndSettle();

    final MdStyles styles =
        MdStyles.of(tester.element(find.byType(MarkdownText)), fontSize: 14, height: 1.55);
    expect(styles.link.color, EditorSettings.instance.fileNameColor);
    expect(styles.link.color, const Color(0xFF6FB8F1),
        reason: '出厂淡蓝，与「文件名高亮」同一项');
    expect(
      styles.link.color,
      isNot(Theme.of(tester.element(find.byType(MarkdownText)))
          .colorScheme
          .primary),
      reason: '不再跟主题色（默认荧光绿）走',
    );
    // 真的画在屏幕上：链接文字的 color 就是这一色
    final List<TextSpan> linkLeaves = linkLeavesOf(tester, '打开文档');
    expect(linkLeaves.first.style?.color, const Color(0xFF6FB8F1));
  });

  testWidgets('http(s) 外链不抢行为：不挂识别器、点了也不发请求',
      (WidgetTester tester) async {
    await tester.pumpWidget(host('[外链](https://example.com/a)'));
    await tester.pumpAndSettle();

    final int before = FileOpenRequest.instance.revision;
    final String beforePath = FileOpenRequest.instance.path;
    expect(linkLeavesOf(tester, '外链'), isEmpty, reason: '外链不挂识别器');

    await tapLinkText(tester, '外链');
    expect(FileOpenRequest.instance.revision, before,
        reason: '带 scheme 的链接交给系统，本仓不抢行为');
    expect(FileOpenRequest.instance.path, beforePath);
  });

  testWidgets('页内锚点 `#小节` 也不抢行为', (WidgetTester tester) async {
    await tester.pumpWidget(host('[锚点](#小节)'));
    await tester.pumpAndSettle();

    final int before = FileOpenRequest.instance.revision;
    expect(linkLeavesOf(tester, '锚点'), isEmpty);
    await tapLinkText(tester, '锚点');
    expect(FileOpenRequest.instance.revision, before);
  });

  testWidgets('相对链接的 `#片段` 只取路径部分', (WidgetTester tester) async {
    await tester.pumpWidget(host('[小节](docs/README.md#用法)'));
    await tester.pumpAndSettle();
    await tapLinkText(tester, '小节');
    expect(FileOpenRequest.instance.path, 'docs/README.md');
  });

  testWidgets('hover 到链接时加下划线，移开就收回去', (WidgetTester tester) async {
    await tester.pumpWidget(host('[打开文档](docs/a.md)'));
    await tester.pumpAndSettle();

    final Offset at = tester.getTopLeft(find.text('打开文档')) + const Offset(8, 8);
    final TestGesture mouse =
        await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await tester.pump();

    await mouse.moveTo(at);
    await tester.pumpAndSettle();
    expect(
      linkLeavesOf(tester, '打开文档').first.style?.decoration,
      TextDecoration.underline,
      reason: 'hover 是可点的提示：下划线',
    );

    await mouse.moveTo(const Offset(1, 1));
    await tester.pumpAndSettle();
    expect(
      linkLeavesOf(tester, '打开文档').first.style?.decoration,
      isNot(TextDecoration.underline),
      reason: '移开就收回，免得整段像链接',
    );

    await mouse.removePointer();
    await tester.pumpAndSettle();
  });

  testWidgets('没有工作区作用域时点击不崩：弹一句人话，不发请求',
      (WidgetTester tester) async {
    FileOpenRequest.instance.updateScope(workspaceId: '', workspaceRoot: '');
    await tester.pumpWidget(host('[打开文档](docs/a.md)'));
    await tester.pumpAndSettle();

    final int before = FileOpenRequest.instance.revision;
    await tapLinkText(tester, '打开文档');
    expect(FileOpenRequest.instance.revision, before);
    expect(find.textContaining('无法在当前工作区打开'), findsOneWidget,
        reason: '打不开要给一句人话，而不是静默');
  });

  test('行内解析：链接里可以带强调，href 原样保留', () {
    final List<MdInline> inlines = parseInlines('[**粗**文档](docs/a.md)');
    final MdLink link = inlines.single as MdLink;
    expect(link.href, 'docs/a.md');
    expect(link.children.whereType<MdStrong>(), hasLength(1));
    expect(link.image, isFalse);
  });
}
