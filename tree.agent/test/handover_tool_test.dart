import 'dart:io';

import 'package:test/test.dart';
import 'package:tree_agent_loop/src/paths.dart';
import 'package:tree_agent_loop/src/runtime/agent_runtime.dart';
import 'package:tree_agent_loop/src/store/file_store.dart';
import 'package:tree_agent_loop/src/store/records.dart';
import 'package:tree_agent_loop/src/store/tree_paths.dart';
import 'package:tree_agent_loop/src/tool/tool_runner.dart';

void main() {
  late Directory temp;
  late AgentDataPaths paths;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('tree_handover_tool_');
    paths = AgentDataPaths(temp.path);
    final FileTreeStore store = FileTreeStore(TreePaths(temp.path));
    final CoreAgent agent = store.createAgent(name: '夹具', modelId: 'm1');
    store.ensureDefaultSession(agent.id);
    await store.flush();
    await store.close();
  });

  tearDown(() async {
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('handover 工具：默认可见，只登记 pending，不动水位线', () async {
    final AgentRuntime runtime = AgentRuntime(paths: paths);
    final CoreAgent agent = runtime.store.agents().first;
    final String sessionId = CoreSession.defaultSessionId;

    expect(
      runtime.stationToolRunner
          .specsFor(agentId: agent.id, sessionId: sessionId)
          .any((ToolSpec spec) => spec.name == 'handover'),
      isTrue,
    );

    final ToolOutcome outcome = await runtime.stationToolRunner.run(
      ToolInvocation(
        id: 'tool_handover_1',
        name: 'handover',
        arguments: <String, dynamic>{'summary': '新任务：修登录'},
        agentId: agent.id,
        sessionId: sessionId,
      ),
    );
    expect(outcome.isError, isFalse);

    final CoreSession after = runtime.store.session(agent.id, sessionId)!;
    expect(after.pendingHandover?.summary, '新任务：修登录');
    expect(after.pendingHandover?.toolId, 'tool_handover_1');
    expect(after.compactedMessageCount, 0, reason: '工具只登记，不推水位线');
    await runtime.close();
  });

  test('handover 工具：空摘要 / 超长摘要拒绝', () async {
    final AgentRuntime runtime = AgentRuntime(paths: paths);
    final String agentId = runtime.store.agents().first.id;
    final String sessionId = CoreSession.defaultSessionId;

    final ToolOutcome empty = await runtime.stationToolRunner.run(
      ToolInvocation(
        id: 'tool_1',
        name: 'handover',
        arguments: <String, dynamic>{'summary': '   '},
        agentId: agentId,
        sessionId: sessionId,
      ),
    );
    expect(empty.isError, isTrue);

    final ToolOutcome tooLong = await runtime.stationToolRunner.run(
      ToolInvocation(
        id: 'tool_2',
        name: 'handover',
        arguments: <String, dynamic>{'summary': 'x' * (64 * 1024 + 1)},
        agentId: agentId,
        sessionId: sessionId,
      ),
    );
    expect(tooLong.isError, isTrue);
    await runtime.close();
  });
}
