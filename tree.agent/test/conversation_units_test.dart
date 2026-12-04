import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:tree_agent_loop/src/conversation_store.dart';
import 'package:tree_agent_loop/src/delegate.dart'
    show conversationRunPattern, conversationUnitsPattern;
import 'package:tree_agent_loop/src/paths.dart';
import 'package:tree_agent_loop/src/store/conversation_db.dart';
import 'package:tree_agent_loop/src/store/records.dart';
import 'package:tree_agent_loop/tree_agent_loop.dart' show kDeclaredRoutes;

CoreMessage msg(
  String id, {
  String sessionId = 'ses',
  String role = 'agent',
  String content = '正文',
  String kind = 'text',
  int timestamp = 1000,
  String? toolName,
  String subagentId = '',
}) {
  return CoreMessage(
    id: id,
    agentId: 'agt',
    sessionId: sessionId,
    role: role,
    content: content,
    timestamp: timestamp,
    kind: kind,
    toolName: toolName,
    subagentId: subagentId,
  );
}

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('tree_units_');
  });

  tearDown(() {
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<ConversationDb> openDb([String name = 'conv.semdb']) =>
      ConversationDatabase.open(p.join(temp.path, name));

  List<Map<String, dynamic>> unitsOf(Map<String, dynamic> page) =>
      (page['units'] as List<dynamic>).cast<Map<String, dynamic>>();

  List<Map<String, dynamic>> membersOf(Map<String, dynamic> page) =>
      (page['members'] as List<dynamic>).cast<Map<String, dynamic>>();

  group('conversationUnits 分组', () {
    test('连续工具/思考合并成 run，文本断开；单条工具也成组', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(msg('u1', role: 'user', content: '开始'));
      await db.appendMessage(msg('k1', kind: 'thinking', content: '想一下'));
      await db.appendMessage(msg('t1', kind: 'tool', toolName: 'read'));
      await db.appendMessage(msg('t2', kind: 'tool', toolName: 'terminal'));
      await db.appendMessage(msg('a1', content: '中间说明'));
      await db.appendMessage(msg('t3', kind: 'tool', toolName: 'edit'));

      final Map<String, dynamic> page = await conversationUnits(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses',
      );
      final List<Map<String, dynamic>> units = unitsOf(page);
      expect(page['total'], 4);
      expect(page['offset'], 0);
      expect(page['has_more'], isFalse);
      expect(units.map((Map<String, dynamic> u) => u['kind']), <String>[
        'message',
        'run',
        'message',
        'run',
      ]);

      final Map<String, dynamic> firstRun = units[1];
      expect(firstRun['from_seq'], 2);
      expect(firstRun['to_seq'], 4);
      expect(firstRun['message_count'], 3);
      expect(firstRun['tool_count'], 2);
      expect(firstRun['thinking_count'], 1);
      expect(firstRun['tool_counts_by_name'], <String, int>{
        'read': 1,
        'terminal': 1,
      });
      expect(firstRun['anchor_id'], 'k1');
      expect('${firstRun['unit_id']}', startsWith('run:2-4'));

      final Map<String, dynamic> singleRun = units[3];
      expect(singleRun['kind'], 'run');
      expect(singleRun['tool_count'], 1);
      expect(singleRun['thinking_count'], 0);
      expect(singleRun['message_count'], 1);

      // 普通消息单元仍只带显示行，不带重负载。
      final Map<String, dynamic> firstMessage = (units.first['message'] as Map)
          .cast<String, dynamic>();
      expect(firstMessage['id'], 'u1');
      expect(firstMessage['tool_arguments'], isNull);
      expect(firstMessage['tool_result'], '');
      await db.close();
    });

    test('session_id=all 时 run 不跨会话合并', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(
        msg('a1', sessionId: 'ses1', kind: 'tool', toolName: 'read'),
      );
      await db.appendMessage(
        msg('b1', sessionId: 'ses2', kind: 'tool', toolName: 'read'),
      );
      await db.appendMessage(
        msg('a2', sessionId: 'ses1', kind: 'tool', toolName: 'read'),
      );

      final Map<String, dynamic> page = await conversationUnits(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'all',
      );
      final List<Map<String, dynamic>> units = unitsOf(page);
      expect(units, hasLength(3));
      expect(
        units.every((Map<String, dynamic> u) => u['kind'] == 'run'),
        isTrue,
      );
      expect(units.map((Map<String, dynamic> u) => u['message_count']), <int>[
        1,
        1,
        1,
      ]);
      await db.close();
    });

    test('view=main 先过滤临时员工行再分组', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(msg('u1', role: 'user', content: '干活'));
      await db.appendMessage(msg('m1', kind: 'thinking', content: '主想法'));
      await db.appendMessage(
        msg('sub1', kind: 'tool', toolName: 'read', subagentId: 'sub_x'),
      );
      await db.appendMessage(msg('m2', kind: 'tool', toolName: 'edit'));
      await db.appendMessage(msg('t1', content: '完成'));

      final Map<String, dynamic> page = await conversationUnits(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses',
        mainOnly: true,
      );
      final List<Map<String, dynamic>> units = unitsOf(page);
      expect(page['view'], 'main');
      expect(page['total'], 3);
      expect(units.map((Map<String, dynamic> u) => u['kind']), <String>[
        'message',
        'run',
        'message',
      ]);
      final Map<String, dynamic> run = units[1];
      expect(run['message_count'], 2);
      expect(run['tool_count'], 1);
      expect(run['thinking_count'], 1);
      await db.close();
    });
  });

  group('conversationUnits 分页', () {
    Future<ConversationDb> seedTen() async {
      final ConversationDb db = await openDb();
      for (int i = 1; i <= 10; i++) {
        await db.appendMessage(msg('m$i', content: '消息$i'));
      }
      return db;
    }

    test('limit 取末尾；before 用 unit id 接上；from 按下标', () async {
      final ConversationDb db = await seedTen();
      final AgentDataPaths paths = AgentDataPaths(temp.path);

      final Map<String, dynamic> tail = await conversationUnits(
        db,
        paths,
        'agt',
        sessionId: 'ses',
        limit: 3,
      );
      expect(tail['total'], 10);
      expect(tail['offset'], 7);
      expect(tail['has_more'], isTrue);
      expect(
        unitsOf(tail).map((Map<String, dynamic> u) => u['unit_id']),
        <String>['msg:m8', 'msg:m9', 'msg:m10'],
      );

      final Map<String, dynamic> older = await conversationUnits(
        db,
        paths,
        'agt',
        sessionId: 'ses',
        limit: 3,
        before: 'msg:m8',
      );
      expect(
        unitsOf(older).map((Map<String, dynamic> u) => u['unit_id']),
        <String>['msg:m5', 'msg:m6', 'msg:m7'],
      );
      expect((older['offset'] as int) + unitsOf(older).length, tail['offset']);

      final Map<String, dynamic> from = await conversationUnits(
        db,
        paths,
        'agt',
        sessionId: 'ses',
        from: 2,
        limit: 2,
      );
      expect(
        unitsOf(from).map((Map<String, dynamic> u) => u['unit_id']),
        <String>['msg:m3', 'msg:m4'],
      );
      expect(from['offset'], 2);
      await db.close();
    });

    test('at 命中 run 内部时返回包含该 run 的页', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(msg('u1', role: 'user', content: '开始'));
      for (int i = 1; i <= 6; i++) {
        await db.appendMessage(msg('t$i', kind: 'tool', toolName: 'read'));
      }
      await db.appendMessage(msg('a1', content: '结束'));

      final Map<String, dynamic> page = await conversationUnits(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses',
        at: 't4',
        limit: 2,
      );
      final List<Map<String, dynamic>> units = unitsOf(page);
      expect(units, hasLength(2));
      expect(
        units.any(
          (Map<String, dynamic> u) => '${u['unit_id']}'.startsWith('run:'),
        ),
        isTrue,
      );
      expect(page['total'], 3);
      await db.close();
    });
  });

  group('conversationRunMembers', () {
    test('按 seq 区间分页返回组员显示行，参数/结果仍为空默认值', () async {
      final ConversationDb db = await openDb();
      await db.appendMessage(msg('u1', role: 'user', content: '开始'));
      for (int i = 1; i <= 5; i++) {
        await db.appendMessage(msg('t$i', kind: 'tool', toolName: 'read'));
      }
      await db.appendMessage(msg('a1', content: '结束'));

      final ({int fromSeq, int toSeq})? range = parseRunRange('run:2-6');
      expect(range, isNotNull);

      final Map<String, dynamic> first = await conversationRunMembers(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses',
        fromSeq: range!.fromSeq,
        toSeq: range.toSeq,
        limit: 2,
      );
      expect(first['run_id'], 'run:2-6');
      expect(first['total'], 5);
      expect(first['offset'], 0);
      expect(first['has_more'], isTrue);
      expect(
        membersOf(first).map((Map<String, dynamic> m) => m['id']),
        <String>['t1', 't2'],
      );
      expect(membersOf(first).first['tool_arguments'], isNull);
      expect(membersOf(first).first['tool_result'], '');

      final Map<String, dynamic> last = await conversationRunMembers(
        db,
        AgentDataPaths(temp.path),
        'agt',
        sessionId: 'ses',
        fromSeq: range.fromSeq,
        toSeq: range.toSeq,
        offset: 4,
        limit: 2,
      );
      expect(last['has_more'], isFalse);
      expect(membersOf(last).map((Map<String, dynamic> m) => m['id']), <String>[
        't5',
      ]);
      await db.close();
    });

    test('runId 解析：非法 / 反向区间返回 null', () {
      expect(parseRunRange('run:1-5'), isA<({int fromSeq, int toSeq})>());
      expect(parseRunRange('run:5-1'), isNull);
      expect(parseRunRange('run:abc-1'), isNull);
      expect(parseRunRange('msg:1-5'), isNull);
      expect(parseRunRange(''), isNull);
    });
  });

  group('委派路由申报', () {
    test('unit 模式两条 GET 必须申报（漏申报 = 核心回「未知接口」）', () {
      final Set<String> keys = <String>{
        for (final Map<String, String> route in kDeclaredRoutes)
          '${route['method']} ${route['pattern']}',
      };
      expect(keys, contains('GET $conversationUnitsPattern'));
      expect(keys, contains('GET $conversationRunPattern'));
    });
  });
}
