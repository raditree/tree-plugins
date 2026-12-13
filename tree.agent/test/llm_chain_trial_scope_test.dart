import 'package:test/test.dart';

import 'fake_transport.dart';
import 'ported_core.dart';

/// 增量链的**试错粒度**门禁（2026-12-13 用户拍板）。
///
/// 口径：`if_response_chain` 打开时，**每个会话开始时试一次**增量；
/// 试失败只让**本会话**退回全量，别的会话照旧从"试一次"开始。
///
/// 为什么是这个粒度：
/// - 端点是否支持 `previous_response_id` 是**按模型/端点**的，而同一进程可能同时
///   跑多个会话、也可能中途换端点。进程级永久停用会让"后来变支持了"永远试不到；
///   每跳都试又会每跳白撞一次 400。
/// - 会话级是成本最低的折中：一次失败 = 一次 400 往返（被拒请求不产生 usage），
///   换来的是"这个端点将来支持了，新会话立刻能用上"。
void main() {
  Future<List<AgentEvent>> collect(Stream<AgentEvent> stream) =>
      stream.toList();

  const LlmMessage sys = LlmMessage.system('sys');
  const LlmMessage u1 = LlmMessage.user('u1');
  const LlmMessage assistant1 = LlmMessage(
    role: LlmRole.assistant,
    content: '好',
  );
  const LlmMessage u2 = LlmMessage.user('u2');

  const String rejected =
      'previous_response_id: requires a native Responses target; '
      'portable routing requires the full conversation in input';

  /// 首轮：只有 sys + u1，成功后链覆盖 3 条（sys / u1 / 模型回复）。
  Future<void> firstTurn(FakeTransport transport, ResponseChain chain) =>
      collect(
        LlmSession(
          transport: transport,
          model: 'demo',
          toolRunner: const EmptyToolRunner(),
          chain: chain,
        ).run(
          messages: const <LlmMessage>[sys, u1],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );

  /// 第二轮的本地历史：必须包含上一轮的 assistant 回复，链才可能与服务端对齐。
  const List<LlmMessage> round2 = <LlmMessage>[sys, u1, assistant1, u2];

  FakeTransport ok(String id, String text) =>
      FakeTransport(<List<LlmStreamEvent>>[
        <LlmStreamEvent>[
          LlmTextDelta(text),
          LlmFinishEvent('stop', responseId: id),
        ],
      ]);

  /// 一次失败 + 一次成功：模拟"增量被端点拒绝 ⇒ 退回全量重试"。
  FakeTransport rejectThenOk(String id) =>
      FakeTransport(<List<LlmStreamEvent>>[
        const <LlmStreamEvent>[
          LlmFailureEvent(rejected, statusCode: 400),
        ],
        <LlmStreamEvent>[
          const LlmTextDelta('补'),
          LlmFinishEvent('stop', responseId: id),
        ],
      ]);

  test('新会话的链默认可用：每个会话都重新拥有试错机会', () {
    final ResponseChain fresh = ResponseChain(modelKey: 'm|x');
    expect(fresh.available, isTrue, reason: '新会话必须重新拥有试错机会');
    expect(fresh.active, isFalse, reason: '还没有 responseId，谈不上 active');
  });

  test('会话内试失败 ⇒ 只停用本会话的链，另一个会话仍可试', () async {
    final ResponseChain chainA = ResponseChain(modelKey: 'm|x');
    await firstTurn(ok('resp_a1', '好'), chainA);
    expect(chainA.active, isTrue, reason: '首轮成功应建立可用链');

    final FakeTransport a2 = rejectThenOk('resp_a2');
    await collect(
      LlmSession(
        transport: a2,
        model: 'demo',
        toolRunner: const EmptyToolRunner(),
        chain: chainA,
      ).run(
        messages: round2,
        agentId: 'agt',
        sessionId: 'sesA',
        isCancelled: () => false,
      ),
    );
    expect(chainA.available, isFalse, reason: '会话 A 已确认这个端点不支持');
    expect(a2.requests[0].previousResponseId, 'resp_a1', reason: '先试增量');
    expect(a2.requests[1].previousResponseId, isEmpty, reason: '再退回全量');

    // 会话 B：引擎按 agentId|sessionId 分实例 ⇒ 是一条全新的链
    final ResponseChain chainB = ResponseChain(modelKey: 'm|x');
    expect(
      chainB.available,
      isTrue,
      reason: '会话 A 的失败不能连坐会话 B——否则会变成事实上的进程级停用',
    );
    await firstTurn(ok('resp_b1', '好'), chainB);
    expect(chainB.responseId, 'resp_b1');
    expect(chainB.available, isTrue, reason: '会话 B 自己试成功了');
  });

  test('停用后本会话不再带 previous_response_id（之后每跳都是全量）', () async {
    final ResponseChain chain = ResponseChain(modelKey: 'm|x');
    await firstTurn(ok('resp_1', '好'), chain);

    await collect(
      LlmSession(
        transport: rejectThenOk('resp_2'),
        model: 'demo',
        toolRunner: const EmptyToolRunner(),
        chain: chain,
      ).run(
        messages: round2,
        agentId: 'agt',
        sessionId: 'ses',
        isCancelled: () => false,
      ),
    );
    expect(chain.available, isFalse);

    // 第三轮：即使本地前缀与上次完全一致，也不该再试增量
    final FakeTransport third = ok('resp_3', '再');
    await collect(
      LlmSession(
        transport: third,
        model: 'demo',
        toolRunner: const EmptyToolRunner(),
        chain: chain,
      ).run(
        messages: round2,
        agentId: 'agt',
        sessionId: 'ses',
        isCancelled: () => false,
      ),
    );
    expect(
      third.requests.single.previousResponseId,
      isEmpty,
      reason: '本会话已确认不支持 ⇒ 之后每跳都发全量，不再白撞 400',
    );
    expect(third.requests.single.inputStart, 0);
    expect(
      third.requests,
      hasLength(1),
      reason: '不该再有"失败 + 重试"两跳',
    );
  });

  test('试错成本 = 一次被拒请求，且对用户无感（重试成功不报错）', () async {
    final ResponseChain chain = ResponseChain(modelKey: 'm|x');
    await firstTurn(ok('resp_1', '好'), chain);

    final FakeTransport second = rejectThenOk('resp_2');
    final List<AgentEvent> events = await collect(
      LlmSession(
        transport: second,
        model: 'demo',
        toolRunner: const EmptyToolRunner(),
        chain: chain,
      ).run(
        messages: round2,
        agentId: 'agt',
        sessionId: 'ses',
        isCancelled: () => false,
      ),
    );
    expect(second.requests, hasLength(2), reason: '被拒一次 + 全量重试一次');
    expect(
      events.whereType<AgentError>(),
      isEmpty,
      reason: '试错对用户应当无感：重试成功就不该报错',
    );
  });
}
