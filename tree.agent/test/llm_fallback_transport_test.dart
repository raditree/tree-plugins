import 'package:test/test.dart';

import 'ported_core.dart';

/// 脚本化假传输：按顺序产出事件；[throwError] 非空时直接抛异常。
class _ScriptedTransport implements LlmTransport {
  _ScriptedTransport({required this.events, this.throwError});

  final List<LlmStreamEvent> events;
  final Object? throwError;
  final List<LlmRequest> requests = <LlmRequest>[];
  bool closed = false;

  @override
  Stream<LlmStreamEvent> stream(
    LlmRequest request, {
    bool Function()? isCancelled,
  }) async* {
    requests.add(request);
    if (throwError != null) throw throwError!;
    for (final LlmStreamEvent event in events) {
      yield event;
    }
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

void main() {
  const LlmRequest request = LlmRequest(
    model: 'm',
    messages: <LlmMessage>[LlmMessage.user('hi')],
  );

  test('主传输未产出任何事件即失败 ⇒ 回退备用传输并记日志', () async {
    final List<String> logs = <String>[];
    final _ScriptedTransport primary = _ScriptedTransport(
      events: const <LlmStreamEvent>[LlmFailureEvent('HTTP 404 Not Found')],
    );
    final _ScriptedTransport fallback = _ScriptedTransport(
      events: const <LlmStreamEvent>[
        LlmTextDelta('ok'),
        LlmFinishEvent('stop'),
      ],
    );
    final FallbackLlmTransport transport = FallbackLlmTransport(
      primary: primary,
      fallback: fallback,
      log: logs.add,
    );
    final List<LlmStreamEvent> events = await transport
        .stream(request)
        .toList();
    expect(events.whereType<LlmTextDelta>().single.text, 'ok');
    expect(fallback.requests, hasLength(1));
    expect(identical(fallback.requests.single, request), isTrue);
    expect(logs.single, contains('回退 chat/completions'));
    expect(logs.single, contains('HTTP 404'));
  });

  test('主传输直接抛异常且未产出 ⇒ 回退备用传输', () async {
    final _ScriptedTransport primary = _ScriptedTransport(
      events: const <LlmStreamEvent>[],
      throwError: StateError('连接断开'),
    );
    final _ScriptedTransport fallback = _ScriptedTransport(
      events: const <LlmStreamEvent>[
        LlmTextDelta('ok'),
        LlmFinishEvent('stop'),
      ],
    );
    final FallbackLlmTransport transport = FallbackLlmTransport(
      primary: primary,
      fallback: fallback,
    );
    final List<LlmStreamEvent> events = await transport
        .stream(request)
        .toList();
    expect(events.whereType<LlmTextDelta>().single.text, 'ok');
    expect(fallback.requests, hasLength(1));
  });

  test('主传输已产出增量后失败 ⇒ 不回退（避免重放并列）', () async {
    final _ScriptedTransport primary = _ScriptedTransport(
      events: const <LlmStreamEvent>[
        LlmTextDelta('前半段'),
        LlmFailureEvent('读取中断'),
      ],
    );
    final _ScriptedTransport fallback = _ScriptedTransport(
      events: const <LlmStreamEvent>[LlmTextDelta('不该出现')],
    );
    final FallbackLlmTransport transport = FallbackLlmTransport(
      primary: primary,
      fallback: fallback,
    );
    final List<LlmStreamEvent> events = await transport
        .stream(request)
        .toList();
    expect(events.whereType<LlmTextDelta>().single.text, '前半段');
    expect(events.whereType<LlmFailureEvent>().single.message, '读取中断');
    expect(fallback.requests, isEmpty);
  });

  // 2026-12-13 现场：会话 ses_1797090595078_2332b9_7e2 里增量/全量逐跳交替，
  // 增量 14 次 / 回退 chat 14 次、一次没成功。根因是这条 400 被回退层吃掉，
  // 上层永远不知道"增量在这条端点上不可能成功"，于是每两跳重犯一次。
  // 这两条用例钉住"链类错误必须透传、不回退"。
  test('端点拒绝响应链（requires a native Responses target）⇒ 不透传前先回退', () async {
    final List<String> logs = <String>[];
    const String message =
        '模型端点返回 HTTP 400：{"error":{"type":"invalid_request_error",'
        '"message":"previous_response_id: requires a native Responses target; '
        'portable routing requires the full conversation in input"}}';
    final _ScriptedTransport primary = _ScriptedTransport(
      events: const <LlmStreamEvent>[LlmFailureEvent(message)],
    );
    final _ScriptedTransport fallback = _ScriptedTransport(
      events: const <LlmStreamEvent>[LlmTextDelta('不该出现')],
    );
    final FallbackLlmTransport transport = FallbackLlmTransport(
      primary: primary,
      fallback: fallback,
      log: logs.add,
    );
    final List<LlmStreamEvent> events = await transport
        .stream(request)
        .toList();
    expect(
      fallback.requests,
      isEmpty,
      reason: '链类错误回退 chat 只会把失败吃掉，上层再无从停用增量',
    );
    expect(
      events.whereType<LlmFailureEvent>().single.message,
      contains('native Responses target'),
      reason: '必须原样交给上层，由它 chain.disable() / clear() 决定后续',
    );
    expect(logs.single, contains('拒绝响应链'));
  });

  test('链仅失效（previous_response_not_found）⇒ 同样不透传前回退，交由上层清链重试', () async {
    final _ScriptedTransport primary = _ScriptedTransport(
      events: const <LlmStreamEvent>[
        LlmFailureEvent('Previous response with id resp_x not found.'),
      ],
    );
    final _ScriptedTransport fallback = _ScriptedTransport(
      events: const <LlmStreamEvent>[LlmTextDelta('不该出现')],
    );
    final FallbackLlmTransport transport = FallbackLlmTransport(
      primary: primary,
      fallback: fallback,
    );
    final List<LlmStreamEvent> events = await transport
        .stream(request)
        .toList();
    expect(fallback.requests, isEmpty);
    expect(events.whereType<LlmFailureEvent>(), hasLength(1));
  });

  test('与响应链无关的失败仍然回退（新规则不能把普通故障也扣下来）', () async {
    final _ScriptedTransport primary = _ScriptedTransport(
      events: const <LlmStreamEvent>[
        LlmFailureEvent('模型端点返回 HTTP 503：upstream unavailable'),
      ],
    );
    final _ScriptedTransport fallback = _ScriptedTransport(
      events: const <LlmStreamEvent>[LlmTextDelta('备用成功')],
    );
    final FallbackLlmTransport transport = FallbackLlmTransport(
      primary: primary,
      fallback: fallback,
    );
    final List<LlmStreamEvent> events = await transport
        .stream(request)
        .toList();
    expect(fallback.requests, hasLength(1), reason: '普通故障照旧回退');
    expect(events.whereType<LlmTextDelta>().single.text, '备用成功');
  });

  test('用户取消 ⇒ 不回退', () async {    final _ScriptedTransport primary = _ScriptedTransport(
      events: const <LlmStreamEvent>[LlmFailureEvent('已取消', cancelled: true)],
    );
    final _ScriptedTransport fallback = _ScriptedTransport(
      events: const <LlmStreamEvent>[LlmTextDelta('不该出现')],
    );
    final FallbackLlmTransport transport = FallbackLlmTransport(
      primary: primary,
      fallback: fallback,
    );
    final List<LlmStreamEvent> events = await transport
        .stream(request)
        .toList();
    expect((events.single as LlmFailureEvent).cancelled, isTrue);
    expect(fallback.requests, isEmpty);
  });

  test('主传输正常结束 ⇒ 不触发回退', () async {
    final _ScriptedTransport primary = _ScriptedTransport(
      events: const <LlmStreamEvent>[
        LlmTextDelta('done'),
        LlmFinishEvent('stop'),
      ],
    );
    final _ScriptedTransport fallback = _ScriptedTransport(
      events: const <LlmStreamEvent>[LlmTextDelta('不该出现')],
    );
    final FallbackLlmTransport transport = FallbackLlmTransport(
      primary: primary,
      fallback: fallback,
    );
    final List<LlmStreamEvent> events = await transport
        .stream(request)
        .toList();
    expect(events.whereType<LlmTextDelta>().single.text, 'done');
    expect(fallback.requests, isEmpty);
  });

  test('close 同时关闭两条传输', () async {
    final _ScriptedTransport primary = _ScriptedTransport(
      events: const <LlmStreamEvent>[],
    );
    final _ScriptedTransport fallback = _ScriptedTransport(
      events: const <LlmStreamEvent>[],
    );
    final FallbackLlmTransport transport = FallbackLlmTransport(
      primary: primary,
      fallback: fallback,
    );
    await transport.close();
    expect(primary.closed, isTrue);
    expect(fallback.closed, isTrue);
  });
}
