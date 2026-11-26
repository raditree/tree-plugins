import '../store/tree_store.dart';
import '../team/team_service.dart';
import 'subagent_tool.dart';
import 'tool_run_registry.dart';
import 'tool_runs_tool.dart';

/// `tool_runs` 的**生产落点**：作用域来自**既有的关系**，关闭落到**同一个** closer。
///
/// 两条口径都是"复用"而不是"另造"：
/// 1. **谁是我的直属下级**：
///    - 团队成员：`TeamService.directMembers`——`parent_agent_id == 我`，与广播
///      （`message broadcast` 只发直属）、派发、级联停止是**同一份**判据；
///    - 临时员工：`SubagentChannel.directSubagentsOf`——名册里既有的 `parentId`
///      关系（与 `privateOwnerOf` / 复用解析同一份），它按会话分栏，所以只认**本会话**的；
///    - **只收直属**：隔代下级由它的直接上级去管（契约"自己 + 直属下级"）。
/// 2. **关闭**：[ToolRunRegistry.close]——右栏「正在执行的 tool」的关闭按钮走的 REST
///    (`POST /api/tools/running/{handle}/close`) 与执行站 `tool.close` 都是它；
///    本类只做"归属校验"，真正的终止 / 收敛 / 登记表移除全在那一份实现里。
///
/// 因此这里**没有**第二套关闭语义、也没有第二套"下级"定义。
class ToolRunsScope implements ToolRunsChannel {
  ToolRunsScope({required this.registry, this.teamService, this.subagents});

  /// **进程级唯一那一份**登记表（生产 = `WorkspaceToolRunner.toolRuns`）。
  final ToolRunRegistry registry;

  /// 团队关系（可为 null：没有团队服务时只看得见自己，不算未接线）。
  final TeamService? teamService;

  /// 临时员工名册（可为 null：没有它时只看团队那一路）。
  final SubagentChannel? subagents;

  @override
  Duration get threshold => registry.threshold;

  @override
  List<ToolRun> listVisible({
    required String agentId,
    required String sessionId,
  }) {
    final _ScopeIds scope = _scopeIds(agentId, sessionId);
    return registry
        .list()
        .where((ToolRun run) => _visible(run, scope, sessionId))
        .toList(growable: false);
  }

  @override
  Future<ToolCloseOutcome> closeVisible({
    required String agentId,
    required String sessionId,
    required String handle,
    String memberId = '',
  }) async {
    final String key = handle.trim();
    final ToolRun? run = _find(key);
    if (run == null) {
      // 句柄失效（不存在 / 核心重启过 / 这次运行早已结束）：交给**同一个** closer
      // 回它那句可读原因（"登记表是纯内存的……"），不在这里另写一份文案。
      return registry.close(key);
    }
    final _ScopeIds scope = _scopeIds(agentId, sessionId);
    if (!_visible(run, scope, sessionId)) {
      return ToolCloseOutcome.denied(
        '这条运行不属于你或你的直属下级（或不在本会话），拒绝关闭：handle=$key 的 '
        'agent_id=${run.agentId}（session_id=${run.sessionId}，tool=${run.tool}）。'
        '${_crossSessionNote(run, scope, sessionId)}'
        '你只能关闭自己（$agentId）与本会话临时员工的运行；'
        '团队成员的运行由它自己、它的上级或用户/插件显式关闭。',
      );
    }
    final String expected = memberId.trim();
    if (expected.isNotEmpty && expected != run.agentId) {
      return ToolCloseOutcome.denied(
        'member_id=$expected 与这条运行的 agent_id=${run.agentId} 不符：'
        '请核对 handle（可能抄到了别的下级的运行）。',
      );
    }
    return registry.close(key);
  }

  ToolRun? _find(String handle) {
    if (handle.isEmpty) return null;
    for (final ToolRun run in registry.list()) {
      if (run.handle == handle) return run;
    }
    return null;
  }

  /// 本 agent 自己 + 其**直属**下级，拆成"按会话隔离"与"跨会话"两个小集合
  /// （判据全部来自既有关系，见类文档；只在每次调用时算一次，避免逐条运行重算名册）。
  ///
  /// 为什么要分会话：临时员工只活在**召它的那个会话**里（名册按
  /// `(会话主人, sessionId)` 分栏、跨会话不保留），工具运行也带着 `sessionId`；
  /// 多会话并行后同 agent 的两个会话各有各的运行，再按 agent 全量可见/可关就会
  /// "在 A 会话看见并关掉 B 会话的运行"。团队成员是**跨会话的独立 agent**
  /// （它有自己的会话），因此维持既有口径、不按会话过滤。
  _ScopeIds _scopeIds(String agentId, String sessionId) {
    final Set<String> own = <String>{agentId};
    final SubagentChannel? subs = subagents;
    if (subs != null) {
      for (final SubagentTag tag in subs.directSubagentsOf(
        agentId,
        sessionId,
      )) {
        own.add(tag.id);
      }
    }
    final Set<String> team = <String>{};
    final TeamService? service = teamService;
    if (service != null) {
      for (final CoreAgent member in service.directMembers(agentId)) {
        team.add(member.id);
      }
    }
    return _ScopeIds(own: own, team: team);
  }

  /// 一条运行是否在作用域内：自己/本会话临时员工**只认本会话**（`sessionId` 为空
  /// = agent 级、保持旧行为），团队成员照旧只看归属。
  bool _visible(ToolRun run, _ScopeIds scope, String sessionId) {
    final String sid = sessionId.trim();
    if (scope.own.contains(run.agentId)) {
      return sid.isEmpty || run.sessionId == sid;
    }
    return scope.team.contains(run.agentId);
  }

  /// 拒绝文案里"跨会话"那一句（不是自己/临时员工时为空：交给通用那句）。
  String _crossSessionNote(ToolRun run, _ScopeIds scope, String sessionId) {
    if (!scope.own.contains(run.agentId)) return '';
    final String sid = sessionId.trim();
    return '它属于你（或你的临时员工），但属于另一个会话'
        '（当前会话=${sid.isEmpty ? '（空）' : sid}）——'
        '临时员工与它在本会话的工具运行只在召它的会话内可见。';
  }
}

/// 作用域的两组 id（见 `_scopeIds` 的注释）。
class _ScopeIds {
  const _ScopeIds({required this.own, required this.team});

  /// 本 agent 自己 + 本会话的临时员工：**按会话隔离**。
  final Set<String> own;

  /// 团队成员：跨会话的独立 agent，**不按会话过滤**。
  final Set<String> team;
}
