import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/widgets/agent_config_panel.dart';

/// 假核心：只实现 agent 配置页（模型 / 工具 / 记忆 / 提示词）用得上的端点。
///
/// 与 production_line_panel_test 同一套路：真起一个本机 HttpServer，让
/// ApiService / MemoryApi 真发请求，才能验证"保存打到了哪个端点、body 里有什么"。
class _FakeCore {
  _FakeCore._(this._http);

  final HttpServer _http;

  /// `METHOD path` → 请求体（同路径多次调用以最后一次为准）。
  final Map<String, Map<String, dynamic>> bodies =
      <String, Map<String, dynamic>>{};

  /// `METHOD path?query` 流水（断言检索 / 快照请求确实发生）。
  final List<String> calls = <String>[];

  Map<String, dynamic> bodyOf(String method, String path) =>
      bodies['$method $path'] ?? <String, dynamic>{};

  Map<String, dynamic> _config = <String, dynamic>{
    'embedding_model': '',
    'extract_llm_model': '',
    'weights': <String, dynamic>{
      'importance': 0.35,
      'confidence': 0.2,
      'time': 0.25,
      'relevance': 0.2,
    },
    'l0_threshold': 0.6,
    'archive_threshold': 0.15,
    'confidence_default': 0.5,
    'half_life_days': <String, dynamic>{'L0': 0, 'L1': 180, 'L2': 30},
    'top_n': <String, dynamic>{'L1': 10, 'L2': 10},
    'l0_budget_tokens': 4000,
    'reuse': <String, dynamic>{'min_sources': 2, 'min_score_sum': 1.0},
    'cluster': <String, dynamic>{
      'tag_overlap_min': 1,
      'similarity': 0.82,
      'lexical_jaccard': 0.6,
    },
  };

  static Future<_FakeCore> start() async {
    final HttpServer http = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final _FakeCore core = _FakeCore._(http);
    http.listen(core._handle);
    return core;
  }

  String get baseUrl => 'http://127.0.0.1:${_http.port}';

  Future<void> close() => _http.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final String method = request.method;
    final String path = request.uri.path;
    final String raw = await utf8.decoder.bind(request).join();
    calls.add('$method $path'
        '${request.uri.query.isEmpty ? '' : '?${request.uri.query}'}');
    Map<String, dynamic> body = <String, dynamic>{};
    if (raw.trim().isNotEmpty) {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map) {
        body = decoded.map(
          (Object? k, Object? v) => MapEntry<String, dynamic>('$k', v),
        );
      }
    }
    bodies['$method $path'] = body;

    Map<String, dynamic> payload = <String, dynamic>{'ok': true};
    int status = 200;

    if (path == '/api/agents/agent1/models-info') {
      payload = <String, dynamic>{
        'agent': <String, dynamic>{
          'id': 'agent1',
          'model_id': 'chat-1',
          'system_prompt': '你是助手',
        },
        'models': <Map<String, dynamic>>[
          <String, dynamic>{
            'model_id': 'chat-1',
            'key': 'prov/chat-1',
            'name': 'Chat One',
            'kind': 'chat',
            'max_seqlen': 128000,
            'thinking': false,
            'if_vision': false,
            'base_url': 'https://example.test',
          },
          <String, dynamic>{
            'model_id': 'emb-1',
            'key': 'prov/emb-1',
            'name': 'Emb One',
            'kind': 'embedding',
            'dimensions': 1024,
          },
        ],
        'overrides': <String, dynamic>{},
        'tool_policy': null,
        'tool_catalog': <Map<String, dynamic>>[
          <String, dynamic>{
            'name': 'read_file',
            'group': 'fs',
            'enabled': true,
            'description': '读文件',
          },
        ],
        'tool_groups': <Map<String, dynamic>>[
          <String, dynamic>{'key': 'fs', 'label': '文件'},
        ],
      };
    } else if (path == '/api/agents/agent1/memory-config') {
      if (method == 'PATCH') {
        final Map<String, dynamic> next = Map<String, dynamic>.from(_config);
        for (final MapEntry<dynamic, dynamic> entry in body.entries) {
          if (entry.key == 'weights') continue;
          next['${entry.key}'] = entry.value;
        }
        if (body['weights'] is Map) {
          next['weights'] = <String, dynamic>{
            ...(_config['weights'] as Map<String, dynamic>? ??
                const <String, dynamic>{}),
            for (final MapEntry<dynamic, dynamic> entry
                in (body['weights'] as Map).entries)
              '${entry.key}': entry.value,
          };
        }
        _config = next;
      }
      payload = <String, dynamic>{
        'ok': true,
        'config': _config,
        'defaults': _config,
      };
    } else if (path == '/api/agents/agent1/memory') {
      payload = <String, dynamic>{
        'ok': true,
        'total': 0,
        'records': <Map<String, dynamic>>[],
      };
    } else if (path == '/api/agents/agent1/memory/pipeline/status') {
      payload = <String, dynamic>{
        'ok': true,
        'ready': true,
        'counts': <String, dynamic>{
          'active': 3,
          'archived': 1,
          'by_level': <String, dynamic>{'L0': 1, 'L1': 1, 'L2': 1},
        },
        'config': <String, dynamic>{
          'embedding_model': '',
          'extract_llm_model': '',
          'top_n': <String, dynamic>{'L1': 10, 'L2': 10},
          'l0_budget_tokens': 4000,
        },
        'last_tick': <String, dynamic>{
          'at': '2026-11-21T10:00:00Z',
          'counts': <String, dynamic>{'l2_new': 2},
        },
        'corrupt_skipped': 0,
      };
    } else if (path == '/api/agents/agent1/sessions/s1/prompt-snapshot') {
      payload = <String, dynamic>{
        'ok': true,
        'ready': true,
        'agent_id': 'agent1',
        'session_id': 's1',
        'system_prompt': '你是助手\n\n## 长期记忆（显式）\n- 用户喜欢深色主题',
        'chars': 32,
        'pinned_at': '2026-11-21T09:00:00Z',
        'sections': <Map<String, dynamic>>[
          <String, dynamic>{
            'name': 'agent 提示词源（基础 + 自身）',
            'chars': 4,
            'source': 'agent 提示词源',
          },
          <String, dynamic>{
            'name': '长期记忆（显式）',
            'chars': 20,
            'source': 'L0',
          },
        ],
        'dirty_sources': <String>['记忆（当前记忆段与快照不一致，可能已更新）'],
        'next_rebuild_hint': '改了提示词 / 记忆后不会自动生效——开新会话或压缩一次才会重建。',
      };
    } else if (path == '/api/agents/agent1' && method == 'PATCH') {
      payload = <String, dynamic>{'ok': true};
    }

    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(payload));
    await request.response.close();
  }
}

void main() {
  late _FakeCore core;

  setUp(() async {
    HttpOverrides.global = null;
    core = await _FakeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
  });

  tearDown(() async {
    await core.close();
    ApiService.setToken(null);
    ApiService.baseUrl = 'http://127.0.0.1:0';
  });

  Widget harness() => const MaterialApp(
    home: Scaffold(
      body: SizedBox(
        width: 1100,
        height: 2400,
        child: AgentConfigPanel(agentId: 'agent1', sessionId: 's1'),
      ),
    ),
  );

  Future<void> flyIO(WidgetTester tester, {int rounds = 8}) async {
    for (int i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  testWidgets('四个 tab 齐全，切换后内容可见（记忆 / 提示词）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(harness());
    await flyIO(tester, rounds: 40);

    expect(find.byKey(const ValueKey('agent-config-tab-model')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-config-tab-tools')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-config-tab-memory')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-config-tab-prompt')), findsOneWidget);
    await flyIO(tester, rounds: 10);
    expect(find.text('模型配置').hitTestable(), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('agent-config-tab-memory')));
    await tester.pump();
    await flyIO(tester, rounds: 10);
    expect(find.text('记忆管理').hitTestable(), findsWidgets);
    expect(find.text('管道状态').hitTestable(), findsOneWidget);
    expect(find.text('记忆配置（全部阈值）').hitTestable(), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('agent-config-tab-prompt')));
    await tester.pump();
    expect(find.text('系统提示词').hitTestable(), findsWidgets);
    expect(
      find.text('快照（只读 · 真正发给模型的那份字节）').hitTestable(),
      findsOneWidget,
    );
    // 快照按会话取到并展示 dirty 提示（只读查看器）
    expect(find.textContaining('未生效：').hitTestable(), findsOneWidget);
    expect(
      find.textContaining('用户喜欢深色主题').hitTestable(),
      findsOneWidget,
    );
    expect(
      core.calls.any(
        (String c) =>
            c == 'GET /api/agents/agent1/sessions/s1/prompt-snapshot',
      ),
      isTrue,
    );
  });

  testWidgets('记忆配置保存：PATCH memory-config 带上全部阈值', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(harness());
    await flyIO(tester, rounds: 40);
    await tester.tap(find.byKey(const ValueKey('agent-config-tab-memory')));
    await tester.pump();
    await flyIO(tester, rounds: 10);

    // 阈值收在分组里：先展开「注入与归档」。
    await tester.tap(find.text('注入与归档'));
    await tester.pumpAndSettle();

    final Finder l0Field = find.byKey(
      const ValueKey('memory-config-l0_threshold'),
    );
    expect(l0Field, findsOneWidget);
    await tester.enterText(l0Field, '0.7');
    await tester.tap(find.byKey(const ValueKey('memory-config-save')));
    await flyIO(tester);

    final Map<String, dynamic> body = core.bodyOf(
      'PATCH',
      '/api/agents/agent1/memory-config',
    );
    expect(body['l0_threshold'], 0.7);
    expect(body['archive_threshold'], 0.15);
    expect(body['top_n'], <String, dynamic>{'L1': 10, 'L2': 10});
    expect(
      body['half_life_days'],
      <String, dynamic>{'L0': 0, 'L1': 180, 'L2': 30},
    );
    expect(
      body['weights'],
      <String, dynamic>{
        'importance': 0.35,
        'confidence': 0.2,
        'time': 0.25,
        'relevance': 0.2,
      },
    );
  });

  testWidgets('提示词保存只 PATCH agent.system_prompt（快照只读）', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(harness());
    await flyIO(tester, rounds: 40);
    await tester.tap(find.byKey(const ValueKey('agent-config-tab-prompt')));
    await tester.pump();
    await flyIO(tester, rounds: 12);

    await tester.enterText(
      find.byKey(const ValueKey('prompt-source-input')),
      '新的提示词',
    );
    await tester.tap(find.byKey(const ValueKey('prompt-save')));
    await flyIO(tester);

    final Map<String, dynamic> body = core.bodyOf('PATCH', '/api/agents/agent1');
    expect(body['system_prompt'], '新的提示词');
    // 提示词 tab 不碰工具 / 模型覆盖：只下发 system_prompt。
    expect(body.containsKey('tool_policy'), isFalse);
    expect(body.containsKey('model_id'), isFalse);
    // 快照只读：没有任何 PATCH 打到 prompt-snapshot。
    expect(
      core.calls.any(
        (String c) => c.startsWith('PATCH ') && c.contains('prompt-snapshot'),
      ),
      isFalse,
    );
  });
}
