/// LLM 线协议编解码接口：把与厂商相关的"端点 / 请求体 / 流式分片"收在一个可替换
/// 对象里，传输层（[HttpSseTransport]）只负责 HTTP、SSE、重试、心跳与取消。
///
/// 为什么是**工厂**而不是单例：Responses 的工具调用分片需要按请求累积少量状态
/// （哪些 item 已经发过 name/arguments），因此每次请求都要一个全新的编解码实例。
/// chat/completions 的实现无状态，返回 `const` 实例即可。
library;

import 'llm_types.dart';

/// 一种线协议的编解码器。
abstract interface class LlmWireCodec {
  /// 拼出该协议的完整端点 URL。
  String endpointFor(String baseUrl);

  /// 构造请求体（[stream] 为 true 时按流式口径）。
  Map<String, dynamic> requestBody(LlmRequest request, {required bool stream});

  /// 解码一个 SSE `data:` 分片。返回空列表表示该分片没有可用事件。
  List<LlmStreamEvent> decodeChunk(String payload);
}
