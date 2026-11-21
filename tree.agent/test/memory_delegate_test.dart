import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'package:tree_agent_loop/src/delegate.dart';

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

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('POST /memory 新建 → GET /memory 列表可见', () async {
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

    final Map<String, dynamic> list = await _call(
      'GET',
      '/api/agents/$agentId/memory',
      dataDir,
      params: <String, String>{'agentId': agentId},
    );
    expect(_status(list), 200);
    expect((_body(list)['records'] as List).length, 1);
  });

  test('PATCH /memory/{id} 修正：version 自增、旧版进归档', () async {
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
      body: <String, dynamic>{'title': '新', 'content': 'y'},
    );
    expect(_status(patched), 200);
    final Map record = _body(patched)['record'] as Map;
    expect(record['version'], 2);
    expect(record['title'], '新');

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

  test('config：GET 回默认；PATCH 部分更新；非法权重和回 400', () async {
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
          'time': 0.2,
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
          'importance': 0.9,
          'confidence': 0.2,
          'time': 0.2,
          'relevance': 0.1,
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

  test('prompt-snapshot M2 阶段回 ready:false（诚实标注未接线）', () async {
    final Map<String, dynamic> snap = await _call(
      'GET',
      '/api/agents/$agentId/sessions/s1/prompt-snapshot',
      dataDir,
      params: <String, String>{'agentId': agentId, 'sessionId': 's1'},
    );
    expect(_status(snap), 200);
    expect(_body(snap)['ready'], isFalse);
    expect(_body(snap)['reason'], contains('M4'));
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
