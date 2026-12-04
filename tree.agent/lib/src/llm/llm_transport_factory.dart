import '../settings/domain_settings.dart';
import 'llm_fallback_transport.dart';
import 'llm_transport.dart';
import 'responses_codec.dart';

/// 按模型配置创建传输层（生产路径统一入口）。
///
/// - `protocol=openai`（缺省）：原 chat/completions 传输，**请求字节不变**；
/// - `protocol=responses`：Responses 传输 + 失败回退 chat/completions。
///
/// 回退包装要求 Responses 侧**不做内部重试**：否则端点不支持 `/responses` 时
/// 会先退避 5 次（约 2.6 分钟）才轮到 chat，用户会以为界面卡死。
LlmTransport createLlmTransportFor(
  CoreModelConfig config, {
  void Function(String message)? log,
}) {
  final String baseUrl = config.effectiveBaseUrl;
  final String apiKey = config.effectiveApiKey;
  if (config.protocol != kModelProtocolResponses) {
    return HttpSseTransport(baseUrl: baseUrl, apiKey: apiKey);
  }
  return FallbackLlmTransport(
    primary: HttpSseTransport(
      baseUrl: baseUrl,
      apiKey: apiKey,
      codecFactory: ResponsesCodec.new,
      retryBackoff: const <Duration>[],
    ),
    fallback: HttpSseTransport(baseUrl: baseUrl, apiKey: apiKey),
    log: log,
  );
}
