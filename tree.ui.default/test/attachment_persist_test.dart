import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/file_kind.dart';
import 'package:tree_ui_default/ui/services/file_meta_cache.dart';
import 'package:tree_ui_default/ui/services/file_open_request.dart';
import 'package:tree_ui_default/ui/text/markdown/embed_card.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';

import 'support/message_feed_test_utils.dart';

/// P5（T3-4 / T5-2）：对话页附件卡 = **同一个 `MdEmbedCard`**，且只靠显示行也能出卡。
///
/// 用户问题（主索引 §0 第 8 条）：带附件的用户消息**切会话 / 重启后附件卡消失**。
/// 根因在 tree.agent（显示行把 `attachments` 硬写成 `null`，T5-1 已修）；
/// 这一侧要保证的是：**只要 `attachments` 有值（哪怕来自显示行、不带内容），卡片就能画出来**，
/// 而且 `null` 时安静地不出卡、不报错。
void main() {
  setUp(() {
    FileMetaCache.instance.clear();
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws',
      workspaceRoot: r'E:\work\tree',
    );
  });

  ChatMessage userWith(List<Attachment>? attachments) => ChatMessage(
    id: 'm1',
    role: 'user',
    content: '这条消息带了附件',
    timestamp: DateTime(2026, 12, 13, 10),
    attachments: attachments,
  );

  Future<void> pump(WidgetTester tester, ChatMessage message) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(body: MessageList(feed: feedOf(<ChatMessage>[message]), revision: 1)),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('附件卡用的是 MdEmbedCard（与 Markdown 内嵌卡同一个控件）',
      (WidgetTester tester) async {
    await pump(
      tester,
      userWith(<Attachment>[
        Attachment(
          name: 'design.png',
          size: 204800,
          type: 'image/png',
          path: '.input/20261201/design.png',
        ),
      ]),
    );

    expect(find.byType(MdEmbedCard), findsOneWidget);
    expect(find.text('design.png'), findsOneWidget, reason: '卡标题 = 附件名');
    expect(
      find.textContaining('200.0 KB'),
      findsOneWidget,
      reason: '大小来自附件元数据（**不发目录请求**：重启后附件可能已不在盘上）',
    );
    expect(find.textContaining('图片'), findsOneWidget, reason: '种类来自 FileKind');
  });

  testWidgets('**只给显示行**（attachments 有值、无内容）也能出卡：切会话 / 重启后仍在',
      (WidgetTester tester) async {
    // 显示行的形状：4 键，没有 base64 / 没有内容字段
    final ChatMessage fromDisplayRow = ChatMessage.fromJson(<String, dynamic>{
      'id': 'msg_1',
      'role': 'user',
      'content': '这条消息带了附件',
      'timestamp': '2026-12-13T10:00:00.000',
      // 与 `tree.agent` 的 `displayRowToJson` 回包同形
      'attachments': <Map<String, dynamic>>[
        <String, dynamic>{
          'name': 'spec.md',
          'size': 1832,
          'type': 'text/markdown',
          'path': '.input/20261201/spec.md',
        },
        <String, dynamic>{
          'name': 'design.png',
          'size': 204800,
          'type': 'image/png',
          'path': '.input/20261201/design.png',
        },
      ],
    });

    await pump(tester, fromDisplayRow);

    expect(
      find.byType(MdEmbedCard),
      findsNWidgets(2),
      reason: '两个附件两张卡 —— 这就是"切会话后附件卡还在"的 UI 侧判据',
    );
    expect(find.text('spec.md'), findsOneWidget);
    expect(find.text('design.png'), findsOneWidget);
    expect(find.textContaining('1.8 KB'), findsOneWidget);
  });

  testWidgets('attachments 为 null ⇒ 不出卡、不报错（老数据 / 无附件的消息）',
      (WidgetTester tester) async {
    await pump(tester, userWith(null));
    expect(find.byType(MdEmbedCard), findsNothing);
    expect(find.text('这条消息带了附件'), findsOneWidget, reason: '正文照常渲染');
  });

  testWidgets('空列表同样不出卡（显示行写成 [] 的形态）', (WidgetTester tester) async {
    await pump(tester, userWith(const <Attachment>[]));
    expect(find.byType(MdEmbedCard), findsNothing);
  });

  testWidgets('附件没有 path（旧数据）⇒ 卡片显示文件名但不挂点击',
      (WidgetTester tester) async {
    final int before = FileOpenRequest.instance.revision;
    await pump(
      tester,
      userWith(<Attachment>[
        Attachment(name: 'legacy.bin', size: 10, type: 'application/octet-stream'),
      ]),
    );

    expect(find.byType(MdEmbedCard), findsOneWidget);
    expect(find.text('legacy.bin'), findsOneWidget);
    // 不可点：没有 MouseRegion 的点击光标 + 点下去不发请求
    await tester.tap(find.byType(MdEmbedCard));
    await tester.pumpAndSettle();
    expect(
      FileOpenRequest.instance.revision,
      before,
      reason: '没有路径就绝不画"看着能点却没反应"的卡',
    );
  });

  testWidgets('有 path 的附件卡点开 → 走 FileOpenRequest（右栏打开）',
      (WidgetTester tester) async {
    await pump(
      tester,
      userWith(<Attachment>[
        Attachment(
          name: 'a.md',
          size: 100,
          type: 'text/markdown',
          path: '.input/20261201/a.md',
        ),
      ]),
    );

    final int before = FileOpenRequest.instance.revision;
    await tester.tap(find.byType(MdEmbedCard));
    await tester.pumpAndSettle();
    expect(FileOpenRequest.instance.revision, before + 1);
    expect(FileOpenRequest.instance.path, '.input/20261201/a.md');
  });

  testWidgets('user 消息的底色规则不变（附件卡改造没动气泡）',
      (WidgetTester tester) async {
    await pump(
      tester,
      userWith(<Attachment>[
        Attachment(name: 'a.md', size: 100, type: 'text/markdown', path: 'a.md'),
      ]),
    );
    // 用户消息仍有一档轻量底色（AppTheme.userBubbleLight），agent 消息没有
    final Iterable<BoxDecoration> decorations = tester
        .widgetList<Container>(find.byType(Container))
        .map((Container c) => c.decoration)
        .whereType<BoxDecoration>();
    expect(
      decorations.any((BoxDecoration d) => d.color == AppTheme.userBubbleLight),
      isTrue,
      reason: '用户消息的底色口径是既有行为，改附件卡不该碰它',
    );
  });

  test('附件 path 带回车/反斜杠也归一到工作区相对路径', () {
    // 显示行里的 path 由上传得到，理论上已经是 `/` 口径；这里钉住"不会因为反斜杠丢掉种类"
    expect(fileKindOf(r'.input\20261201\a.md'), FileKind.markdown);
  });
}
