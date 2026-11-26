import 'package:test/test.dart';

import 'ported_core.dart';

/// `tool_runs` 的会话隔离（Task 5 回归）。
///
/// 病根：多会话并行后，同 agent 的两个会话各有各的工具运行；若列表/关闭仍按
/// agent 全量判定，就会"在 A 会话看见并关掉 B 会话的运行"。团队成员是跨会话的
/// 独立 agent，维持既有口径（本用例不涉及，teamService / subagents 传 null）。
void main() {
  test('同 agent 按会话隔离：列表只含本会话，跨会话关闭被拒', () async {
    final ToolRunRegistry registry = ToolRunRegistry();
    final ToolRun runA = registry.start(
      tool: 'read',
      agentId: 'agt',
      sessionId: 'A',
    );
    final ToolRun runB = registry.start(
      tool: 'read',
      agentId: 'agt',
      sessionId: 'B',
    );
    final ToolRunsScope scope = ToolRunsScope(registry: registry);
    try {
      expect(
        scope
            .listVisible(agentId: 'agt', sessionId: 'A')
            .map((ToolRun run) => run.handle),
        <String>[runA.handle],
        reason: 'A 会话只看得见自己的运行',
      );
      // 空串 = agent 级（保持旧行为）：该 agent 的全部会话都可见。
      expect(
        scope
            .listVisible(agentId: 'agt', sessionId: '')
            .map((ToolRun run) => run.handle),
        <String>[runA.handle, runB.handle],
      );

      final ToolCloseOutcome crossed = await scope.closeVisible(
        agentId: 'agt',
        sessionId: 'A',
        handle: runB.handle,
      );
      expect(crossed.closed, isFalse);
      expect(crossed.note, contains('另一个会话'), reason: '要给出可读的跨会话原因');
      expect(registry.length, 2, reason: '被拒绝的关闭一个字都不动登记表');

      final ToolCloseOutcome own = await scope.closeVisible(
        agentId: 'agt',
        sessionId: 'A',
        handle: runA.handle,
      );
      expect(own.closed, isTrue, reason: '本会话的运行可以关闭（未接线终止器也能收敛）');
      expect(registry.length, 1);
    } finally {
      // 关掉还在跑的计时器（默认 300s），别让测试进程被挂住。
      registry.shutdown();
    }
  });
}
