import '../store/tree_store.dart';

/// 一次 handover 的消费结果（纯数据，便于测试断言）。
class HandoverApply {
  const HandoverApply({
    required this.applied,
    required this.cut,
    this.summary = '',
    this.reason = '',
  });

  /// 是否真的改了会话（写摘要 + 推进水位线）。
  final bool applied;

  /// 计算出的切点（[applied] 为 false 时可能是 0 / -1）。
  final int cut;

  /// 写进会话的摘要正文（[applied] 为 false 时为空）。
  final String summary;

  /// 未生效原因：`no_session` / `no_pending` / `tool_not_found` /
  /// `nothing_to_do` / `store_failed`；生效时为 `applied`。
  final String reason;
}

/// **上下文交接**（handover）的领域实现。
///
/// 它不依赖压缩服务 / 总结模型：handover 用的是 agent 自己写的交接说明，
/// 只做「显式摘要 + 显式切点」这一件事。工具批结束后由会话层调用。
class HandoverService {
  HandoverService({required this.store});

  final TreeStore store;

  /// 写进会话摘要的固定头（与内置压缩的 `summaryHeader` 同级，便于区分来源）。
  static const String summaryHeader =
      '以下是上一次任务的交接说明（上下文已按 handover 重置，旧历史不再进入模型上下文）:';

  /// 摘要正文 = 固定头 + 交接说明。
  static String summaryText(String raw) {
    final String body = raw.trim();
    if (body.isEmpty) return '';
    return '$summaryHeader\n$body';
  }

  /// 计算切点（纯函数）。
  ///
  /// 规则：
  /// 1. 找到触发 handover 的工具卡（优先按 [toolId]，缺失时按名字兜底）；
  /// 2. 在它之前找**本轮新到的输入**（时间戳 >= [runStartedAt] 且属于
  ///    user / notice / subagent_report / system_message）——找到就让切点落到
  ///    这条输入之前，绝不吞用户插话；
  /// 3. 否则切到工具卡之后（handover 卡与本轮轨迹都不再进模型）；
  /// 4. 不允许倒退到当前水位线之前。
  ///
  /// 返回 -1 = 找不到 handover 卡（调用方按“不生效”处理）。
  static int cutFor({
    required List<CoreMessage> messages,
    required String toolId,
    required int runStartedAt,
    required int watermark,
  }) {
    int h = -1;
    for (int i = 0; i < messages.length; i++) {
      final CoreMessage m = messages[i];
      if (!m.isTool) continue;
      if (toolId.isNotEmpty && m.id == toolId) {
        h = i;
        break;
      }
    }
    if (h < 0) {
      for (int i = 0; i < messages.length; i++) {
        final CoreMessage m = messages[i];
        if (m.isTool && m.toolName == 'handover') h = i;
      }
    }
    if (h < 0) return -1;

    int cut = h + 1;
    if (runStartedAt > 0) {
      for (int i = 0; i < h; i++) {
        final CoreMessage m = messages[i];
        if (m.llmHidden) continue;
        if (m.timestamp < runStartedAt) continue;
        final bool input =
            m.role == 'user' || m.isNotice || m.messageType.isNotEmpty;
        if (input) {
          cut = i;
          break;
        }
      }
    }
    if (cut < watermark) cut = watermark;
    if (cut > messages.length) cut = messages.length;
    return cut;
  }

  /// 消费会话上待生效的 handover；成功后清空记录。
  Future<HandoverApply> apply({
    required CoreAgent agent,
    required CoreSession session,
    required int runStartedAt,
  }) async {
    final CoreSession? current = store.session(agent.id, session.sessionId);
    if (current == null) {
      return const HandoverApply(
        applied: false,
        cut: 0,
        reason: 'no_session',
      );
    }
    final PendingHandover? pending = current.pendingHandover;
    if (pending == null || !pending.isUsable) {
      return const HandoverApply(
        applied: false,
        cut: 0,
        reason: 'no_pending',
      );
    }
    final List<CoreMessage> messages = store.messages(agent.id, current.sessionId);
    final int cut = cutFor(
      messages: messages,
      toolId: pending.toolId,
      runStartedAt: runStartedAt,
      watermark: current.compactedMessageCount,
    );
    if (cut < 0) {
      store.clearPendingHandover(agent.id, current.sessionId);
      return const HandoverApply(
        applied: false,
        cut: -1,
        reason: 'tool_not_found',
      );
    }
    if (cut <= current.compactedMessageCount) {
      store.clearPendingHandover(agent.id, current.sessionId);
      return HandoverApply(
        applied: false,
        cut: cut,
        reason: 'nothing_to_do',
      );
    }
    final String summary = summaryText(pending.summary);
    final bool ok = store.setCompacted(
      agent.id,
      current.sessionId,
      summary: summary,
      messageCount: cut,
    );
    if (!ok) {
      // 失败保留 pending：下一次轮边界还能重试。
      return const HandoverApply(
        applied: false,
        cut: 0,
        reason: 'store_failed',
      );
    }
    store.clearPendingHandover(agent.id, current.sessionId);
    return HandoverApply(
      applied: true,
      cut: cut,
      summary: summary,
      reason: 'applied',
    );
  }
}
