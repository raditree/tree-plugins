import 'package:test/test.dart';
import 'package:tree_agent_loop/src/station/tool_contributions.dart';
import 'package:tree_agent_loop/src/tool/station_tool_runner.dart';
import 'package:tree_agent_loop/src/tool/tool_runner.dart';

void main() {
  test('站点身份 / schema / readme', () {
    expect(toolCollectStationId('tree.agent'), 'plugin.tree.agent.collect.tools');
    expect(kToolCollectName, 'tools');
    final Map<String, dynamic> schema = toolCollectSchema();
    expect(schema['kind'], 'object');
    final List<dynamic> fields = schema['fields'] as List<dynamic>;
    expect((fields.single as Map)['name'], 'tools');
    expect(kToolCollectReadme, contains('tool.call'));
  });

  test('解析收集回包：坏条目跳过，工具名带命名空间', () {
    final List<ContributedTool> tools = parseContributedTools(<String, dynamic>{
      'result': <String, dynamic>{
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'plugin_id': 'tree.sample',
            'payload': <String, dynamic>{
              'tools': <Map<String, dynamic>>[
                <String, dynamic>{
                  'name': 'query',
                  'description': '查一条',
                  'parameters': <String, dynamic>{'type': 'object'},
                },
                <String, dynamic>{'description': '没有名字'},
              ],
            },
          },
          <String, dynamic>{'plugin_id': '', 'payload': <String, dynamic>{}},
        ],
      },
    });
    expect(tools, hasLength(1));
    expect(tools.single.pluginId, 'tree.sample');
    expect(tools.single.coreName, 'plugin__tree.sample__query');
    expect(tools.single.parameters, <String, dynamic>{'type': 'object'});
  });

  test('核心 plugin.list 的工具声明按采集期并入：已贡献的不重复，未运行的跳过', () {
    const ContributedTool fromStation = ContributedTool(
      pluginId: 'mcp',
      name: 'mcp',
      description: '收集站那条',
      parameters: <String, dynamic>{'type': 'object'},
    );
    final List<ContributedTool> merged = mergePluginListTools(
      <ContributedTool>[fromStation],
      <String, dynamic>{
        'plugins': <Map<String, dynamic>>[
          <String, dynamic>{
            'plugin_id': 'mcp',
            'running': true,
            'tools': <Map<String, dynamic>>[
              <String, dynamic>{'name': 'mcp', 'description': '核心那条（应被忽略）'},
            ],
          },
          <String, dynamic>{
            'plugin_id': 'self_updater',
            'running': true,
            'tools': <Map<String, dynamic>>[
              <String, dynamic>{
                'name': 'plugin_hot_restart',
                'description': '热重启插件',
                'parameters': <String, dynamic>{'type': 'object'},
              },
            ],
          },
          <String, dynamic>{
            'plugin_id': 'stopped',
            'running': false,
            'tools': <Map<String, dynamic>>[
              <String, dynamic>{'name': 'ghost'},
            ],
          },
        ],
      },
    );
    expect(merged.map((ContributedTool t) => t.coreName), <String>[
      'plugin__mcp__mcp',
      'plugin__self_updater__plugin_hot_restart',
    ]);
    expect(merged.first.description, '收集站那条', reason: '收集站那一份优先');
  });

  test('贡献工具进入 specs，执行走 tool.call', () async {
    final List<Map<String, dynamic>> calls = <Map<String, dynamic>>[];
    final StationToolRunner runner = StationToolRunner(
      contributed: () => <ContributedTool>[
        const ContributedTool(
          pluginId: 'tree.sample',
          name: 'query',
          description: '查一条',
          parameters: <String, dynamic>{'type': 'object'},
        ),
      ],
      client: (String command, Map<String, dynamic> arguments, Map<String, dynamic> scope) async {
        calls.add(<String, dynamic>{
          'command': command,
          'arguments': arguments,
          'scope': scope,
        });
        return <String, dynamic>{
          // 真核心的形状（plugin_tool_call_station_test 钉住的那一层）：
          // 外层执行站载荷，工具结论在 payload 里。
          'ok': true,
          'payload': <String, dynamic>{
            'tool': 'query',
            'result': '来自插件的答案',
            'is_error': false,
          },
        };
      },
      scopeFor: (String agentId, String sessionId) => <String, dynamic>{
        'agent_id': agentId,
        'team_id': 'top',
        'mode_key': 'local',
        'session_id': sessionId,
      },
    );
    final List<String> names = runner
        .specsFor(agentId: 'agt', sessionId: 's')
        .map((ToolSpec spec) => spec.name)
        .toList();
    expect(names, contains('plugin__tree.sample__query'));
    final ToolOutcome outcome = await runner.run(
      const ToolInvocation(
        id: 'c1',
        name: 'plugin__tree.sample__query',
        arguments: <String, dynamic>{'id': 1},
        agentId: 'agt',
        sessionId: 's',
      ),
    );
    expect(outcome.content, '来自插件的答案');
    expect(outcome.isError, isFalse);
    expect(calls.single['command'], 'plugin.toolCall');
    final Map<String, dynamic> callArgs =
        calls.single['arguments'] as Map<String, dynamic>;
    expect(callArgs['plugin_id'], 'tree.sample');
    expect(callArgs['tool'], 'query');
    expect(
      callArgs['scope'],
      <String, dynamic>{
        'agent_id': 'agt',
        'team_id': 'top',
        'mode_key': 'local',
        'session_id': 's',
      },
      reason: '领域身份放 payload；核心不解析这些字段',
    );
    expect(calls.single['scope'], isEmpty, reason: '顶层 scope 留空');
  });

  test('贡献工具回包缺 result 时按失败处理（不把空结果当成功）', () async {
    final StationToolRunner runner = StationToolRunner(
      contributed: () => <ContributedTool>[
        const ContributedTool(
          pluginId: 'tree.sample',
          name: 'query',
          description: '查一条',
          parameters: <String, dynamic>{'type': 'object'},
        ),
      ],
      client: (String command, Map<String, dynamic> arguments, Map<String, dynamic> scope) async =>
          <String, dynamic>{
            'ok': true,
            'payload': <String, dynamic>{
              'tool': 'query',
              'result': '   ',
              'is_error': false,
            },
          },
      scopeFor: (String agentId, String sessionId) => <String, dynamic>{
        'agent_id': agentId,
        'team_id': 'top',
        'mode_key': 'local',
        'session_id': sessionId,
      },
    );
    final ToolOutcome outcome = await runner.run(
      const ToolInvocation(
        id: 'c2',
        name: 'plugin__tree.sample__query',
        arguments: <String, dynamic>{'id': 1},
        agentId: 'agt',
        sessionId: 's',
      ),
    );
    expect(outcome.isError, isTrue);
    expect(outcome.content, contains('没有回传任何结果文本'));
  });
}