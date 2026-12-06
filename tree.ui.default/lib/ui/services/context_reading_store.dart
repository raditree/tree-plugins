import 'package:flutter/foundation.dart';

import 'conversation_view.dart';

/// 「当前上下文读数」的**发布桥**：中栏（会话状态的真源）发布，右栏
/// 「LLM 调用」窗（用户 2026-12-06：「把对话页的上下文数据显示移到右侧的
/// LLM 调用页」）只读。
///
/// 为什么要有它：`prompt_tokens` / `max_tokens` 只出现在两处——实时 WS 的 usage
/// 帧与消息详情（`getMessageDetail`），两者都握在中栏 [MessagePanel] 手里
/// （它还要负责"临时员工的读数不污染主 agent"这条硬口径）。右栏若自己去猜，
/// 就会变成第二份口径、两边迟早漂开。所以沿用中栏 → 左栏会话列表那一套范式
/// （见 `SessionListBridge`）：**一处发布、别处只画**。
///
/// 三条硬口径：
/// 1. **键是 `(agentId, sessionId)`**：读数属于某个会话的某一刻，不同 agent 的
///    `session_default` 会撞 id（与 `SessionPinStore` 同一理由）；
/// 2. **内容没变就不通知**：中栏每帧都可能发布一次，读数没变时通知会让右栏每帧重画；
/// 3. **发布方身份校验**（[release]）：中栏在桌面端 / 移动端各有一份实例，页面销毁
///    顺序不定，旧实例的 [release] 不能把新实例刚发布的读数作废。
///
/// 发布方**不清理历史读数**：切走再切回来时右栏应当立刻显示上次那条读数（空一下
/// 再跳回来才是噪音）；条目只有"每个访问过的会话一条"，量级可以忽略。
class ContextReadingStore extends ChangeNotifier {
  ContextReadingStore._();

  /// 全局单例（与 [SessionListBridge] / [SessionPinStore] 同一范式）。
  static final ContextReadingStore instance = ContextReadingStore._();

  /// 读数表：`agentId\0sessionId` → 该会话最近一次的上下文读数。
  final Map<String, ContextReading> _readings = <String, ContextReading>{};

  /// 当前发布者（中栏实例）；null = 没有中栏在发布。
  Object? _owner;

  static String _key(String agentId, String sessionId) =>
      '$agentId\u0000$sessionId';

  /// 当前发布者（仅调试 / 测试用）。
  Object? get owner => _owner;

  /// 取某个会话的读数；没有（还没收到任何 usage）时返回 null。
  ContextReading? readingFor(String agentId, String sessionId) {
    if (agentId.isEmpty || sessionId.isEmpty) return null;
    return _readings[_key(agentId, sessionId)];
  }

  /// 发布一份读数（[reading] 为 null = 这个会话确实没有读数，撤掉旧值）。
  void publish({
    required Object owner,
    required String agentId,
    required String sessionId,
    ContextReading? reading,
  }) {
    _owner = owner;
    if (agentId.isEmpty || sessionId.isEmpty) return;
    final String key = _key(agentId, sessionId);
    final ContextReading? previous = _readings[key];
    if (reading == null) {
      if (previous == null) return;
      _readings.remove(key);
      notifyListeners();
      return;
    }
    if (previous != null &&
        previous.promptTokens == reading.promptTokens &&
        previous.maxTokens == reading.maxTokens) {
      return;
    }
    _readings[key] = reading;
    notifyListeners();
  }

  /// 中栏销毁时交还发布权（只认自己的身份，见不变量 3）。
  void release(Object owner) {
    if (!identical(_owner, owner)) return;
    _owner = null;
  }

  /// 清空状态（仅测试用：单例跨用例存活，必须能复位）。
  @visibleForTesting
  void resetForTest() {
    _owner = null;
    _readings.clear();
  }
}
