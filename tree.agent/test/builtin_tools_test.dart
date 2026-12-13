import 'dart:convert';

import 'package:test/test.dart';

import 'fake_transport.dart';
import 'ported_core.dart';

/// **Responses 内置工具**（B 项）的端到端自检：B1 只读可见 / B2 可声明与降级 /
/// 三口径的 ② 落账。
///
/// 这里打的是**会话层**（[LlmSession]），因为它才是"事件 → 用户看得见的东西"与
/// "读数 → 账本"的唯一交汇处；codec 的字段级断言在 `responses_codec_test.dart`。
void main() {
  /// 把 SSE 片段喂给真 codec，得到该跳要回放的事件序列。
  List<LlmStreamEvent> frames(List<Map<String, dynamic>> raw) {
    final ResponsesCodec codec = ResponsesCodec();
    return <LlmStreamEvent>[
      for (final Map<String, dynamic> frame in raw)
        ...codec.decodeChunk(jsonEncode(frame)),
    ];
  }

  Future<List<AgentEvent>> runSession(
    LlmSession session, {
    String user = 'x',
  }) async => session
      .run(
        messages: <LlmMessage>[LlmMessage.user(user)],
        agentId: 'agt_1',
        sessionId: 'ses_1',
        isCancelled: () => false,
      )
      .toList();

  group('B1 只读可见：内置工具 / 引用 / 审批', () {
    test('内置工具 item ⇒ 一条可读 notice（不占我们的工具循环、不进历史）', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        frames(<Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'response.output_item.done',
            'output_index': 0,
            'item': <String, dynamic>{
              'type': 'web_search_call',
              'id': 'ws_1',
              'status': 'completed',
              'action': <String, dynamic>{'query': 'flutter 3.47'},
            },
          },
          <String, dynamic>{
            'type': 'response.output_text.delta',
            'output_index': 1,
            'delta': '查到了',
          },
          <String, dynamic>{
            'type': 'response.completed',
            'response': <String, dynamic>{'id': 'resp_1'},
          },
        ]),
      ]);
      final LlmSession session = LlmSession(
        transport: transport,
        model: 'gpt-x',
        builtinTools: const <String>['web_search'],
      );
      final List<AgentEvent> events = await runSession(session, user: '查一下');
      // 用户看得见：一行工具名 + 查询词
      final List<String> notices = <String>[
        for (final AgentEvent event in events)
          if (event is AgentNotice) event.text,
      ];
      expect(notices, hasLength(1));
      expect(notices.single, contains('内置工具 web_search'));
      expect(notices.single, contains('flutter 3.47'));
      // 正文照常
      expect(
        events.whereType<AgentText>().map((AgentText e) => e.delta).join(),
        '查到了',
      );
      // **不占我们的工具循环**：内置工具不产生 tool_call，也不回灌 tool 结果
      expect(events.whereType<AgentToolStart>(), isEmpty);
      expect(events.whereType<AgentToolEnd>(), isEmpty);
      // 这一跳的 HTTP 请求数仍是 1（① 与 ② 不成比例的直接证据）
      expect(transport.requests, hasLength(1));
      expect(
        transport.requests.single.builtinTools,
        <String>['web_search'],
        reason: '声明要真的进请求',
      );
    });

    test('mcp_approval_request ⇒ 如实降级成一条可读提示，不做审批流', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        frames(<Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'response.output_item.done',
            'item': <String, dynamic>{
              'type': 'mcp_approval_request',
              'id': 'appr_1',
              'server_label': 'my-server',
            },
          },
          <String, dynamic>{
            'type': 'response.completed',
            'response': <String, dynamic>{'id': 'resp_1'},
          },
        ]),
      ]);
      final LlmSession session = LlmSession(transport: transport, model: 'm');
      final List<AgentEvent> events = await runSession(session);
      final AgentNotice notice = events.whereType<AgentNotice>().single;
      expect(notice.text, contains('不支持审批流'));
      expect(notice.text, contains('my-server'));
    });

    test('url_citation ⇒ 标题与 URL 原样落成一条提示（数据不丢）', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        frames(<Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'response.output_text.delta',
            'output_index': 0,
            'delta': '看这里',
          },
          <String, dynamic>{
            'type': 'response.output_text.annotation.added',
            'output_index': 0,
            'annotation': <String, dynamic>{
              'type': 'url_citation',
              'url': 'https://example.com/a',
              'title': 'A 页面',
            },
          },
          <String, dynamic>{
            'type': 'response.completed',
            'response': <String, dynamic>{'id': 'resp_1'},
          },
        ]),
      ]);
      final LlmSession session = LlmSession(transport: transport, model: 'm');
      final List<AgentEvent> events = await runSession(session);
      final String notice = events.whereType<AgentNotice>().single.text;
      expect(notice, contains('联网检索引用'));
      expect(notice, contains('A 页面'));
      expect(notice, contains('https://example.com/a'));
      // 引用**不混进正文**（正文与端点发的逐字一致）
      expect(
        events.whereType<AgentText>().map((AgentText e) => e.delta).join(),
        '看这里',
      );
    });

    test('纯函数：citationNoticeText / builtinToolLine 的形状', () {
      expect(citationNoticeText(const <LlmUrlCitation>[]), isEmpty);
      expect(
        citationNoticeText(const <LlmUrlCitation>[
          LlmUrlCitation(url: 'https://a.example', title: '标题'),
        ]),
        contains('- 标题：https://a.example'),
      );
      expect(
        builtinToolLine(
          const LlmBuiltinToolEvent(
            tool: 'web_search',
            kind: 'web_search_call',
            status: 'in_progress',
          ),
        ),
        contains('进行中'),
      );
      expect(
        builtinToolLine(
          const LlmBuiltinToolEvent(
            tool: 'file_search',
            kind: 'file_search_call',
            status: 'failed',
          ),
        ),
        contains('失败'),
      );
    });
  });

  group('B2 可声明：chat 回退的**显式降级**', () {
    test('chat 协议：开场一条可读说明，丢内置工具但不报错', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        frames(<Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'response.output_text.delta',
            'output_index': 0,
            'delta': '正常回复',
          },
          <String, dynamic>{
            'type': 'response.completed',
            'response': <String, dynamic>{'id': 'resp_1'},
          },
        ]),
      ]);
      final String note = builtinToolsUnavailableNote(const <String>['web_search']);
      expect(note, contains('chat/completions'));
      final LlmSession session = LlmSession(
        transport: transport,
        model: 'm',
        // 协议是 chat：请求里一个内置工具都不许带（带了会 400）
        builtinTools: const <String>[],
        builtinToolsUnsupportedNote: note,
      );
      final List<AgentEvent> events = await runSession(session);
      // 1) 用户看得到那句说明
      final AgentNotice notice = events.whereType<AgentNotice>().single;
      expect(notice.text, contains('chat/completions'));
      expect(notice.text, contains('web_search'));
      expect(notice.text, contains('已按「不声明」继续本次请求'));
      // 2) 没有失败事件（不是 400）
      expect(events.whereType<AgentError>(), isEmpty);
      expect(events.whereType<AgentDone>(), isNotEmpty);
      // 3) 请求里确实没有内置工具
      expect(transport.requests.single.builtinTools, isEmpty);
    });

    test('说明只发一次（工具循环里不刷屏）', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        // 第一跳：要一次（不存在的）工具调用
        frames(<Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'response.output_item.done',
            'output_index': 0,
            'item': <String, dynamic>{
              'type': 'function_call',
              'call_id': 'call_1',
              'name': 'missing_tool',
              'arguments': '{}',
            },
          },
          <String, dynamic>{
            'type': 'response.completed',
            'response': <String, dynamic>{'id': 'resp_1'},
          },
        ]),
        // 第二跳：最终正文
        frames(<Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'response.output_text.delta',
            'output_index': 0,
            'delta': '好了',
          },
          <String, dynamic>{
            'type': 'response.completed',
            'response': <String, dynamic>{'id': 'resp_2'},
          },
        ]),
      ]);
      final LlmSession session = LlmSession(
        transport: transport,
        model: 'm',
        builtinToolsUnsupportedNote: builtinToolsUnavailableNote(
          const <String>['web_search'],
        ),
        toolWatchdogInterval: const Duration(milliseconds: 10),
      );
      final List<AgentEvent> events = await runSession(session);
      expect(transport.requests.length, greaterThanOrEqualTo(2));
      expect(
        events.whereType<AgentNotice>().length,
        1,
        reason: '说明是一句开场，不是每跳一条',
      );
    });

    test('没声明内置工具 ⇒ 一句话都不多说（零变化路径）', () {
      expect(builtinToolsUnavailableNote(const <String>[]), isEmpty);
    });
  });

  group('三口径 ②：内置工具次数落账（与 ① 请求数分开）', () {
    test('端点报 tool_usage ⇒ 账目里带 builtin_tool_calls，请求数仍是 1', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        frames(<Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'response.output_text.delta',
            'output_index': 0,
            'delta': '结果',
          },
          <String, dynamic>{
            'type': 'response.completed',
            'response': <String, dynamic>{
              'id': 'resp_1',
              'usage': <String, dynamic>{
                'input_tokens': 100,
                'output_tokens': 10,
                'tool_usage': <String, dynamic>{
                  'web_search': <String, dynamic>{'num_requests': 3},
                },
              },
            },
          },
        ]),
      ]);
      final LlmSession session = LlmSession(transport: transport, model: 'm');
      final List<AgentEvent> events = await runSession(session);
      final Map<String, dynamic> usageEvent = events
          .whereType<AgentUsage>()
          .single
          .usage;
      // 内部键带上 ②（引擎读完剥掉，不进公开 usage）
      final Map<String, dynamic> call =
          usageEvent[LlmSession.callUsageKey] as Map<String, dynamic>;
      expect(call['builtin_tool_calls'], 3);
      expect(call['prompt_tokens'], 100);
      // ① 请求次数：这一整轮只发了 1 次 HTTP
      expect(transport.requests, hasLength(1));
      // 公开 usage 里不许出现这个键（那是内部通道）
      expect(usageEvent.containsKey('builtin_tool_calls'), isFalse);
    });

    test('端点没报 tool_usage ⇒ 不写这个键（字节与改前一致）', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        frames(<Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'response.output_text.delta',
            'output_index': 0,
            'delta': '结果',
          },
          <String, dynamic>{
            'type': 'response.completed',
            'response': <String, dynamic>{
              'id': 'resp_1',
              'usage': <String, dynamic>{
                'input_tokens': 100,
                'output_tokens': 10,
              },
            },
          },
        ]),
      ]);
      final LlmSession session = LlmSession(transport: transport, model: 'm');
      final List<AgentEvent> events = await runSession(session);
      final Map<String, dynamic> call =
          events.whereType<AgentUsage>().single.usage[LlmSession.callUsageKey]
              as Map<String, dynamic>;
      expect(call.containsKey('builtin_tool_calls'), isFalse);
    });

    test('端点只给 item 不给 tool_usage ⇒ 用收到的 item 数兜底', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        frames(<Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'response.output_item.done',
            'output_index': 0,
            'item': <String, dynamic>{
              'type': 'web_search_call',
              'id': 'ws_1',
              'status': 'completed',
            },
          },
          <String, dynamic>{
            'type': 'response.output_item.done',
            'output_index': 1,
            'item': <String, dynamic>{
              'type': 'file_search_call',
              'id': 'fs_1',
              'status': 'completed',
            },
          },
          <String, dynamic>{
            'type': 'response.completed',
            'response': <String, dynamic>{
              'id': 'resp_1',
              'usage': <String, dynamic>{
                'input_tokens': 10,
                'output_tokens': 2,
              },
            },
          },
        ]),
      ]);
      final LlmSession session = LlmSession(transport: transport, model: 'm');
      final List<AgentEvent> events = await runSession(session);
      final Map<String, dynamic> call =
          events.whereType<AgentUsage>().single.usage[LlmSession.callUsageKey]
              as Map<String, dynamic>;
      expect(
        call['builtin_tool_calls'],
        2,
        reason: '端点没报数字时，用「这一跳收到几个内置工具 item」兜底',
      );
    });
  });
}
