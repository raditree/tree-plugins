import 'package:test/test.dart';

import 'ported_core.dart';

CoreMessage _msg(
  String id, {
  String agentId = 'agt',
  String sessionId = 's1',
  String role = 'agent',
  String kind = 'text',
  String content = '',
  String? toolName,
  String? toolCallId,
  int timestamp = 0,
  String messageType = '',
}) => CoreMessage(
  id: id,
  agentId: agentId,
  sessionId: sessionId,
  role: role,
  content: content,
  timestamp: timestamp,
  kind: kind,
  toolName: toolName,
  toolCallId: toolCallId,
  messageType: messageType,
);

void main() {
  group('HandoverService.cutFor', () {
    test('卡在末尾：切到卡之后', () {
      final List<CoreMessage> messages = <CoreMessage>[
        _msg('m1', role: 'user', content: '旧任务', timestamp: 100),
        _msg('m2', content: '好', timestamp: 200),
        _msg(
          'tool_1',
          kind: 'tool',
          toolName: 'handover',
          timestamp: 300,
        ),
      ];
      expect(
        HandoverService.cutFor(
          messages: messages,
          toolId: 'tool_1',
          runStartedAt: 150,
          watermark: 0,
        ),
        3,
      );
    });

    test('本轮新用户插话在卡之前：切到插话之前，绝不吞用户输入', () {
      final List<CoreMessage> messages = <CoreMessage>[
        _msg('m1', role: 'user', content: '旧任务', timestamp: 100),
        _msg('m2', role: 'user', content: '插话', timestamp: 600),
        _msg(
          'tool_1',
          kind: 'tool',
          toolName: 'handover',
          timestamp: 700,
        ),
      ];
      expect(
        HandoverService.cutFor(
          messages: messages,
          toolId: 'tool_1',
          runStartedAt: 500,
          watermark: 0,
        ),
        1,
      );
    });

    test('卡之后的新用户消息本来就在保留区', () {
      final List<CoreMessage> messages = <CoreMessage>[
        _msg('m1', role: 'user', content: '旧任务', timestamp: 100),
        _msg(
          'tool_1',
          kind: 'tool',
          toolName: 'handover',
          timestamp: 200,
        ),
        _msg('m2', role: 'user', content: '新任务', timestamp: 300),
      ];
      expect(
        HandoverService.cutFor(
          messages: messages,
          toolId: 'tool_1',
          runStartedAt: 150,
          watermark: 0,
        ),
        2,
      );
    });

    test('水位线不允许倒退', () {
      final List<CoreMessage> messages = <CoreMessage>[
        _msg('m1', role: 'user', content: 'a', timestamp: 100),
        _msg(
          'tool_1',
          kind: 'tool',
          toolName: 'handover',
          timestamp: 200,
        ),
      ];
      expect(
        HandoverService.cutFor(
          messages: messages,
          toolId: 'tool_1',
          runStartedAt: 0,
          watermark: 2,
        ),
        2,
      );
    });

    test('找不到卡返回 -1（调用方按不生效处理）', () {
      expect(
        HandoverService.cutFor(
          messages: <CoreMessage>[_msg('m1', role: 'user', timestamp: 1)],
          toolId: 'missing',
          runStartedAt: 0,
          watermark: 0,
        ),
        -1,
      );
    });
  });

  group('HandoverService.apply', () {
    late MemoryStore store;
    late CoreAgent agent;
    late CoreSession session;

    setUp(() {
      store = MemoryStore();
      agent = store.createAgent(name: '夹具', modelId: 'm1');
      session = store.ensureDefaultSession(agent.id);
    });

    test('写摘要 + 推进水位线 + 清 pending', () async {
      store.appendMessage(
        _msg(
          'm1',
          agentId: agent.id,
          sessionId: session.sessionId,
          role: 'user',
          content: '旧任务',
          timestamp: 100,
        ),
      );
      store.appendMessage(
        _msg(
          'tool_1',
          agentId: agent.id,
          sessionId: session.sessionId,
          kind: 'tool',
          toolName: 'handover',
          timestamp: 200,
        ),
      );
      store.setPendingHandover(
        agent.id,
        session.sessionId,
        summary: '新任务：修登录',
        toolId: 'tool_1',
      );

      final HandoverApply result = await HandoverService(
        store: store,
      ).apply(agent: agent, session: session, runStartedAt: 150);

      expect(result.applied, isTrue);
      expect(result.cut, 2);
      final CoreSession after = store.session(agent.id, session.sessionId)!;
      expect(after.compactedMessageCount, 2);
      expect(after.compactedSummary, contains('新任务：修登录'));
      expect(after.compactedSummary, contains(HandoverService.summaryHeader));
      expect(after.pendingHandover, isNull);
    });

    test('没有 pending 时不动会话', () async {
      final HandoverApply result = await HandoverService(
        store: store,
      ).apply(agent: agent, session: session, runStartedAt: 0);
      expect(result.applied, isFalse);
      expect(result.reason, 'no_pending');
      expect(store.session(agent.id, session.sessionId)!.compactedMessageCount, 0);
    });

    test('切点不前进时清掉 pending（幂等，不反复提示）', () async {
      store.appendMessage(
        _msg(
          'tool_1',
          agentId: agent.id,
          sessionId: session.sessionId,
          kind: 'tool',
          toolName: 'handover',
          timestamp: 200,
        ),
      );
      store.setCompacted(
        agent.id,
        session.sessionId,
        summary: '已压过',
        messageCount: 1,
      );
      store.setPendingHandover(
        agent.id,
        session.sessionId,
        summary: '重复交接',
        toolId: 'tool_1',
      );
      final HandoverApply result = await HandoverService(
        store: store,
      ).apply(agent: agent, session: session, runStartedAt: 0);
      expect(result.applied, isFalse);
      expect(result.reason, 'nothing_to_do');
      expect(store.session(agent.id, session.sessionId)!.pendingHandover, isNull);
    });
  });
}
