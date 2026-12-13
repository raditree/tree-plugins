import 'llm_chain_support.dart';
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

    // **响应链类错误不回退**（2026-12-13）：这类失败是"这个端点承载不了
    // `previous_response_id`"，与协议本身无关——回退 chat 也能跑，但会把这个错
    // **吃掉**，上层（`LlmSession`）就再也不知道"增量在这条端点上永远不可能成功"，
    // 于是 `chain.available` 永远为 true：每两跳带一次 `previous_response_id`
    // 撞一次 400，而每两跳里有一跳被迫走 chat（带明文 reasoning_content、输入约翻倍）。
    // 现场实测：增量 14 次 / 回退 14 次，一次没成功。
    //
    // 交给上层的收益是它能**区分**两种反应：`unsupported` ⇒ `chain.disable()`
    // 永久停用（本文案）；仅仅是 `not found`/过期 ⇒ 清链退回全量重试一次。
    // 更关键的细节：`previous_response_id` 只在**本地链可信**时才会出现在请求里，
    // 所以"在 responses 上重放全量"本身是安全的（上层就是这么做的）。
    if (!produced &&
        (looksLikeUnsupportedResponseChain(failure.message) ||
            looksLikePreviousResponseNotFound(failure.message))) {
      log?.call(
        '[llm] $primaryName 端点拒绝响应链（不回退 $fallbackName，交给上层决定）'
        '｜session=${request.sessionId} model=${request.model}'
        '｜${failure.message}',
      );
      yield failure;
      return;
    }

    log?.call(
      '[llm] $primaryName 端点失败，回退 $fallbackName（同一模型 / 上下文 / 工具表）'
      // 会话标识必带：不带就分不清"哪个会话的哪一跳走了 chat"，而 chat 回退会
      // 多带明文 reasoning_content（输入约翻倍），这是要能逐跳对账的关键信息。
      '｜session=${request.sessionId} model=${request.model}'
      '｜${failure.message}',
    );
    yield* fallback.stream(request, isCancelled: isCancelled);
  }

  @override
  Future<void> close() async {
    await primary.close();
    await fallback.close();
  }
}
