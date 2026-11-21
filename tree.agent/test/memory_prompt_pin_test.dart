import 'dart:io';

import 'package:test/test.dart';

import 'package:tree_agent_loop/src/agent/scripted_agent.dart';
import 'package:tree_agent_loop/src/agent/workspace_prompt.dart';
import 'package:tree_agent_loop/src/memory/memory_config.dart';
import 'package:tree_agent_loop/src/memory/memory_db.dart';
import 'package:tree_agent_loop/src/memory/memory_record.dart';
import 'package:tree_agent_loop/src/paths.dart';
import 'package:tree_agent_loop/src/runtime/agent_runtime.dart';
import 'package:tree_agent_loop/src/store/file_store.dart';
import 'package:tree_agent_loop/src/store/records.dart';
import 'package:tree_agent_loop/src/store/tree_paths.dart';

/// M4 出口判据：记忆段注入后**两处拼装同字节**，且快照重建前后钉住不变。
void main() {
  late Directory temp;
  late AgentDataPaths paths;
  const String agentId = 'agt';

  MemoryRecord l0(String id, String title, String content) => MemoryRecord(
        id: id,
        level: MemoryLevel.l0,
        type: MemoryType.fact,
        tag: const <String>['preference'],
        version: 1,
        title: title,
        content: content,
        importance: 1,
        confidence: 1,
        relevance: 1,
        source: <MemorySource>[
          MemorySource(sessionId: 's1', score: 1),
        ],
        createdAt: 1,
        updatedAt: 1,
      );

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('memory_prompt_pin_');
    paths = AgentDataPaths(temp.path);
    final FileTreeStore store = FileTreeStore(TreePaths(temp.path));
    store.putAgent(
      CoreAgent(
        id: agentId,
        name: '夹具',
        createdAt: 1,
        updatedAt: 1,
        modelId: 'm1',
        systemPrompt: '自己的提示词',
      ),
    );
    await store.flush();
    await store.close();
    await AgentRuntime.debugCloseAll();
  });

  tearDown(() async {
    AgentRuntime.stationClient = null;
    AgentRuntime.stationTrigger = null;
    await AgentRuntime.debugCloseAll();
    MemoryDbRegistry.forgetForTest(temp.path, agentId);
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('两处拼装同字节；新增记忆不重建；invalidate 后重建才更新', () async {
    final MemoryDb db = await MemoryDbRegistry.openAt(temp.path, agentId);
    await db.put(l0('mem_1', '深色主题', '用户偏好深色配色'));

    final AgentRuntime runtime = AgentRuntime(
      paths: paths,
      engine: ScriptedAgent(chunkDelay: Duration.zero),
    );
    final Map<String, dynamic> first = (await runtime.sendMessage(
      agentId: agentId,
      content: '你好',
    ))!;
    await runtime.waitIdle();
    final String sessionId = '${first['session_id']}';
    final String pinned =
        runtime.conversation.pinnedSystemPrompt(agentId, sessionId) ?? '';

    expect(pinned, contains('## 记忆（本次快照，按 score 排序）'));
    expect(pinned, contains('深色主题'));
    // 会话生成与压缩估算共用同一函数：直接调一次必须逐字一致。
    final CoreAgent agent = runtime.store.agent(agentId)!;
    expect(
      pinned,
      systemPromptWithWorkspace(agent, sessionId: sessionId),
      reason: '两处拼装必须同字节',
    );

    // 钉住之后新增记忆：当前会话字节不变（D1）。
    await db.put(l0('mem_2', '构建命令', '项目用 dart test 验证'));
    await runtime.sendMessage(agentId: agentId, content: '再来', sessionId: sessionId);
    await runtime.waitIdle();
    expect(
      runtime.conversation.pinnedSystemPrompt(agentId, sessionId),
      pinned,
      reason: '来源变化不触发重建',
    );

    // 显式失效（等价于压缩后重建）→ 新快照包含新记忆。
    runtime.conversation.invalidateSystemPrompt(agentId, sessionId);
    await runtime.sendMessage(agentId: agentId, content: '继续', sessionId: sessionId);
    await runtime.waitIdle();
    final String rebuilt =
        runtime.conversation.pinnedSystemPrompt(agentId, sessionId) ?? '';
    expect(rebuilt, contains('构建命令'));
    expect(rebuilt, isNot(pinned));

    await runtime.close();
  });
}
