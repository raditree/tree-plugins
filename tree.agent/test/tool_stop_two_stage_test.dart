import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tree_agent_loop/src/agent/agent_instance.dart';
import 'package:tree_agent_loop/src/message/inbox_ledger.dart';
import 'package:tree_agent_loop/src/paths.dart';
import 'package:tree_agent_loop/src/tool/tool_run_registry.dart';

import 'ported_core.dart';

/// 两级停止（用户 2026-11-28）：
/// ① 点一次且还有工具在跑 ⇒ `status=stopping`（红键 + 转圈）；
/// ② 再点一次（`force`）⇒ 按 `(agent, 会话)` 关掉在途工具（收敛 + 本机真杀），
///    **不牵涉临时员工**。
void main() {
  group('强制停止的过滤口径（toolRunsOwnedBy）', () {
    late ToolRunRegistry registry;

    ToolRun start(String tool, String agentId, String sessionId) =>
        registry.start(
          tool: tool,
          arguments: <String, dynamic>{'command': 'sleep 300'},
          agentId: agentId,
          sessionId: sessionId,
        );

    setUp(() {
      registry = ToolRunRegistry();
    });

    test('只挑本 agent 本会话的运行；临时员工与兄弟会话不受牵连', () {
      final ToolRun own = start('terminal', 'agt', 'ses_a');
      final ToolRun sibling = start('terminal', 'agt', 'ses_b');
      final ToolRun subagent = start('terminal', 'sub_1', 'ses_a');
      final ToolRun otherAgent = start('terminal', 'agt_2', 'ses_a');

      final List<String> picked = toolRunsOwnedBy(registry, 'agt', 'ses_a')
          .map((ToolRun r) => r.handle)
          .toList();
      expect(picked, <String>[own.handle]);
      expect(picked, isNot(contains(sibling.handle)));
      expect(picked, isNot(contains(subagent.handle)));
      expect(picked, isNot(contains(otherAgent.handle)));

      // 会话为空 = agent 级（本 agent 的全部会话，仍不含临时员工/别的 agent）
      final List<String> all = toolRunsOwnedBy(registry, 'agt', '')
          .map((ToolRun r) => r.handle)
          .toList();
      expect(all, containsAll(<String>[own.handle, sibling.handle]));
      expect(all, isNot(contains(subagent.handle)));
    });
  });

  group('停止的两级形态（会话服务）', () {
    late Directory temp;
    late AgentInstanceRegistry instances;
    late MemoryStore store;
    late _RecordingHub hub;
    late _GatedEngine engine;
    late ConversationService service;
    late CoreAgent agent;
    const String sessionId = TreeStore.defaultSessionId;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('tree_agent_stop_');
      instances = AgentInstanceRegistry(paths: AgentDataPaths(temp.path));
      store = MemoryStore();
      hub = _RecordingHub();
      engine = _GatedEngine();
      service = ConversationService(
        store: store,
        hub: hub,
        settings: CoreSettings(),
        engine: engine,
        agentInstances: instances,
        pacingEnabled: false,
      );
      agent = store.createAgent(name: '两级停止用例');
    });

    tearDown(() async {
      service.dispose();
      await instances.disposeAll();
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows 偶发占用：交给系统清理。
      }
    });

    Future<void> waitUntil(bool Function() predicate, String reason) async {
      for (int i = 0; i < 3000; i++) {
        if (predicate()) return;
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      fail('等待超时：$reason');
    }

    test('有工具在跑：点一次发 stopping；再点一次按该会话关工具', () async {
      bool toolsRunning = true;
      final List<String> closedTargets = <String>[];
      service.hasRunningTools = (String agentId, String sid) => toolsRunning;
      service.closeRunningTools = (String agentId, String sid) async {
        closedTargets.add('$agentId|$sid');
        toolsRunning = false;
        return 1;
      };
      engine.gate = Completer<void>();
      final Future<Map<String, dynamic>> running = service.acceptMessage(
        <String, dynamic>{
          'type': 'common_message',
          'subtype': 'task',
          'inject_mode': 'direct',
          'source': <String, dynamic>{
            'team_id': 'inner',
            'agent_id': 'user',
            'session_id': 'main',
          },
          'target': <String, dynamic>{
            'agent_id': agent.id,
            'session_id': sessionId,
          },
          'content': '一',
        },
      );
      await waitUntil(() => engine.started == 1, '首轮启动');

      // ① 第一次点：只取消，不关工具；帧里必须是 stopping，且 session 仍在跑
      expect(service.cancelSession(agent.id, sessionId), isTrue);
      final Map<String, dynamic> stoppingFrame = hub.frames.lastWhere(
        (Map<String, dynamic> f) =>
            f['type'] == 'agent_status' &&
            (f['data'] as Map)['status'] == 'stopping',
      );
      final Map<String, dynamic> stoppingData =
          (stoppingFrame['data'] as Map).cast<String, dynamic>();
      expect(stoppingData['session_id'], sessionId);
      expect(stoppingData['session_running'], isTrue, reason: '还在收尾');
      expect(closedTargets, isEmpty, reason: '第一次点不杀工具');
      expect(
        instances.instanceOf(agent.id).stateOfSession(sessionId).wire,
        'stopping',
      );

      // ② 再点一次：强制停止 ⇒ 按 (agent, 会话) 关工具
      expect(
        service.cancelSession(agent.id, sessionId, force: true),
        isTrue,
      );
      await waitUntil(() => closedTargets.isNotEmpty, '强制停止关闭了工具');
      expect(closedTargets.single, '${agent.id}|$sessionId');

      engine.gate!.complete();
      engine.gate = null;
      await running;
      // 收尾后实例状态回到 idle（不会卡在 stopping）
      await waitUntil(
        () => instances.instanceOf(agent.id).stateOfSession(sessionId).wire ==
            'idle',
        '收尾回到 idle',
      );
    });

    test('没有工具在跑：不发 stopping（避免无谓的红键）', () async {
      service.hasRunningTools = (String agentId, String sid) => false;
      engine.gate = Completer<void>();
      final Future<Map<String, dynamic>> running = service.acceptMessage(
        <String, dynamic>{
          'type': 'common_message',
          'subtype': 'task',
          'inject_mode': 'direct',
          'source': <String, dynamic>{
            'team_id': 'inner',
            'agent_id': 'user',
            'session_id': 'main',
          },
          'target': <String, dynamic>{
            'agent_id': agent.id,
            'session_id': sessionId,
          },
          'content': '一',
        },
      );
      await waitUntil(() => engine.started == 1, '首轮启动');
      hub.frames.clear();
      expect(service.cancelSession(agent.id, sessionId), isTrue);
      expect(
        hub.frames.where(
          (Map<String, dynamic> f) =>
              f['type'] == 'agent_status' &&
              (f['data'] as Map)['status'] == 'stopping',
        ),
        isEmpty,
      );
      engine.gate!.complete();
      engine.gate = null;
      await running;
    });
  });
}

/// 记录帧的 hub（与 message_machine_test 同口径的最小实现）。
class _RecordingHub extends WsHub {
  final List<Map<String, dynamic>> frames = <Map<String, dynamic>>[];

  @override
  void broadcast(Map<String, dynamic> frame) {
    frames.add(frame);
    super.broadcast(frame);
  }
}

/// 可控引擎：闸门卡住首轮，便于在"正在跑"时按停止。
class _GatedEngine implements AgentEngine {
  int started = 0;
  Completer<void>? gate;

  @override
  Stream<AgentEvent> run(
    AgentRunContext context, {
    required bool Function() isCancelled,
  }) async* {
    started++;
    final Completer<void>? waiting = gate;
    if (waiting != null) await waiting.future;
    yield AgentText('回复');
    yield const AgentDone(finishReason: 'stop');
  }

  @override
  Future<void> close() async {}
}
