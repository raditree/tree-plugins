import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tree_local_executor/tree_local_executor.dart';

/// `local.exec.cancel`：让「正在执行的 tool → 关闭」真的能停掉本机进程树
/// （用户 2026-11-28：「关停后没有立即停止运行」）。
///
/// 三条口径：
/// 1. 同步执行（不带 timeout_seconds）给了 `run_id` ⇒ 取消后进程真的没了；
/// 2. 软超时路径（带 timeout_seconds）给了 `run_id` ⇒ 取消后同样停；
/// 3. 句柄失效（没给过 / 已结束 / 重启过）⇒ `cancelled:false` + 可读原因，
///    **不假装杀成功**。
void main() {
  late Directory temp;
  late LocalExecutor executor;
  late String leaseId;

  /// 一条至少跑 30s 的命令（跨平台），用于"取消前仍在跑"。
  String longCommand() => Platform.isWindows
      ? 'ping -n 30 127.0.0.1'
      : 'sleep 30';

  Future<Map<String, dynamic>> exec(
    Map<String, dynamic> args,
  ) => executor.execute('local.exec.command', <String, dynamic>{
    'local_lease_id': leaseId,
    ...args,
  }, sourcePluginId: 'tree.agent');

  Future<Map<String, dynamic>> cancel(String runId) =>
      executor.execute('local.exec.cancel', <String, dynamic>{
        'local_lease_id': leaseId,
        'run_id': runId,
      }, sourcePluginId: 'tree.agent');

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('tree_exec_cancel_');
    executor = LocalExecutor();
    final Map<String, dynamic> registered = await executor.execute(
      kLocalLeaseRegisterCommand,
      <String, dynamic>{'dir': temp.path},
      sourcePluginId: 'tree.agent',
    );
    leaseId = (registered['lease_id'] ?? '').toString();
    expect(leaseId, isNotEmpty, reason: '租约登记必须成功');
  });

  tearDown(() async {
    try {
      await temp.delete(recursive: true);
    } catch (_) {}
  });

  test('同步执行：取消后进程树真的被终止', () async {
    // 不开软超时：走 Process.start 那条同步路径。
    final Future<Map<String, dynamic>> pending = exec(<String, dynamic>{
      'command': longCommand(),
      'run_id': 'toolrun_test_sync_1',
    });
    // 给进程一点时间起来（Process.start 之后才会登记）
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final Map<String, dynamic> outcome = await cancel('toolrun_test_sync_1');
    expect(outcome['cancelled'], true, reason: '在跑的执行必须能取消');
    expect((outcome['pid'] as num?)?.toInt() ?? 0, greaterThan(0));
    expect('${outcome['text']}', contains('已终止'));

    // 取消之后那次调用本身要收尾（进程被杀 ⇒ exitCode 立刻回来，不该吊住）
    final Map<String, dynamic> result =
        await pending.timeout(const Duration(seconds: 20));
    expect(result.containsKey('exit_code'), true);
  }, skip: !Platform.isWindows && !Platform.isLinux);

  test('软超时路径（hook 任务）：取消同样生效', () async {
    final Future<Map<String, dynamic>> pending = exec(<String, dynamic>{
      'command': longCommand(),
      'timeout_seconds': 30,
      'run_id': 'toolrun_test_hook_1',
    });
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final Map<String, dynamic> outcome = await cancel('toolrun_test_hook_1');
    expect(outcome['cancelled'], true);
    final Map<String, dynamic> result =
        await pending.timeout(const Duration(seconds: 20));
    // hook 路径被取消 ⇒ 得到非 0 退出码（taskkill 之后进程结束）
    expect(result.containsKey('is_error'), true);
  }, skip: !Platform.isWindows && !Platform.isLinux);

  test('句柄失效：如实回 cancelled:false，不假装成功', () async {
    final Map<String, dynamic> outcome = await cancel('toolrun_missing_handle');
    expect(outcome['cancelled'], false);
    expect('${outcome['text']}', contains('句柄失效'));
  });

  test('缺少 run_id：参数错误', () async {
    await expectLater(
      () => executor.execute('local.exec.cancel', <String, dynamic>{
        'local_lease_id': leaseId,
      }, sourcePluginId: 'tree.agent'),
      throwsA(isA<ExecutorError>()),
    );
  });
}
