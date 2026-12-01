import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'package:tree_agent_loop/src/delegate.dart';
import 'package:tree_agent_loop/src/runtime/agent_runtime.dart';
import 'package:tree_agent_loop/src/store/records.dart';

Future<Map<String, dynamic>> _call(
  String method,
  String path,
  String dataDir, {
  Map<String, String> params = const <String, String>{},
  Map<String, String> query = const <String, String>{},
  Map<String, dynamic>? body,
}) =>
    handleApiDelegate(<String, dynamic>{
      'method': method,
      'path': path,
      'params': params,
      'query': query,
      'headers': <String, dynamic>{},
      'scope': <String, dynamic>{},
      'workspace_dir': '',
      'data_dir': dataDir,
      'agent_id': params['agentId'] ?? '',
      'team_id': '',
      'request_id': 'test-$method-$path',
      'body': ?body,
    });

Map<String, dynamic> _body(Map<String, dynamic> reply) =>
    (jsonDecode('${reply['body'] ?? '{}'}') as Map).cast<String, dynamic>();

int _status(Map<String, dynamic> reply) => (reply['status'] as num).toInt();

void main() {
  late Directory dir;
  late String dataDir;
  const String agentId = 'a1';

  setUp(() {
    dir = Directory.systemTemp.createTempSync('memory_delegate_test_');
    dataDir = dir.path;
  });

  tearDown(() async {
    await AgentRuntime.debugCloseAll();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('POST /memory 新建 → GET /memory 列表可见；重复内容回附 similar（D17）', () async {
    final Map<String, dynamic> created = await _call(
      'POST',
      '/api/agents/$agentId/memory',
      dataDir,
      params: <String, String>{'agentId': agentId},
      body: <String, dynamic>{
        'title': '测试偏好',
        'content': '用深色主题',
        'tag': <String>['preference'],
        'type': 'preference',
        'importance': 0.9,
      },
    );
    expect(_status(created), 200);
    final Map<String, dynamic> body = _body(created);
    expect(body['ok'], isTrue);
    final String id = (body['record'] as Map)['id'] as String;
    expect(id, isNotEmpty);

    // 同样的内容再建一次：不再阻塞，但回包必须带 similar（模型据此 update/merge）。
    final Map<String, dynamic> duplicate = await _call(
      'POST',
      '/api/agents/$agentId/memory',
      dataDir,
      params: <String, String>{'agentId': agentId},
      body: <String, dynamic>{
        'title': '测试偏好',
        'content': '用深色主题',
        'tag': <String>['preference'],
        'type': 'preference',
      },
    );
    expect(_status(duplicate), 200);
    final List<dynamic> similar = _body(duplicate)['similar'] as List<dynamic>;
    expect(similar, isNotEmpty);
    expect((similar.first as Map)['id'], id);
    expect((similar.first as Map)['mode'], 'lexical');

    final Map<String, dynamic> list = await _call(
      'GET',
      '/api/agents/$agentId/memory',
      dataDir,
      params: <String, String>{'agentId': agentId},
    );
    expect(_status(list), 200);
    expect((_body(list)['records'] as List).length, 2);
  });

  test('PATCH /memory/{id} 修正：version 自增、旧版进归档、可改层级（D18）', () async {
    final Map<String, dynamic> created = await _call(
      'POST',
      '/api/agents/$agentId/memory',
      dataDir,
      params: <String, String>{'agentId': agentId},
      body: <String, dynamic>{'title': '旧', 'content': 'x'},
    );
    final String id = (_body(created)['record'] as Map)['id'] as String;

    final Map<String, dynamic> patched = await _call(
      'PATCH',
      '/api/agents/$agentId/memory/$id',
      dataDir,
      params: <String, String>{'agentId': agentId, 'memoryId': id},
      body: <String, dynamic>{'title': '新', 'content': 'y', 'level': 'L0'},
    );
    expect(_status(patched), 200);
    final Map record = _body(patched)['record'] as Map;
    expect(record['version'], 2);
    expect(record['title'], '新');
    expect(record['level'], 'l0');

    final Map<String, dynamic> status = await _call(
      'GET',
      '/api/agents/$agentId/memory/pipeline/status',
      dataDir,
      params: <String, String>{'agentId': agentId},
    );
    expect((_body(status)['counts'] as Map)['archived'], 1);
  });

  test('DELETE /memory/{id} 移入 L4', () async {
    final Map<String, dynamic> created = await _call(
      'POST',
      '/api/agents/$agentId/memory',
      dataDir,
      params: <String, String>{'agentId': agentId},
      body: <String, dynamic>{'title': 't', 'content': 'c'},
    );
    final String id = (_body(created)['record'] as Map)['id'] as String;
    final Map<String, dynamic> deleted = await _call(
      'DELETE',
      '/api/agents/$agentId/memory/$id',
      dataDir,
      params: <String, String>{'agentId': agentId, 'memoryId': id},
    );
    expect(_status(deleted), 200);
    expect(_body(deleted)['archived'], id);
    final Map<String, dynamic> list = await _call(
      'GET',
      '/api/agents/$agentId/memory',
      dataDir,
      params: <String, String>{'agentId': agentId},
    );
    expect((_body(list)['records'] as List).isEmpty, isTrue);
  });

  test('config：GET 回默认；PATCH 部分更新；非法权重回 400', () async {
    final Map<String, dynamic> get = await _call(
      'GET',
      '/api/agents/$agentId/memory-config',
      dataDir,
      params: <String, String>{'agentId': agentId},
    );
    expect(_status(get), 200);
    expect((_body(get)['config'] as Map)['l0_threshold'], 0.6);

    final Map<String, dynamic> patched = await _call(
      'PATCH',
      '/api/agents/$agentId/memory-config',
      dataDir,
      params: <String, String>{'agentId': agentId},
      body: <String, dynamic>{
        'weights': <String, dynamic>{
          'importance': 0.5,
          'confidence': 0.2,
          'relevance': 0.1,
        },
      },
    );
    expect(_status(patched), 200);
    expect((_body(patched)['config'] as Map)['weights']['importance'], 0.5);

    final Map<String, dynamic> bad = await _call(
      'PATCH',
      '/api/agents/$agentId/memory-config',
      dataDir,
      params: <String, String>{'agentId': agentId},
      body: <String, dynamic>{
        'weights': <String, dynamic>{
          'importance': 0,
          'confidence': 0,
          'relevance': 0,
        },
      },
    );
    expect(_status(bad), 400);
    expect(_body(bad)['code'], 'invalid_config');
  });

  test('PATCH /memory-config 不被 /memory/{memoryId} 吃掉（路径不冲突）', () async {
    // 关键回归：config 路径若被 {memoryId} 占位符匹配，会回 memory_not_found。
    final Map<String, dynamic> patched = await _call(
      'PATCH',
      '/api/agents/$agentId/memory-config',
      dataDir,
      params: <String, String>{'agentId': agentId},
      body: <String, dynamic>{'top_n': <String, dynamic>{'L1': 7, 'L2': 7}},
    );
    expect(_status(patched), 200, reason: '${_body(patched)}');
    expect((_body(patched)['config'] as Map)['top_n']['L1'], 7);
  });

  test('POST /memory/search lexical 命中；include_archive 召回归档', () async {
    await _call(
      'POST',
      '/api/agents/$agentId/memory',
      dataDir,
      params: <String, String>{'agentId': agentId},
      body: <String, dynamic>{
        'title': '深色主题',
        'content': 'UI 偏好深色配色',
        'tag': <String>['preference'],
      },
    );
    final Map<String, dynamic> hit = await _call(
      'POST',
      '/api/agents/$agentId/memory/search',
      dataDir,
      params: <String, String>{'agentId': agentId},
      body: <String, dynamic>{'query': '深色'},
    );
    expect(_status(hit), 200);
    expect((_body(hit)['results'] as List).length, 1);
    expect(_body(hit)['mode'], 'lexical');

    final Map<String, dynamic> miss = await _call(
      'POST',
      '/api/agents/$agentId/memory/search',
      dataDir,
      params: <String, String>{'agentId': agentId},
      body: <String, dynamic>{'query': '完全不相干'},
    );
    expect((_body(miss)['results'] as List).isEmpty, isTrue);
  });

  test('prompt-snapshot M4 接实：回钉住字节 + sections + 重建提示', () async {
    final Map<String, dynamic> snap = await _call(
      'GET',
      '/api/agents/$agentId/sessions/s1/prompt-snapshot',
      dataDir,
      params: <String, String>{'agentId': agentId, 'sessionId': 's1'},
    );
    expect(_status(snap), 200);
    final Map<String, dynamic> body = _body(snap);
    expect(body['ready'], isTrue);
    expect(body['system_prompt'], isA<String>());
    expect(body['sections'], isA<List<dynamic>>());
    expect(body['dirty_sources'], isA<List<dynamic>>());
    // 未钉过时给出「还没生成」提示；钉过时给出「开新会话或压缩」提示。
    expect('${body['next_rebuild_hint']}', isNotEmpty);
  });

  test('prompt-snapshot：sections 带 source；钉住有记忆段但当前为空 ⇒ dirty', () async {
    const String pinned = '自己的提示词\n\n'
        '## 工作空间（软约束）\n\n- 根目录\n\n'
        '## 记忆（本次快照，按 score 排序）\n\n- 记住这条';
    final AgentRuntime runtime = AgentRuntime.forDataDir(dataDir);
    runtime.store.putAgent(
      CoreAgent(
        id: agentId,
        name: '夹具',
        createdAt: 1,
        updatedAt: 1,
        modelId: 'm1',
      ),
    );
    runtime.store.createSession(agentId, sessionId: 's1');
    runtime.store.setPinnedSystemPrompt(agentId, 's1', pinned);
    await runtime.store.flush();
    await AgentRuntime.debugCloseAll();

    final Map<String, dynamic> snap = await _call(
      'GET',
      '/api/agents/$agentId/sessions/s1/prompt-snapshot',
      dataDir,
      params: <String, String>{'agentId': agentId, 'sessionId': 's1'},
    );
    final Map<String, dynamic> body = _body(snap);
    expect(body['system_prompt'], pinned);
    final List<dynamic> sections = body['sections'] as List<dynamic>;
    expect(sections, isNotEmpty);
    for (final dynamic item in sections) {
      expect((item as Map).containsKey('source'), isTrue);
    }
    final Map<dynamic, dynamic> memorySection = sections
        .cast<Map<dynamic, dynamic>>()
        .firstWhere((Map<dynamic, dynamic> s) =>
            '${s['name']}'.contains('记忆'));
    expect(memorySection['source'], '记忆（L0/L1/L2）');
    expect(
      (body['dirty_sources'] as List<dynamic>).join(),
      contains('记忆'),
      reason: '当前记忆为空而快照里有记忆段 ⇒ 必须提示 dirty',
    );
  });

  test('prompt-snapshot：history 元数据 + ?version=N 取全文 + 不存在 404', () async {
    const String pinned = '自己的提示词';
    final AgentRuntime runtime = AgentRuntime.forDataDir(dataDir);
    runtime.store.putAgent(
      CoreAgent(
        id: agentId,
        name: '夹具',
        createdAt: 1,
        updatedAt: 1,
        modelId: 'm1',
      ),
    );
    runtime.store.createSession(agentId, sessionId: 's1');
    runtime.store.setPinnedSystemPrompt(agentId, 's1', pinned);
    await runtime.promptSnapshots.record(
      agentId: agentId,
      sessionId: 's1',
      reason: 'initial',
      modelId: 'm1',
      systemPrompt: pinned,
      summary: '',
      watermark: 0,
    );
    await runtime.promptSnapshots.record(
      agentId: agentId,
      sessionId: 's1',
      reason: 'compact',
      modelId: 'm1',
      systemPrompt: pinned,
      summary: '压缩摘要',
      watermark: 4,
    );
    await runtime.promptSnapshots.flush();
    await runtime.store.flush();
    await AgentRuntime.debugCloseAll();

    final Map<String, dynamic> snap = await _call(
      'GET',
      '/api/agents/$agentId/sessions/s1/prompt-snapshot',
      dataDir,
      params: <String, String>{'agentId': agentId, 'sessionId': 's1'},
    );
    final Map<String, dynamic> body = _body(snap);
    expect(body['latest_version'], 2);
    final List<dynamic> history = body['history'] as List<dynamic>;
    expect(history.length, 2);
    expect((history.first as Map)['version'], 2, reason: 'history 按时间倒序');
    expect((history.first as Map)['reason'], 'compact');

    final Map<String, dynamic> versionOne = await _call(
      'GET',
      '/api/agents/$agentId/sessions/s1/prompt-snapshot',
      dataDir,
      params: <String, String>{'agentId': agentId, 'sessionId': 's1'},
      query: <String, String>{'version': '1'},
    );
    expect(_status(versionOne), 200);
    expect(_body(versionOne)['effective_system'], pinned);
    expect(_body(versionOne)['watermark'], 0);

    final Map<String, dynamic> missing = await _call(
      'GET',
      '/api/agents/$agentId/sessions/s1/prompt-snapshot',
      dataDir,
      params: <String, String>{'agentId': agentId, 'sessionId': 's1'},
      query: <String, String>{'version': '99'},
    );
    expect(_status(missing), 404);
  });

  test('非法参数回 400（空 query / 缺 agentId）', () async {
    final Map<String, dynamic> emptyQuery = await _call(
      'POST',
      '/api/agents/$agentId/memory/search',
      dataDir,
      params: <String, String>{'agentId': agentId},
      body: <String, dynamic>{'query': ''},
    );
    expect(_status(emptyQuery), 400);

    // 空 agentId 段不匹配占位符 ⇒ 记忆 handler 不接管，主分发回 501（路径形状非法）。
    final Map<String, dynamic> noAgent = await _call(
      'GET',
      '/api/agents//memory',
      dataDir,
    );
    expect(_status(noAgent), 501);
  });
}
