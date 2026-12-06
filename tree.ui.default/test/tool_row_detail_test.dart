import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tree_ui_default/ui/app_radius.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/detail_selection.dart';
import 'package:tree_ui_default/ui/services/editor_settings.dart';
import 'package:tree_ui_default/ui/services/file_open_request.dart';
import 'package:tree_ui_default/ui/services/tool_row_facts.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/widgets/detail_panel.dart';
import 'package:tree_ui_default/ui/widgets/thinking_card.dart';
import 'package:tree_ui_default/ui/widgets/tool_call_card.dart';

/// 消息流的两行式排版 + 右栏「详情」页。
///
/// 口径（[lib/README.md](../lib/README.md) 不变量 11）：工具调用与思考默认各占**一行**
/// （中文标签 + 关键参数），完整内容不在中栏就地展开，而是点这一行 → 右栏「详情」页；
/// 悬停要有呼应——**只换文字颜色**（图标提亮 + 标签转正文色），不铺任何底色
/// （用户 2026-12-05：「工具由卡片改成纯文本（但要保留各工具前的标识）」）。
ChatMessage toolMessage({
  String id = 't1',
  String name = 'read',
  // 参数键名按核心工具 schema 写（builtin_tools.dart 的 read/write/edit 都用
  // file_path，不是 path）——臆想的键名取不到参数，行正文与行尾增量都会是空的。
  Map<String, dynamic> args =
      const <String, dynamic>{'file_path': 'lib/main.dart'},
  String result = '',
  bool running = false,
}) =>
    ChatMessage(
      id: id,
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026, 10, 2, 21, 39),
      kind: 'tool',
      toolName: name,
      toolArguments: args,
      toolResult: result,
      toolRunning: running,
    );

ChatMessage thinkingMessage({
  String id = 'k1',
  String text = '先看看 team 的字段，再决定怎么改',
  bool streaming = false,
}) =>
    ChatMessage(
      id: id,
      role: 'assistant',
      content: text,
      timestamp: DateTime(2026, 10, 2, 21, 39),
      kind: 'thinking',
      isStreaming: streaming,
    );

Widget rowOf(ChatMessage m) =>
    m.kind == 'tool' ? ToolCallCard(message: m) : ThinkingCard(message: m);

Future<void> pumpRow(WidgetTester tester, ChatMessage m) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(body: ListView(children: <Widget>[rowOf(m)])),
  ));
}

/// 一边是中栏的行、一边是右栏的详情页（真实布局就是这个关系）
Future<void> pumpRowWithDetail(WidgetTester tester, ChatMessage m) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Row(
        children: <Widget>[
          Expanded(child: rowOf(m)),
          const SizedBox(width: 320, child: DetailPanel()),
        ],
      ),
    ),
  ));
}

/// 行尾增量（`+3 -2`）的纯文本；没有这一块时给 null。
///
/// 增量是**分段着色**的富文本（加行绿 / 删行红，见 `_diffStat`），所以断言走
/// `TextSpan.toPlainText()`，与着色方式无关。
String? diffStatOf(WidgetTester tester, {String id = 't1'}) {
  final Finder f = find.byKey(ValueKey<String>('tool-diff-$id'));
  if (f.evaluate().isEmpty) return null;
  return tester.widget<Text>(f).textSpan?.toPlainText();
}

/// 详情页里出现过的某段可选文本
/// 某段文本出现在可选文本里（纯文本与富文本都要认：详情页的变更块着色后走 textSpan）。
bool hasSelectableText(WidgetTester tester, String expected) => tester
    .widgetList<SelectableText>(find.byType(SelectableText))
    .any(
      (SelectableText t) => (t.data ?? t.textSpan?.toPlainText()) == expected,
    );

void main() {
  setUp(() async {
    DetailSelection.instance.clear();
    // 同一条工具行会跨用例复用同一个消息 id（'t1'）：增量缓存按 id 记账，
    // 不清就会串味（上一个用例的 `+3 -2` 跑到下一个用例的空行上）
    ToolDiffStatCache.clear();
    // 「打开文件」是全局请求：作用域按用例显式给，跑完还原成"没有作用域"
    FileOpenRequest.instance.updateScope(workspaceId: '', workspaceRoot: '');
    // 文本高亮色也是全局单例：每个用例都从出厂值（#6FB8F1）出发
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await EditorSettings.instance.load();
  });

  group('临时员工（subagent）工具行', () {
    testWidgets('详情页摊开**完整 task**：长任务不再打省略号（右侧详情就是看全文的地方）',
        (WidgetTester tester) async {
      // 撑到 400 字以上（旧口径正好在那里截断加「…」），并保留真实 subagent 任务书里常见的换行
      final String longTask = List<String>.generate(
        12,
        (int i) =>
            '第 ${i + 1} 段：这一段是为了把 task 撑到 400 字以上，并保留真实任务书里常见的换行与分点，'
            '以便验证详情页确实摊开了全文而不是截断。',
      ).join('\n');
      expect(longTask.length, greaterThan(400),
          reason: '必须超过旧的截断线（400 字），否则这条用例测不到东西');
      await pumpRowWithDetail(
        tester,
        toolMessage(
          id: 'sub1',
          name: 'subagent',
          args: <String, dynamic>{
            'task': longTask,
            'subagent_id': 'sub_1791018557990_6bdd4c_6da',
          },
          // 注意：不能给 running: true —— 卡片在转圈，`pumpAndSettle` 永远不会 settle。
        ),
      );

      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();

      expect(find.text('调用参数'), findsOneWidget);
      expect(hasSelectableText(tester, longTask), isTrue,
          reason: '详情页要给全文（用户 2026-10-03：「subagent 的工具调用详情的 task 过长会打省略号'
              '（在现在的右侧查看详情的设计下，没必要省略了）」）');
      expect(
        hasSelectableText(tester, '${longTask.substring(0, 400)}…'),
        isFalse,
        reason: '旧的"400 字 + 省略号"截断必须消失',
      );
      expect(
        hasSelectableText(tester, 'sub_1791018557990_6bdd4c_6da'),
        isTrue,
        reason: '复用的 subagent_id 照旧给出来',
      );
    });

    testWidgets('中文标签是「临时员工」，正文给 task；行尾不给增量',
        (WidgetTester tester) async {
      await pumpRow(
        tester,
        toolMessage(
          name: 'subagent',
          args: const <String, dynamic>{
            'task': '把 a.dart 里的旧 API 全部换成新 API',
          },
        ),
      );

      expect(find.text('临时员工'), findsOneWidget);
      expect(find.text('把 a.dart 里的旧 API 全部换成新 API'), findsOneWidget);
      expect(
        toolDiffStat('subagent', const <String, dynamic>{'task': 'x'}),
        isNull,
        reason: '不是编辑/写入类工具，行尾宁缺勿假（不给 +0 -0）',
      );
    });

    testWidgets('复用与后台在行里能一眼看出来', (WidgetTester tester) async {
      await pumpRow(
        tester,
        toolMessage(
          name: 'subagent',
          args: const <String, dynamic>{
            'subagent_id': 'sub_1790_ab_1',
            'background': true,
            'task': '接着把剩下的两个文件改完',
          },
        ),
      );

      expect(
        find.text('复用 sub_1790_ab_1 · 后台 · 接着把剩下的两个文件改完'),
        findsOneWidget,
      );
    });

    testWidgets('只有复用入口没有 task：行里只写复用入口，不留空行',
        (WidgetTester tester) async {
      await pumpRow(
        tester,
        toolMessage(
          name: 'subagent',
          args: const <String, dynamic>{'subagent_id': 'sub_9'},
        ),
      );

      expect(find.text('复用 sub_9'), findsOneWidget);
    });
  });

  group('工具行只占一行（数据同行，行间由连接线串起）', () {
    testWidgets('中文标签 + 关键参数，不把参数表和结果铺开',
        (WidgetTester tester) async {
      await pumpRow(
        tester,
        toolMessage(result: '第一行\n第二行不该出现在行里'),
      );

      // 文件动作说完成时口径（用户 2026-12-05）：读取 → 已读取
      expect(find.text('已读取'), findsOneWidget);
      // 用户 2026-12-06：「文件只留文件名，不带完整路径」
      expect(find.text('main.dart'), findsOneWidget);
      expect(find.text('lib/main.dart'), findsNothing,
          reason: '完整路径只留在悬停提示与详情页里');
      expect(find.textContaining('第二行不该出现在行里'), findsNothing,
          reason: '一行只给关键参数，完整结果去详情页');
      expect(find.byType(SelectableText), findsNothing);
    });

    testWidgets('编辑类工具：标签 + 文件名同行，行尾给增量',
        (WidgetTester tester) async {
      await pumpRow(
        tester,
        toolMessage(
          name: 'edit',
          args: const <String, dynamic>{
            'file_path': 'a.dart',
            'old_text': 'old1\nold2',
            'new_text': 'new1\nnew2\nnew3',
          },
        ),
      );

      expect(find.text('已编辑'), findsOneWidget);
      expect(find.text('a.dart'), findsOneWidget, reason: '行正文取 file_path');
      expect(diffStatOf(tester), '+3 -2');
      // 单行：标签与文件名在同一行里（横向并排，不是上下两行）
      expect(
        (tester.getCenter(find.text('已编辑')).dy -
                tester.getCenter(find.text('a.dart')).dy)
            .abs(),
        lessThan(2),
        reason: '标签与关键参数必须在同一行（不再拆第二行）',
      );
    });

    testWidgets('edit 单行替换 ⇒ +1 -1', (WidgetTester tester) async {
      await pumpRow(
        tester,
        toolMessage(
          name: 'edit',
          args: const <String, dynamic>{
            'file_path': '.self/memory.md',
            'old_text': '旧的一行',
            'new_text': '新的一行',
          },
        ),
      );

      expect(diffStatOf(tester), '+1 -1');
    });

    testWidgets('write ⇒ +N（整段内容行数），行尾没有 - 一侧',
        (WidgetTester tester) async {
      await pumpRow(
        tester,
        toolMessage(
          name: 'write',
          args: const <String, dynamic>{
            'file_path': 'notes/todo.md',
            'content': '第一行\n第二行\n',
          },
        ),
      );

      expect(find.text('已写入'), findsOneWidget);
      expect(diffStatOf(tester), '+2');
    });

    testWidgets('取不到参数时行尾不显示 +0 -0（只显示能确定的一侧或什么都不显示）',
        (WidgetTester tester) async {
      // 参数缺失（老键名 / 被截断）：宁可什么都不显示
      await pumpRow(
        tester,
        toolMessage(
          name: 'edit',
          args: const <String, dynamic>{'file_path': 'a.dart'},
        ),
      );
      expect(diffStatOf(tester), isNull);

      // 只拿到旧文本：只显示 -N（没有文件名 ⇒ 退回单行，增量落在行尾）
      await pumpRow(
        tester,
        toolMessage(
          name: 'edit',
          args: const <String, dynamic>{'old_text': 'l1\nl2\nl3'},
        ),
      );
      expect(diffStatOf(tester), '-3');
    });

    testWidgets('运行中的工具行给进度圈', (WidgetTester tester) async {
      await pumpRow(tester, toolMessage(running: true));

      expect(
        find.descendant(
          of: find.byType(ToolCallCard),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.chevron_right), findsNothing);
    });

    testWidgets('悬停有呼应：图标从半透明提亮到实色', (WidgetTester tester) async {
      await pumpRow(tester, toolMessage());
      Icon icon() =>
          tester.widget<Icon>(find.byIcon(Icons.description_outlined));
      final Color idle = icon().color!;

      final TestGesture gesture =
          await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await tester.pump();
      await gesture.moveTo(tester.getCenter(find.byType(ToolCallCard)));
      await tester.pump();

      expect(icon().color, isNot(idle), reason: '鼠标附上来要有变化');
    });
  });

  group('文件类工具行（用户 2026-12-06：只留文件名 + 前面加文件标识 + 增量挨着）', () {
    toolFixture() => toolMessage(
      id: 'f1',
      name: 'edit',
      args: <String, dynamic>{
        'file_path': 'proj/app/lib/src/harness.js',
        'old_text': List<String>.filled(44, 'old();').join('\n'),
        'new_text': 'new();',
      },
    );

    testWidgets('行里只有文件名，完整路径一个字都不露', (WidgetTester tester) async {
      await pumpRow(tester, toolFixture());

      expect(find.text('已编辑'), findsOneWidget);
      expect(find.text('harness.js'), findsOneWidget);
      expect(
        find.textContaining('proj/app/lib/src/harness.js'),
        findsNothing,
        reason: '完整路径只挂在悬停提示（Tooltip）与详情页上，不占行里的宽度',
      );
    });

    testWidgets('文件名前面有文件标识（与文件树同一套类型图标）',
        (WidgetTester tester) async {
      await pumpRow(tester, toolFixture());

      // .js 在文件树里是「源码」一档（Icons.code）
      expect(
        find.descendant(
          of: find.byType(ToolCallCard),
          matching: find.byIcon(Icons.code),
        ),
        findsOneWidget,
        reason: '文件标识必须和右栏文件树同口径（靠形状区分，颜色跟主题走）',
      );
    });

    testWidgets('增量紧跟在文件名后面，不被推到行尾', (WidgetTester tester) async {
      await pumpRow(tester, toolFixture());

      final double nameRight = tester.getTopRight(find.text('harness.js')).dx;
      final double statLeft = tester
          .getTopLeft(find.byKey(const ValueKey<String>('tool-diff-f1')))
          .dx;
      expect(statLeft - nameRight, lessThan(16),
          reason: '「+x -x」不要隔太远（旧实现被 Expanded 顶到了行尾）');
      expect(diffStatOf(tester, id: 'f1'), '+1 -44');
    });

    testWidgets('切一次会话也不丢增量：显示行没有参数时按消息 id 取缓存',
        (WidgetTester tester) async {
      // ① 先来一条**全量**消息（流式 / 详情端点都是这个形状）：这一刻增量被记账
      await pumpRow(tester, toolFixture());
      expect(ToolDiffStatCache.of('f1'), '+1 -44');

      // ② 切会话后再回来：列表端点回的是显示行（没有 tool_arguments，只有 preview）
      final ChatMessage displayRow = ChatMessage(
        id: 'f1',
        role: 'assistant',
        content: '',
        timestamp: DateTime(2026, 12, 6, 16, 0),
        kind: 'tool',
        toolName: 'edit',
        preview: 'proj/app/lib/src/harness.js',
      );
      await pumpRow(tester, displayRow);

      expect(diffStatOf(tester, id: 'f1'), '+1 -44',
          reason: '用户 2026-12-06：「加缓存（不要切一次会话就丢）」');
      expect(find.text('harness.js'), findsOneWidget,
          reason: '文件名也得从 preview 兜底取回来');
    });

    testWidgets('增量的**权威来源是显示行自带的 diff**（切会话 / 重启都在，不必点开详情）',
        (WidgetTester tester) async {
      // 用户 2026-12-06：「发现现在 「+x -x」要点开看一次详情才会被缓存」——
      // 现在 `tree.agent` 把增量写进显示行（`ChatMessage.diff`），首屏就有
      ToolDiffStatCache.clear();
      final ChatMessage displayRow = ChatMessage(
        id: 'f2',
        role: 'assistant',
        content: '',
        timestamp: DateTime(2026, 12, 6, 16, 0),
        kind: 'tool',
        toolName: 'edit',
        preview: 'proj/app/lib/src/harness.js',
        diff: '+44 -0',
      );
      await pumpRow(tester, displayRow);

      expect(diffStatOf(tester, id: 'f2'), '+44 -0');
      // 参数在场时以现算为准（详情端点回来的全量消息）
      final ChatMessage full = ChatMessage(
        id: 'f2',
        role: 'assistant',
        content: '',
        timestamp: DateTime(2026, 12, 6, 16, 0),
        kind: 'tool',
        toolName: 'edit',
        preview: 'proj/app/lib/src/harness.js',
        diff: '+44 -0',
        toolArguments: <String, dynamic>{
          'file_path': 'proj/app/lib/src/harness.js',
          'old_text': 'a\nb',
          'new_text': 'c',
        },
      );
      await pumpRow(tester, full);
      expect(diffStatOf(tester, id: 'f2'), '+1 -2');
    });

    testWidgets('edit 点**文件名**：打开文件 + 带上锚点 + 要求框选对应行',
        (WidgetTester tester) async {
      FileOpenRequest.instance
          .updateScope(workspaceId: 'ws-1', workspaceRoot: '/ws');

      await pumpRow(tester, toolFixture());
      await tester.tap(find.text('harness.js'));
      await tester.pumpAndSettle();

      expect(FileOpenRequest.instance.path, 'proj/app/lib/src/harness.js');
      expect(FileOpenRequest.instance.selectLine, isTrue,
          reason: '用户 2026-12-06：「对应行要框选」');
      expect(FileOpenRequest.instance.needle, isNotEmpty,
          reason: '行号要读文件后才算得出来，所以把 new_text 交给右栏去定位');
      expect(DetailSelection.instance.message, isNull,
          reason: '点文件名走文件页，不进详情');
    });

    testWidgets('edit 点行内其它地方：仍然进详情页', (WidgetTester tester) async {
      FileOpenRequest.instance
          .updateScope(workspaceId: 'ws-1', workspaceRoot: '/ws');
      final int before = FileOpenRequest.instance.revision;

      await pumpRowWithDetail(tester, toolFixture());
      // 点标签（不在文件名上）
      await tester.tap(find.text('已编辑'));
      await tester.pumpAndSettle();

      expect(FileOpenRequest.instance.revision, before);
      expect(DetailSelection.instance.selectedId, 'f1');
      expect(find.text('调用参数'), findsOneWidget);
    });

    testWidgets('文件名用「文件名高亮」（出厂 #6FB8F1），与主题色、「文本高亮」都解耦',
        (WidgetTester tester) async {
      await pumpRow(tester, toolFixture());

      Color nameColor() =>
          tester.widget<Text>(find.text('harness.js')).style!.color!;

      // 常态压暗一档（0.92），只看色相
      expect(nameColor().withValues(alpha: 1), const Color(0xFF6FB8F1));
      expect(nameColor().withValues(alpha: 1), isNot(
        Theme.of(tester.element(find.byType(ToolCallCard))).colorScheme.primary,
      ), reason: '不再继承全局高亮色（默认荧光绿）');
      expect(nameColor().withValues(alpha: 1), isNot(
        EditorSettings.instance.textHighlightColor,
      ), reason: '用户 2026-12-06：「还是再拆一类」——文件名与文本高亮是两个色');

      // 设置一改，行里立刻跟上（ToolCallCard 监听着 EditorSettings）
      await EditorSettings.instance.setFileNameHex('E05252');
      await tester.pump();
      expect(nameColor().withValues(alpha: 1), const Color(0xFFE05252));
    });

    testWidgets('点开详情后：行内文字用「文本高亮」（白），文件名仍是「文件名高亮」（蓝）',
        (WidgetTester tester) async {
      await pumpRowWithDetail(tester, toolFixture());
      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();

      final Text label = tester.widget<Text>(
        find.descendant(
          of: find.byType(ToolCallCard),
          matching: find.text('已编辑'),
        ),
      );
      expect(label.style?.color, EditorSettings.instance.textHighlightColor);
      expect(label.style?.color, const Color(0xFFFFFFFF),
          reason: '「文本高亮」出厂白（用户：点击工具查看详情后文本变绿不好看）');
      expect(
        tester.widget<Text>(find.text('harness.js')).style!.color!
            .withValues(alpha: 1),
        const Color(0xFF6FB8F1),
        reason: '文件名那一类不受选中态影响，仍是 #6FB8F1',
      );
    });

    testWidgets('read 点了直接在「文件」页打开，并定位到 start_line',
        (WidgetTester tester) async {
      FileOpenRequest.instance
          .updateScope(workspaceId: 'ws-1', workspaceRoot: '/ws');
      final int before = FileOpenRequest.instance.revision;

      await pumpRow(
        tester,
        toolMessage(
          id: 'r1',
          name: 'read',
          args: const <String, dynamic>{
            'path': 'lib/harness.js',
            'start_line': 12,
            'line_count': 40,
          },
        ),
      );
      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();

      expect(FileOpenRequest.instance.revision, before + 1);
      expect(FileOpenRequest.instance.path, 'lib/harness.js');
      expect(FileOpenRequest.instance.line, 12);
      expect(FileOpenRequest.instance.selectLine, isTrue,
          reason: '用户 2026-12-06：「read 工具导航后对应行也要框选」');
      expect(DetailSelection.instance.message, isNull,
          reason: 'read 不再绕详情页（用户 2026-12-06 定稿）');
    });

    testWidgets('write 点了也直接打开文件（从第 1 行看起）',
        (WidgetTester tester) async {
      FileOpenRequest.instance
          .updateScope(workspaceId: 'ws-1', workspaceRoot: '/ws');

      await pumpRow(
        tester,
        toolMessage(
          id: 'w1',
          name: 'write',
          args: const <String, dynamic>{
            'path': 'notes/todo.md',
            'content': '第一行\n',
          },
        ),
      );
      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();

      expect(FileOpenRequest.instance.path, 'notes/todo.md');
      expect(FileOpenRequest.instance.line, 1);
      expect(FileOpenRequest.instance.selectLine, isFalse,
          reason: 'write 是整篇新写，框第 1 行没有意义');
    });

    testWidgets('edit 点了仍然进详情页（diff 才是它的价值）',
        (WidgetTester tester) async {
      FileOpenRequest.instance
          .updateScope(workspaceId: 'ws-1', workspaceRoot: '/ws');

      await pumpRowWithDetail(tester, toolFixture());
      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();

      expect(DetailSelection.instance.selectedId, 'f1');
      expect(find.text('调用参数'), findsOneWidget);
    });

    testWidgets('详情页有「打开 <文件名>」按钮：点了在「文件」页打开同一个文件',
        (WidgetTester tester) async {
      FileOpenRequest.instance
          .updateScope(workspaceId: 'ws-1', workspaceRoot: '/ws');
      final int before = FileOpenRequest.instance.revision;

      await pumpRowWithDetail(tester, toolFixture());
      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();

      final Finder openButton =
          find.byKey(const ValueKey<String>('tool-detail-open-file'));
      expect(openButton, findsOneWidget);
      expect(find.text('打开 harness.js'), findsOneWidget,
          reason: '按钮文案是「打开 <file_name>」');

      await tester.tap(openButton);
      await tester.pumpAndSettle();

      expect(FileOpenRequest.instance.revision, before + 1);
      expect(FileOpenRequest.instance.path, 'proj/app/lib/src/harness.js');
    });

    testWidgets('不是文件类工具就没有这个按钮', (WidgetTester tester) async {
      await pumpRowWithDetail(
        tester,
        toolMessage(name: 'terminal', args: const <String, dynamic>{
          'purpose': '跑测试',
          'command': 'flutter test',
        }),
      );
      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('tool-detail-open-file')),
        findsNothing,
      );
    });
  });

  group('思考行', () {
    testWidgets('一行摘要（去掉 markdown 标记）', (WidgetTester tester) async {
      await pumpRow(
        tester,
        thinkingMessage(text: '## 先看字段\n后面还有一大段不该显示'),
      );

      expect(find.text('思考'), findsOneWidget);
      expect(find.text('先看字段'), findsOneWidget);
      expect(find.textContaining('后面还有一大段'), findsNothing);
    });

    testWidgets('思考中：标签变「思考中」并转圈', (WidgetTester tester) async {
      await pumpRow(tester, thinkingMessage(streaming: true));

      expect(find.text('思考中'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });
  });

  group('点击 → 右栏详情页', () {
    testWidgets('工具：完整参数与完整结果都在详情页', (WidgetTester tester) async {
      await pumpRowWithDetail(
        tester,
        toolMessage(
          name: 'edit',
          args: const <String, dynamic>{
            'file_path': 'lib/team/team_service.dart',
            'old_text': '旧的一段',
            'new_text': '新的一段',
          },
          result: '{"content": "改完了，共 1 处"}',
        ),
      );

      // 点之前：详情页是空态，参数正文一个字都不在中栏
      expect(find.text('点中栏的工具调用或思考'), findsOneWidget);
      expect(find.text('调用参数'), findsNothing);

      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();

      expect(find.text('调用参数'), findsOneWidget);
      expect(find.text('执行结果'), findsOneWidget);
      expect(hasSelectableText(tester, 'lib/team/team_service.dart'), isTrue,
          reason: '「文件」取 file_path');
      expect(hasSelectableText(tester, '旧的一段'), isTrue,
          reason: '「查找」取 old_text');
      expect(hasSelectableText(tester, '新的一段'), isTrue,
          reason: '「替换」取 new_text');
      expect(hasSelectableText(tester, '改完了，共 1 处'), isTrue,
          reason: '结果要走可读字段，不是原始 JSON');
      expect(DetailSelection.instance.selectedId, 't1');
    });

    testWidgets('写入：详情页摊开**内容本身**（不再只给"内容长度"）', (
      WidgetTester tester,
    ) async {
      await pumpRowWithDetail(
        tester,
        toolMessage(
          name: 'write',
          args: const <String, dynamic>{
            'file_path': 'lib/a.dart',
            'content': 'class A {\n  int x = 1;\n}\n',
          },
          result: '已写入 lib/a.dart（24 字节，3 行）',
        ),
      );

      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();

      expect(find.text('变更'), findsOneWidget);
      expect(
        hasSelectableText(tester, 'class A {\n  int x = 1;\n}\n'),
        isTrue,
        reason: '写入的内容必须能看到（用户 2026-10-04：「写入的具体内容呢？」）',
      );
      expect(find.textContaining('3 行'), findsWidgets, reason: '行数摘要照旧给');
    });

    testWidgets('编辑：拿不到文件时如实说明，并退回「查找 / 替换」参数视图', (
      WidgetTester tester,
    ) async {
      // 这个夹具的 DetailPanel 没有工作空间 ⇒ 读不到文件 ⇒ 不许编一份像 diff 的东西
      await pumpRowWithDetail(
        tester,
        toolMessage(
          name: 'edit',
          args: const <String, dynamic>{
            'file_path': 'lib/a.dart',
            'old_text': 'old();',
            'new_text': 'new();',
          },
        ),
      );

      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('上下文不可得'),
        findsOneWidget,
        reason: '拿不到就直说，别让用户以为看到的是完整 diff',
      );
      expect(hasSelectableText(tester, 'old();'), isTrue, reason: '旧行（-）');
      expect(hasSelectableText(tester, 'new();'), isTrue, reason: '新行（+）');
      expect(find.text('-'), findsOneWidget);
      expect(find.text('+'), findsOneWidget);
    });

    testWidgets('再点一次同一条工具行 = 取消选中（不用去详情页点「关闭详情」）', (
      WidgetTester tester,
    ) async {
      await pumpRowWithDetail(tester, toolMessage(result: '结果'));

      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();
      expect(DetailSelection.instance.selectedId, 't1');
      expect(find.text('调用参数'), findsOneWidget);

      // 再点一次同一条：取消（详情页回到空态，右键「关闭详情」那颗键都不用碰）
      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();
      expect(DetailSelection.instance.message, isNull);
      expect(find.text('点中栏的工具调用或思考'), findsOneWidget);
      expect(find.text('调用参数'), findsNothing);
    });

    testWidgets('思考行同一口径：再点一次也取消', (WidgetTester tester) async {
      await pumpRowWithDetail(tester, thinkingMessage(text: '理由'));
      await tester.tap(find.byType(ThinkingCard));
      await tester.pumpAndSettle();
      expect(DetailSelection.instance.selectedId, 'k1');
      await tester.tap(find.byType(ThinkingCard));
      await tester.pumpAndSettle();
      expect(DetailSelection.instance.message, isNull);
    });

    testWidgets('思考：详情页给完整推理内容', (WidgetTester tester) async {
      await pumpRowWithDetail(
        tester,
        thinkingMessage(text: '第一段理由\n\n第二段理由（完整内容）'),
      );

      await tester.tap(find.byType(ThinkingCard));
      await tester.pumpAndSettle();

      expect(find.byType(ThinkingDetail), findsOneWidget);
      // 完整推理走自研 markdown：断言 MarkdownText 拿到的原文，而不是屏幕上被
      // 折行 / 渲染后的碎片
      final MarkdownText body = tester.widget<MarkdownText>(find.descendant(
        of: find.byType(ThinkingDetail),
        matching: find.byType(MarkdownText),
      ));
      expect(body.data, '第一段理由\n\n第二段理由（完整内容）');
    });

    testWidgets('关闭按钮清空选中，详情页回到空态', (WidgetTester tester) async {
      await pumpRowWithDetail(tester, toolMessage());
      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();
      expect(find.text('调用参数'), findsOneWidget);

      await tester.tap(find.byTooltip('关闭详情'));
      await tester.pumpAndSettle();

      expect(DetailSelection.instance.message, isNull);
      expect(find.text('点中栏的工具调用或思考'), findsOneWidget);
    });

    testWidgets('选中的那一行只换文字颜色（不铺底色）', (WidgetTester tester) async {
      await pumpRowWithDetail(tester, toolMessage());
      final ColorScheme cs = Theme.of(
        tester.element(find.byType(ToolCallCard)),
      ).colorScheme;

      // 纯文本口径（用户 2026-12-05「工具由卡片改成纯文本 / 文本高亮，非背景」）：
      // 行里没有任何画底的容器——既没有 Material 卡片底，也没有整行薄涂
      expect(
        find.descendant(
          of: find.byType(ToolCallCard),
          matching: find.byType(AnimatedContainer),
        ),
        findsNothing,
      );

      // 标签是这一行的"叫什么"：常态是次级灰
      Text labelOf() => tester.widget<Text>(
        find.descendant(
          of: find.byType(ToolCallCard),
          matching: find.text('已读取'),
        ),
      );
      expect(labelOf().style?.color, cs.onSurfaceVariant);

      // 悬停：提亮到正文墨色（仍然不铺底）
      final TestGesture mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: tester.getCenter(find.byType(ToolCallCard)));
      await tester.pumpAndSettle();
      expect(labelOf().style?.color, cs.onSurface);
      await mouse.moveTo(Offset.zero);
      await mouse.removePointer();
      await tester.pumpAndSettle();

      // 选中：换成**文本高亮色**（用户 2026-12-06：不再借用主题色 —
      // 「点击工具查看详情后文本变绿不是很好看」）；行首工具标识（图标）照旧在
      await tester.tap(find.byType(ToolCallCard));
      await tester.pumpAndSettle();
      expect(labelOf().style?.color, EditorSettings.instance.textHighlightColor);
      expect(
        labelOf().style?.color,
        isNot(cs.primary),
        reason: '高亮色与主题色是两项设置，默认值不同（#6FB8F1 vs 荧光绿）',
      );
      expect(
        find.descendant(
          of: find.byType(ToolCallCard),
          matching: find.byType(Icon),
        ),
        findsWidgets,
      );
      expect(
        find.descendant(
          of: find.byType(ToolCallCard),
          matching: find.byType(AnimatedContainer),
        ),
        findsNothing,
      );
    });
  });

  group('派生的显示文本（纯函数）', () {
    test('中文短名认不出工具时退回原名，空名给「工具」', () {
      expect(toolLabel('read'), '读取');
      expect(toolLabel('terminal'), '运行命令');
      expect(toolLabel('weird_tool'), 'weird_tool');
      expect(toolLabel(''), '工具');
    });

    test('一行正文取最关键参数（read/write/edit 用核心的 file_path），grep 带搜索词与路径',
        () {
      expect(
        toolLineValue(toolMessage(
          name: 'read',
          args: const <String, dynamic>{'file_path': 'lib/main.dart'},
        )),
        'lib/main.dart',
      );
      expect(
        toolLineValue(toolMessage(
          name: 'grep',
          args: const <String, dynamic>{'pattern': 'team_id', 'path': 'lib'},
        )),
        'team_id  ·  lib',
      );
      expect(
        toolLineValue(toolMessage(
          name: 'terminal',
          args: const <String, dynamic>{'cmd': 'flutter test'},
        )),
        'flutter test',
      );
      // 有 purpose 时行里给 purpose，命令原文留给详情页
      expect(
        toolLineValue(toolMessage(
          name: 'terminal',
          args: const <String, dynamic>{'purpose': '跑单元测试', 'command': 'flutter test'},
        )),
        '跑单元测试',
      );
      // 认不出的工具没有关键参数时，退回结果摘要（别留一行空白）
      expect(
        toolLineValue(toolMessage(name: 'weird', args: const {}, result: '{"content": "做完了"}')),
        '做完了',
      );
    });

    test('增量只给编辑/写入，并直接吃真实核心 schema 的键名', () {
      // 下面两个 map 就是核心 builtin_tools.dart 里 edit / write 的 invocation JSON：
      // edit 在 176-194 行（file_path / old_text / new_text / replace_all），
      // write 在 162-169 行（file_path / content）。
      const Map<String, dynamic> editInvocation = <String, dynamic>{
        'file_path': '.self/memory.md',
        'old_text': '第一行\n第二行',
        'new_text': '换成一行',
        'replace_all': false,
      };
      expect(toolDiffStat('edit', editInvocation), '+1 -2');

      const Map<String, dynamic> writeInvocation = <String, dynamic>{
        'file_path': 'notes/todo.md',
        'content': '第一行\n第二行\n',
      };
      expect(toolDiffStat('write', writeInvocation), '+2');

      // 臆想的键名（别的生态的 path/old_string/new_string）不是数据来源
      expect(
        toolDiffStat('edit', <String, dynamic>{
          'path': 'a.dart',
          'old_string': 'a',
          'new_string': 'b\nc',
        }),
        isNull,
      );
      expect(toolDiffStat('write', <String, dynamic>{'path': 'a'}), isNull);
      expect(toolDiffStat('read', <String, dynamic>{'file_path': 'x'}), isNull);
      expect(toolDiffStat('write', <String, dynamic>{'content': ''}), isNull);
    });

    test('edit 的加减两侧：单行 +1 -1，三行换两行 +2 -3', () {
      expect(
        toolDiffStat('edit', <String, dynamic>{
          'old_text': '同一行',
          'new_text': '也是同一行',
        }),
        '+1 -1',
      );
      expect(
        toolDiffStat('edit', <String, dynamic>{
          'old_text': 'l1\nl2\nl3',
          'new_text': 'n1\nn2',
        }),
        '+2 -3',
      );
      // 三行删成空串 = 有效编辑：+0 -3（两侧都给参数时保持 +A -B 格式）
      expect(
        toolDiffStat('edit', <String, dynamic>{
          'old_text': 'l1\nl2\nl3',
          'new_text': '',
        }),
        '+0 -3',
      );
    });

    test('缺参数时不给增量（不显示 +0 -0），只给一侧时只显示那一侧', () {
      expect(toolDiffStat('edit', null), isNull);
      expect(toolDiffStat('edit', const <String, dynamic>{}), isNull);
      expect(toolDiffStat('edit', const <String, dynamic>{'file_path': 'a.dart'}),
          isNull);
      expect(
        toolDiffStat('edit', const <String, dynamic>{'old_text': 'l1\nl2'}),
        '-2',
      );
      expect(toolDiffStat('edit', const <String, dynamic>{'new_text': 'n1'}), '+1');
      expect(
        toolDiffStat('edit',
            const <String, dynamic>{'old_text': '', 'new_text': ''}),
        isNull,
      );
      expect(toolDiffStat('write', const <String, dynamic>{'file_path': 'x'}), isNull);
      expect(toolDiffStat('write', null), isNull);
      expect(toolDiffStat('terminal', const <String, dynamic>{'cmd': 'ls'}), isNull);
    });

    test('行数口径与核心 LineSplitter 一致：末尾换行不多算、空行照算', () {
      expect(countTextLines(''), 0);
      expect(countTextLines('a'), 1);
      expect(countTextLines('a\n'), 1);
      expect(countTextLines('a\nb'), 2);
      expect(countTextLines('a\n\nb'), 3);
      expect(countTextLines('a\n\n'), 2);
      expect(countTextLines('\n'), 1);
      expect(countTextLines('a\r\nb\r\n'), 2);
      expect(countTextLines('a\rb'), 2);
      expect(countTextLines('a\r'), 1);
    });

    test('思考摘要：去 markdown 标记、压空白、超长截断', () {
      expect(thinkingSummary('## 标题\n正文'), '标题');
      expect(thinkingSummary('**加粗** 与 `代码`'), '加粗 与 代码');
      final String long = List<String>.filled(100, '字').join();
      expect(thinkingSummary(long).length, 41, reason: '40 字 + 省略号');
    });
  });

  group('右栏「详情」窗口的接线（源钉）', () {
    final String panel =
        File('lib/ui/widgets/file_panel.dart').readAsStringSync();
    final String page = File('lib/ui/pages/main_page.dart').readAsStringSync();
    final String host =
        File('lib/ui/widgets/right_panel_host.dart').readAsStringSync();

    test('右栏窗口化：FilePanel 只剩「文件」身体，不再有顶层页签', () {
      // 用户 2026-10-18：右栏不再是六页签的一根栏，而是窗口宿主。
      expect(panel.contains('_tabController'), isFalse,
          reason: '顶层页签已撤，改由 RightPanelHost 的窗口 chip 承担');
      expect(panel.contains("const Tab(text: '详情')"), isFalse);
      // 用户 2026-10-19：Git 历史 / Todo 也从文件窗移出；Git 已于 2026-10-25 下线。
      // 文件窗只留"看文件"这一件事，TickerProvider + TabController 一并撤掉。
      expect(panel.contains("Tab(text: 'Git 历史')"), isFalse);
      expect(panel.contains("Tab(text: 'Todo')"), isFalse);
      // 只钉「Material TabBar 组件」，不钉方法名：`_buildViewerTabBar` 是查看器
      // 上方的自绘 tab 条容器（`_buildFileTabStrip` 的宿主），不是顶层页签。
      expect(
        RegExp(r'(^|[^A-Za-z0-9_])TabBar(?![A-Za-z0-9_])').hasMatch(panel),
        isFalse,
        reason: '顶层已不用 Material TabBar；自绘 tab 条的方法名不算',
      );
    });

    test('Git 历史已下线；Todo 仍为独立窗口', () {
      // 2026-10-25：git 路由/API 已删除，右栏不再提供 Git 历史窗口。
      expect(page.contains("id: 'git'"), isFalse);
      expect(page.contains('GitHistory('), isFalse);
      expect(page.contains("id: 'todo'"), isTrue);
      expect(page.contains('TodoPanel('), isTrue);
      // 文件窗不再透传 git/todo 刷新触发
      expect(panel.contains('gitRefreshTrigger'), isFalse);
      expect(panel.contains('todoRefreshTrigger'), isFalse);
    });

    test('文件窗支持多文件（tab 条），分屏仍是同一文件的第二个视图', () {
      // 用户 2026-10-19：「支持多文件同时存在（目前仅支持单文件+二分屏）」
      expect(panel.contains('_openFiles'), isTrue);
      expect(panel.contains('_buildFileTabStrip'), isTrue);
      expect(panel.contains("ValueKey<String>('file-tab-"), isTrue);
      // 分屏两侧看同一个文件：一个路径一份缓冲 ⇒ 两个视图共用一个实例
      expect(panel.contains('_buffers[path]'), isTrue);
    });

    test('右栏窗口标签：常显滑动条，且字重跟随主题（不再写死）', () {
      // 用户 2026-10-19：「窗口标签栏被挡住，需增加滑动条」「文字粗细不受设置影响」
      expect(
        host.contains("ValueKey<String>('right-panel-chip-scrollbar')"),
        isTrue,
      );
      expect(host.contains('thumbVisibility: true'), isTrue);
      expect(host.contains('_bumpWeight'), isTrue,
          reason: 'chip 字重取主题字重 +1 档，才会跟着「界面字重」设置走');
    });

    test('文件预览改用统一 markdown 渲染器（代码块 / 表格都能画）', () {
      // 用户 2026-10-19：「内置代码块、表格等无法正常渲染」；2026-11-21 收口到
      // MarkdownView（与中栏消息同源）——预览里的路径点击也走右栏文件窗。
      final String viewer =
          File('lib/ui/widgets/file_viewer.dart').readAsStringSync();
      expect(viewer.contains('MarkdownView('), isTrue);
      expect(viewer.contains('class _MarkdownRenderer'), isFalse,
          reason: '自绘渲染器不认表格，已删除');
      final String markdownView =
          File('lib/ui/widgets/markdown_view.dart').readAsStringSync();
      expect(markdownView.contains('codeblockDecoration'), isTrue);
      expect(markdownView.contains('FileOpenRequest'), isTrue,
          reason: '正文里的工作区路径要能点开');
    });

    test('「详情」是一个窗口，且排在「正在执行的 tool」之后', () {
      expect(page.contains("id: 'detail'"), isTrue);
      expect(page.contains('autoOpenOnSelection: true'), isTrue);
      // 详情窗要带上工作空间：edit 的「变更」得读一次当前文件才有上下文（用户 2026-10-04）
      expect(page.contains('DetailPanel('), isTrue);
      expect(page.contains('workspaceId: workspaceId'), isTrue);
      expect(page.indexOf("id: 'toolRuns'"),
          lessThan(page.indexOf("id: 'detail'")),
          reason: '内置顺序：… 问题回复 / 正在执行的 tool / 详情');
    });

    test('选中 / 注入详情时自动打开详情窗，并让右栏收着就展开', () {
      // 窗口宿主：选中详情 → 自动打开被标了 autoOpenOnSelection 的窗口
      expect(
        host.contains(
            'DetailSelection.instance.addListener(_onDetailSelected)'),
        isTrue,
      );
      expect(host.contains('autoOpenOnSelection'), isTrue);
      // 主页面：右栏收着就展开（否则点了半天什么也没发生）
      expect(
        page.contains(
            'DetailSelection.instance.addListener(_onDetailSelected)'),
        isTrue,
      );
      expect(page.contains('if (!_rightCollapsed) return;'), isTrue);
    });
  });

  group('详情页整页圆角（用户 2026-11-13：「详情页这个没给圆角吗？补上」）', () {
    testWidgets('整页是一张 AppRadius.md 圆角卡，内容裁进圆角里',
        (WidgetTester tester) async {
      DetailSelection.instance.toggle(toolMessage(
        name: 'terminal',
        args: const <String, dynamic>{'cmd': 'flutter test'},
        result: 'All tests passed!',
      ));
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: SizedBox(width: 320, height: 600, child: DetailPanel()),
        ),
      ));
      await tester.pumpAndSettle();

      final Container card = tester.widget<Container>(
        find
            .descendant(
              of: find.byType(DetailPanel),
              matching: find.byType(Container),
            )
            .first,
      );
      expect(card.clipBehavior, Clip.antiAlias,
          reason: '圆角要真的裁住页头与正文（否则内容会盖掉角）');
      final BoxDecoration deco = card.decoration! as BoxDecoration;
      expect(
        (deco.borderRadius! as BorderRadius).topLeft.x,
        AppRadius.md,
        reason: '详情页按「容器」档 16 收边，与卡片 / 对话框同一套尺子',
      );
    });
  });
}
