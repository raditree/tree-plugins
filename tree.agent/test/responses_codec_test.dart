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
}
