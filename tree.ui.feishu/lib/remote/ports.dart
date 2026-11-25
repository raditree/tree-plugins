import '../io/core_api.dart';

/// 发消息到飞书的端口（生产实现是 `SidecarClient`）。
abstract class FeishuSender {
  Future<String> sendText(String chatId, String text);

  /// 发一条**可原地更新**的消息（飞书要求卡片形态才能 PATCH），返回 message_id。
  Future<String> sendEditable(String chatId, String text);

  Future<void> updateText(String messageId, String text);
}

/// 操作 TREE agent 的端口（生产实现是 `CoreApi`）。
abstract class AgentGateway {
  Future<List<AgentSummary>> agents();

  Future<String> createSession(String agentId, {String title = ''});

  Future<String> sendMessage(
    String agentId,
    String content, {
    String sessionId = '',
  });

  Future<void> cancel(String agentId, String sessionId);

  Future<void> answerQuestion(String questionId, List<String> answers);
}
