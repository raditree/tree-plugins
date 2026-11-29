import '../io/core_api.dart';

/// 发消息到飞书的端口（生产实现是 `SidecarClient`）。
abstract class FeishuSender {
  Future<String> sendText(String chatId, String text);

  /// 发一条**可原地更新**的消息（飞书要求卡片形态才能 PATCH），返回 message_id。
  Future<String> sendEditable(String chatId, String text);

  Future<void> updateText(String messageId, String text);

  /// 发一张结构任意的互动卡片（带下拉 / 按钮 / 表单的 JSON 2.0 卡片）。
  Future<String> sendCard(String chatId, Map<String, dynamic> card);

  /// 原地把一条卡片消息换成新卡片（卡片交互的结果反馈）。
  Future<void> updateCard(String messageId, Map<String, dynamic> card);
}

/// 操作 TREE agent 的端口（生产实现是 `CoreApi`）。
abstract class AgentGateway {
  Future<List<AgentSummary>> agents();

  /// 某个 agent 的会话列表（核心按 `updated_at` 降序返回）。
  Future<List<AgentSessionSummary>> sessions(String agentId);

  /// 某个会话末尾若干条历史（显示行；切会话后推一条"上次干到哪"用）。
  Future<List<SessionHistoryEntry>> recentHistory(
    String agentId,
    String sessionId, {
    int limit = 20,
  });

  Future<String> createSession(String agentId, {String title = ''});

  Future<String> sendMessage(
    String agentId,
    String content, {
    String sessionId = '',
  });

  Future<void> cancel(String agentId, String sessionId);

  Future<void> answerQuestion(String questionId, List<String> answers);
}
