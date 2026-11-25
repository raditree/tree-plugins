import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_feishu/io/core_api.dart';

void main() {
  test('只挑 runtime = ui 的条目，并合并运行态', () {
    final List<UiPluginEntry> entries = UiPluginEntry.listFromConfigs(
      <String, dynamic>{
        'configs': <Object>[
          <String, Object>{
            'id': 'tree.ui.default',
            'name': '树',
            'runtime': 'ui',
            'enabled': true,
            'command': 'tree_ui.exe',
          },
          <String, Object>{
            'id': 'tree.agent',
            'name': 'Agent',
            'enabled': true,
            'command': 'tree_agent.exe',
          },
          <String, Object>{
            'id': 'tree.ui.feishu',
            'name': '飞书远程控制',
            'runtime': 'ui',
            'enabled': false,
            'command': 'tree_ui_feishu.exe',
          },
        ],
        'runtime': <String, Object>{
          'tree.ui.default': <String, Object>{
            'running': true,
            'health': 'alive',
          },
        },
      },
    );

    expect(entries.map((UiPluginEntry e) => e.id), <String>[
      'tree.ui.default',
      'tree.ui.feishu',
    ]);
    expect(entries.first.running, isTrue);
    expect(entries.first.health, 'alive');
    expect(entries.last.enabled, isFalse);
    expect(entries.last.running, isFalse);
  });

  test('agents 解析（缺字段回默认）', () {
    final List<AgentSummary> agents = AgentSummary.listFromAgents(
      <String, dynamic>{
        'agents': <Object>[
          <String, Object>{
            'id': 'a1',
            'name': '写代码',
            'model_id': 'gpt-x',
            'has_ssh': true,
          },
          <String, Object>{'name': '没有 id 的脏数据'},
        ],
      },
    );

    expect(agents, hasLength(1));
    expect(agents.single.id, 'a1');
    expect(agents.single.modelId, 'gpt-x');
    expect(agents.single.hasSsh, isTrue);
  });

  test('setPluginEnabled 发 PATCH + Bearer + {enabled}', () async {
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(() => server.close(force: true));

    String method = '';
    String path = '';
    String authorization = '';
    String requestBody = '';
    server.listen((HttpRequest request) async {
      method = request.method;
      path = request.uri.path;
      authorization = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
      requestBody = await utf8.decoder.bind(request).join();
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"ok":true}');
      await request.response.close();
    });

    final CoreApi api = CoreApi(
      baseUrl: 'http://127.0.0.1:${server.port}',
      token: 'tok',
    );
    addTearDown(api.close);

    await api.setPluginEnabled('tree.ui.feishu', false);

    expect(method, 'PATCH');
    expect(path, '/api/plugin/configs/tree.ui.feishu');
    expect(authorization, 'Bearer tok');
    expect(jsonDecode(requestBody), <String, Object>{'enabled': false});
  });

  test('bootstrapUrl 把核心返回的相对地址补成绝对地址', () async {
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(() => server.close(force: true));
    server.listen((HttpRequest request) async {
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"ticket":"t1","expires_in":60,"url":"/bootstrap?t=t1"}');
      await request.response.close();
    });

    final CoreApi api = CoreApi(
      baseUrl: 'http://127.0.0.1:${server.port}',
      token: 'tok',
    );
    addTearDown(api.close);

    expect(
      await api.bootstrapUrl(),
      'http://127.0.0.1:${server.port}/bootstrap?t=t1',
    );
  });
}
