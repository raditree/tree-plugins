import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sembast/sembast.dart';
import 'package:test/test.dart';
import 'package:tree_agent_loop/src/conversation_store.dart';
import 'package:tree_agent_loop/src/paths.dart';
import 'package:tree_agent_loop/src/store/conversation_db.dart';
import 'package:tree_agent_loop/src/store/records.dart';
import 'package:tree_agent_loop/src/store/tree_paths.dart';

CoreMessage msg(
  String id, {
  String agentId = 'agt',
  String sessionId = 'ses',
  String role = 'agent',
  String content = '正文',
  String kind = 'text',
  int timestamp = 1000,
  String? toolName,
  Map<String, dynamic>? toolArguments,
  String toolResult = '',
  String subagentId = '',
}) {
  return CoreMessage(
    id: id,
    agentId: agentId,
    sessionId: sessionId,
    role: role,
    content: content,
    timestamp: timestamp,
    kind: kind,
    toolName: toolName,
    toolArguments: toolArguments,
    toolResult: toolResult,
    subagentId: subagentId,
  );
}

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('tree_convdb_');
  });

  tearDown(() async {
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<ConversationDb> openDb([String name = 'conv.semdb']) =>
      ConversationDatabase.open(p.join(temp.path, name));

  group('追加与读取', () {
    test('seq 全局单调、displayRows 按 seq 升序、detailRow 回读整份 payload', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(msg('m1', role: 'user', content: '你好'));
      await db.appendMessage(msg('m2', sessionId: 'ses_b', content: '另一会话'));
      await db.appendMessage(
        msg(
          'm3',
          kind: 'tool',
          toolName: 'edit',
          toolArguments: <String, dynamic>{'file_path': 'a.dart'},
          toolResult: 'ok',
        ),
      );

      final List<Map<String, dynamic>> all = await db.displayRows();
      expect(all.map((Map<String, dynamic> r) => r['seq']), <Object?>[1, 2, 3]);
      expect(all.map((Map<String, dynamic> r) => r['msg_id']), <Object?>[
        'm1',
        'm2',
        'm3',
      ]);

      final Map<String, dynamic>? detail = await db.detailRow('m3');
      expect(detail, isNotNull);
      expect(detail!['seq'], 3);
      expect(detail['session_id'], 'ses');
      final Map<String, dynamic> payload =
          Map<String, dynamic>.from(detail['payload'] as Map);
      expect(payload['tool_result'], 'ok');
      expect(payload['tool_arguments'], <String, dynamic>{'file_path': 'a.dart'});

      // 显示行不带重负载：tool 行 content 置空、preview 带关键值。
      final Map<String, dynamic> toolRow = all.last;
      expect(toolRow['content'], '');
      expect(toolRow['preview'], 'a.dart');

      await db.close();
    });

    test('工具卡带的图像（base64）跟着 detail payload 落库、回读还在', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(
        CoreMessage(
          id: 'm_img',
          agentId: 'agt',
          sessionId: 'ses',
          role: 'agent',
          content: '',
          timestamp: 1000,
          kind: 'tool',
          toolName: 'read',
          toolCallId: 'call_a',
          toolResult: '（图像）.input/a.png：PNG 808×88',
          toolResultImages: <Map<String, dynamic>>[
            <String, dynamic>{
              'path': '.input/a.png',
              'mime': 'image/png',
              'base64': 'AAAA',
            },
          ],
        ),
      );

      final Map<String, dynamic>? detail = await db.detailRow('m_img');
      expect(detail, isNotNull);
      final Map<String, dynamic> payload = Map<String, dynamic>.from(
        detail!['payload'] as Map,
      );
      final List<dynamic> images =
          payload['tool_result_images'] as List<dynamic>;
      expect(images, hasLength(1), reason: '字节要落进会话库（后面轮次回放要用）');
      expect((images.single as Map)['base64'], 'AAAA');
      expect((images.single as Map)['mime'], 'image/png');

      // 再从落库形态恢复成记录：字段原样在（回放读的就是它）
      final CoreMessage restored = CoreMessage.fromJson(payload);
      expect(restored.toolResultImages, hasLength(1));
      expect(restored.toolResultImages!.single['base64'], 'AAAA');

      await db.close();
    });

    test('updateDetailResult 只动 detail payload；不存在返回 false', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(
        msg('m1', kind: 'tool', toolName: 'terminal', toolResult: ''),
      );
      expect(
        await db.updateDetailResult(
          'm1',
          toolResult: 'done',
          toolResultForModel: 'done',
        ),
        isTrue,
      );
      expect(await db.updateDetailResult('nope', toolResult: '', toolResultForModel: ''), isFalse);
      final Map<String, dynamic>? detail = await db.detailRow('m1');
      final Map<String, dynamic> payload =
          Map<String, dynamic>.from(detail!['payload'] as Map);
      expect(payload['tool_result'], 'done');
      await db.close();
    });

    test('deleteSession 清两 store；其余会话不受影响', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(msg('m1', sessionId: 'a'));
      await db.appendMessage(msg('m2', sessionId: 'b'));
      await db.deleteSession('a');
      expect(await db.displayCount('a'), 0);
      expect(await db.displayCount('b'), 1);
      expect(await db.detailRow('m1'), isNull);
      expect(await db.detailRow('m2'), isNotNull);
      await db.close();
    });

    test('lastTextDisplayRow 排 tool / 排 user / 排临时员工，取 seq 最大', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(msg('m1', content: '最早回复'));
      await db.appendMessage(msg('m2', role: 'user', content: '用户'));
      await db.appendMessage(
        msg('m3', kind: 'tool', toolName: 'grep', toolArguments: <String, dynamic>{'pattern': 'x'}),
      );
      await db.appendMessage(msg('m4', content: '最新回复'));
      await db.appendMessage(msg('m5', content: '子员工', subagentId: 'sub1'));
      final Map<String, dynamic>? row = await db.lastTextDisplayRow();
      expect(row?['msg_id'], 'm4');
      await db.close();
    });
  });

  group('preview 生成（toolLinePreview）', () {
    test('各工具取关键参数；取不到退回结果摘要', () async {
      expect(
        ConversationDb.toolLinePreview(
          msg('m', kind: 'tool', toolName: 'write', toolArguments: <String, dynamic>{'path': 'b.dart'}),
        ),
        'b.dart',
        reason: 'read / write 的 schema 键是 path（不是 file_path）',
      );
      expect(
        ConversationDb.toolLinePreview(
          msg('m', kind: 'tool', toolName: 'read', toolArguments: <String, dynamic>{'path': 'lib/a.dart'}),
        ),
        'lib/a.dart',
      );
      expect(
        ConversationDb.toolLinePreview(
          msg('m', kind: 'tool', toolName: 'write', toolArguments: <String, dynamic>{'file_path': 'b.dart'}),
        ),
        'b.dart',
        reason: '老参数 / edit 那种 file_path 也要继续认',
      );
      expect(
        ConversationDb.toolLinePreview(
          msg('m', kind: 'tool', toolName: 'grep', toolArguments: <String, dynamic>{'pattern': 'foo', 'path': 'lib'}),
        ),
        'foo  ·  lib',
      );
      expect(
        ConversationDb.toolLinePreview(
          msg('m', kind: 'tool', toolName: 'terminal', toolArguments: <String, dynamic>{'command': 'ls -la'}),
        ),
        'ls -la',
      );
      // 有 purpose 时行里给 purpose，命令原文不进预览
      expect(
        ConversationDb.toolLinePreview(
          msg(
            'm',
            kind: 'tool',
            toolName: 'terminal',
            toolArguments: <String, dynamic>{'purpose': '查看目录内容', 'command': 'ls -la'},
          ),
        ),
        '查看目录内容',
      );
      expect(
        ConversationDb.toolLinePreview(
          msg('m', kind: 'tool', toolName: 'unknown_tool', toolResult: '  多行\n结果  '),
        ),
        '多行 结果',
      );
    });
  });

  group('行尾增量（toolDiffStatFromParts）落显示行', () {
    test('edit / write 按行数给 +N -M，其余工具与参数不全时为空', () {
      expect(
        ConversationDb.toolDiffStatFromParts('edit', <String, dynamic>{
          'file_path': 'a.dart',
          'old_text': 'old1\nold2',
          'new_text': 'new1\nnew2\nnew3',
        }),
        '+3 -2',
      );
      expect(
        ConversationDb.toolDiffStatFromParts('edit', <String, dynamic>{
          'file_path': 'a.dart',
          'old_text': '同一行',
          'new_text': '',
        }),
        '+0 -1',
        reason: '整段删除时新增侧是 0（键在、值是空串），与主仓 toolDiffStat 逐字一致',
      );
      expect(
        ConversationDb.toolDiffStatFromParts('edit', <String, dynamic>{
          'file_path': 'a.dart',
          'old_text': 'l1\nl2\nl3',
        }),
        '-3',
        reason: '**缺** new_text 这个键 ⇒ 只报删的那一侧',
      );
      expect(
        ConversationDb.toolDiffStatFromParts('write', <String, dynamic>{
          'path': 'notes/todo.md',
          'content': '第一行\n第二行\n',
        }),
        '+2',
        reason: '末尾换行不多算一行（与核心 LineSplitter 同口径）',
      );
      expect(
        ConversationDb.toolDiffStatFromParts('read', <String, dynamic>{
          'path': 'a.dart',
        }),
        '',
      );
      expect(
        ConversationDb.toolDiffStatFromParts('write', <String, dynamic>{'path': 'a'}),
        '',
        reason: '参数不全就不给数字（+0 -0 是假信息）',
      );
    });

    test('写入显示行时就带上 diff，且随显示行 JSON 回给前端', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(
        msg(
          'e1',
          kind: 'tool',
          toolName: 'edit',
          toolArguments: <String, dynamic>{
            'file_path': 'proj/app/lib/harness.js',
            'old_text': 'a\nb',
            'new_text': 'c',
          },
        ),
      );
      final List<Map<String, dynamic>> rows = await db.displayRows();
      expect(rows.single['diff'], '+1 -2',
          reason: '用户 2026-12-06：「「+x -x」要点开看一次详情才会被缓存」——'
              '增量要落库，切会话 / 重启后不用再点开详情');
      expect(rows.single['preview'], 'proj/app/lib/harness.js');

      final Map<String, dynamic> json =
          displayRowToJson(Map<String, dynamic>.from(rows.single), 'agt');
      expect(json['diff'], '+1 -2');
      expect(json['tool_arguments'], isNull, reason: '显示行仍不带重负载');
      await db.close();
    });

    test('老库只有 preview 没有 diff：回填时一并补上并写回', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(
        msg(
          'w1',
          kind: 'tool',
          toolName: 'write',
          toolArguments: <String, dynamic>{
            'path': 'a.md',
            'content': '第一行\n第二行',
          },
        ),
      );
      // 模拟旧版本写下的行：有 preview、没有 diff（老库根本没有这个键）
      final List<Map<String, dynamic>> rows = await db.displayRows();
      final Map<String, dynamic> legacy =
          Map<String, dynamic>.from(rows.single)..remove('diff');
      await StoreRef<int, Map<String, Object?>>(
        ConversationDb.storeDisplay,
      ).record(legacy['seq'] as int).put(db.database, legacy);
      expect((await db.displayRows()).single['diff'], isNull);

      final List<Map<String, dynamic>> page = await db.displayRows();
      await db.backfillPreviews(page);
      expect(page.single['diff'], '+2');
      expect((await db.displayRows()).single['diff'], '+2',
          reason: '回填要写回库，不能只改这一页');
      await db.close();
    });
  });

  group('附件摘要进显示行', () {
    /// 真实形态（`conversation_service._attachments` 的产物）就是这四键；第二项额外
    /// 塞一个 `base64`，用来证明投影**不是**原样复制、内容字段一律丢掉。
    CoreMessage userWithAttachments(String id) => CoreMessage(
          id: id,
          agentId: 'agt',
          sessionId: 'ses',
          role: 'user',
          content: '看这两个文件',
          timestamp: 1000,
          attachments: <Map<String, dynamic>>[
            <String, dynamic>{
              'name': 'a.png',
              'size': 2048,
              'type': 'image/png',
              'path': '.input/a.png',
            },
            <String, dynamic>{
              'name': 'b.md',
              'size': 12,
              'type': 'text/markdown',
              'path': '.input/b.md',
              'base64': 'AAAA',
            },
          ],
        );

    const List<Map<String, dynamic>> expected = <Map<String, dynamic>>[
      <String, dynamic>{
        'name': 'a.png',
        'size': 2048,
        'type': 'image/png',
        'path': '.input/a.png',
      },
      <String, dynamic>{
        'name': 'b.md',
        'size': 12,
        'type': 'text/markdown',
        'path': '.input/b.md',
      },
    ];

    test('buildDisplayRecord 写出四键摘要，附件内容不进显示行', () {
      final Map<String, Object?> rec =
          ConversationDb.buildDisplayRecord(userWithAttachments('u1'), 1);
      final List<dynamic> atts = rec['attachments']! as List<dynamic>;
      expect(atts, expected);
      for (final dynamic item in atts) {
        expect(
          (item as Map<String, dynamic>).keys.toSet(),
          <String>{'name', 'size', 'type', 'path'},
          reason: '每项恰好四键（界面 Attachment.fromJson 只读这四个）',
        );
      }
      expect(
        jsonEncode(rec),
        isNot(contains('AAAA')),
        reason: '附件内容（内联图像的 base64 等）绝不进显示行：一进就顶爆分页字节预算',
      );
    });

    test('没有附件的消息：显示行写 null，不是空列表也不是缺键', () {
      final Map<String, Object?> rec = ConversationDb.buildDisplayRecord(
        msg('u2', role: 'user'),
        1,
      );
      expect(
        rec.containsKey('attachments'),
        isTrue,
        reason: '键要在：键存在且为 null 是"这条没有附件"的权威形态',
      );
      expect(rec['attachments'], isNull);
      // 老行（连键都没有）读侧同样回 null，不抛。
      final Map<String, dynamic> legacy =
          Map<String, dynamic>.from(rec)..remove('attachments');
      expect(displayRowToJson(legacy, 'agt')['attachments'], isNull);
    });

    test('displayRowToJson / 列表端点把附件原样回给前端', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(userWithAttachments('u1'));
      await db.appendMessage(msg('m1', content: '收到'));

      final List<Map<String, dynamic>> rows = await db.displayRows();
      expect(displayRowToJson(rows.first, 'agt')['attachments'], expected);
      expect(displayRowToJson(rows.last, 'agt')['attachments'], isNull);

      // 列表端点（中栏历史加载走这条）：附件卡以前就是在这里变成 null 的。
      final Map<String, dynamic> page = await conversationPage(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses',
      );
      final List<Map<String, dynamic>> messages =
          (page['messages'] as List<dynamic>).cast<Map<String, dynamic>>();
      expect(messages.first['attachments'], expected);
      expect(messages.last['attachments'], isNull);

      // 详细 payload 的形状不动：仍是完整那一份（含内容字段）。
      final Map<String, dynamic> payload = Map<String, dynamic>.from(
        (await db.detailRow('u1'))!['payload'] as Map,
      );
      expect(payload['attachments'], hasLength(2));
      expect(
        (payload['attachments'] as List<dynamic>).last,
        containsPair('base64', 'AAAA'),
      );
      await db.close();
    });

    test('显示行里的 attachments 形状不对（老库 / 手工写坏）：回 null，不抛', () {
      expect(
        displayRowToJson(
          <String, dynamic>{'msg_id': 'x', 'attachments': '一张图'},
          'agt',
        )['attachments'],
        isNull,
      );
      expect(
        displayRowToJson(
          <String, dynamic>{
            'msg_id': 'x',
            'attachments': <dynamic>['a.png', 42],
          },
          'agt',
        )['attachments'],
        isNull,
        reason: '整条没有可用条目 ⇒ 与"没有附件"同义',
      );
      expect(
        displayRowToJson(
          <String, dynamic>{
            'msg_id': 'x',
            'attachments': <dynamic>[
              <String, dynamic>{'path': '.input/c.txt'},
            ],
          },
          'agt',
        )['attachments'],
        <Map<String, dynamic>>[
          <String, dynamic>{
            'name': '',
            'size': 0,
            'type': '',
            'path': '.input/c.txt',
          },
        ],
        reason: '缺键按空串 / 0 兜底，一个脏元素不该让整页 500',
      );
    });

    test('老库：显示行没有 attachments、detail 有 ⇒ 回填后 API 给得出并写回库', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(userWithAttachments('u1'));
      await db.appendMessage(msg('u2', role: 'user', content: '没有附件的旧消息'));
      // 模拟旧版本写下的行：老库根本没有 attachments 这个键。
      final StoreRef<int, Map<String, Object?>> display =
          StoreRef<int, Map<String, Object?>>(ConversationDb.storeDisplay);
      for (final int seq in <int>[1, 2]) {
        final Map<String, Object?>? row = await display.record(seq).get(
          db.database,
        );
        final Map<String, Object?> copy =
            Map<String, Object?>.from(row!)..remove('attachments');
        await display.record(seq).put(db.database, copy);
      }
      expect(
        displayRowToJson((await db.displayRows()).first, 'agt')['attachments'],
        isNull,
        reason: '回填前：正是用户看到"附件卡消失"的那种行',
      );

      final Map<String, dynamic> page = await conversationPage(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses',
      );
      final List<Map<String, dynamic>> messages =
          (page['messages'] as List<dynamic>).cast<Map<String, dynamic>>();
      expect(messages.first['attachments'], expected);
      expect(messages.last['attachments'], isNull);

      // 回填要写回库：下次补页直接读到，不再为这条查详细数据。
      final Map<String, Object?>? after = await display.record(1).get(
        db.database,
      );
      expect(after!['attachments'], expected);
      // 没有附件的老行**不写**（没有可写的形态，硬写 null 等于给老行改形状）。
      final Map<String, Object?>? afterNoAtt = await display.record(2).get(
        db.database,
      );
      expect(afterNoAtt!.containsKey('attachments'), isFalse);
      await db.close();
    });
  });

  group('思考摘要与旧行回填', () {
    test('thinkingLinePreview：首行去 markdown、截断 40 字', () {
      expect(
        ConversationDb.thinkingLinePreview('  先看目录结构\n第二行不该出现  '),
        '先看目录结构',
      );
      expect(
        ConversationDb.thinkingLinePreview('## 标题\n正文'),
        '标题',
      );
      final String long = 'x' * 100;
      expect(ConversationDb.thinkingLinePreview(long).length, 40);
    });

    test('显示行缓存思考首行（切 agent 后卡片仍有内容）', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(
        msg('th1', kind: 'thinking', content: '第一行完整内容\n第二行'),
      );
      final List<Map<String, dynamic>> rows = await db.displayRows();
      expect(rows.single['content'], '', reason: 'thinking 正文仍属详细数据');
      expect(rows.single['preview'], '第一行完整内容');
      await db.close();
    });

    test('旧行 preview 为空：按详细数据回填并写回库', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(
        msg(
          't1',
          kind: 'tool',
          toolName: 'read',
          toolArguments: <String, dynamic>{'path': 'lib/a.dart'},
          toolResult: 'ok',
        ),
      );
      await db.appendMessage(
        msg('th1', kind: 'thinking', content: '  先看看目录结构\n后面'),
      );
      // 模拟旧版本写下的空 preview（键名取错 / thinking 未缓存）
      final StoreRef<int, Map<String, Object?>> display =
          StoreRef<int, Map<String, Object?>>('messages_display');
      for (final int seq in <int>[1, 2]) {
        final Map<String, Object?>? row = await display.record(seq).get(
          db.database,
        );
        final Map<String, Object?> copy = Map<String, Object?>.from(row!);
        copy['preview'] = '';
        await display.record(seq).put(db.database, copy);
      }

      final Map<String, dynamic> page = await conversationPage(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses',
      );
      final List<Map<String, dynamic>> messages =
          (page['messages'] as List<dynamic>).cast<Map<String, dynamic>>();
      expect(messages[0]['preview'], 'lib/a.dart');
      expect(messages[1]['preview'], '先看看目录结构');

      // 回填要写回库：下次补页不再重复查详细数据
      final Map<String, Object?>? after = await display.record(1).get(
        db.database,
      );
      expect(after!['preview'], 'lib/a.dart');
      await db.close();
    });
  });

  group('conversationPage 分页', () {
    test('limit 取末尾一页；before 截断；all 合并会话；键集无重负载', () async {
      final ConversationDb db = await openDb();
      for (int i = 1; i <= 10; i++) {
        await db.appendMessage(msg('s1_$i', sessionId: 'ses1', content: '消息$i'));
      }
      for (int i = 1; i <= 3; i++) {
        await db.appendMessage(msg('s2_$i', sessionId: 'ses2', content: '另一$i'));
      }

      final Map<String, dynamic> tail = await conversationPage(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses1',
        limit: 4,
      );
      expect(tail['total'], 10);
      expect(tail['offset'], 6);
      expect(tail['has_more'], isTrue);
      final List<Map<String, dynamic>> page =
          (tail['messages'] as List<dynamic>).cast<Map<String, dynamic>>();
      expect(page.map((Map<String, dynamic> m) => m['id']), <String>[
        's1_7',
        's1_8',
        's1_9',
        's1_10',
      ]);

      final Map<String, dynamic> before = await conversationPage(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses1',
        limit: 3,
        before: 's1_5',
      );
      final List<Map<String, dynamic>> bPage =
          (before['messages'] as List<dynamic>).cast<Map<String, dynamic>>();
      expect(bPage.map((Map<String, dynamic> m) => m['id']), <String>[
        's1_2',
        's1_3',
        's1_4',
      ]);

      final Map<String, dynamic> all = await conversationPage(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'all',
      );
      expect(all['total'], 13);
      expect(all['offset'], 0);
      expect(all['has_more'], isFalse);

      // 列表页只给显示数据：重负载键回空默认。
      final Map<String, dynamic> first =
          ((all['messages'] as List<dynamic>).first as Map<String, dynamic>);
      expect(first['tool_arguments'], isNull);
      expect(first['tool_result'], '');
      expect(first.containsKey('preview'), isTrue);
      expect(first['seq'], isNotNull);

      expect(await messageCountOf(db, 'ses1'), 10);
      await db.close();
    });
  });

  group('conversationPage 视图口径（view=main）', () {
    // 现场形态：主 agent 的思考/工具行与临时员工的行**交错**在同一个会话流里
    // （中栏折叠被切碎的根因，见 docs/subagent-out-of-main-feed-plan.md §1）。
    Future<ConversationDb> seed() async {
      final ConversationDb db = await openDb();
      await db.appendMessage(msg('u1', role: 'user', content: '干活'));
      await db.appendMessage(
        msg('m1', kind: 'thinking', content: '想一下', timestamp: 1001),
      );
      await db.appendMessage(
        msg(
          'sub1',
          kind: 'tool',
          toolName: 'terminal',
          subagentId: 'sub_x',
          timestamp: 1002,
        ),
      );
      await db.appendMessage(
        msg('m2', kind: 'tool', toolName: 'terminal', timestamp: 1003),
      );
      await db.appendMessage(
        msg(
          'sub2',
          kind: 'thinking',
          content: '子想法',
          subagentId: 'sub_x',
          timestamp: 1004,
        ),
      );
      await db.appendMessage(
        msg('m3', kind: 'tool', toolName: 'edit', timestamp: 1005),
      );
      await db.appendMessage(msg('t1', content: '完成', timestamp: 1006));
      return db;
    }

    List<String> idsOf(Map<String, dynamic> page) => <String>[
          for (final dynamic m in page['messages'] as List<dynamic>)
            '${(m as Map<String, dynamic>)['id']}',
        ];

    test('mainOnly 只回主 agent 的行，顺序仍按 seq', () async {
      final ConversationDb db = await seed();
      final List<Map<String, dynamic>> all = await db.displayRows(
        sessionId: 'ses',
      );
      expect(all.length, 7);
      final List<Map<String, dynamic>> main = await db.displayRows(
        sessionId: 'ses',
        mainOnly: true,
      );
      expect(
        main.map((Map<String, dynamic> r) => r['msg_id']),
        <Object?>['u1', 'm1', 'm2', 'm3', 't1'],
      );
      // 全局合并（sessionId = null）同口径
      final List<Map<String, dynamic>> mergedMain = await db.displayRows(
        mainOnly: true,
      );
      expect(mergedMain.length, 5);
      await db.close();
    });

    test('total / offset / has_more / before / from / at 全在过滤集上自洽', () async {
      final ConversationDb db = await seed();
      final AgentDataPaths paths = AgentDataPaths(temp.path);

      final Map<String, dynamic> tail = await conversationPage(
        db,
        paths,
        'agt',
        sessionId: 'ses',
        limit: 2,
        mainOnly: true,
      );
      expect(tail['view'], 'main');
      expect(tail['total'], 5);
      expect(tail['offset'], 3);
      expect(tail['has_more'], isTrue);
      expect(idsOf(tail), <String>['m3', 't1']);

      // before：以本页第一条为游标往回翻，必须**接上**（offset + 条数 = 上一页 offset）
      final Map<String, dynamic> older = await conversationPage(
        db,
        paths,
        'agt',
        sessionId: 'ses',
        limit: 2,
        before: 'm3',
        mainOnly: true,
      );
      expect(idsOf(older), <String>['m1', 'm2']);
      expect(older['offset'], 1);
      expect(older['has_more'], isTrue);
      expect((older['offset'] as int) + idsOf(older).length, tail['offset']);

      // from：按下标取一段（滑块出窗重锚走这条）
      final Map<String, dynamic> from = await conversationPage(
        db,
        paths,
        'agt',
        sessionId: 'ses',
        from: 1,
        limit: 2,
        mainOnly: true,
      );
      expect(idsOf(from), <String>['m1', 'm2']);
      expect(from['offset'], 1);

      // at：以目标为中心取一页
      final Map<String, dynamic> at = await conversationPage(
        db,
        paths,
        'agt',
        sessionId: 'ses',
        at: 'm2',
        limit: 3,
        mainOnly: true,
      );
      expect(idsOf(at), <String>['m1', 'm2', 'm3']);

      // all 合并会话同口径（total 也按过滤集）
      final Map<String, dynamic> merged = await conversationPage(
        db,
        paths,
        'agt',
        sessionId: 'all',
        mainOnly: true,
      );
      expect(merged['total'], 5);
      expect(merged['offset'], 0);
      expect(merged['has_more'], isFalse);

      // 被排掉的那些行仍能按 id 即查详情（详情端点不受 view 影响）
      expect(await db.detailRow('sub2'), isNotNull);
      await db.close();
    });

    test('缺省 / mainOnly=false 逐字等于改造前（含 subagent 行）', () async {
      final ConversationDb db = await seed();
      final AgentDataPaths paths = AgentDataPaths(temp.path);

      final Map<String, dynamic> page = await conversationPage(
        db,
        paths,
        'agt',
        sessionId: 'ses',
        limit: 2,
      );
      expect(page['view'], 'all');
      expect(page['total'], 7);
      expect(page['offset'], 5);
      expect(idsOf(page), <String>['m3', 't1']);

      // 会话列表条数口径不变（排 tool、排临时员工）：u1 / m1 / t1
      expect(await messageCountOf(db, 'ses'), 3);
      await db.close();
    });
  });

  group('conversationPage 字节预算', () {
    test('超预算从页首丢行：offset 前移、has_more 保持真', () async {
      final ConversationDb db = await openDb();
      final String big = 'x' * 400000;
      for (int i = 1; i <= 3; i++) {
        await db.appendMessage(msg('big_$i', sessionId: 'ses1', content: big));
      }

      final Map<String, dynamic> tail = await conversationPage(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses1',
      );
      final List<Map<String, dynamic>> page =
          (tail['messages'] as List<dynamic>).cast<Map<String, dynamic>>();
      // 两条就超 768 KiB ⇒ 末尾页只留最后一条，offset 前移到它的下标。
      expect(page.map((Map<String, dynamic> m) => m['id']), <String>['big_3']);
      expect(tail['total'], 3);
      expect(tail['offset'], 2);
      expect(tail['has_more'], isTrue);
      await db.close();
    });

    test('单条自己超预算时保留这一条（交给 result_path 回写）', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(msg('small', sessionId: 'ses1', content: '短'));
      await db.appendMessage(
        msg('huge', sessionId: 'ses1', content: 'y' * 900000),
      );

      final Map<String, dynamic> tail = await conversationPage(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses1',
      );
      final List<Map<String, dynamic>> page =
          (tail['messages'] as List<dynamic>).cast<Map<String, dynamic>>();
      expect(page.map((Map<String, dynamic> m) => m['id']), <String>['huge']);
      expect(tail['offset'], 1);
      expect(tail['has_more'], isTrue);
      await db.close();
    });
  });

  group('jsonl 迁移（注册表首开顺带）', () {
    test('导入 + 改名 .migrated；重开不重复；seq 接库尾', () async {
      final TreePaths treePaths = TreePaths(temp.path);
      final AgentDataPaths paths = AgentDataPaths(temp.path);
      final Directory sessionDir = Directory(
        p.join(paths.agentDataDir('agt'), 'ses_a'),
      )..createSync(recursive: true);
      final List<CoreMessage> old = <CoreMessage>[
        msg('o1', sessionId: 'ses_a', role: 'user', content: '旧用户', timestamp: 10),
        msg('o2', sessionId: 'ses_a', content: '旧回复', timestamp: 20),
        msg(
          'o3',
          sessionId: 'ses_a',
          kind: 'tool',
          toolName: 'read',
          toolArguments: <String, dynamic>{'file_path': 'x'},
          timestamp: 30,
        ),
      ];
      File(p.join(sessionDir.path, 'messages.jsonl')).writeAsStringSync(
        old.map((CoreMessage m) => jsonEncode(m.toJson())).join('\n'),
      );

      final ConversationDb db = await ConversationDbRegistry.open(
        treePaths,
        'agt',
      );
      expect(await db.displayCount('ses_a'), 3);
      expect(
        await db.detailRow('o2'),
        isNotNull,
        reason: '详细行也应导入',
      );
      expect(File(p.join(sessionDir.path, 'messages.jsonl')).existsSync(), isFalse);
      expect(
        File('${p.join(sessionDir.path, 'messages.jsonl')}.migrated')
            .existsSync(),
        isTrue,
      );

      // 迁移后再追加：seq 接在导入的最大值之后（agent 全局单调）。
      await db.appendMessage(msg('n1', sessionId: 'ses_a', content: '新消息'));
      final List<Map<String, dynamic>> rows = await db.displayRows(
        sessionId: 'ses_a',
      );
      expect(rows.map((Map<String, dynamic> r) => r['seq']), <Object?>[1, 2, 3, 4]);

      // 重开（模拟进程重启）：不重复导入、不重复计数。
      final String dbPath = ConversationDbRegistry.pathFor(treePaths, 'agt');
      await ConversationDbRegistry.close(dbPath);
      final ConversationDb again = await ConversationDbRegistry.open(
        treePaths,
        'agt',
      );
      expect(await again.displayCount('ses_a'), 4);
      await ConversationDbRegistry.close(dbPath);
    });
  });
}
