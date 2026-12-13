import 'dart:convert';

import '../team/message_dispatcher.dart';
import 'tool_doc.dart';
import 'tool_runner.dart';

/// `message` 工具（M5c）：团队通信域——派活、点对点沟通、直属广播、等待交付。
///
/// 语义边界（照抄参考实现的提示词）：
/// - **不存在"任务"对象**：派活就是 `send_message`；
/// - **正文靠"拉"不靠"推"**：成员正常完成**不会**把结果送到任何人面前（它的结论只落
///   它自己的会话）；`wait_for` 只会把成员**本次等待期间**的最后一段正文带回；
/// - **回执要写进派活消息**：需要对方回什么、用什么格式回、什么时候回，都得在正文里
///   明确要求；不要为了确认收到而互发；
/// - `broadcast` 只发给**直属**成员（不跨层级）；
/// - `wait_for` 只有在"先观测到 working 再转 idle"时才算 completed。
abstract final class MessageTool {
  static const String name = 'message';

  static ToolSpec spec() => ToolSpec(
    name: name,
    description: toolDoc(
      domain: '[团队协作-通信域]',
      summary: '向成员派活、点对点沟通、直属广播、等待交付。',
      routes: const <ToolRoute>[
        ToolRoute('给一个成员派活 / 发消息', <String>['action', 'target_member_id', 'message']),
        ToolRoute('一对多派活', <String>['action', 'target_ids', 'message']),
        ToolRoute('给全部直属成员广播', <String>['action', 'message']),
        ToolRoute('连文件一起投递',
            <String>['action', 'target_member_id', 'message', 'files']),
        ToolRoute('投递到指定目录',
            <String>['action', 'target_member_id', 'message', 'files', 'dest_dir']),
        ToolRoute('等成员干完并取回它的最后一段正文',
            <String>['action', 'target_member_ids']),
        ToolRoute('看本团队成员 / 团队名单', <String>['action']),
      ],
      tips: const <String>[
        '**回执口径（派活前必须想清楚）**：系统不替任何人转达内容——成员这一轮跑完，'
            '它的报告只落在它自己的会话里，**不会自动出现在你面前**；`wait_for` 带回来的 '
            'report 只是它最后一段正文，不等于完整交付。所以要结果时必须在消息正文里写明'
            '"做完用 send_message 把 <什么> 按 <什么格式> 回发给我"。'
            '禁止仅为确认收到 / 寒暄 / 复述而互发。',
        '`wait_for` **没有静态时长上限**：活着的成员一直等；只有心跳丢失 / 未响应的成员'
            '才会被列进 unresponsive 并返回部分结果。',
        '`broadcast` 只发给**直属**成员（不跨层级）。',
        '**别与临时员工混淆**：`subagent` 的 background 才有"完成后报告注入本会话"，'
            '团队成员**没有**这条通道。',
        'files 是本 agent 工作空间内的相对路径，会复制到接收方 `.input/<日期>/`'
            '（或用 dest_dir 指定目录）；**本机与 SSH 成员之间都能投递**（local↔SSH、'
            'SSH↔SSH 都行），跨机经本机进程中转、单文件上限 32 MB——'
            '超限或路径越界只记该文件失败、其余照投，结果里会如实回"已投递 N 个 / 失败：…"。',
      ],
    ).render(),
    parameters: <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{
        'action': <String, dynamic>{
          'type': 'string',
          'description': '[团队协作-通信域] 消息派发、广播、等待完成。',
          'enum': TeamMessageDispatcher.actions,
        },
        'target_member_id': <String, dynamic>{
          'type': 'string',
          'description': 'send_message 目标：成员 ID/名称、直属 leader、其他 TOP',
        },
        'target_ids': <String, dynamic>{
          'type': 'array',
          'items': <String, dynamic>{'type': 'string'},
          'description': 'send_message 一对多目标列表（与 target_member_id 二选一）',
        },
        'target_member_ids': <String, dynamic>{
          'type': 'string',
          'description': 'wait_for 必填；多个目标用英文逗号分隔',
        },
        'message': <String, dynamic>{
          'type': 'string',
          'description': 'send_message / broadcast 的消息正文',
        },
        'files': <String, dynamic>{
          'type': 'array',
          'items': <String, dynamic>{'type': 'string'},
          'description': 'send_message 可选：本 agent 工作空间内的相对路径（**本机与 SSH 成员之间都能投递**：'
              '跨机经本机中转、单文件上限 32 MB；越界 / 超限只失败该文件，其余照投）',
        },
        'dest_dir': <String, dynamic>{
          'type': 'string',
          'description': 'files 的目标目录（默认 .input/<日期>）；须是**接收方工作空间内**的相对路径（空 / 绝对路径 / 盘符 / ~ / .. 逃逸一律拒绝）',
        },
        // 这里**没有** timeout：M9 §1.1 起等待不再有静态时长上限（判据换成成员
        // 活性：心跳丢失 / 未响应才收口，并把未响应者显式列出来）。
        'session_id': <String, dynamic>{
          'type': 'string',
          'description': '接收方归集的会话 id（缺省 = 发起这一跳的会话；'
              '显式写 session_default 才会落进对方的默认会话）',
        },
      },
      'required': <String>['action'],
    },
  );

  /// 补上"接收方归集到哪个会话"：缺省 = **发起这一跳的会话**。
  ///
  /// 为什么不沿用旧口径（一律 `session_default`）：用户在某个会话里让 leader 派活，
  /// 成员却把活干在它自己的默认会话里——而「teammates 窗口」的历史与实时帧都按
  /// **当前会话**过滤（见 `TeammateDetailPage`），于是用户全程看不到成员有任何动作；
  /// 成员回发给 leader 的消息同样落进 leader 的默认会话，leader 当前会话里既没有
  /// 交付回信、也等不到后续。用户侧接口（`POST .../teammate/{id}/message`）早就带上了
  /// 当前会话，agent 侧必须同口径（见 docs/known-issues.md #9）。
  ///
  /// 显式传了 `session_id` 的调用方仍然说了算。
  static Map<String, dynamic> _withCallerSession(ToolInvocation invocation) {
    final Map<String, dynamic> args = Map<String, dynamic>.of(
      invocation.arguments,
    );
    final String explicit = (args['session_id'] ?? '').toString().trim();
    final String current = invocation.sessionId.trim();
    if (explicit.isEmpty && current.isNotEmpty) {
      args['session_id'] = current;
    }
    return args;
  }

  /// 执行一次调用（异步：`wait_for` 会真的等）。
  static Future<ToolOutcome> run(
    ToolInvocation invocation,
    TeamMessageDispatcher dispatcher,
  ) async {
    final Map<String, dynamic> result = await dispatcher.run(
      invocation.agentId,
      _withCallerSession(invocation),
    );
    return ToolOutcome(
      const JsonEncoder.withIndent('  ').convert(result),
      isError: result.containsKey('error'),
    );
  }
}
