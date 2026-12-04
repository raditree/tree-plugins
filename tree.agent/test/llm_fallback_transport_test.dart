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

  test('用户取消 ⇒ 不回退', () async {
    final _ScriptedTransport primary = _ScriptedTransport(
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
