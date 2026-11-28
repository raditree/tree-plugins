import 'dart:async';

import 'package:test/test.dart';
import 'package:tree_agent_loop/src/tool/station_tool_runner.dart';
import 'package:tree_agent_loop/src/tool/tool_run_registry.dart';
import 'package:tree_agent_loop/src/tool/tool_runner.dart';

/// 「正在执行的 tool → 关闭」必须**立刻收敛**（用户 2026-11-28 报的第 1 条）。
///
/// 现场：迁到插件后 `StationToolRunner.run` 只 `await` 工具 future，没人等
/// `run.closeRequested` ⇒ 关闭只让登记表少一行，本轮永远卡在那条命令上。
/// 这里用一条**永不完成**的 `local.exec.command` 钉住两条口径：
/// 1. 关闭 ⇒ 调用在 1s 内返回「已按显式关闭请求终止」的可读结果；
/// 2. 关闭会先走**本运行专属**的终止落点（`local.exec.cancel`）——句柄与 run_id 一致。
void main() {
  late List<Map<String, dynamic>> calls;
  late Completer<Map<String, dynamic>> forever;

  StationToolRunner runnerFor(ToolRunRegistry registry) {
    Future<Map<String, dynamic>> client(
      String command,
      Map<String, dynamic> arguments,
      Map<String, dynamic> scope,
    ) async {
      calls.add(<String, dynamic>{
        'command': command,
        'arguments': arguments,
      });
      if (command == 'local.exec.cancel') {
        return <String, dynamic>{'text': '已终止本机进程树（pid=1234）'};
      }
      if (command == 'local.exec.command') {
        // 卡住的命令：永不返回（真实的 `find /` / `sleep 300` 就长这样）
        return forever.future;
      }
      throw StateError('未知命令：$command');
    }

    return StationToolRunner(
      client: client,
      toolRuns: registry,
      scopeFor: (String agentId, String sessionId) => <String, dynamic>{
        'agent_id': agentId,
        'team_id': 'top',
        'mode_key': 'local',
        if (sessionId.isNotEmpty) 'session_id': sessionId,
      },
    );
  }

  setUp(() {
    calls = <Map<String, dynamic>>[];
    forever = Completer<Map<String, dynamic>>();
  });

  tearDown(() {
    if (!forever.isCompleted) {
      forever.complete(<String, dynamic>{'text': 'late', 'is_error': false});
    }
  });

  test('关闭运行中的 terminal：调用立刻收敛并说清原因', () async {
    final ToolRunRegistry registry = ToolRunRegistry();
    final StationToolRunner runner = runnerFor(registry);

    final Future<ToolOutcome> pending = runner.run(
      const ToolInvocation(
        id: 't1',
        name: 'terminal',
        arguments: <String, dynamic>{'command': 'sleep 300'},
        agentId: 'agt',
        sessionId: 'ses_1',
      ),
    );
    // 等登记表里出现这条运行
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(registry.list().length, 1, reason: '工具一开始执行就登记');
    final ToolRun run = registry.list().single;
    expect(run.tool, 'terminal');
    // 句柄必须随命令下发（执行器据此登记进程，取消才有对象）
    final Map<String, dynamic> execCall = calls.firstWhere(
      (Map<String, dynamic> c) => c['command'] == 'local.exec.command',
    );
    expect(
      (execCall['arguments'] as Map<String, dynamic>)['run_id'],
      run.handle,
    );

    final Future<ToolCloseOutcome> closing = registry.close(run.handle);
    final ToolOutcome outcome = await pending.timeout(
      const Duration(seconds: 1),
    );
    expect(outcome.content, contains('已按显式关闭请求终止'));
    expect(outcome.isError, true);

    final ToolCloseOutcome closed = await closing;
    expect(closed.closed, true);
    // 专属终止落点：执行站收到 `local.exec.cancel {run_id}`
    final Map<String, dynamic> cancelCall = calls.firstWhere(
      (Map<String, dynamic> c) => c['command'] == 'local.exec.cancel',
    );
    expect(
      (cancelCall['arguments'] as Map<String, dynamic>)['run_id'],
      run.handle,
    );
    expect(closed.note, contains('已终止'));

    // 收尾：登记表清空（不留下假的"正在执行的工具"）
    expect(registry.list(), isEmpty);
  });

  test('未关闭时工具结果照常返回（竞速不改变正常路径）', () async {
    final ToolRunRegistry registry = ToolRunRegistry();
    final StationToolRunner runner = runnerFor(registry);
    final Future<ToolOutcome> pending = runner.run(
      const ToolInvocation(
        id: 't2',
        name: 'terminal',
        arguments: <String, dynamic>{'command': 'echo hi'},
        agentId: 'agt',
        sessionId: 'ses_1',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    forever.complete(<String, dynamic>{'text': 'hi', 'is_error': false});
    final ToolOutcome outcome = await pending.timeout(
      const Duration(seconds: 2),
    );
    expect(outcome.content, 'hi');
    expect(outcome.isError, false);
    expect(registry.list(), isEmpty);
  });

  test('后台 hook（hook=true）不挂 run_id：它有自己的 task_id 口', () async {
    final ToolRunRegistry registry = ToolRunRegistry();
    final StationToolRunner runner = runnerFor(registry);
    final Future<ToolOutcome> pending = runner.run(
      const ToolInvocation(
        id: 't3',
        name: 'terminal',
        arguments: <String, dynamic>{'command': 'echo hi', 'hook': true},
        agentId: 'agt',
        sessionId: 'ses_1',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final Map<String, dynamic> execCall = calls.firstWhere(
      (Map<String, dynamic> c) => c['command'] == 'local.exec.command',
    );
    expect(
      (execCall['arguments'] as Map<String, dynamic>).containsKey('run_id'),
      false,
    );
    forever.complete(<String, dynamic>{'text': 'ok', 'is_error': false});
    await pending.timeout(const Duration(seconds: 2));
  });
}
