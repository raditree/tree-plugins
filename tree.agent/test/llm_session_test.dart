import 'package:test/test.dart';
import 'ported_core.dart';

import 'fake_transport.dart';

void main() {
  LlmSession session(
    FakeTransport transport, {
    ToolRunner? tools,
    int maxSeqlen = 128000,
    int? maxOutputTokens,
    double tokenScale = defaultTokenScale,
    ToolResultGate? gate,
    Future<List<LlmMessage>?> Function({required bool force})? compact,
    Future<List<LlmMessage>?> Function()? replace,
    ToolImageResolver? imagesFor,
    ToolMediaResolver? mediaFor,
    ResponseChain? chain,
    bool inlineToolMedia = false,
    void Function(String message)? log,
  }) => LlmSession(
    transport: transport,
    model: 'demo',
    toolRunner: tools ?? const EmptyToolRunner(),
    maxSeqlen: maxSeqlen,
    maxOutputTokens: maxOutputTokens,
    tokenScale: tokenScale,
    resultGate: gate,
    compactContext: compact,
    replaceContext: replace,
    imagesFor: imagesFor,
    mediaFor: mediaFor,
    chain: chain,
    inlineToolMedia: inlineToolMedia,
    log: log,
  );

  Future<List<AgentEvent>> collect(Stream<AgentEvent> stream) =>
      stream.toList();

  group('纯文本生成', () {
    test('正文增量按序产出，最后以 finish_reason 结束', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        textScript('你好，世界！'),
      ]);
      final List<AgentEvent> events = await collect(
        session(transport).run(
          messages: <LlmMessage>[const LlmMessage.user('hi')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      final String text = events
          .whereType<AgentText>()
          .map((AgentText e) => e.delta)
          .join();
      expect(text, '你好，世界！');
      expect(events.whereType<AgentUsage>(), hasLength(1));
      expect((events.last as AgentDone).finishReason, 'stop');
      expect((events.last as AgentDone).cancelled, isFalse);
      expect(transport.turnsUsed, 1);
    });

    test('每个请求都带会话亲和标识（值 = sessionId，由端点规则决定请求头）', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        textScript('好'),
      ]);
      await collect(
        session(transport).run(
          messages: <LlmMessage>[const LlmMessage.user('hi')],
          agentId: 'a',
          sessionId: 'ses_abc',
          isCancelled: () => false,
        ),
      );
      expect(transport.requests.single.sessionId, 'ses_abc');
    });

    test('usage 映射符合前端口径（prompt=上下文长度，completion=累计）', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        textScript('abc'),
      ]);
      final List<AgentEvent> events = await collect(
        session(transport).run(
          messages: <LlmMessage>[const LlmMessage.user('hi')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      final Map<String, dynamic> usage =
          (events.whereType<AgentUsage>().first).usage;
      expect(usage['prompt_tokens'], 100);
      expect(usage['completion_tokens'], 7);
      expect(usage['total_tokens'], 107);
      expect(usage['max_tokens'], 128000);
      expect(usage.containsKey('estimated'), isFalse);
    });

    test('端点没给 usage 时用本地估算并标注 estimated', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        textScript('你好你好', withUsage: false),
      ]);
      final List<AgentEvent> events = await collect(
        session(transport).run(
          messages: <LlmMessage>[const LlmMessage.user('你好吗')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      final Map<String, dynamic> usage =
          (events.whereType<AgentUsage>().first).usage;
      expect(usage['estimated'], isTrue);
      expect(usage['prompt_tokens'], greaterThan(0));
      expect(usage['completion_tokens'], greaterThan(0));
    });
  });

  group('工具循环', () {
    test('分片的工具调用被拼接、解析、执行并回灌', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(
          name: 'read_file',
          arguments: '{"path":"a/b.txt","n":2}',
        ),
        textScript('读到了'),
      ]);
      final FakeToolRunner tools = FakeToolRunner(
        specs: const <ToolSpec>[
          ToolSpec(name: 'read_file', description: '读文件'),
        ],
        result: '文件内容',
      );
      final List<AgentEvent> events = await collect(
        session(transport, tools: tools).run(
          messages: <LlmMessage>[const LlmMessage.user('读 a/b.txt')],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );

      final AgentToolStart start = events.whereType<AgentToolStart>().single;
      expect(start.name, 'read_file');
      expect(start.arguments, <String, dynamic>{'path': 'a/b.txt', 'n': 2});
      expect(start.callId, 'call_1');
      final AgentToolEnd end = events.whereType<AgentToolEnd>().single;
      expect(end.result, '文件内容');
      expect(end.id, start.id);
      expect(
        events.whereType<AgentText>().map((AgentText e) => e.delta).join(),
        '读到了',
        reason: '工具跑完还要继续生成最终回答',
      );

      // 第二次请求必须带上 assistant 的 tool_calls 与配对的 tool 结果
      final List<LlmMessage> second = transport.requests[1].messages;
      final LlmMessage assistant = second.firstWhere(
        (LlmMessage m) => m.toolCalls.isNotEmpty,
      );
      expect(assistant.toolCalls.single.name, 'read_file');
      expect(assistant.toolCalls.single.id, 'call_1');
      final LlmMessage result = second.firstWhere(
        (LlmMessage m) => m.isToolResult,
      );
      expect(result.toolCallId, 'call_1');
      expect(result.content, '文件内容');

      // 工具收到的调用上下文
      expect(tools.invocations.single.agentId, 'agt');
      expect(tools.invocations.single.sessionId, 'ses');
      expect(tools.invocations.single.rawArguments, '{"path":"a/b.txt","n":2}');
      expect(events.last, isA<AgentDone>());
    });

    test('工具抛异常不中断本轮：回灌错误结果后继续', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'boom', arguments: '{}'),
        textScript('兜住了'),
      ]);
      final List<AgentEvent> events = await collect(
        session(transport, tools: FakeToolRunner(shouldThrow: true)).run(
          messages: <LlmMessage>[const LlmMessage.user('x')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      expect(
        events.whereType<AgentToolEnd>().single.result,
        contains('工具执行异常'),
      );
      expect(
        events.whereType<AgentText>().map((AgentText e) => e.delta).join(),
        '兜住了',
      );
    });

    test('参数不是合法 JSON 时仍发卡片，arguments 为空 Map 且保留原文', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'bad', arguments: '{不是 json'),
        textScript('ok'),
      ]);
      final FakeToolRunner tools = FakeToolRunner();
      final List<AgentEvent> events = await collect(
        session(transport, tools: tools).run(
          messages: <LlmMessage>[const LlmMessage.user('x')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      expect(events.whereType<AgentToolStart>().single.arguments, isEmpty);
      expect(tools.invocations.single.rawArguments, '{不是 json');
    });

    test('不再有轮次上限（Q8）：模型一直要工具就一直跑，直到给出最终文本', () async {
      const int rounds = 30;
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        for (int i = 0; i < rounds; i++)
          toolCallScript(name: 'loop', arguments: '{}', callId: 'call_$i'),
        textScript('终于收工'),
      ]);
      final List<AgentEvent> events = await collect(
        session(
          transport,
          tools: FakeToolRunner(
            specs: const <ToolSpec>[ToolSpec(name: 'loop', description: 'l')],
          ),
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('x')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      expect(events.whereType<AgentToolStart>(), hasLength(rounds));
      expect(events.whereType<AgentError>(), isEmpty);
      expect(
        events.whereType<AgentText>().map((AgentText e) => e.delta).join(),
        '终于收工',
      );
      expect(transport.turnsUsed, rounds + 1);
    });
  });


  group('工具读到的图像（read 认出来的图片）', () {
    test('这一批结果之后追加一条带图像块的 user 消息', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'read', arguments: '{"path":".input/a.png"}'),
        textScript('看到了'),
      ]);
      final FakeToolRunner tools = FakeToolRunner(
        specs: const <ToolSpec>[
          ToolSpec(name: 'read', description: '读文件'),
        ],
        result: '（图像）.input/a.png：PNG 808×88',
        images: const <ToolImagePayload>[
          ToolImagePayload(
            path: '.input/a.png',
            mime: 'image/png',
            base64: 'AAAA',
          ),
        ],
      );
      final List<String> asked = <String>[];
      final List<AgentEvent> events = await collect(
        session(
          transport,
          tools: tools,
          imagesFor: (String path) async {
            asked.add(path);
            return <LlmContentPart>[
              LlmContentPart.imageUrl('data:image/png;base64,AAAA'),
            ];
          },
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('看一眼 a.png')],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );

      expect(asked, <String>['.input/a.png'], reason: '路径要交给引擎去解析成内容块');
      // 字节随事件交给存储层 ⇒ **base64 写进会话库**，后面轮次还能回放
      final AgentToolEnd end = events.whereType<AgentToolEnd>().single;
      expect(end.images.single['path'], '.input/a.png');
      expect(end.images.single['mime'], 'image/png');
      expect(end.images.single['base64'], 'AAAA');
      final List<LlmMessage> second = transport.requests[1].messages;
      final int toolAt = second.indexWhere((LlmMessage m) => m.isToolResult);
      final int imageAt = second.lastIndexWhere(
        (LlmMessage m) => m.contentParts.isNotEmpty,
      );
      expect(toolAt, greaterThanOrEqualTo(0));
      expect(
        imageAt,
        greaterThan(toolAt),
        reason: '同一批的 tool 消息必须紧跟那条 assistant（中间插 user 会被端点 400），'
            '图像只能排在整批之后',
      );
      expect(second[imageAt].role, LlmRole.user);
      expect(
        second[imageAt].contentParts.single.imageDataUrl,
        'data:image/png;base64,AAAA',
      );
      expect(events.last, isA<AgentDone>());
    });

    test('Responses：图像挂在工具结果项上，不再追加 user 消息', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'read', arguments: '{"path":".input/a.png"}'),
        textScript('看到了'),
      ]);
      final FakeToolRunner tools = FakeToolRunner(
        specs: const <ToolSpec>[
          ToolSpec(name: 'read', description: '读文件'),
        ],
        result: '（图像）.input/a.png：PNG 808×88',
        images: const <ToolImagePayload>[
          ToolImagePayload(
            path: '.input/a.png',
            mime: 'image/png',
            base64: 'AAAA',
          ),
        ],
      );
      await collect(
        session(
          transport,
          tools: tools,
          inlineToolMedia: true,
          imagesFor: (String path) async => <LlmContentPart>[
            LlmContentPart.imageUrl('data:image/png;base64,AAAA'),
          ],
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('看一眼 a.png')],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );
      final List<LlmMessage> second = transport.requests[1].messages;
      final LlmMessage tool = second.lastWhere(
        (LlmMessage m) => m.isToolResult,
      );
      expect(
        tool.contentParts.single.imageDataUrl,
        'data:image/png;base64,AAAA',
        reason: 'function_call_output.output 可以直接带 input_image',
      );
      expect(
        second.where((LlmMessage m) => m.role == LlmRole.user).length,
        1,
        reason: '只应有最初那条 user 消息，不再为图像追加一条',
      );
    });

    test('上传这条路走不通：回退内联（手里就有字节），模型照样看得见', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'read', arguments: '{"path":".input/a.png"}'),
        textScript('好'),
      ]);
      final FakeToolRunner tools = FakeToolRunner(
        specs: const <ToolSpec>[
          ToolSpec(name: 'read', description: '读文件'),
        ],
        result: '（图像）.input/a.png：PNG 808×88',
        images: const <ToolImagePayload>[
          ToolImagePayload(
            path: '.input/a.png',
            mime: 'image/png',
            base64: 'AAAA',
          ),
        ],
      );
      await collect(
        session(
          transport,
          tools: tools,
          // 视觉接线了，但解析不出（端点不支持上传 / 超限）
          imagesFor: (String path) async => const <LlmContentPart>[],
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('看一眼 a.png')],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );
      final LlmMessage image = transport.requests[1].messages.last;
      expect(image.role, LlmRole.user);
      expect(
        image.contentParts.single.imageDataUrl,
        'data:image/png;base64,AAAA',
        reason: '有字节就内联：不因为上传失败把"看得见"降级成"看不见"',
      );
    });

    test('视觉没开 / 送不进去：如实说明，不让模型以为自己看见了', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'read', arguments: '{"path":".input/a.png"}'),
        textScript('好'),
      ]);
      final FakeToolRunner tools = FakeToolRunner(
        specs: const <ToolSpec>[
          ToolSpec(name: 'read', description: '读文件'),
        ],
        result: '（图像）.input/a.png：PNG 808×88',
        images: const <ToolImagePayload>[
          ToolImagePayload(
            path: '.input/a.png',
            mime: 'image/png',
            base64: 'AAAA',
          ),
        ],
      );
      // 不传 imagesFor ⇒ 等于视觉没接线
      await collect(
        session(transport, tools: tools).run(
          messages: <LlmMessage>[const LlmMessage.user('看一眼 a.png')],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );

      final LlmMessage note = transport.requests[1].messages.last;
      expect(note.role, LlmRole.user);
      expect(note.content, contains('没能作为图像送进本模型'));
      expect(note.content, contains('.input/a.png'));
      expect(note.content, contains('offset / length'), reason: '要给出能取到内容的路');
      expect(note.contentParts, isEmpty);
    });
  });

  group('工具读到的音频 / 视频', () {
    const ToolMediaPayload clip = ToolMediaPayload(
      path: '.input/a.mp4',
      mime: 'video/mp4',
      kind: 'video',
      size: 1024,
    );

    test('Responses：上传成功 ⇒ 工具结果项带 file 引用，不再追加 user 消息', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'read', arguments: '{"path":".input/a.mp4"}'),
        textScript('看完了'),
      ]);
      final FakeToolRunner tools = FakeToolRunner(
        specs: const <ToolSpec>[
          ToolSpec(name: 'read', description: '读文件'),
        ],
        result: '（MP4 视频）.input/a.mp4',
        media: const <ToolMediaPayload>[clip],
      );
      final List<String> uploaded = <String>[];
      await collect(
        session(
          transport,
          tools: tools,
          inlineToolMedia: true,
          mediaFor: (ToolMediaPayload media) async {
            uploaded.add(media.path);
            return 'file-video-1';
          },
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('看一下视频')],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );
      expect(uploaded, <String>['.input/a.mp4']);
      final List<LlmMessage> second = transport.requests[1].messages;
      final LlmMessage tool = second.lastWhere(
        (LlmMessage m) => m.isToolResult,
      );
      expect(tool.contentParts.single.fileId, 'file-video-1');
      expect(
        second.where((LlmMessage m) => m.role == LlmRole.user).length,
        1,
        reason: '媒体挂在结果项上，不该再追加 user 消息',
      );
    });

    test('chat：没有媒体内容块 ⇒ 批后如实说明，不盲目发文件块', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'read', arguments: '{"path":".input/a.mp4"}'),
        textScript('好'),
      ]);
      final FakeToolRunner tools = FakeToolRunner(
        specs: const <ToolSpec>[
          ToolSpec(name: 'read', description: '读文件'),
        ],
        result: '（MP4 视频）.input/a.mp4',
        media: const <ToolMediaPayload>[clip],
      );
      await collect(
        session(
          transport,
          tools: tools,
          // chat 下即便接线了也不该上传 / 发文件块
          mediaFor: (ToolMediaPayload media) async => 'file-should-not-be-used',
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('看一下视频')],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );
      final List<LlmMessage> second = transport.requests[1].messages;
      final LlmMessage note = second.last;
      expect(note.role, LlmRole.user);
      expect(note.content, contains('没能作为媒体送进本模型'));
      expect(note.content, contains('.input/a.mp4'));
      expect(note.contentParts, isEmpty);
    });

    test('Responses：上传失败 ⇒ 批后如实说明', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'read', arguments: '{"path":".input/a.mp4"}'),
        textScript('好'),
      ]);
      final FakeToolRunner tools = FakeToolRunner(
        specs: const <ToolSpec>[
          ToolSpec(name: 'read', description: '读文件'),
        ],
        result: '（MP4 视频）.input/a.mp4',
        media: const <ToolMediaPayload>[clip],
      );
      await collect(
        session(
          transport,
          tools: tools,
          inlineToolMedia: true,
          mediaFor: (ToolMediaPayload media) async => null,
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('看一下视频')],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );
      final List<LlmMessage> second = transport.requests[1].messages;
      final LlmMessage tool = second.lastWhere(
        (LlmMessage m) => m.isToolResult,
      );
      expect(tool.contentParts, isEmpty, reason: '没有 file_id 就不该造内容块');
      expect(second.last.content, contains('没能作为媒体送进本模型'));
    });
  });

  group('Responses 增量上下文（previous_response_id）', () {
    const LlmMessage sys = LlmMessage.system('sys');
    const LlmMessage u1 = LlmMessage.user('u1');
    const LlmMessage u2 = LlmMessage.user('u2');
    const LlmMessage assistant1 = LlmMessage(
      role: LlmRole.assistant,
      content: '好',
    );

    Future<void> firstTurn(
      FakeTransport transport,
      ResponseChain chain, {
      void Function(String message)? log,
    }) => collect(
      session(transport, chain: chain, log: log).run(
        messages: const <LlmMessage>[sys, u1],
        agentId: 'agt',
        sessionId: 'ses',
        isCancelled: () => false,
      ),
    );

    FakeTransport okTransport(String id, String text) =>
        FakeTransport(<List<LlmStreamEvent>>[
          <LlmStreamEvent>[
            LlmTextDelta(text),
            LlmFinishEvent('stop', responseId: id),
          ],
        ]);

    test('前缀未变：第二轮只发新增消息并带 previous_response_id', () async {
      final ResponseChain chain = ResponseChain(modelKey: 'demo|x');
      await firstTurn(okTransport('resp_1', '好'), chain);
      expect(chain.responseId, 'resp_1');
      expect(
        chain.coveredCount,
        3,
        reason: 'system + user1 + 模型最终正文都已在服务端上下文里',
      );

      final FakeTransport second = okTransport('resp_2', '嗯');
      await collect(
        session(second, chain: chain).run(
          messages: const <LlmMessage>[sys, u1, assistant1, u2],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );
      final LlmRequest request = second.requests.single;
      expect(request.previousResponseId, 'resp_1');
      expect(request.inputStart, 3);
      expect(request.chainInput.single.content, 'u2');
      expect(request.messages, hasLength(4), reason: '全量仍留在请求里，供 chat 回退');
    });

    test('前缀被改写（压缩 / 修复）：退回全量且不带 id', () async {
      final ResponseChain chain = ResponseChain(modelKey: 'demo|x');
      await firstTurn(okTransport('resp_1', '好'), chain);

      final FakeTransport second = okTransport('resp_2', '嗯');
      await collect(
        session(second, chain: chain).run(
          messages: const <LlmMessage>[
            LlmMessage.system('sys changed'),
            u1,
            assistant1,
            u2,
          ],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );
      final LlmRequest request = second.requests.single;
      expect(request.previousResponseId, isEmpty);
      expect(request.inputStart, 0);
      expect(request.chainInput, hasLength(4));
    });

    test('previous_response_not_found：自动退回全量重试一次', () async {
      final ResponseChain chain = ResponseChain(modelKey: 'demo|x');
      await firstTurn(okTransport('resp_1', '好'), chain);

      final FakeTransport second = FakeTransport(<List<LlmStreamEvent>>[
        <LlmStreamEvent>[
          const LlmFailureEvent(
            '模型端点返回 HTTP 404：previous_response_not_found'
            '（param=previous_response_id）',
            statusCode: 404,
          ),
        ],
        <LlmStreamEvent>[
          const LlmTextDelta('补'),
          const LlmFinishEvent('stop', responseId: 'resp_2'),
        ],
      ]);
      await collect(
        session(second, chain: chain).run(
          messages: const <LlmMessage>[sys, u1, assistant1, u2],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );
      expect(second.requests, hasLength(2), reason: '先增量失败，再全量重试');
      expect(second.requests[0].previousResponseId, 'resp_1');
      expect(second.requests[1].previousResponseId, isEmpty);
      expect(second.requests[1].inputStart, 0);
      expect(second.requests[1].chainInput, hasLength(4));
      expect(chain.responseId, 'resp_2', reason: '全量重试成功后重新起链');
    });

    test('端点不认识 previous_response_id：停用增量，不再每轮白试', () async {
      final ResponseChain chain = ResponseChain(modelKey: 'demo|x');
      await firstTurn(okTransport('resp_1', '好'), chain);

      final FakeTransport second = FakeTransport(<List<LlmStreamEvent>>[
        <LlmStreamEvent>[
          const LlmFailureEvent(
            '模型端点返回 HTTP 400：unsupported parameter'
            '（param=previous_response_id）',
            statusCode: 400,
          ),
        ],
        <LlmStreamEvent>[
          const LlmTextDelta('补'),
          const LlmFinishEvent('stop', responseId: 'resp_2'),
        ],
      ]);
      await collect(
        session(second, chain: chain).run(
          messages: const <LlmMessage>[sys, u1, assistant1, u2],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );
      expect(second.requests, hasLength(2));
      expect(chain.available, isFalse);
    });

    // 2026-12-13 现场原文。端点没说 "unsupported"，而是说"这需要原生 Responses
    // 目标 / 翻译路由要全量对话"——旧判定认不出这种措辞，于是 available 永远为
    // true：每两跳带一次 previous_response_id 撞一次 400，且被拒那跳回退 chat
    // （带明文 reasoning_content，输入近翻倍）。实测增量 14 次 / 回退 14 次、零成功。
    test('路由级拒绝（requires a native Responses target）⇒ 同样停用增量', () async {
      const String rejected =
          '模型端点返回 HTTP 400：{"type":"error","error":{"type":'
          '"invalid_request_error","message":"previous_response_id: requires a '
          'native Responses target; portable routing requires the full '
          'conversation in input"}}';
      final List<String> logs = <String>[];
      final ResponseChain chain = ResponseChain(modelKey: 'demo|x');
      await firstTurn(okTransport('resp_1', '好'), chain);

      final FakeTransport second = FakeTransport(<List<LlmStreamEvent>>[
        <LlmStreamEvent>[const LlmFailureEvent(rejected, statusCode: 400)],
        <LlmStreamEvent>[
          const LlmTextDelta('补'),
          const LlmFinishEvent('stop', responseId: 'resp_2'),
        ],
      ]);
      final List<AgentEvent> events = await collect(
        session(second, chain: chain, log: logs.add).run(
          messages: const <LlmMessage>[sys, u1, assistant1, u2],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );
      expect(
        chain.available,
        isFalse,
        reason: '结构性拒绝必须永久停用；只清链会让它每两跳重犯一次',
      );
      expect(second.requests, hasLength(2), reason: '同轮退回全量重试一次');
      expect(second.requests[1].previousResponseId, isEmpty);
      expect(
        logs.any((String l) => l.contains('已停用增量上下文')),
        isTrue,
        reason: '停用这件事必须留痕，否则下次又只能靠 usage 反推',
      );
      expect(
        events.whereType<AgentError>(),
        isEmpty,
        reason: '重试成功 ⇒ 用户不该看到错误',
      );
    });

    // 2026-12-12 现场：会话 ses_1797068966743_7ac043_c 的相邻两跳输入在 44 万 / 80 万
    // 间严格交替（usage.jsonl 逐条可查），而当时**一条日志都没有**——`LlmAgentEngine`
    // 构造时漏了 `log:`，引擎与会话里所有 `log?.call(...)` 全静默，只能从 usage 反推
    // "哪一跳是全量、哪一跳是增量"。这两条用例钉住"每一跳都必须留下可定性的日志"。
    test('每跳都留日志：全量跳标 full，增量跳标条数与 previous_response_id', () async {
      final List<String> logs = <String>[];
      final ResponseChain chain = ResponseChain(modelKey: 'demo|x');
      await firstTurn(okTransport('resp_1', '好'), chain, log: logs.add);
      expect(
        logs.where((String l) => l.startsWith('请求已发出：')).single,
        allOf(
          contains('agent=agt'),
          contains('session=ses'),
          contains('turn=0'),
          contains('上下文消息=2'),
          contains('字符='),
          contains('链=full'),
        ),
        reason: '首跳没有链可用 ⇒ 必须是全量，且要能归到 agent/session',
      );

      final FakeTransport second = okTransport('resp_2', '嗯');
      await collect(
        session(second, chain: chain, log: logs.add).run(
          messages: const <LlmMessage>[sys, u1, assistant1, u2],
          agentId: 'agt',
          sessionId: 'ses',
          isCancelled: () => false,
        ),
      );
      expect(
        logs.where((String l) => l.startsWith('请求已发出：')).last,
        allOf(
          contains('上下文消息=4'),
          contains('链=增量 1/4 条'),
          contains('previous_response_id=resp_1'),
        ),
        reason: '前缀未变的那一跳只发增量，日志必须说清"只发了 1/4 条"',
      );
    });

    test('未接 log 时不产出任何日志（接线是可选项，不接线不能崩）', () async {
      final ResponseChain chain = ResponseChain(modelKey: 'demo|x');
      await firstTurn(okTransport('resp_1', '好'), chain);
      expect(chain.responseId, 'resp_1', reason: '不接日志也要照常跑完并推进链');
    });
  });

  group('失败与取消', () {
    test('传输失败 → AgentError + AgentDone（不再继续请求）', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        <LlmStreamEvent>[
          const LlmTextDelta('半截'),
          const LlmFailureEvent(
            '模型端点返回 HTTP 401：invalid api key',
            statusCode: 401,
          ),
        ],
      ]);
      final List<AgentEvent> events = await collect(
        session(transport).run(
          messages: <LlmMessage>[const LlmMessage.user('x')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      expect((events.whereType<AgentError>().single).message, contains('401'));
      expect(events.last, isA<AgentDone>());
      expect(transport.turnsUsed, 1);
    });

    test('取消 → AgentDone(cancelled: true) 且不再产生请求', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        textScript('不会到这里'),
      ]);
      final List<AgentEvent> events = await collect(
        session(transport).run(
          messages: <LlmMessage>[const LlmMessage.user('x')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => true,
        ),
      );
      expect(events, hasLength(1));
      expect((events.single as AgentDone).cancelled, isTrue);
      expect(transport.requests, isEmpty);
    });
  });

  group('上下文裁剪', () {
    test('超预算时按 user 边界裁掉最早的历史，并保证 tool 配对不被拆散', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        textScript('ok'),
      ]);
      final String longText = 'x' * 3000; // 约 750 token
      final List<LlmMessage> messages = <LlmMessage>[
        const LlmMessage.system('系统提示'),
        LlmMessage.user(longText),
        const LlmMessage.assistant('第一轮回答'),
        // 一组"工具调用 + 结果"（应与所属 user 轮一起被裁掉）
        const LlmMessage(
          role: LlmRole.assistant,
          toolCalls: <LlmToolCall>[
            LlmToolCall(id: 'call_x', name: 'read', arguments: '{}'),
          ],
        ),
        const LlmMessage.toolResult(content: '结果', toolCallId: 'call_x'),
        const LlmMessage.user('最后一轮问题'),
      ];
      final List<AgentEvent> events = await collect(
        session(transport, maxSeqlen: 1200, maxOutputTokens: 200).run(
          messages: messages,
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      final List<LlmMessage> sent = transport.requests.single.messages;
      expect(sent.first.role, LlmRole.system, reason: 'system 永不裁剪');
      expect(sent.last.content, '最后一轮问题', reason: '最新一轮永不裁剪');
      expect(sent.any((LlmMessage m) => m.content == longText), isFalse);
      expect(
        sent.any((LlmMessage m) => m.toolCalls.isNotEmpty),
        isFalse,
        reason: 'tool_calls 与其结果必须同进同出',
      );
      expect(sent.any((LlmMessage m) => m.isToolResult), isFalse);
      expect(
        (events.whereType<AgentUsage>().single).usage['trimmed_messages'],
        greaterThan(0),
      );
    });

    test('预算足够时不裁剪', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        textScript('ok'),
      ]);
      await collect(
        session(transport).run(
          messages: <LlmMessage>[
            const LlmMessage.user('短'),
            const LlmMessage.assistant('也短'),
            const LlmMessage.user('最后'),
          ],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      expect(transport.requests.single.messages, hasLength(3));
    });
  });

  group('超长工具结果门控（Q1-②）', () {
    ToolResultGate gate({
      required Future<void> Function(
        String agentId,
        String path,
        String content,
      )
      write,
    }) => ToolResultGate(
      agentId: 'agt',
      thresholdTokens: 800,
      writer: write,
    );

    Future<List<AgentEvent>> runWith(
      FakeTransport transport, {
      required String result,
      required ToolResultGate resultGate,
    }) => collect(
      session(
        transport,
        tools: FakeToolRunner(result: result),
        gate: resultGate,
      ).run(
        messages: <LlmMessage>[const LlmMessage.user('x')],
        agentId: 'agt',
        sessionId: 's',
        isCancelled: () => false,
      ),
    );

    test('超阈值：完整结果落文件，卡片仍是全文，送模型的是提示', () async {
      final String huge = 'x' * 4000; // 4000 字符 @2.0 = 2000 token > 800
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'read', arguments: '{}'),
        textScript('继续'),
      ]);
      final List<String> writes = <String>[];
      final List<AgentEvent> events = await runWith(
        transport,
        result: huge,
        resultGate: gate(
          write: (String agentId, String path, String content) async =>
              writes.add('$agentId|$path|${content.length}'),
        ),
      );
      // 界面/落库：完整结果（AgentToolEnd）
      expect(events.whereType<AgentToolEnd>().single.result, huge);
      // 文件：完整原文 + 约定路径
      final String path =
          '.self/results/read_${ToolResultGate.fingerprint('read', huge)}.result';
      expect(writes.single, 'agt|$path|4000');
      // 模型：提示 + 前 300 字符预览
      final LlmMessage forModel = transport.requests[1].messages.firstWhere(
        (LlmMessage m) => m.isToolResult,
      );
      expect(forModel.content, contains('[工具结果已重定向]'));
      expect(forModel.content, contains('4000 字符'));
      expect(forModel.content, contains(path));
      expect(forModel.content, contains(huge.substring(0, 300)));
      expect(forModel.content, contains('read'));
      expect(forModel.content.length, lessThan(1000));
    });

    test('未超阈值：模型拿到的仍是原文，也不落文件', () async {
      final String small = 'x' * 100;
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'read', arguments: '{}'),
        textScript('继续'),
      ]);
      int writes = 0;
      await runWith(
        transport,
        result: small,
        resultGate: gate(
          write: (String a, String p, String c) async => writes++,
        ),
      );
      expect(writes, 0);
      expect(
        transport.requests[1].messages
            .firstWhere((LlmMessage m) => m.isToolResult)
            .content,
        small,
      );
    });

    test('写入失败 → 退化为按阈值截断（上下文必须有界）', () async {
      final String huge = 'y' * 4000;
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'read', arguments: '{}'),
        textScript('继续'),
      ]);
      final List<AgentEvent> events = await runWith(
        transport,
        result: huge,
        resultGate: gate(
          write: (String a, String p, String c) async =>
              throw StateError('磁盘满了'),
        ),
      );
      expect(events.whereType<AgentToolEnd>().single.result, huge);
      final String forModel = transport.requests[1].messages
          .firstWhere((LlmMessage m) => m.isToolResult)
          .content;
      expect(
        forModel,
        startsWith('y' * 1600),
        reason: '800 token × 2.0 = 1600 字符',
      );
      expect(forModel, contains('已截断至'));
      expect(forModel.length, lessThan(huge.length));
    });
  });

  group('工具循环内压缩与超限重试（Q1-③）', () {
    test('每轮 API 调用前问一次压缩钩子；压动后重建的上下文不丢在途工具轨迹', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'noop', arguments: '{}'),
        textScript('done'),
      ]);
      final List<bool> asks = <bool>[];
      int turn = 0;
      final List<AgentEvent> events = await collect(
        session(
          transport,
          tools: FakeToolRunner(
            specs: const <ToolSpec>[ToolSpec(name: 'noop', description: 'n')],
          ),
          compact: ({required bool force}) async {
            asks.add(force);
            turn++;
            // 第二轮才"压动"（模拟工具轨迹把上下文顶过阈值）：压完给一份新的基础上下文
            if (turn < 2) return null;
            return <LlmMessage>[const LlmMessage.system('摘要后的基础上下文')];
          },
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('x')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      expect(asks, <bool>[false, false], reason: '每轮各问一次，都不是强制压缩');
      final List<LlmMessage> second = transport.requests[1].messages;
      expect(second.first.content, '摘要后的基础上下文');
      expect(
        second.any((LlmMessage m) => m.toolCalls.isNotEmpty),
        isTrue,
        reason: '在途的 tool_calls 不能因为重建上下文而丢',
      );
      expect(
        second.any((LlmMessage m) => m.isToolResult),
        isTrue,
        reason: '在途的工具结果不能因为重建上下文而丢',
      );
      expect(
        events.whereType<AgentText>().map((AgentText e) => e.delta).join(),
        'done',
      );
    });

    test('replaceContext：整体替换时清空在途工具轨迹（handover 语义）', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        toolCallScript(name: 'noop', arguments: '{}'),
        textScript('done'),
      ]);
      int calls = 0;
      final List<AgentEvent> events = await collect(
        session(
          transport,
          tools: FakeToolRunner(
            specs: const <ToolSpec>[ToolSpec(name: 'noop', description: 'n')],
          ),
          replace: () async {
            calls++;
            // 第一轮正常；第二轮（工具批之后）整体替换。
            if (calls < 2) return null;
            return <LlmMessage>[const LlmMessage.system('交接后的上下文')];
          },
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('x')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      final List<LlmMessage> second = transport.requests[1].messages;
      expect(
        second,
        hasLength(1),
        reason: 'handover 后旧轨迹（含 tool_calls / tool 结果）必须整体消失',
      );
      expect(second.single.content, '交接后的上下文');
      expect(
        events.whereType<AgentText>().map((AgentText e) => e.delta).join(),
        'done',
      );
    });

    test('端点报上下文超限：强制压缩一次并重试该轮', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        <LlmStreamEvent>[
          const LlmFailureEvent(
            'maximum context length is 8192 tokens',
            statusCode: 400,
          ),
        ],
        textScript('压缩后成功'),
      ]);
      final List<bool> forces = <bool>[];
      final List<AgentEvent> events = await collect(
        session(
          transport,
          compact: ({required bool force}) async {
            forces.add(force);
            if (!force) return null;
            return <LlmMessage>[const LlmMessage.user('重建后的上下文')];
          },
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('x')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      expect(forces.first, isFalse, reason: '轮首那次是常规检查，不是强制压缩');
      expect(
        forces.where((bool force) => force),
        hasLength(1),
        reason: '重试时强制压一次',
      );
      expect(events.whereType<AgentError>(), isEmpty, reason: '重试成功不该报错');
      expect(
        events.whereType<AgentText>().map((AgentText e) => e.delta).join(),
        '压缩后成功',
      );
      expect(transport.turnsUsed, 2);
      expect(transport.requests[1].messages.single.content, '重建后的上下文');
    });

    test('超限重试只给一次：再失败如实报错', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        for (int i = 0; i < 4; i++)
          <LlmStreamEvent>[
            const LlmFailureEvent('exceeds the available context size'),
          ],
      ]);
      final List<bool> forces = <bool>[];
      final List<AgentEvent> events = await collect(
        session(
          transport,
          compact: ({required bool force}) async {
            forces.add(force);
            if (!force) return null;
            return <LlmMessage>[const LlmMessage.user('重建后的上下文')];
          },
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('x')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      expect(forces.where((bool f) => f).length, 1, reason: '整轮只强制压一次');
      expect(
        (events.whereType<AgentError>().single).message,
        contains('exceeds the available context size'),
      );
      expect(transport.turnsUsed, 2);
    });

    test('不是超限的失败不触发压缩重试', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        <LlmStreamEvent>[
          const LlmFailureEvent('invalid api key', statusCode: 401),
        ],
      ]);
      int asks = 0;
      final List<AgentEvent> events = await collect(
        session(
          transport,
          compact: ({required bool force}) async {
            asks++;
            return <LlmMessage>[const LlmMessage.user('不该重建')];
          },
        ).run(
          messages: <LlmMessage>[const LlmMessage.user('x')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      expect(asks, 1, reason: '只有轮首那一次检查，失败后不再压缩');
      expect(
        (events.whereType<AgentError>().single).message,
        contains('invalid api key'),
      );
      expect(transport.turnsUsed, 1);
    });
  });

  group('token_scale 学习口径（Q1-①）', () {
    test('真实 usage 夹带本次请求的上下文字符数', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        textScript('abc'),
      ]);
      final List<AgentEvent> events = await collect(
        session(transport).run(
          messages: <LlmMessage>[const LlmMessage.user('hello')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      final Map<String, dynamic> usage =
          (events.whereType<AgentUsage>().first).usage;
      expect(usage[LlmSession.contextCharsKey], 5);
    });

    test('没有 usage 的端点不带该键（只读不写）', () async {
      final FakeTransport transport = FakeTransport(<List<LlmStreamEvent>>[
        textScript('abc', withUsage: false),
      ]);
      final List<AgentEvent> events = await collect(
        session(transport).run(
          messages: <LlmMessage>[const LlmMessage.user('hello')],
          agentId: 'a',
          sessionId: 's',
          isCancelled: () => false,
        ),
      );
      final Map<String, dynamic> usage =
          (events.whereType<AgentUsage>().first).usage;
      expect(usage.containsKey(LlmSession.contextCharsKey), isFalse);
      expect(usage['estimated'], isTrue);
    });
  });
}