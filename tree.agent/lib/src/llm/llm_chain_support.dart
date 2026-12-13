/// 响应链（`previous_response_id`）相关的**错误文案判定**。
///
/// 为什么单独一个文件：这三个判定有两个消费者，而它们处在依赖的两个方向——
/// - `LlmSession`：拿到失败后决定"清链重试"还是"永久停用"；
/// - `FallbackLlmTransport`：决定这条失败该**回退 chat**，还是**原样交给上层**
///   （链类错误必须交给上层，回退帮不上忙，反而更贵）。
///
/// 放在 `llm_types.dart` 里会把"纯数据模型"和"文案启发式"混在一起；放在任一侧的
/// 消费方文件里则会制造循环依赖。故独立成文件，两边都 import 它。
library;

/// 端点报错文案是否在说 `previous_response_id` 已失效（响应不存在 / 过期）。
///
/// 命中后的正确反应是**退回全量重发一次**（不能原样重试——同一条失效的 id 只会再失败一次）。
bool looksLikePreviousResponseNotFound(String message) {
  final String text = message.toLowerCase();
  return text.contains('previous_response_not_found') ||
      text.contains('previous response') ||
      text.contains('previous_response_id') ||
      text.contains('response not found') ||
      text.contains('响应不存在') ||
      text.contains('响应未找到');
}

/// 端点是否在说"**这个部署/模型**根本承载不了 `previous_response_id`"（→ 永久停用增量）。
///
/// 两类措辞都要认（2026-12-13 现场补第二类）：
///
/// 1. **参数级拒绝**："unsupported parameter" / "unknown field" / "not support"
///    —— 端点只是不认这个键；
/// 2. **路由级拒绝**：`previous_response_id: requires a native Responses target;
///    portable routing requires the full conversation in input`。
///    真因是"这个模型在网关里**不是原生 Responses 模型**"（Go 的模型目录里
///    `deepseek-v4.1-flash` 的 `recommended_api` 就是 `chat-completions`，
///    `api` 字段下压根没有 `responses` 条目），网关只能把 `/responses` 的请求
///    **翻译**成 chat/completions 转发——翻译路由承载不了服务端响应链，所以链在
///    这里**永远不可能成功**。
///
/// **为什么必须认（而不是"清一次链再重试"就够）**：清链只让下一跳回到全量；而全量
/// 在 responses 上成功后又会 checkpoint 出新链 ⇒ 再下一跳又带 `previous_response_id`
/// ⇒ 再被拒。于是表现为 **增量/全量逐跳交替**：每两跳白付一次 400，被拒后还会回退
/// chat 重放（带明文 `reasoning_content`），输入 token 约翻倍。现场实测（会话
/// `ses_1797090595078_2332b9_7e2`）：增量请求 14 次 / 回退 chat 14 次，**一次没成功**。
bool looksLikeUnsupportedResponseChain(String message) {
  final String text = message.toLowerCase();
  if (!text.contains('previous_response_id')) return false;
  if (text.contains('unsupported') ||
      text.contains('unknown') ||
      text.contains('unrecognized') ||
      text.contains('unexpected') ||
      text.contains('not support') ||
      text.contains('不支持')) {
    return true;
  }
  // 路由级：网关说"这需要原生 Responses 目标 / 翻译路由要求全量对话"。
  // 这是**结构性**不支持（换请求参数救不回来），与参数级拒绝同等处理。
  return text.contains('native responses target') ||
      text.contains('portable routing') ||
      text.contains('native responses');
}

/// 端点报错文案是否在说"上下文超限"（Q1-③）。
///
/// 各家措辞差异极大（OpenAI 的 "maximum context length"、vLLM 的 max_model_len、
/// llama.cpp 的 "exceeds the available context size"、中文网关的"上下文超长"…），
/// 这里只认**明确的超限信号**：宁可漏判（后果是按原样如实报错），也不要把普通
/// 400（例如参数非法）当成超限去压缩重试——那会白压一次还多打一次请求。
bool looksLikeContextOverflow(String message) {
  final String text = message.toLowerCase();
  const List<String> markers = <String>[
    'context length',
    'context_length',
    'context window',
    'context size',
    'maximum context',
    'max_model_len',
    'max_seqlen',
    'too many tokens',
    'prompt is too long',
    'input is too long',
    '上下文超',
    '上下文长度',
    '超出上下文',
  ];
  return markers.any(text.contains);
}
