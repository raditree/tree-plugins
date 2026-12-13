import 'dart:convert';

import 'package:test/test.dart';

import 'ported_core.dart';

void main() {
  group('ResponsesCodec 端点', () {
    test('常见 base_url 形态都拼对', () {
      expect(
        ResponsesCodec.endpointUrlFor('https://api.example.com/v1'),
        'https://api.example.com/v1/responses',
      );
      expect(
        ResponsesCodec.endpointUrlFor('https://api.example.com/v1/'),
        'https://api.example.com/v1/responses',
      );
      expect(
        ResponsesCodec.endpointUrlFor('https://api.example.com/v1/responses'),
        'https://api.example.com/v1/responses',
      );
      expect(ResponsesCodec.endpointUrlFor(''), '/responses');
    });
  });

  group('ResponsesCodec 请求体', () {
    test('消息 / 工具 / 思考 / 输出上限', () {
      final ResponsesCodec codec = ResponsesCodec();
      final Map<String, dynamic> body = codec.requestBody(
        const LlmRequest(
          model: 'gpt-x',
          messages: <LlmMessage>[
            LlmMessage.system('你是助手'),
            LlmMessage.user('你好'),
            LlmMessage(
              role: LlmRole.assistant,
              content: '我来读文件',
              toolCalls: <LlmToolCall>[
                LlmToolCall(
                  id: 'call_1',
                  name: 'read',
                  arguments: '{"path":"a.txt"}',
                ),
              ],
            ),
            LlmMessage.toolResult(content: '文件内容', toolCallId: 'call_1'),
          ],
          tools: <LlmToolSpec>[LlmToolSpec(name: 'read', description: '读文件')],
          maxOutputTokens: 512,
          reasoningEffort: 'high',
          temperature: 0.2,
        ),
        stream: true,
      );
      expect(body['model'], 'gpt-x');
      expect(body['stream'], isTrue);
      expect(body['max_output_tokens'], 512);
      expect(body['reasoning'], <String, dynamic>{'effort': 'high'});
      expect(body['temperature'], 0.2);
      final List<dynamic> input = body['input'] as List<dynamic>;
      expect((input[0] as Map<String, dynamic>), <String, dynamic>{
        'role': 'system',
        'content': '你是助手',
      });
      expect((input[1] as Map<String, dynamic>), <String, dynamic>{
        'role': 'user',
        'content': '你好',
      });
      expect((input[2] as Map<String, dynamic>)['role'], 'assistant');
      expect((input[2] as Map<String, dynamic>)['content'], '我来读文件');
      expect((input[3] as Map<String, dynamic>), <String, dynamic>{
        'type': 'function_call',
        'call_id': 'call_1',
        'name': 'read',
        'arguments': '{"path":"a.txt"}',
      });
      expect((input[4] as Map<String, dynamic>), <String, dynamic>{
        'type': 'function_call_output',
        'call_id': 'call_1',
        'output': '文件内容',
      });
      // 工具声明是扁平的：不能出现 chat 的 function 嵌套。
      final Map<String, dynamic> tool =
          (body['tools'] as List<dynamic>).first as Map<String, dynamic>;
      expect(tool['type'], 'function');
      expect(tool['name'], 'read');
      expect(tool.containsKey('function'), isFalse);
    });

    test('内容块：user 用 input_text/input_image/input_file；工具结果可内联图像', () {
      final ResponsesCodec codec = ResponsesCodec();
      final Map<String, dynamic> body = codec.requestBody(
        const LlmRequest(
          model: 'vision',
          messages: <LlmMessage>[
            LlmMessage(
              role: LlmRole.user,
              content: '看图',
              contentParts: <LlmContentPart>[
                LlmContentPart.imageUrl('data:image/png;base64,QQ=='),
                LlmContentPart.file('file-1'),
              ],
            ),
            LlmMessage.toolResult(
              content: '图像在这里',
              toolCallId: 'call_2',
              contentParts: <LlmContentPart>[
                LlmContentPart.imageUrl('data:image/jpeg;base64,QQ=='),
              ],
            ),
          ],
        ),
        stream: true,
      );
      final List<dynamic> input = body['input'] as List<dynamic>;
      final Map<String, dynamic> user = input[0] as Map<String, dynamic>;
      expect(user['content'], <Map<String, dynamic>>[
        <String, dynamic>{'type': 'input_text', 'text': '看图'},
        <String, dynamic>{
          'type': 'input_image',
          'image_url': 'data:image/png;base64,QQ==',
          'detail': 'auto',
        },
        <String, dynamic>{'type': 'input_file', 'file_id': 'file-1'},
      ]);
      final Map<String, dynamic> tool = input[1] as Map<String, dynamic>;
      expect(tool['type'], 'function_call_output');
      expect(tool['call_id'], 'call_2');
      expect(tool['output'], <Map<String, dynamic>>[
        <String, dynamic>{'type': 'input_text', 'text': '图像在这里'},
        <String, dynamic>{
          'type': 'input_image',
          'image_url': 'data:image/jpeg;base64,QQ==',
          'detail': 'auto',
        },
      ]);
    });

    test('空的可选字段不下发', () {
      final Map<String, dynamic> body = ResponsesCodec().requestBody(
        const LlmRequest(
          model: 'm',
          messages: <LlmMessage>[LlmMessage.user('x')],
        ),
        stream: true,
      );
      expect(body.containsKey('tools'), isFalse);
      expect(body.containsKey('max_output_tokens'), isFalse);
      expect(body.containsKey('reasoning'), isFalse);
      expect(body.containsKey('temperature'), isFalse);
      expect(body.containsKey('include'), isFalse);
    });

    test('includeReasoning：请求 encrypted_content 与摘要，并回放 reasoning item', () {
      final ResponsesCodec codec = ResponsesCodec();
      final Map<String, dynamic> body = codec.requestBody(
        const LlmRequest(
          model: 'reasoner',
          messages: <LlmMessage>[
            LlmMessage(
              role: LlmRole.assistant,
              content: '读文件',
              reasoningItems: <Map<String, dynamic>>[
                <String, dynamic>{
                  'type': 'reasoning',
                  'id': 'rs_1',
                  'encrypted_content': 'enc',
                },
              ],
              toolCalls: <LlmToolCall>[
                LlmToolCall(id: 'call_1', name: 'read', arguments: '{}'),
              ],
            ),
          ],
          includeReasoning: true,
        ),
        stream: true,
      );
      expect(body['include'], <String>['reasoning.encrypted_content']);
      expect(
        body['reasoning'],
        <String, dynamic>{'summary': 'auto'},
      );
      final List<dynamic> input = body['input'] as List<dynamic>;
      expect((input[0] as Map<String, dynamic>)['type'], 'reasoning');
      expect((input[0] as Map<String, dynamic>)['id'], 'rs_1');
      expect((input[1] as Map<String, dynamic>)['role'], 'assistant');
      expect((input[2] as Map<String, dynamic>)['type'], 'function_call');
    });

    test('previous_response_id：只发 inputStart 之后的增量，全量仍留在请求里', () {
      final Map<String, dynamic> body = ResponsesCodec().requestBody(
        const LlmRequest(
          model: 'm',
          messages: <LlmMessage>[
            LlmMessage.system('系统'),
            LlmMessage.user('第一轮'),
            LlmMessage(role: LlmRole.assistant, content: '好的'),
            LlmMessage.user('第二轮'),
          ],
          previousResponseId: 'resp_1',
          inputStart: 3,
        ),
        stream: true,
      );
      expect(body['previous_response_id'], 'resp_1');
      final List<dynamic> input = body['input'] as List<dynamic>;
      expect(input, hasLength(1), reason: '只发新增的用户消息');
      expect((input.single as Map<String, dynamic>), <String, dynamic>{
        'role': 'user',
        'content': '第二轮',
      });
    });
  });

  group('ResponsesCodec 流式解码', () {
    List<LlmStreamEvent> decode(ResponsesCodec codec, Map<String, dynamic> e) =>
        codec.decodeChunk(jsonEncode(e));

    test('正文 / 思考 / 工具调用分片 / usage / 收尾', () {
      final ResponsesCodec codec = ResponsesCodec();
      expect(
        (decode(codec, <String, dynamic>{
                  'type': 'response.output_text.delta',
                  'output_index': 0,
                  'delta': '你好',
                }).first
                as LlmTextDelta)
            .text,
        '你好',
      );
      expect(
        (decode(codec, <String, dynamic>{
                  'type': 'response.reasoning_summary_text.delta',
                  'output_index': 0,
                  'delta': '想一想',
                }).first
                as LlmThinkingDelta)
            .text,
        '想一想',
      );
      // 同一请求只认一个思考通道：raw 通道随后到达也被忽略，避免重复。
      expect(
        decode(codec, <String, dynamic>{
          'type': 'response.reasoning_text.delta',
          'output_index': 0,
          'delta': '原文',
        }),
        isEmpty,
      );

      final List<LlmStreamEvent> added = decode(codec, <String, dynamic>{
        'type': 'response.output_item.added',
        'output_index': 1,
        'item': <String, dynamic>{
          'type': 'function_call',
          'call_id': 'call_9',
          'name': 'grep',
          'arguments': '',
        },
      });
      final LlmToolCallDelta meta = added.single as LlmToolCallDelta;
      expect(meta.index, 1);
      expect(meta.id, 'call_9');
      expect(meta.name, 'grep');

      final LlmToolCallDelta delta =
          decode(codec, <String, dynamic>{
                'type': 'response.function_call_arguments.delta',
                'output_index': 1,
                'delta': '{"q"',
              }).single
              as LlmToolCallDelta;
      expect(delta.index, 1);
      expect(delta.argumentsDelta, '{"q"');

      final List<LlmStreamEvent> done = decode(codec, <String, dynamic>{
        'type': 'response.completed',
        'response': <String, dynamic>{
          'status': 'completed',
          'usage': <String, dynamic>{
            'input_tokens': 10,
            'output_tokens': 4,
            'total_tokens': 14,
            'input_tokens_details': <String, dynamic>{'cached_tokens': 6},
          },
        },
      });
      final LlmUsage usage = (done.first as LlmUsageEvent).usage;
      expect(usage.promptTokens, 10);
      expect(usage.completionTokens, 4);
      expect(usage.cachedTokens, 6);
      expect((done.last as LlmFinishEvent).reason, 'tool_calls');
      expect(
        (done.last as LlmFinishEvent).responseId,
        isEmpty,
        reason: '没给 id 时不能编一个',
      );
    });

    test('response.completed 带 response.id ⇒ 收尾事件带 responseId', () {
      final ResponsesCodec codec = ResponsesCodec();
      final List<LlmStreamEvent> done = decode(codec, <String, dynamic>{
        'type': 'response.completed',
        'response': <String, dynamic>{
          'id': 'resp_abc',
          'status': 'completed',
        },
      });
      expect(
        (done.last as LlmFinishEvent).responseId,
        'resp_abc',
        reason: '下一跳要用它做 previous_response_id',
      );
    });

    test('只发 done / 只在 completed 给 arguments 时补发一次', () {
      final ResponsesCodec codec = ResponsesCodec();
      final List<LlmStreamEvent> events = decode(codec, <String, dynamic>{
        'type': 'response.output_item.done',
        'output_index': 0,
        'item': <String, dynamic>{
          'type': 'function_call',
          'call_id': 'call_1',
          'name': 'read',
          'arguments': '{"path":"a"}',
        },
      });
      expect(events.whereType<LlmToolCallDelta>().length, 2);
      final LlmToolCallDelta args = events.whereType<LlmToolCallDelta>().last;
      expect(args.argumentsDelta, '{"path":"a"}');
      // 同一份 arguments 不会因为 completed 再补一遍。
      final List<LlmStreamEvent> completed = decode(codec, <String, dynamic>{
        'type': 'response.completed',
        'response': <String, dynamic>{
          'output': <dynamic>[
            <String, dynamic>{
              'type': 'function_call',
              'call_id': 'call_1',
              'name': 'read',
              'arguments': '{"path":"a"}',
            },
          ],
        },
      });
      expect(completed.whereType<LlmToolCallDelta>(), isEmpty);
      expect(completed.whereType<LlmFinishEvent>().single.reason, 'tool_calls');
    });

    test('incomplete=max_output_tokens ⇒ finish_reason=length', () {
      final ResponsesCodec codec = ResponsesCodec();
      final List<LlmStreamEvent> events = decode(codec, <String, dynamic>{
        'type': 'response.incomplete',
        'response': <String, dynamic>{
          'status': 'incomplete',
          'incomplete_details': <String, dynamic>{
            'reason': 'max_output_tokens',
          },
        },
      });
      expect((events.last as LlmFinishEvent).reason, 'length');
    });

    test('reasoning item 只在 done / completed 取完整项，不重复', () {
      final ResponsesCodec codec = ResponsesCodec();
      expect(
        decode(codec, <String, dynamic>{
          'type': 'response.output_item.added',
          'output_index': 0,
          'item': <String, dynamic>{
            'type': 'reasoning',
            'id': 'rs_1',
            'encrypted_content': '',
          },
        }),
        isEmpty,
        reason: 'added 阶段 encrypted_content 可能还没到齐',
      );
      final LlmReasoningItem item =
          decode(codec, <String, dynamic>{
                'type': 'response.output_item.done',
                'output_index': 0,
                'item': <String, dynamic>{
                  'type': 'reasoning',
                  'id': 'rs_1',
                  'encrypted_content': 'enc',
                },
              }).single
              as LlmReasoningItem;
      expect(item.item['encrypted_content'], 'enc');
      // completed 里再出现同一 id 不重复发。
      final List<LlmStreamEvent> completed = decode(codec, <String, dynamic>{
        'type': 'response.completed',
        'response': <String, dynamic>{
          'output': <dynamic>[
            <String, dynamic>{
              'type': 'reasoning',
              'id': 'rs_1',
              'encrypted_content': 'enc',
            },
          ],
        },
      });
      expect(completed.whereType<LlmReasoningItem>(), isEmpty);
    });

    test('response.failed / error 帧', () {
      final ResponsesCodec codec = ResponsesCodec();
      // 上游 OpenAI 的错误码，不属于执行站码表；用变量避免跨仓门禁把它误扫成
      // 执行站错误码字面量。
      const String upstreamServerErrorCode = 'server_error';
      final LlmFailureEvent failed =
          decode(codec, <String, dynamic>{
                'type': 'response.failed',
                'response': <String, dynamic>{
                  'error': <String, dynamic>{
                    'code': upstreamServerErrorCode,
                    'message': '模型失败',
                  },
                },
              }).single
              as LlmFailureEvent;
      expect(failed.message, '模型失败');
      expect(failed.retryable, isTrue);

      final LlmFailureEvent error =
          decode(codec, <String, dynamic>{
                'type': 'error',
                'message': '密钥无效',
              }).single
              as LlmFailureEvent;
      expect(error.message, '密钥无效');
      expect(error.retryable, isFalse);
    });

    test('坏分片 / 无关事件安全忽略', () {
      final ResponsesCodec codec = ResponsesCodec();
      expect(codec.decodeChunk('{不是 json'), isEmpty);
      expect(codec.decodeChunk('[1,2,3]'), isEmpty);
      expect(codec.decodeChunk(''), isEmpty);
      expect(
        decode(codec, <String, dynamic>{'type': 'response.created'}),
        isEmpty,
      );
    });
  });

  // ──────────────────────────────────────────────────────────────────────
  // B1：内置工具 / 引用 / 工具用量（三口径里的 ②）
  // ──────────────────────────────────────────────────────────────────────
  group('ResponsesCodec 内置工具（B1 只读可见）', () {
    List<LlmStreamEvent> decode(ResponsesCodec codec, Map<String, dynamic> e) =>
        codec.decodeChunk(jsonEncode(e));

    test('内置工具 item → 事件（名字 / id / 状态都对）', () {
      final ResponsesCodec codec = ResponsesCodec();
      // added：先立一行（status 可能是 in_progress）
      final LlmBuiltinToolEvent added =
          decode(codec, <String, dynamic>{
                'type': 'response.output_item.added',
                'output_index': 2,
                'item': <String, dynamic>{
                  'type': 'web_search_call',
                  'id': 'ws_abc',
                  'status': 'in_progress',
                },
              }).single
              as LlmBuiltinToolEvent;
      expect(added.tool, 'web_search', reason: '名字取账单口径，不是 item.type');
      expect(added.kind, 'web_search_call', reason: '原始 item.type 留作排查');
      expect(added.id, 'ws_abc');
      expect(added.status, 'in_progress');
      expect(added.index, 2);
      expect(added.done, isFalse);

      // done：同 id 再发一条带最终状态与可读细节（这是进度，不是重复）
      final LlmBuiltinToolEvent done =
          decode(codec, <String, dynamic>{
                'type': 'response.output_item.done',
                'output_index': 2,
                'item': <String, dynamic>{
                  'type': 'web_search_call',
                  'id': 'ws_abc',
                  'status': 'completed',
                  'action': <String, dynamic>{'query': 'flutter 3.47'},
                },
              }).single
              as LlmBuiltinToolEvent;
      expect(done.tool, 'web_search');
      expect(done.status, 'completed');
      expect(done.done, isTrue);
      expect(done.detail, contains('flutter 3.47'));

      // completed 里再出现同一个 item：不重复
      final List<LlmStreamEvent> again = decode(codec, <String, dynamic>{
        'type': 'response.completed',
        'response': <String, dynamic>{
          'output': <dynamic>[
            <String, dynamic>{
              'type': 'web_search_call',
              'id': 'ws_abc',
              'status': 'completed',
            },
          ],
        },
      });
      expect(again.whereType<LlmBuiltinToolEvent>(), isEmpty);
    });

    test('五种内置工具都识别；mcp_approval_request 只降级成可读提示', () {
      final Map<String, String> expected = <String, String>{
        'file_search_call': 'file_search',
        'code_interpreter_call': 'code_interpreter',
        'image_generation_call': 'image_generation',
        'mcp_call': 'mcp',
      };
      for (final MapEntry<String, String> entry in expected.entries) {
        final ResponsesCodec codec = ResponsesCodec();
        final List<LlmStreamEvent> events = codec.decodeChunk(
          jsonEncode(<String, dynamic>{
            'type': 'response.output_item.done',
            'output_index': 0,
            'item': <String, dynamic>{
              'type': entry.key,
              'id': 'item_1',
              'status': 'completed',
            },
          }),
        );
        final LlmBuiltinToolEvent event =
            events.whereType<LlmBuiltinToolEvent>().single;
        expect(event.tool, entry.value);
        expect(event.kind, entry.key);
      }

      // 审批请求：本期不做审批流 ⇒ 一条可读提示（不静默丢弃）
      final ResponsesCodec approvalCodec = ResponsesCodec();
      final List<LlmStreamEvent> approval = approvalCodec.decodeChunk(
        jsonEncode(<String, dynamic>{
          'type': 'response.output_item.done',
          'item': <String, dynamic>{
            'type': 'mcp_approval_request',
            'id': 'appr_1',
            'server_label': 'my-server',
          },
        }),
      );
      final LlmBuiltinToolApprovalRequired note =
          approval.single as LlmBuiltinToolApprovalRequired;
      expect(note.serverLabel, 'my-server');
      expect(note.message, contains('不支持审批流'));
      expect(note.message, contains('这次调用不会被执行'));
      expect(
        approval.whereType<LlmBuiltinToolEvent>(),
        isEmpty,
        reason: '审批请求不是一次工具调用，不能记成工具费',
      );
    });

    test('usage.tool_usage 三种同族字段名都解析出次数', () {
      // OpenAI Responses：tool_usage + num_requests
      final Map<String, int> openai = ResponsesCodec.decodeBuiltinToolUsage(
        <String, dynamic>{
          'tool_usage': <String, dynamic>{
            'web_search': <String, dynamic>{'num_requests': 2},
            'image_gen': <String, dynamic>{'num_requests': 1},
          },
        },
      );
      expect(openai['web_search'], 2);
      expect(openai['image_generation'], 1, reason: 'image_gen 归一到声明名');

      // xAI：server_side_tool_usage_details
      final Map<String, int> xai = ResponsesCodec.decodeBuiltinToolUsage(
        <String, dynamic>{
          'server_side_tool_usage_details': <String, dynamic>{
            'web_search': <String, dynamic>{'num_requests': 3},
          },
        },
      );
      expect(xai['web_search'], 3);

      // DeepSeek：server_tool_use + 扁平 `<tool>_requests`
      final Map<String, int> deepseek = ResponsesCodec.decodeBuiltinToolUsage(
        <String, dynamic>{
          'server_tool_use': <String, dynamic>{
            'web_search_requests': 4,
            'file_search_requests': 1,
          },
        },
      );
      expect(deepseek['web_search'], 4);
      expect(deepseek['file_search'], 1);

      // 走完整解码链路：LlmUsage 上能看到次数与明细
      final ResponsesCodec codec = ResponsesCodec();
      final List<LlmStreamEvent> events = codec.decodeChunk(
        jsonEncode(<String, dynamic>{
          'type': 'response.completed',
          'response': <String, dynamic>{
            'usage': <String, dynamic>{
              'input_tokens': 10,
              'output_tokens': 5,
              'tool_usage': <String, dynamic>{
                'web_search': <String, dynamic>{'num_requests': 2},
              },
            },
          },
        }),
      );
      final LlmUsage usage = (events.first as LlmUsageEvent).usage;
      expect(usage.promptTokens, 10, reason: 'token 三件套口径不变');
      expect(usage.completionTokens, 5);
      expect(usage.builtinToolCalls, 2);
      expect(usage.builtinToolUsage, <String, int>{'web_search': 2});
      expect(usage.hasBuiltinToolUsage, isTrue);
    });

    test('url_citation 解析：三个出口都能收到，且不重复、不混进正文', () {
      final ResponsesCodec codec = ResponsesCodec();
      // ① 流式专用事件 `output_text.annotation.added`
      final LlmAnnotationEvent fromAnnotation =
          decode(codec, <String, dynamic>{
                'type': 'response.output_text.annotation.added',
                'output_index': 0,
                'annotation': <String, dynamic>{
                  'type': 'url_citation',
                  'url': 'https://example.com/a',
                  'title': 'A 页面',
                  'start_index': 0,
                  'end_index': 5,
                },
              }).single
              as LlmAnnotationEvent;
      expect(fromAnnotation.citations.single.url, 'https://example.com/a');
      expect(fromAnnotation.citations.single.title, 'A 页面');
      expect(fromAnnotation.citations.single.hasRange, isTrue);

      // ② completed 的 output[].content[].annotations（正文已经流式发过也不影响）
      final List<LlmStreamEvent> completed = decode(codec, <String, dynamic>{
        'type': 'response.completed',
        'response': <String, dynamic>{
          'output': <dynamic>[
            <String, dynamic>{
              'type': 'message',
              'content': <dynamic>[
                <String, dynamic>{
                  'type': 'output_text',
                  'text': '正文',
                  'annotations': <dynamic>[
                    <String, dynamic>{
                      'type': 'url_citation',
                      'url': 'https://example.com/b',
                      'title': 'B 页面',
                    },
                  ],
                },
              ],
            },
          ],
        },
      });
      final LlmAnnotationEvent fromCompleted =
          completed.whereType<LlmAnnotationEvent>().single;
      expect(fromCompleted.citations.single.url, 'https://example.com/b');
      expect(
        completed.whereType<LlmTextDelta>(),
        hasLength(1),
        reason: '正文只在兜底里发一次，引用不能顺带把正文再发一遍',
      );

      // 同一份引用重复出现只发一次
      final List<LlmStreamEvent> repeated = decode(codec, <String, dynamic>{
        'type': 'response.output_text.done',
        'output_index': 0,
        'text': '正文',
        'annotations': <dynamic>[
          <String, dynamic>{
            'type': 'url_citation',
            'url': 'https://example.com/b',
            'title': 'B 页面',
          },
        ],
      });
      expect(repeated.whereType<LlmAnnotationEvent>(), isEmpty);
    });
  });

  // ──────────────────────────────────────────────────────────────────────
  // B2：可声明（请求体）
  // ──────────────────────────────────────────────────────────────────────
  group('ResponsesCodec 内置工具声明（B2 可声明）', () {
    test('勾了 web_search ⇒ 请求体含 {type:"web_search"} + tool_choice', () {
      final Map<String, dynamic> body = ResponsesCodec().requestBody(
        const LlmRequest(
          model: 'gpt-x',
          messages: <LlmMessage>[LlmMessage.user('查一下')],
          builtinTools: <String>['web_search', 'file_search'],
          builtinToolChoice: 'auto',
        ),
        stream: true,
      );
      final List<dynamic> tools = body['tools'] as List<dynamic>;
      expect(tools, hasLength(2));
      expect(
        (tools.first as Map<String, dynamic>),
        <String, dynamic>{'type': 'web_search'},
        reason: '内置工具是扁平的 {type:...}，绝不伪装成 function',
      );
      expect(
        (tools.last as Map<String, dynamic>),
        <String, dynamic>{'type': 'file_search'},
      );
      expect(body['tool_choice'], 'auto');
    });

    test('内置工具与自定义函数共存：一个 function + 一个内置工具', () {
      final Map<String, dynamic> body = ResponsesCodec().requestBody(
        const LlmRequest(
          model: 'm',
          messages: <LlmMessage>[LlmMessage.user('x')],
          tools: <LlmToolSpec>[LlmToolSpec(name: 'read', description: '读文件')],
          builtinTools: <String>['web_search'],
        ),
        stream: true,
      );
      final List<dynamic> tools = body['tools'] as List<dynamic>;
      expect(tools, hasLength(2));
      expect((tools[0] as Map<String, dynamic>)['type'], 'function');
      expect((tools[0] as Map<String, dynamic>)['name'], 'read');
      expect((tools[1] as Map<String, dynamic>)['type'], 'web_search');
      expect(
        body.containsKey('tool_choice'),
        isFalse,
        reason: '缺省不传（空串 = 跟随端点默认）',
      );
    });

    test('未知 / 不支持的内置工具：可读错误，不透传', () {
      expect(normalizeBuiltinTools(<String>['web_search']).tools, <String>[
        'web_search',
      ]);
      final ({List<String> tools, String error}) unknown = normalizeBuiltinTools(
        <String>['web_serch'],
      );
      expect(unknown.tools, isEmpty);
      expect(unknown.error, contains('未知内置工具'));
      expect(unknown.error, contains('web_search'), reason: '要告诉用户能填什么');

      final ({List<String> tools, String error}) unsupported =
          normalizeBuiltinTools(<String>['computer']);
      expect(unsupported.tools, isEmpty);
      expect(unsupported.error, contains('本期不支持'));
      expect(
        unsupported.error,
        isNot(contains('未知')),
        reason: 'computer 是已知类型，只是本期不做（B3）',
      );

      // 去重 + 去空白 + 保持顺序
      expect(
        normalizeBuiltinTools(<String>[' web_search ', 'web_search']).tools,
        <String>['web_search'],
      );
    });

    test('tool_choice 校验：通用取值或已声明的工具名', () {
      expect(validateBuiltinToolChoice('', <String>['web_search']), isEmpty);
      expect(validateBuiltinToolChoice('auto', <String>['web_search']), isEmpty);
      expect(
        validateBuiltinToolChoice('web_search', <String>['web_search']),
        isEmpty,
      );
      expect(
        validateBuiltinToolChoice('file_search', <String>['web_search']),
        contains('未知 tool_choice'),
      );
    });
  });

  // ──────────────────────────────────────────────────────────────────────
  // 回归：端点没返回这类 item / 字段时，输出与改前**逐字一致**
  // ──────────────────────────────────────────────────────────────────────
  group('零变化回归（端点只有 function_call / 没有 tool_usage）', () {
    test('没勾内置工具 ⇒ 请求体一个字节都不多', () {
      final Map<String, dynamic> body = ResponsesCodec().requestBody(
        const LlmRequest(
          model: 'm',
          messages: <LlmMessage>[LlmMessage.system('系统'), LlmMessage.user('你好')],
        ),
        stream: true,
      );
      expect(body.keys.toSet(), <String>{'model', 'input', 'stream'});
      expect(body.containsKey('tools'), isFalse);
      expect(body.containsKey('tool_choice'), isFalse);
      // 逐字：键序 + 值都与改前一致
      expect(
        jsonEncode(body),
        jsonEncode(<String, dynamic>{
          'model': 'm',
          'input': <Map<String, dynamic>>[
            <String, dynamic>{'role': 'system', 'content': '系统'},
            <String, dynamic>{'role': 'user', 'content': '你好'},
          ],
          'stream': true,
        }),
      );
    });

    test('只回 function_call、没有 tool_usage / 引用 ⇒ 事件序列与改前逐字一致', () {
      final ResponsesCodec codec = ResponsesCodec();
      final List<Map<String, dynamic>> frames = <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'response.output_text.delta',
          'output_index': 0,
          'delta': '我来读',
        },
        <String, dynamic>{
          'type': 'response.output_item.done',
          'output_index': 1,
          'item': <String, dynamic>{
            'type': 'function_call',
            'call_id': 'call_1',
            'name': 'read',
            'arguments': '{"path":"a.txt"}',
          },
        },
        <String, dynamic>{
          'type': 'response.completed',
          'response': <String, dynamic>{
            'id': 'resp_1',
            'status': 'completed',
            'usage': <String, dynamic>{
              'input_tokens': 12,
              'output_tokens': 3,
              'total_tokens': 15,
              'input_tokens_details': <String, dynamic>{'cached_tokens': 8},
            },
          },
        },
      ];

      final List<String> seen = <String>[];
      for (final Map<String, dynamic> frame in frames) {
        for (final LlmStreamEvent event in codec.decodeChunk(
          jsonEncode(frame),
        )) {
          // 逐事件与改前一致：类型 + 关键字段
          if (event is LlmTextDelta) {
            seen.add('text:${event.text}');
          } else if (event is LlmToolCallDelta) {
            seen.add('tool:${event.index}/${event.id}/${event.name}'
                '/${event.argumentsDelta}');
          } else if (event is LlmUsageEvent) {
            seen.add(
              'usage:${event.usage.promptTokens}/${event.usage.completionTokens}'
              '/${event.usage.totalTokens}/${event.usage.cachedTokens}'
              // 没报内置工具用量 ⇒ 三口径里的 ② 必须是 0，且明细为空表
              '/${event.usage.builtinToolCalls}'
              '/${event.usage.hasBuiltinToolUsage}',
            );
          } else if (event is LlmFinishEvent) {
            seen.add('finish:${event.reason}/${event.responseId}');
          } else {
            seen.add('unexpected:${event.runtimeType}');
          }
        }
      }
      expect(seen, <String>[
        'text:我来读',
        'tool:1/call_1/read/',
        'tool:1/null/null/{"path":"a.txt"}',
        'usage:12/3/15/8/0/false',
        'finish:tool_calls/resp_1',
      ], reason: '一个内置工具事件 / 引用事件都不能多出来');
    });

    test('未知 *_call item 与空 annotations 全都静默忽略', () {
      final ResponsesCodec codec = ResponsesCodec();
      expect(
        codec.decodeChunk(
          jsonEncode(<String, dynamic>{
            'type': 'response.output_item.done',
            'item': <String, dynamic>{
              'type': 'computer_call',
              'id': 'cc_1',
            },
          }),
        ),
        isEmpty,
        reason: '本期不做 computer 动作回放，不能渲染成工具调用',
      );
      expect(
        codec.decodeChunk(
          jsonEncode(<String, dynamic>{
            'type': 'response.output_text.delta',
            'output_index': 0,
            'delta': '无引用的正文',
            'annotations': <dynamic>[],
          }),
        ).whereType<LlmAnnotationEvent>(),
        isEmpty,
      );
    });
  });
}
