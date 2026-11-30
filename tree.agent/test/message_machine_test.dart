import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tree_agent_loop/src/agent/agent_instance.dart';
import 'package:tree_agent_loop/src/message/inbox_ledger.dart';
import 'package:tree_agent_loop/src/message/message_envelope.dart';
import 'package:tree_agent_loop/src/message/notice_envelope.dart';
import 'package:tree_agent_loop/src/tool/subagent_tool.dart';
import 'package:tree_agent_loop/src/paths.dart';

import 'ported_core.dart';

/// 可控引擎：记录每轮输入与"收尾那一刻是否被取消"，可选闸门阻塞首轮。
///
/// **模拟真实引擎的插入点**（AC-3 / 2026-11-28 起 direct 消息不再结束本轮）：
/// 闸门放开后（= 这一跳跑完）取一次 `pullInputs`，把结果记进 [injectedInputs]。
class _GatedEngine implements AgentEngine {
  final List<String> prompts = <String>[];
  final List<bool> cancelledAtEnd = <bool>[];

  /// 与 [cancelledAtEnd] **同下标**的会话 id：两会话并行时只看布尔值分不清
  /// "被取消的是谁"，靠它把结论映射回具体会话。
  final List<String> cancelledSessions = <String>[];
  final List<List<CoreMessageRef>> histories = <List<CoreMessageRef>>[];

  /// 每个 loop 在"这一跳跑完"之后取到的插入点内容（按内容顺序）。
  final List<List<String>> injectedInputs = <List<String>>[];

  /// 每轮拿到的一次性投递清单（`AgentRunContext.promoteMessageIds`，known-issues #65）。
  final List<List<String>> promotes = <List<String>>[];

  /// 同 [injectedInputs]，但取的是**送模型那一份**（`CoreMessageRef.modelText`）：
  /// NOTICE 信封只在这一份里，落库正文保持干净。
  final List<List<String>> injectedModelTexts = <List<String>>[];

  /// 非空时，这一轮在产出任何事件之前等它完成（模拟"正在跑"）。
  Completer<void>? gate;

  /// true = 这一轮**一次插入点都不取**（模拟"本轮一个窗口都没开到"：
  /// 模型一次生成就收尾、没有工具调用）。用来验 [_settlePendingInputs] 的 carry 语义。
  bool skipPull = false;

  /// 按会话的闸门：命中时优先于 [gate]（多会话并行用例要分别卡住不同会话）。
  final Map<String, Completer<void>> gates = <String, Completer<void>>{};

  @override
  Stream<AgentEvent> run(
    AgentRunContext context, {
    required bool Function() isCancelled,
  }) async* {
    prompts.add(context.userContent);
    histories.add(context.history);
    // 一次性投递清单（known-issues #65）：这一轮要把哪些消息提到末尾
    promotes.add(List<String>.of(context.promoteMessageIds));
    final Completer<void>? waiting = gates[context.sessionId] ?? gate;
    if (waiting != null) await waiting.future;
    // 下一跳之前：插入点取件（与 llm_session.dart 的 pullInputs 同一时机）
    final AgentInputBatch batch = skipPull
        ? const AgentInputBatch()
        : (context.pullInputs?.call() ?? const AgentInputBatch());
    injectedInputs.add(<String>[
      for (final CoreMessageRef ref in batch.history) ref.content,
    ]);
    injectedModelTexts.add(<String>[
      for (final CoreMessageRef ref in batch.history) ref.modelText,
    ]);
    yield AgentText('回复:${context.userContent}');
    cancelledAtEnd.add(isCancelled());
    cancelledSessions.add(context.sessionId);
    yield const AgentDone(finishReason: 'stop');
  }

  @override
  Future<void> close() async {}
}

void main() {
  group('消息信封校验（AC-2）', () {
    test('缺省值：common_message / task / direct / inner-user-main', () {
      final MessageEnvelope envelope = MessageEnvelope.parse(<String, dynamic>{
        'agent_id': 'agt_1',
        'content': '你好',
      });
      expect(envelope.type, MessageType.commonMessage);
      expect(envelope.subtype, MessageSubtype.task);
      expect(envelope.injectMode, InjectMode.direct);
      expect(envelope.source.teamId, MessageSources.innerTeam);
      expect(envelope.source.agentId, MessageSources.user);
      expect(envelope.source.sessionId, MessageSources.mainSession);
      expect(envelope.targetAgentId, 'agt_1');
      expect(envelope.generatedId, isTrue);
      expect(envelope.wakesLoop, isTrue);
    });

    test('非法 type / subtype / inject_mode 一律拒绝', () {
      Matcher rejected = throwsA(isA<MessageEnvelopeException>());
      expect(
        () => MessageEnvelope.parse(<String, dynamic>{
          'agent_id': 'agt_1',
          'type': 'notice',
        }),
        rejected,
      );
      expect(
        () => MessageEnvelope.parse(<String, dynamic>{
          'agent_id': 'agt_1',
          'subtype': 'interrupt',
        }),
        rejected,
      );
      expect(
        () => MessageEnvelope.parse(<String, dynamic>{
          'agent_id': 'agt_1',
          'inject_mode': 'immediate',
        }),
        rejected,
      );
    });

    test('特殊来源 / 保留坐标不能作为目标', () {
      for (final String target in <String>[
        MessageSources.user,
        MessageSources.system,
        'plugin_tree.agent',
        MessageSources.innerTeam,
      ]) {
        expect(
          () => MessageEnvelope.parse(<String, dynamic>{
            'agent_id': target,
            'content': 'x',
          }),
          throwsA(isA<MessageEnvelopeException>()),
          reason: '目标 $target 必须被拒绝',
        );
      }
      expect(
        () => MessageEnvelope.parse(<String, dynamic>{
          'target': <String, dynamic>{
            'agent_id': 'agt_1',
            'session_id': MessageSources.mainSession,
          },
        }),
        throwsA(isA<MessageEnvelopeException>()),
        reason: '保留会话 main 不能作为真实目标会话',
      );
    });

    test('inner 来源只配特殊身份 + main；真实团队来源必须是真实 agent', () {
      expect(
        () => MessageEnvelope.parse(<String, dynamic>{
          'agent_id': 'agt_1',
          'source': <String, dynamic>{
            'team_id': MessageSources.innerTeam,
            'agent_id': 'agt_sender',
            'session_id': MessageSources.mainSession,
          },
        }),
        throwsA(isA<MessageEnvelopeException>()),
      );
      expect(
        () => MessageEnvelope.parse(<String, dynamic>{
          'agent_id': 'agt_1',
          'source': <String, dynamic>{
            'team_id': MessageSources.innerTeam,
            'agent_id': 'plugin_x',
            'session_id': 'session_default',
          },
        }),
        throwsA(isA<MessageEnvelopeException>()),
      );
      final MessageEnvelope real = MessageEnvelope.parse(<String, dynamic>{
        'agent_id': 'agt_1',
        'source': <String, dynamic>{
          'team_id': 'team_1',
          'agent_id': 'agt_sender',
          'session_id': 'session_a',
        },
      });
      expect(real.source.teamId, 'team_1');
      expect(real.source.agentId, 'agt_sender');
    });

    test('嵌套 / 扁平两种形态都能读；显式 id 不算生成', () {
      final MessageEnvelope nested = MessageEnvelope.parse(<String, dynamic>{
        'message_id': 'msg_1',
        'type': 'system_message',
        'subtype': 'tip',
        'inject_mode': 'queue',
        'source': <String, dynamic>{
          'team_id': 'inner',
          'agent_id': 'plugin_tree.agent',
          'session_id': 'main',
        },
        'target': <String, dynamic>{
          'agent_id': 'agt_1',
          'session_id': 'session_a',
        },
        'content': '上下文',
      });
      expect(nested.messageId, 'msg_1');
      expect(nested.generatedId, isFalse);
      expect(nested.isSystemMessage, isTrue);
      expect(nested.isTip, isTrue);
      expect(nested.wakesLoop, isFalse);

      final MessageEnvelope flat = MessageEnvelope.parse(<String, dynamic>{
        'message_type': 'common_message',
        'message_subtype': 'task',
        'inject_mode': 'queue',
        'source_team_id': 'inner',
        'source_agent_id': 'system',
        'source_session_id': 'main',
        'agent_id': 'agt_2',
        'session_id': 'session_b',
        'content': '干活',
      });
      expect(flat.type, MessageType.commonMessage);
      expect(flat.injectMode, InjectMode.queue);
      expect(flat.targetAgentId, 'agt_2');
      expect(flat.targetSessionId, 'session_b');
    });
  });

  group('消息机（AC-2）', () {
    late Directory temp;
    late AgentInstanceRegistry registry;
    late MemoryStore store;
    late _RecordingHub hub;
    late _GatedEngine engine;
    late ConversationService service;
    late CoreAgent agent;
    const String sessionId = TreeStore.defaultSessionId;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('tree_agent_ac2_');
      registry = AgentInstanceRegistry(paths: AgentDataPaths(temp.path));
      store = MemoryStore();
      hub = _RecordingHub();
      engine = _GatedEngine();
      service = ConversationService(
        store: store,
        hub: hub,
        settings: CoreSettings(),
        engine: engine,
        agentInstances: registry,
        pacingEnabled: false,
      );
      agent = store.createAgent(name: '消息机用例');
    });

    tearDown(() async {
      service.dispose();
      await registry.disposeAll();
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows 上偶发的"文件仍被占用"：测试用临时目录，留给系统清理。
      }
    });

    MessageInbox inbox([String? session]) =>
        registry.instanceOf(agent.id).inbox(session ?? sessionId);

    Future<void> waitUntil(bool Function() predicate, String reason) async {
      for (int i = 0; i < 2000; i++) {
        if (predicate()) return;
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      fail('等待超时：$reason');
    }

    Future<void> waitInboxCount(int count, {String? session}) async {
      for (int i = 0; i < 500; i++) {
        if ((await inbox(session).readAll()).length >= count) return;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      fail('等待收件箱落盘超时（期望 $count 条）');
    }

    List<String> stateFrames() => <String>[
      for (final Map<String, dynamic> frame in hub.frames)
        if (frame['type'] == WsOutboundType.agentState)
          '${(frame['data'] as Map)['state']}',
    ];

    Map<String, dynamic> task({
      String? id,
      String subtype = 'task',
      String inject = 'direct',
      int createdAt = 0,
      String content = '干活',
      String sourceAgent = 'user',
      String? session,
    }) => <String, dynamic>{
      'message_id': ?id,
      'type': 'common_message',
      'subtype': subtype,
      'inject_mode': inject,
      'source': <String, dynamic>{
        'team_id': 'inner',
        'agent_id': sourceAgent,
        'session_id': 'main',
      },
      'target': <String, dynamic>{
        'agent_id': agent.id,
        'session_id': session ?? sessionId,
      },
      'content': content,
      'created_at': createdAt,
    };

    test('tip：落库为 system、不唤醒 loop、状态保持 idle', () async {
      final Map<String, dynamic> result = await service.acceptMessage(
        <String, dynamic>{
          'message_id': 'msg_tip_1',
          'type': 'system_message',
          'subtype': 'tip',
          'source': <String, dynamic>{
            'team_id': 'inner',
            'agent_id': 'plugin_tree.agent',
            'session_id': 'main',
          },
          'target': <String, dynamic>{
            'agent_id': agent.id,
            'session_id': sessionId,
          },
          'content': '这条只是上下文提示',
        },
      );

      expect(result['ok'], isTrue);
      expect(result['woke'], isFalse);
      expect(engine.prompts, isEmpty, reason: 'tip 不能启动 loop');
      expect(registry.instanceOf(agent.id).state, AgentActivityState.idle);
      expect(stateFrames(), isEmpty, reason: 'tip 不动状态，也不广播 agent.state');

      final CoreMessage saved = store.sessionMessages(agent.id, sessionId).last;
      expect(saved.role, 'system');
      expect(saved.messageType, 'system_message');
      expect(saved.messageSubtype, 'tip');
      expect(saved.sourceMessageId, 'msg_tip_1');
      expect(saved.sourceAgentId, 'plugin_tree.agent');

      final List<InboxEntry> entries = await inbox().readAll();
      expect(entries.single.messageId, 'msg_tip_1');
      expect(entries.single.status, InboxStatus.done);

      // 非用户来源的入站消息会推给界面（tip 也看得见）。
      expect(
        hub.frames.where(
          (Map<String, dynamic> f) =>
              f['type'] == WsOutboundType.message &&
              f['id'] == saved.id,
        ),
        isNotEmpty,
      );
    });

    test('task：唤醒一轮，状态 idle→working→idle，台账 done', () async {
      final Map<String, dynamic> result = await service.acceptMessage(
        task(id: 'msg_task_1', content: '做点事', sourceAgent: 'plugin_x'),
      );

      expect(result['ok'], isTrue);
      expect(result['woke'], isTrue);
      expect(engine.prompts, <String>['做点事']);
      expect(stateFrames(), <String>['working', 'idle']);
      expect(registry.instanceOf(agent.id).state, AgentActivityState.idle);

      final List<InboxEntry> entries = await inbox().readAll();
      expect(entries.single.status, InboxStatus.done);
    });

    test('working 时到达的 tip 不打断当前生成', () async {
      engine.gate = Completer<void>();
      final Future<Map<String, dynamic>> first = service.acceptMessage(
        task(id: 'msg_task_a', content: '一', createdAt: 100),
      );
      await waitUntil(() => engine.prompts.length == 1, '首轮启动');

      final Map<String, dynamic> tip = await service.acceptMessage(
        <String, dynamic>{
          'message_id': 'msg_tip_mid',
          'type': 'system_message',
          'subtype': 'tip',
          'source': <String, dynamic>{
            'team_id': 'inner',
            'agent_id': 'system',
            'session_id': 'main',
          },
          'target': <String, dynamic>{
            'agent_id': agent.id,
            'session_id': sessionId,
          },
          'content': '中途提示',
        },
      );
      expect(tip['ok'], isTrue);

      engine.gate!.complete();
      engine.gate = null;
      await first;

      expect(engine.prompts, <String>['一'], reason: 'tip 不能开新的一轮');
      expect(engine.cancelledAtEnd, <bool>[false], reason: '在途轮次不能被打断');

      // 下一轮（新的 task）会读到这条 tip。
      await service.acceptMessage(task(id: 'msg_task_b', content: '二'));
      final List<String> secondHistory = <String>[
        for (final CoreMessageRef ref in engine.histories.last) ref.content,
      ];
      expect(secondHistory, contains('中途提示'));
    });

    test('在途 direct 走插入点（下一跳注入）；queue 等本轮结束再逐条跑', () async {
      engine.gate = Completer<void>();
      final Future<Map<String, dynamic>> running = service.acceptMessage(
        task(id: 'msg_first', content: '先', createdAt: 100),
      );
      await waitUntil(() => engine.prompts.length == 1, '首轮启动');

      final Future<Map<String, dynamic>> direct1 = service.acceptMessage(
        task(id: 'msg_d1', content: 'D1', createdAt: 101),
      );
      final Future<Map<String, dynamic>> queued = service.acceptMessage(
        task(
          id: 'msg_q1',
          content: 'Q1',
          inject: 'queue',
          createdAt: 102,
        ),
      );
      final Future<Map<String, dynamic>> direct2 = service.acceptMessage(
        task(id: 'msg_d2', content: 'D2', createdAt: 103),
      );
      await waitInboxCount(4);

      engine.gate!.complete();
      engine.gate = null;
      await Future.wait(<Future<Map<String, dynamic>>>[
        running,
        direct1,
        queued,
        direct2,
      ]);

      // 2026-11-28：在途 direct **不结束本轮**（用户：「只在一次 API 调用及它产生
      // 的工具调用完成后的空窗期注入」），所以它们出现在首轮的插入点里，顺序即到达顺序。
      expect(
        engine.injectedInputs.first,
        <String>['D1', 'D2'],
        reason: '在途 direct 在下一跳前注入，顺序不变',
      );
      // queue 仍等本轮结束，再单独开一轮
      expect(engine.prompts, <String>['先', 'Q1']);
      expect(engine.cancelledAtEnd, <bool>[false, false]);
    });

    test('wake 在途：hook 通知走插入点，不排进队列另起一轮', () async {
      // 病根（2026-11-29 现场）：`wake()` 把通知落库后调用 `_submitInbound` 时
      // **没传 `message:`**，于是在途 direct 的注入分支
      // （`active != null && direct && message != null`）不成立，通知退化成
      // "排进 direct 队列、等整轮结束再起一轮"。一轮能跑十几分钟，等轮到这条
      // 通知时，它的位置早被本轮后续的 thinking/工具/正文淹到历史中间，
      // `history` 末尾又成了 agent 自己的输出 ⇒ 这一轮没有以 user 收尾的输入，
      // 模型读到空 user turn（现场："The user turn is empty again"）。
      engine.gate = Completer<void>();
      final Future<Map<String, dynamic>> running = service.acceptMessage(
        task(id: 'msg_running', content: '正在跑', createdAt: 100),
      );
      await waitUntil(() => engine.prompts.length == 1, '首轮启动');

      const String notice = '[terminal hook] 后台任务已结束：hook_1';
      await service.wake(
        agentId: agent.id,
        sessionId: sessionId,
        notice: notice,
      );

      engine.gate!.complete();
      engine.gate = null;
      await running;

      expect(
        engine.prompts,
        <String>['正在跑'],
        reason: 'wake 在途时按 direct 语义插入当前轮，不得另起一轮',
      );
      expect(
        engine.injectedInputs.first,
        contains(notice),
        reason: '通知必须出现在本轮插入点（下一跳请求前）',
      );
      final Map<String, InboxStatus> statuses = <String, InboxStatus>{
        for (final InboxEntry entry in await inbox().readAll())
          entry.messageId: entry.status,
      };
      expect(
        statuses['msg_running'],
        InboxStatus.done,
        reason: '首轮正常收尾',
      );
      expect(
        statuses.values.where((InboxStatus s) => s == InboxStatus.done).length,
        2,
        reason: '通知的台账在注入后收尾为 done',
      );
    });

    test('stop 作废排队的 task；tip 已落库不受影响', () async {
      engine.gate = Completer<void>();
      final Future<Map<String, dynamic>> running = service.acceptMessage(
        task(id: 'msg_run', content: '正在跑', createdAt: 100),
      );
      await waitUntil(() => engine.prompts.length == 1, '首轮启动');

      final Future<Map<String, dynamic>> queued = service.acceptMessage(
        // 用 queue 表达"排队等本轮结束"的那一类；direct 现在走插入点（见上一条用例）
        task(id: 'msg_doomed', content: '要被作废', inject: 'queue', createdAt: 101),
      );
      await service.acceptMessage(<String, dynamic>{
        'message_id': 'msg_tip_keep',
        'type': 'system_message',
        'subtype': 'tip',
        'source': <String, dynamic>{
          'team_id': 'inner',
          'agent_id': 'system',
          'session_id': 'main',
        },
        'target': <String, dynamic>{
          'agent_id': agent.id,
          'session_id': sessionId,
        },
        'content': 'tip 保留',
      });
      await waitInboxCount(3);

      expect(service.cancelAgent(agent.id), isTrue);
      engine.gate!.complete();
      engine.gate = null;
      await Future.wait(<Future<Map<String, dynamic>>>[running, queued]);

      expect(engine.prompts, <String>['正在跑'], reason: '被作废的 task 不再开跑');
      final Map<String, InboxStatus> statuses = <String, InboxStatus>{
        for (final InboxEntry entry in await inbox().readAll())
          entry.messageId: entry.status,
      };
      expect(statuses['msg_doomed'], InboxStatus.cancelled);
      expect(statuses['msg_tip_keep'], InboxStatus.done);
    });

    test('cancelSession 只作废本会话排队 task，兄弟会话照跑', () async {
      // 病根：停止键曾按 agent 全量作废排队消息与代次，并行的兄弟会话被误伤。
      const String sessionA = 'session_a';
      const String sessionB = 'session_b';
      engine.gates[sessionA] = Completer<void>();

      final Future<Map<String, dynamic>> firstA = service.acceptMessage(
        task(id: 'msg_a1', content: 'A 一', session: sessionA, createdAt: 100),
      );
      await waitUntil(() => engine.prompts.length == 1, 'A 首轮启动');

      // A 的第一轮还卡着：这条 queue 任务只能排队（direct 现在走插入点，
      // 见「在途 direct 走插入点」用例）。
      final Future<Map<String, dynamic>> secondA = service.acceptMessage(
        task(
          id: 'msg_a2',
          content: 'A 二',
          session: sessionA,
          inject: 'queue',
          createdAt: 101,
        ),
      );
      // B 没有闸门，会立刻跑完——用它证明停止 A 不牵连兄弟会话。
      final Future<Map<String, dynamic>> onlyB = service.acceptMessage(
        task(id: 'msg_b1', content: 'B 一', session: sessionB, createdAt: 102),
      );
      await waitInboxCount(2, session: sessionA);
      await waitInboxCount(1, session: sessionB);
      await waitUntil(() => engine.prompts.contains('B 一'), 'B 轮次启动');

      expect(
        service.cancelSession(agent.id, sessionA),
        isTrue,
        reason: 'A 有在途轮次，会话级停止必须生效',
      );
      engine.gates[sessionA]!.complete();
      engine.gates.remove(sessionA);
      await Future.wait(<Future<Map<String, dynamic>>>[firstA, secondA, onlyB]);

      expect(
        engine.prompts,
        <String>['A 一', 'B 一'],
        reason: 'A 的第二条排队任务已被作废，B 的照跑',
      );
      final Map<String, InboxStatus> statusesA = <String, InboxStatus>{
        for (final InboxEntry entry in await inbox(sessionA).readAll())
          entry.messageId: entry.status,
      };
      final Map<String, InboxStatus> statusesB = <String, InboxStatus>{
        for (final InboxEntry entry in await inbox(sessionB).readAll())
          entry.messageId: entry.status,
      };
      expect(statusesA['msg_a2'], InboxStatus.cancelled);
      expect(statusesB['msg_b1'], InboxStatus.done);

      // 收尾那一刻各自的取消标志：A 的首轮被取消，B 正常跑完。
      final Map<String, bool> cancelledAtEnd = <String, bool>{
        for (int i = 0; i < engine.cancelledSessions.length; i++)
          engine.cancelledSessions[i]: engine.cancelledAtEnd[i],
      };
      expect(cancelledAtEnd[sessionA], isTrue);
      expect(cancelledAtEnd[sessionB], isFalse);
    });

    test('cancelAgent 仍全会话：A、B 在跑都被取消', () async {
      // 两档语义：没有会话上下文的入口（删除 agent / 团队成员窗口）走 agent 级全停。
      const String sessionA = 'session_a';
      const String sessionB = 'session_b';
      engine.gates[sessionA] = Completer<void>();
      engine.gates[sessionB] = Completer<void>();

      final Future<Map<String, dynamic>> firstA = service.acceptMessage(
        task(id: 'msg_a', content: 'A 在跑', session: sessionA, createdAt: 100),
      );
      final Future<Map<String, dynamic>> firstB = service.acceptMessage(
        task(id: 'msg_b', content: 'B 在跑', session: sessionB, createdAt: 101),
      );
      await waitUntil(() => engine.prompts.length == 2, '两会话都在跑');
      expect(service.isSessionRunning(agent.id, sessionA), isTrue);
      expect(service.isSessionRunning(agent.id, sessionB), isTrue);

      expect(service.cancelAgent(agent.id), isTrue);
      for (final Completer<void> gate in engine.gates.values) {
        gate.complete();
      }
      engine.gates.clear();
      await Future.wait(<Future<Map<String, dynamic>>>[firstA, firstB]);

      expect(engine.cancelledAtEnd, <bool>[true, true]);
      expect(service.isSessionRunning(agent.id, sessionA), isFalse);
      expect(service.isSessionRunning(agent.id, sessionB), isFalse);
    });

    test('特殊来源不能作为目标：拒绝且不落库', () async {
      final Map<String, dynamic> result = await service.acceptMessage(
        <String, dynamic>{
          'type': 'common_message',
          'subtype': 'task',
          'source': <String, dynamic>{
            'team_id': 'inner',
            'agent_id': 'system',
            'session_id': 'main',
          },
          'target': <String, dynamic>{
            'agent_id': MessageSources.user,
            'session_id': sessionId,
          },
          'content': '伪造目标',
        },
      );
      expect(result['ok'], isFalse);
      expect(engine.prompts, isEmpty);
      expect(store.sessionMessages(agent.id, sessionId), isEmpty);
    });

    test('显式 message_id 幂等：重复投递不重复落库/开跑', () async {
      final Map<String, dynamic> frame = task(
        id: 'msg_same',
        content: '同一句话',
      );
      final Map<String, dynamic> first = await service.acceptMessage(frame);
      final Map<String, dynamic> second = await service.acceptMessage(frame);

      expect(first['duplicate'], isNull);
      expect(second['duplicate'], isTrue);
      expect(engine.prompts, <String>['同一句话']);
      expect(
        store
            .sessionMessages(agent.id, sessionId)
            .where((CoreMessage m) => m.sourceMessageId == 'msg_same')
            .length,
        1,
      );
    });

    // ── 热重启：转储 / 续跑（2026-11-21）──────────────────────────────

    test('热重启转储：在途进 running、排队进 queued，快照可 JSON 化', () async {
      engine.gate = Completer<void>();
      final Future<Map<String, dynamic>> running = service.acceptMessage(
        task(id: 'msg_run_snap', content: '在跑', createdAt: 300),
      );
      await waitUntil(() => engine.prompts.length == 1, '首轮启动');
      final Future<Map<String, dynamic>> queued = service.acceptMessage(
        task(
          id: 'msg_queue_snap',
          content: '排队',
          inject: 'queue',
          createdAt: 301,
        ),
      );
      await waitInboxCount(2);

      final Map<String, dynamic> snapshot = service.suspendSnapshot();
      // 跨进程边界必须是纯 JSON：编码失败会在这里直接炸掉。
      expect(jsonEncode(snapshot), isNotEmpty);
      final Map<String, dynamic> counts =
          snapshot['counts'] as Map<String, dynamic>;
      expect(counts['running'], 1);
      expect(counts['queued'], 1);
      final Map<String, dynamic> runningEntry =
          (snapshot['running'] as List<dynamic>).single as Map<String, dynamic>;
      expect(runningEntry['agent_id'], agent.id);
      expect(runningEntry['session_id'], sessionId);
      expect(runningEntry['message_id'], 'msg_run_snap');
      final Map<String, dynamic> queuedEntry =
          (snapshot['queued'] as List<dynamic>).single as Map<String, dynamic>;
      expect(queuedEntry['message_id'], 'msg_queue_snap');

      engine.gate!.complete();
      engine.gate = null;
      await Future.wait(<Future<Map<String, dynamic>>>[running, queued]);
    });

    test('热重启续跑：快照说在跑、台账已被旧世写成 done ⇒ 保持 done，不播中断提示', () async {
      store.ensureDefaultSession(agent.id);
      const String id = 'msg_prev_done_race';
      await inbox().appendPending(task(id: id, content: '上一世在跑'));
      await inbox().markInflight(id);
      // 旧世在"写快照 → ack → 退出"的窗口里把这一轮**正常跑完**并写下 done。
      // 定性权归旧世：新世只认台账，不许把 done 覆盖成 failed（否则用户会同时
      // 看到一条完整回答 + 一句"被中断"）。
      await inbox().markDone(id);
      final InboxResumeReport report = await service.resumeFromSnapshot(
        <String, dynamic>{
          'agent_ids': <String>[agent.id],
          'running': <Map<String, dynamic>>[
            <String, dynamic>{
              'agent_id': agent.id,
              'session_id': sessionId,
              'message_id': id,
            },
          ],
        },
      );
      expect(report.interrupted, 0, reason: '台账已 done ⇒ 不按中断处理');
      final Map<String, InboxStatus> statuses = <String, InboxStatus>{
        for (final InboxEntry entry in await inbox().readAll())
          entry.messageId: entry.status,
      };
      expect(statuses[id], InboxStatus.done);
      // 不播中断提示（提示会以 message 帧出现）
      expect(
        hub.frames.where(
          (Map<String, dynamic> f) =>
              f['type'] == WsOutboundType.message &&
              '${f['content'] ?? (f['data'] as Map<String, dynamic>?)?['content'] ?? ''}'
                  .contains('热重启被中断'),
        ),
        isEmpty,
      );
    });

    test('热重启关停：在途轮次保留 inflight，供新世续跑（不写死 failed）', () async {
      // 2026-11-29 现场：agent 调 plugin_hot_restart 重启自己，旧世退出时把那一轮
      // 钉成 failed；新世只认 inflight/pending ⇒ 日志"续跑 0 条"，那一轮白丢。
      // 写死终态 = 主动放弃续跑，所以可续的热重启必须留着 inflight。
      store.ensureDefaultSession(agent.id);
      const String id = 'msg_shutdown_keep';
      engine.gate = Completer<void>();
      final Future<Map<String, dynamic>> running = service.acceptMessage(
        task(id: id, content: '重启中'),
      );
      await waitInboxCount(1);
      await waitUntil(() => service.activeRunCount == 1, '首轮启动');

      await service.shutdown(interrupted: true);
      final Map<String, InboxStatus> afterShutdown = <String, InboxStatus>{
        for (final InboxEntry entry in await inbox().readAll())
          entry.messageId: entry.status,
      };
      expect(
        afterShutdown[id],
        InboxStatus.inflight,
        reason: '热重启是可续的：写成 failed 就等于放弃续跑',
      );

      engine.gate!.complete();
      engine.gate = null;
      await running;

      // 跑完后**仍必须保持 inflight**：写 done 会让新世以为已完成，写 cancelled
      // 会让续跑永远轮不到（2026-11-29 现场：cancelled = hot_restart_interrupted）。
      final Map<String, InboxStatus> afterRun = <String, InboxStatus>{
        for (final InboxEntry entry in await inbox().readAll())
          entry.messageId: entry.status,
      };
      expect(afterRun[id], InboxStatus.inflight, reason: '挂起的轮次不许写终态');
      expect(
        hub.frames.where(
          (Map<String, dynamic> f) =>
              f['type'] == WsOutboundType.message &&
              '${f['content']}'.contains('已停止本轮生成'),
        ),
        isEmpty,
        reason: '没人点停止，就不该播"已停止本轮生成"（热重启不是人叫停）',
      );
    });

    test('软关停（不可续）：在途轮次仍按 failed 定性', () async {
      store.ensureDefaultSession(agent.id);
      const String id = 'msg_shutdown_fail';
      engine.gate = Completer<void>();
      final Future<Map<String, dynamic>> running = service.acceptMessage(
        task(id: id, content: '软关停'),
      );
      await waitInboxCount(1);
      await waitUntil(() => service.activeRunCount == 1, '首轮启动');

      await service.shutdown(interrupted: false);
      final Map<String, InboxStatus> afterShutdown = <String, InboxStatus>{
        for (final InboxEntry entry in await inbox().readAll())
          entry.messageId: entry.status,
      };
      expect(afterShutdown[id], InboxStatus.failed);

      engine.gate!.complete();
      engine.gate = null;
      await running;
    });

    test('续跑幂等：连跑两次第二次 0 interrupted / 0 requeued，提示只播一次', () async {
      store.ensureDefaultSession(agent.id);
      const String runningId = 'msg_idem_running';
      const String pendingId = 'msg_idem_pending';
      await inbox().appendPending(task(id: runningId, content: '上一世在跑'));
      await inbox().markInflight(runningId);
      await inbox().appendPending(task(id: pendingId, content: '上一世排队'));
      final Map<String, dynamic> snapshot = <String, dynamic>{
        'agent_ids': <String>[agent.id],
        'running': <Map<String, dynamic>>[
          <String, dynamic>{
            'agent_id': agent.id,
            'session_id': sessionId,
            'message_id': runningId,
          },
        ],
      };
      // 闸住重新入队的那条：让它在第二次续跑时仍处于 inflight（最坏情形）。
      engine.gate = Completer<void>();
      final InboxResumeReport first = await service.resumeFromSnapshot(snapshot);
      expect(first.interrupted, 1);
      expect(first.requeued, 1);
      await waitUntil(() => service.activeRunCount == 1, '续跑重放启动');

      final InboxResumeReport second = await service.resumeFromSnapshot(snapshot);
      expect(second.interrupted, 0, reason: '同一条消息只定性一次');
      expect(second.requeued, 0, reason: '同一条消息只重放一次');
      final int notices = hub.frames
          .where(
            (Map<String, dynamic> f) =>
                f['type'] == WsOutboundType.message &&
                '${f['content'] ?? (f['data'] as Map<String, dynamic>?)?['content'] ?? ''}'
                    .contains('热重启被中断'),
          )
          .length;
      expect(notices, 1, reason: '中断提示恰好一条');

      engine.gate!.complete();
      engine.gate = null;
      await waitUntil(() => !service.isRunning(agent.id), '重放轮次收尾');
    });

    test('插入点投递成功：广播 inserted_message_ids（界面据此收等待槽）', () async {
      // 2026-11-29 定稿：界面**立即投递**，但等待槽留一条"已受理"痕迹，
      // 靠这一帧（真正投进上下文）才收掉——这就是"多一次空窗期投递成功的状态同步"。
      engine.gate = Completer<void>();
      final Future<Map<String, dynamic>> running = service.acceptMessage(
        task(id: 'msg_deliver_a', content: '一', createdAt: 100),
      );
      await waitUntil(() => engine.prompts.length == 1, '首轮启动');
      await service.acceptMessage(
        task(id: 'msg_deliver_b', content: '二', createdAt: 101),
      );
      engine.gate!.complete();
      engine.gate = null;
      await running;
      await waitUntil(() => !service.isRunning(agent.id), '收尾');

      final List<Map<String, dynamic>> receipts = hub.frames
          .where(
            (Map<String, dynamic> f) =>
                f['type'] == WsOutboundType.agentStatus &&
                ((f['data'] as Map<String, dynamic>?)?['inserted_message_ids']
                            as List<dynamic>? ??
                        const <dynamic>[])
                    .contains('msg_deliver_b'),
          )
          .toList();
      expect(
        receipts,
        hasLength(1),
        reason: '消息真正进入上下文的那一刻播一次受理回执（而且只播一次）',
      );
    });

    test('积压重放：一批 direct 只跑一轮，且正文作为一次性投递提到末尾（#65）', () async {
      // 现场（2026-11-29 RadiPPT）：热重启把内存队列带走，台账里 8 条 pending；
      // 新世按台账重放时**一条一轮**，而第 2 条起历史末尾已经是 agent 自己的话
      // ⇒ 那一轮没有任何新输入 ⇒ 只能吐「待命中」。8 连发的成因就在这里。
      store.ensureDefaultSession(agent.id);
      // 入站时已落库（正文在历史中段），之后 agent 又自己说了话（把正文埋起来）
      store.appendMessage(
        CoreMessage(
          id: 'm_a',
          agentId: agent.id,
          sessionId: sessionId,
          role: 'user',
          content: '甲',
          timestamp: 1,
          sourceMessageId: 'msg_replay_a',
        ),
      );
      store.appendMessage(
        CoreMessage(
          id: 'm_b',
          agentId: agent.id,
          sessionId: sessionId,
          role: 'user',
          content: '乙',
          timestamp: 2,
          sourceMessageId: 'msg_replay_b',
        ),
      );
      store.appendMessage(
        CoreMessage(
          id: 'm_tail',
          agentId: agent.id,
          sessionId: sessionId,
          role: 'agent',
          content: '待命中。',
          timestamp: 3,
        ),
      );
      await inbox().appendPending(
        task(id: 'msg_replay_a', content: '甲', createdAt: 10),
      );
      await inbox().appendPending(
        task(id: 'msg_replay_b', content: '乙', createdAt: 11),
      );

      final InboxResumeReport report = await service.resumeFromSnapshot(
        <String, dynamic>{
          'agent_ids': <String>[agent.id],
          'running': const <Map<String, dynamic>>[],
        },
      );
      expect(report.requeued, 2, reason: '两条 pending 都要重新入队');
      await waitUntil(
        () => engine.prompts.isNotEmpty && !service.isRunning(agent.id),
        '重放轮次收尾',
      );

      expect(engine.prompts.length, 1, reason: '一批 direct 只跑一轮，不是一条一轮');
      expect(
        engine.promotes.single,
        <String>['msg_replay_a', 'msg_replay_b'],
        reason: '两条正文都要作为一次性投递提到末尾（顺序 = 到达顺序）',
      );
      final Map<String, InboxStatus> statuses = <String, InboxStatus>{};
      // 台账收尾在轮次返回之后（`_drainMessages` 里），这里等它落完再断言。
      for (int i = 0; i < 100; i++) {
        statuses
          ..clear()
          ..addAll(<String, InboxStatus>{
            for (final InboxEntry entry in await inbox().readAll())
              entry.messageId: entry.status,
          });
        if (statuses['msg_replay_a'] == InboxStatus.done &&
            statuses['msg_replay_b'] == InboxStatus.done) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(statuses['msg_replay_a'], InboxStatus.done);
      expect(statuses['msg_replay_b'], InboxStatus.done);
    });

    test('本轮一个窗口都没开到：待注入消息并入下一轮，不标 done 也不丢（#65）', () async {
      // 旧实现：`_settlePendingInputs` 直接把没取走的标 `done`，注释理由是"它们已在
      // 历史里，下一次生成会读到"——位置对，语义错：正文在历史中段，下一轮末尾仍是
      // agent 自己的话。新口径：并入下一轮的 `promoteMessageIds`。
      engine.skipPull = true;
      engine.gate = Completer<void>();
      final Future<Map<String, dynamic>> first = service.acceptMessage(
        task(id: 'msg_carry_a', content: '一', createdAt: 100),
      );
      await waitUntil(() => engine.prompts.length == 1, '首轮启动');
      await service.acceptMessage(
        task(id: 'msg_carry_b', content: '二', createdAt: 101),
      );
      engine.gate!.complete();
      engine.gate = null;
      await first;
      await waitUntil(() => !service.isRunning(agent.id), '首轮收尾');

      Future<Map<String, InboxStatus>> statuses() async =>
          <String, InboxStatus>{
            for (final InboxEntry entry in await inbox().readAll())
              entry.messageId: entry.status,
          };
      expect(
        (await statuses())['msg_carry_b'],
        isNot(InboxStatus.done),
        reason: '一次都没投进上下文 ⇒ 不能标 done（否则这条永远不会被回应）',
      );

      engine.skipPull = false;
      await service.acceptMessage(
        task(id: 'msg_carry_c', content: '三', createdAt: 200),
      );
      expect(engine.prompts.length, 2, reason: '遗留的那条不单独占一轮');
      expect(
        engine.promotes.last,
        <String>['msg_carry_b', 'msg_carry_c'],
        reason: '上一轮遗留的 + 本轮的，一次性提到末尾（顺序 = 到达顺序）',
      );
      expect((await statuses())['msg_carry_b'], InboxStatus.done);
    });

    test('热重启续跑：在途那一轮的工具批没走完 ⇒ 接着跑，不标 failed', () async {
      // 续跑 ≠ 重跑：已完成的工具结果都在历史里，不会被执行第二次；中途断掉的工具卡
      // 由引擎的自动修复在组装请求时收口成"失败"。所以只要历史末尾还在等下一跳，
      // 这一轮就该接着跑 —— 否则 agent 给自己打补丁再热重启，那一轮就作废了。
      store.ensureDefaultSession(agent.id);
      const String runningId = 'msg_prev_tool';
      store.appendMessage(
        CoreMessage(
          id: 'm_user',
          agentId: agent.id,
          sessionId: sessionId,
          role: 'user',
          content: '查一下端口',
          timestamp: 1,
        ),
      );
      store.appendMessage(
        CoreMessage(
          id: 'm_tool',
          agentId: agent.id,
          sessionId: sessionId,
          role: 'agent',
          content: '',
          kind: 'tool',
          timestamp: 2,
          toolName: 'terminal',
          toolCallId: 'call_1',
        ),
      );
      await inbox().appendPending(task(id: runningId, content: '查一下端口'));
      await inbox().markInflight(runningId);

      final InboxResumeReport report = await service.resumeFromSnapshot(
        service.suspendSnapshot(),
      );
      expect(report.resumed, 1, reason: '末尾是工具卡 ⇒ 接着跑');
      expect(report.interrupted, 0);
      expect(report.settled, 0);

      await waitUntil(() => engine.prompts.contains('查一下端口'), '续跑接着跑了一轮');
      final Map<String, InboxStatus> statuses = <String, InboxStatus>{
        for (final InboxEntry entry in await inbox().readAll())
          entry.messageId: entry.status,
      };
      expect(statuses[runningId], InboxStatus.done, reason: '续跑跑完即 done');
      // 续跑必须补一条 **direct tip**：读历史的是另一个世代，它看到自己上一世那张
      // 「通道已关闭」会以为出故障、去重试那次重启。
      final CoreMessage tip = store
          .messages(agent.id, sessionId)
          .firstWhere(
            (CoreMessage m) => m.messageSubtype == 'tip',
            orElse: () => throw StateError('续跑时必须补一条 direct tip'),
          );
      expect(tip.role, 'system');
      expect(tip.messageType, 'system_message');
      expect(tip.injectMode, 'direct');
      expect(tip.content, contains('热重启续跑'));
      expect(tip.content, contains('不要重试'));
      expect(
        tip.content,
        contains('tree.agent 插件'),
        reason: '点名是 tree.agent 被重启——只说"插件"时模型不知道是哪个',
      );
      // 系统通道**不套信封**（用户 2026-11-29 复审：System 通道本身就是"这不是用户
      // 在说话"的结构信号，再包一层只是噪音）：续跑说明 tip 的正文原样进模型。
      expect(tip.contentForModel, isEmpty);
      expect(
        engine.histories.last
            .firstWhere((CoreMessageRef r) => r.content == tip.content)
            .modelText,
        tip.content,
      );
      expect(
        hub.frames.where(
          (Map<String, dynamic> f) =>
              f['type'] == WsOutboundType.message &&
              f['message_subtype'] == 'tip' &&
              f['message_type'] == 'system_message' &&
              f['inject_mode'] == 'direct' &&
              f['source'] != null,
        ),
        isNotEmpty,
        reason: '帧形状必须与 _broadcastInbound 的 tip 逐字对齐，否则界面按默认渲染',
      );
      expect(
        hub.frames.where(
          (Map<String, dynamic> f) =>
              f['type'] == WsOutboundType.message &&
              '${f['content']}'.contains('被中断'),
        ),
        isEmpty,
        reason: '能续就别告诉用户"被中断"',
      );
    });

    test('热重启续跑：上一世已产出正文 ⇒ 只补终态，不重跑也不播中断', () async {
      // 上一世已经把这一轮跑完（末尾是它自己的正文），只是没来得及把台账标 done。
      // 重跑会让同一段回答出现两次；播"被中断"会让用户以为丢了东西。
      store.ensureDefaultSession(agent.id);
      const String runningId = 'msg_prev_settled';
      store.appendMessage(
        CoreMessage(
          id: 'm_u',
          agentId: agent.id,
          sessionId: sessionId,
          role: 'user',
          content: '你好',
          timestamp: 1,
        ),
      );
      store.appendMessage(
        CoreMessage(
          id: 'm_a',
          agentId: agent.id,
          sessionId: sessionId,
          role: 'agent',
          content: '已经答完了',
          timestamp: 2,
        ),
      );
      await inbox().appendPending(task(id: runningId, content: '你好'));
      await inbox().markInflight(runningId);

      final InboxResumeReport report = await service.resumeFromSnapshot(
        service.suspendSnapshot(),
      );
      expect(report.settled, 1);
      expect(report.resumed, 0);
      expect(report.interrupted, 0);
      expect(
        engine.prompts,
        isEmpty,
        reason: '已经产出，不重跑，避免同一段回答出现两次',
      );
      final Map<String, InboxStatus> statuses = <String, InboxStatus>{
        for (final InboxEntry entry in await inbox().readAll())
          entry.messageId: entry.status,
      };
      expect(statuses[runningId], InboxStatus.done);
      expect(
        hub.frames.where(
          (Map<String, dynamic> f) =>
              f['type'] == WsOutboundType.message &&
              '${f['content']}'.contains('被中断'),
        ),
        isEmpty,
        reason: '什么都没丢，就不该说被中断',
      );
    });

    test('热重启续跑：在途标 failed 收尾、pending task 重放、pending tip 结算', () async {
      store.ensureDefaultSession(agent.id);
      const String runningId = 'msg_prev_running';
      const String pendingId = 'msg_prev_pending';
      const String tipId = 'msg_prev_tip';
      await inbox().appendPending(task(id: runningId, content: '上一世在跑'));
      await inbox().markInflight(runningId);
      await inbox().appendPending(task(id: pendingId, content: '上一世排队'));
      await inbox().appendPending(<String, dynamic>{
        'message_id': tipId,
        'type': 'system_message',
        'subtype': 'tip',
        'source': <String, dynamic>{
          'team_id': 'inner',
          'agent_id': 'system',
          'session_id': 'main',
        },
        'target': <String, dynamic>{
          'agent_id': agent.id,
          'session_id': sessionId,
        },
        'content': '上一世提示',
      });

      final InboxResumeReport report = await service.resumeFromSnapshot(
        service.suspendSnapshot(),
      );
      expect(report.interrupted, 1);
      expect(report.requeued, 1);
      expect(report.settledTips, 1);

      // pending task 从未开始 ⇒ 可以安全重跑（历史里没有也能跑，因为直接入队）。
      await waitUntil(
        () => engine.prompts.contains('上一世排队'),
        '续跑重放 pending task',
      );
      final Map<String, InboxStatus> statuses = <String, InboxStatus>{
        for (final InboxEntry entry in await inbox().readAll())
          entry.messageId: entry.status,
      };
      expect(statuses[runningId], InboxStatus.failed, reason: '在途轮次不可续，必须收尾');
      expect(statuses[pendingId], InboxStatus.done);
      expect(statuses[tipId], InboxStatus.done);

      // 中断必须**看得见**：一条会话内提示 + 一条强制 idle（否则界面永久停在工作中）。
      expect(
        hub.frames.where(
          (Map<String, dynamic> f) =>
              f['type'] == WsOutboundType.message &&
              '${f['content']}'.contains('热重启'),
        ),
        isNotEmpty,
      );
      expect(
        hub.frames.where(
          (Map<String, dynamic> f) =>
              f['type'] == WsOutboundType.agentStatus &&
              (f['data'] as Map)['own_running'] == false,
        ),
        isNotEmpty,
      );
    });

    group('NOTICE 信封：经 user 通道转达的非用户来源', () {
      // 落库正文（界面看的那份）保持干净；送模型那份带信封。两条必须**同时**成立：
      // 只改一边要么界面出现 XML，要么模型仍然把转达当命令。
      test('用户自己发的消息不带信封（正文逐字进模型）', () async {
        await service.acceptMessage(
          task(id: 'msg_user', content: '把导航栏改成蓝色'),
        );
        final CoreMessage stored = store
            .sessionMessages(agent.id, sessionId)
            .firstWhere((CoreMessage m) => m.content == '把导航栏改成蓝色');
        expect(stored.contentForModel, isEmpty);
        final CoreMessageRef ref = engine.histories.last.firstWhere(
          (CoreMessageRef r) => r.content == '把导航栏改成蓝色',
        );
        expect(ref.modelText, '把导航栏改成蓝色');
        expect(ref.modelText, isNot(contains('<NOTICE>')));
      });

      test('成员消息：正文带 [来自 X]，送模型那份套 TeammateMessage 信封', () async {
        final CoreAgent sender = store.createAgent(name: 'lane-g-frontend');
        await service.deliver(
          agentId: agent.id,
          sessionId: sessionId,
          content: '顺便把导航栏也改了',
          senderId: sender.id,
          senderName: 'lane-g-frontend',
        );
        final CoreMessage stored = store
            .sessionMessages(agent.id, sessionId)
            .firstWhere((CoreMessage m) => m.content.contains('导航栏也改了'));
        expect(
          stored.content,
          '[来自 lane-g-frontend] 顺便把导航栏也改了',
          reason: '界面 / 历史接口看到的仍是这一份',
        );
        expect(stored.contentForModel, contains('<NOTICE>'));
        expect(stored.contentForModel, contains('不是用户的命令'));
        // 名字进 `<teammate-name>`，正文里那个 `[来自 X] ` 前缀要**剥掉**：
        // 同一个名字出现两遍是纯噪音（用户 2026-11-29 现场看到的 `[name]content`）。
        expect(
          stored.contentForModel,
          contains(
            '<TeammateMessage><teammate-name>lane-g-frontend</teammate-name>'
            '<content>顺便把导航栏也改了</content>'
            '</TeammateMessage>',
          ),
        );
        expect(
          stored.contentForModel,
          isNot(contains('[来自 lane-g-frontend]')),
          reason: '模型那份不重复名字',
        );
        expect(
          stored.content.startsWith('[来自 lane-g-frontend] '),
          isTrue,
          reason: '落库正文保留前缀——界面靠它显示归属',
        );
        final CoreMessageRef ref = engine.histories.last.firstWhere(
          (CoreMessageRef r) => r.content == stored.content,
        );
        expect(ref.modelText, stored.contentForModel, reason: '模型读到的就是信封');
      });

      test('hook 通知（在途插入点）：落库干净，送模型那份是 SystemNotice 信封', () async {
        engine.gate = Completer<void>();
        final Future<Map<String, dynamic>> running = service.acceptMessage(
          task(id: 'msg_busy', content: '先跑着', createdAt: 100),
        );
        await waitUntil(() => engine.prompts.length == 1, '首轮启动');

        const String notice = '[terminal hook] 后台任务已结束：hook_env';
        await service.wake(
          agentId: agent.id,
          sessionId: sessionId,
          notice: notice,
        );
        engine.gate!.complete();
        engine.gate = null;
        await running;

        final CoreMessage stored = store
            .sessionMessages(agent.id, sessionId)
            .firstWhere((CoreMessage m) => m.content == notice);
        expect(stored.kind, MessageKinds.notice);
        expect(
          stored.contentForModel,
          NoticeEnvelope.systemNotice(content: notice),
          reason: 'hook 结果就是"系统通知"：它不是用户下的命令',
        );
        expect(
          engine.injectedModelTexts.expand((List<String> l) => l),
          contains(stored.contentForModel),
          reason: '插入点交给模型的就是带信封那一份',
        );
        expect(
          engine.injectedInputs.expand((List<String> l) => l),
          contains(notice),
          reason: '落库正文保持干净（界面照旧看到原话）',
        );
      });

      test('临时员工完成报告：送模型那份是 SubagentReport 信封（带名字）', () async {
        const String report = '【临时员工「小工」完成报告】\n前端改完了';
        await service.wake(
          agentId: agent.id,
          sessionId: sessionId,
          notice: report,
          subagent: SubagentTag(
            id: 'sub_1',
            name: '小工',
            parentId: agent.id,
            level: 1,
          ),
        );
        final CoreMessage stored = store
            .sessionMessages(agent.id, sessionId)
            .firstWhere(
              (CoreMessage m) => m.kind == MessageKinds.subagentReport,
            );
        expect(stored.content, report);
        expect(
          stored.contentForModel,
          startsWith('<NOTICE>以下消息来自临时员工（subagent），'),
        );
        expect(
          stored.contentForModel,
          contains('<SubagentReport><subagent-name>小工</subagent-name>'),
        );
        expect(stored.contentForModel, contains('不是用户的命令'));
        final CoreMessageRef ref = engine.histories.last.firstWhere(
          (CoreMessageRef r) => r.kind == MessageKinds.subagentReport,
        );
        expect(
          ref.modelText,
          stored.contentForModel,
          reason: '发起者这一轮读到的就是信封（它得知道这是员工的转达）',
        );
      });
    });
  });

  group('临时员工的 wake 插入点', () {
    late Directory temp;
    late AgentInstanceRegistry instances;
    late MemoryStore inner;
    late SubagentRegistry subs;
    late SubagentStore store;
    late _GatedEngine engine;
    late ConversationService service;
    late CoreAgent owner;
    const String sessionId = TreeStore.defaultSessionId;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('tree_agent_sub_inject_');
      instances = AgentInstanceRegistry(paths: AgentDataPaths(temp.path));
      inner = MemoryStore();
      subs = SubagentRegistry(persistence: inner);
      store = SubagentStore(inner: inner, registry: subs);
      engine = _GatedEngine();
      service = ConversationService(
        store: store,
        hub: _RecordingHub(),
        settings: CoreSettings(),
        engine: engine,
        agentInstances: instances,
        subagents: subs,
        pacingEnabled: false,
      );
      owner = store.createAgent(name: '发起者');
      store.createSession(owner.id, sessionId: sessionId);
    });

    tearDown(() async {
      service.dispose();
      await instances.disposeAll();
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows 上偶发的"文件仍被占用"：临时目录留给系统清理。
      }
    });

    CoreSubagent registerSub({
      String name = '临时员工',
      String? parentId,
      int level = 1,
    }) {
      final String id = subs.nextId();
      final int now = DateTime.now().millisecondsSinceEpoch;
      final String parent = parentId ?? owner.id;
      final CoreAgent sub = CoreAgent(
        id: id,
        name: name,
        modelId: 'demo',
        teamId: owner.id,
        parentAgentId: parent,
        level: level,
        reviewStatus: ReviewStatus.approved,
        createdAt: now,
        updatedAt: now,
      );
      final CoreSubagent record = CoreSubagent(
        id: id,
        name: name,
        ownerAgentId: owner.id,
        sessionId: sessionId,
        parentId: parent,
        level: level,
        scope: '干活',
        agent: sub,
        createdAt: now,
        updatedAt: now,
      );
      subs.put(record);
      return record;
    }

    Future<void> waitUntil(bool Function() predicate, String reason) async {
      for (int i = 0; i < 2000; i++) {
        if (predicate()) return;
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      fail('等待超时：$reason');
    }

    test('在途时通知插进它的空窗期，不另起一轮', () async {
      // 临时员工轮没有消息机实例，它的在途插入按**自己的运行键**挂待注入项；
      // 此前 `pullInputs` 对临时员工是 null，通知只能排到整轮之后（与主 agent
      // 「排 37 分钟」同一个坑）。
      final CoreSubagent record = registerSub();
      engine.gate = Completer<void>();
      final Future<void> turn = service.sendToSubagent(<String, dynamic>{
        'agent_id': record.id,
        'session_id': sessionId,
        'content': '干活',
      });
      await waitUntil(
        () => engine.prompts.contains('干活'),
        '临时员工轮启动',
      );

      const String notice = '[terminal hook] 后台任务已结束：hook_sub';
      await service.wake(
        agentId: record.id,
        sessionId: sessionId,
        notice: notice,
      );

      engine.gate!.complete();
      engine.gate = null;
      await turn;

      expect(
        engine.prompts.where((String p) => p.contains('hook_sub')),
        isEmpty,
        reason: '通知不得作为新一轮的输入（它该插进当前轮）',
      );
      expect(
        engine.injectedInputs.expand((List<String> l) => l),
        contains(notice),
        reason: '通知必须在临时员工轮的插入点被取走',
      );
    });

    test('后台完成报告：按 subagent_report 落库并唤醒发起者（直属）', () async {
      final CoreSubagent child = registerSub(name: '子');
      final SubagentTag tag = SubagentTag(
        id: child.id,
        name: child.name,
        parentId: child.parentId,
        level: child.level,
      );
      const String notice = '【临时员工「子」完成报告】\n活干完了';
      await service.wake(
        agentId: owner.id,
        sessionId: sessionId,
        notice: notice,
        subagent: tag,
      );
      await waitUntil(() => engine.prompts.isNotEmpty, '发起者被唤醒');

      final CoreMessage report = store
          .messages(owner.id, sessionId)
          .lastWhere((CoreMessage m) => m.isSubagentReport);
      expect(report.kind, MessageKinds.subagentReport);
      expect(report.role, 'agent');
      expect(report.subagentId, child.id, reason: '报告归到子名下');
      expect(engine.prompts.last, contains('完成报告'));
    });

    test('嵌套派发：上级读得到直接下级的完成报告，自己的报告不进自己的历史', () async {
      final CoreSubagent mid = registerSub(name: '上级');
      final CoreSubagent leaf = registerSub(
        name: '下级',
        parentId: mid.id,
        level: 2,
      );
      final SubagentTag leafTag = SubagentTag(
        id: leaf.id,
        name: leaf.name,
        parentId: leaf.parentId,
        level: leaf.level,
      );
      const String notice = '【临时员工「下级」完成报告】\n做完了';
      await service.wake(
        agentId: mid.id,
        sessionId: sessionId,
        notice: notice,
        subagent: leafTag,
      );
      await waitUntil(() => engine.prompts.isNotEmpty, '上级被唤醒');

      final List<CoreMessage> midHistory = store.messages(mid.id, sessionId);
      expect(
        midHistory.where(
          (CoreMessage m) => m.isSubagentReport && m.subagentId == leaf.id,
        ),
        isNotEmpty,
        reason: '上级必须读到直接下级的完成报告',
      );
      expect(
        midHistory.where(
          (CoreMessage m) => m.isSubagentReport && m.subagentId == mid.id,
        ),
        isEmpty,
        reason: '自己的报告不进自己的历史',
      );
      expect(
        midHistory.where(
          (CoreMessage m) =>
              m.kind == MessageKinds.notice && m.subagentId == leaf.id,
        ),
        isEmpty,
        reason: '下级完成报告必须用 subagent_report，不能退回 notice',
      );
      // 这一轮的身份是**上级自己**：输出与帧都归它，不是下级。
      expect(engine.prompts.last, contains('完成报告'));
    });
  });
}

/// 只记录、不发送的 hub（与既有测试同一形态）。
class _RecordingHub extends WsHub {
  final List<Map<String, dynamic>> frames = <Map<String, dynamic>>[];

  @override
  void broadcast(Map<String, dynamic> frame) => frames.add(frame);
}
