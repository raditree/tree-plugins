import 'llm_transport.dart';
import 'llm_types.dart';

/// 协议级回退：主传输（Responses）失败时改用备用传输（chat/completions）。
///
/// 回退口径（见 `docs/pluginization/llm-responses-protocol-recon.md` §4）：
/// - 只有**尚未向上层产出任何事件**、且**不是用户取消**的失败才回退；
/// - 已产出增量后失败**不回退**（重放会与已经渲染的正文并列），如实报错；
/// - 回退前后都只记日志，不给用户抛错误——协议不可用对用户应当是无感的；
/// - 主传输建议关闭内部重试（空退避），让"端点不支持 Responses"这类确定性失败
///   立刻回退，而不是先退避两分多钟。
class FallbackLlmTransport implements LlmTransport {
  FallbackLlmTransport({
    required this.primary,
    required this.fallback,
    this.log,
    this.primaryName = 'responses',
    this.fallbackName = 'chat/completions',
  });

  final LlmTransport primary;
  final LlmTransport fallback;
  final void Function(String message)? log;
  final String primaryName;
  final String fallbackName;

  @override
  Stream<LlmStreamEvent> stream(
    LlmRequest request, {
    bool Function()? isCancelled,
  }) async* {
    bool produced = false;
    LlmFailureEvent? failure;
    try {
      await for (final LlmStreamEvent event in primary.stream(
        request,
        isCancelled: isCancelled,
      )) {
        if (event is LlmFailureEvent) {
          failure = event;
          break;
        }
        produced = true;
        yield event;
      }
    } catch (error) {
      failure = LlmFailureEvent('$primaryName 传输异常：$error');
    }
    if (failure == null) return;

    if (produced || failure.cancelled || (isCancelled?.call() ?? false)) {
      // 已经产出内容（或用户已取消）：不能重放，原样把失败交给上层。
      yield failure;
      return;
    }

    log?.call(
      '[llm] $primaryName 端点失败，回退 $fallbackName（同一模型 / 上下文 / 工具表）：'
      '${failure.message}',
    );
    yield* fallback.stream(request, isCancelled: isCancelled);
  }

  @override
  Future<void> close() async {
    await primary.close();
    await fallback.close();
  }
}
