import 'dart:convert';

import 'llm_types.dart';
import 'llm_wire_codec.dart';

/// OpenAI **Responses** 协议的编解码。
///
/// 与 `chat/completions` 的差异（字段映射的完整口径见
/// `docs/pluginization/llm-responses-protocol-recon.md`）：
/// - 端点：`{base_url}/responses`；
/// - 消息：`input` 数组；assistant 的工具调用拆成 `function_call` 项，工具结果用
///   `function_call_output`（它的 `output` 可以是字符串，也可以是
///   `input_text` / `input_image` / `input_file` 内容数组——工具因此能**直接**
///   把图像 / 文件交回模型，不必再追加一条 user 消息）；
/// - 工具声明：**扁平** `{type:"function", name, description, parameters}`；
/// - 思考：`reasoning: {effort}`；历史里的 `reasoning_content` **不回传**；
/// - 流式事件：正文 `response.output_text.delta`、思考 `response.reasoning_*_text.delta`、
///   工具调用 `response.output_item.added` + `response.function_call_arguments.delta`、
///   用量与收尾在 `response.completed` / `response.incomplete`。
///
/// **按请求实例化**：工具调用的 name / arguments 可能只出现在 `output_item.done`，
/// 也可能分片到达；这里用小状态去重，避免同一份参数发两遍。
class ResponsesCodec implements LlmWireCodec {
  /// 拼出 Responses 端点（`base_url` 已含 `/responses` 时不重复拼）。
  static String endpointUrlFor(String baseUrl) {
    final String base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return '/responses';
    if (base.endsWith('/responses')) return base;
    return '$base/responses';
  }

  /// 内置工具 item.type → 账单上的工具名（`web_search_call` → `web_search`）。
  ///
  /// 只认这五个（加上审批请求）：其余 `*_call` 一律当未知 **静默忽略**——本期拍板
  /// 不做 `computer` 的动作回放，把它渲染成一行工具调用只会误导用户。
  static const Map<String, String> _builtinItemTools = <String, String>{
    'web_search_call': 'web_search',
    'file_search_call': 'file_search',
    'code_interpreter_call': 'code_interpreter',
    'image_generation_call': 'image_generation',
    'mcp_call': 'mcp',
  };

  /// 已经发过的内置工具 item id（同一个 item 在 added / done / completed 里出现多次）。
  final Set<String> _builtinItemIds = <String>{};

  /// 已经发过的引用（url + 起止位置）：同一份引用会在 delta/done/completed 重复出现。
  final Set<String> _citationKeys = <String>{};

  /// 已经发过 id/name 的 output_index。
  final Set<int> _callMetaSent = <int>{};

  /// 已经发过 arguments 增量的 output_index（有它就不再从 done 补发全文）。
  final Set<int> _argsDeltaSent = <int>{};

  /// 已经从 done / completed 补发过完整 arguments 的 output_index。
  final Set<int> _argsDoneSent = <int>{};

  /// 已经发过正文增量的 output_index。
  final Set<int> _textDeltaSent = <int>{};

  /// 是否收到过任意正文增量（用于"端点只发 completed"的兜底）。
  bool _anyTextDelta = false;

  /// 思考增量只取一个通道（summary 或 raw），避免摘要 + 原文重复。
  String _reasoningChannel = '';

  /// 本跳是否已经收到过思考增量（`reasoning_*_text.delta`）。
  ///
  /// 用于 [replayableReasoningText] 的兜底判据：只有一路增量都没有时，
  /// 才从 item 的 `content` / `summary` 补发正文——否则会与实时渲染重复。
  bool _reasoningDeltaSeen = false;

  /// 已经从 done / completed 发过的推理项 id（避免重复回放）。
  final Set<String> _reasoningItemIds = <String>{};

  bool _sawFunctionCall = false;
  bool _finished = false;

  @override
  String endpointFor(String baseUrl) => ResponsesCodec.endpointUrlFor(baseUrl);

  @override
  Map<String, dynamic> requestBody(LlmRequest request, {required bool stream}) {
    final Map<String, dynamic> body = <String, dynamic>{
      'model': request.model,
      // 有链时只发增量（`messages.sublist(inputStart)`）；chat 回退仍用全量。
      'input': _inputItems(request.chainInput),
      'stream': stream,
    };
    final String previous = request.previousResponseId.trim();
    // `inputStart == 0` 表示全量：此时带 id 会让服务端把同一段再记一遍。
    if (previous.isNotEmpty && request.inputStart > 0) {
      body['previous_response_id'] = previous;
    }
    if (request.tools.isNotEmpty || request.builtinTools.isNotEmpty) {
      body['tools'] = <Map<String, dynamic>>[
        for (final LlmToolSpec tool in request.tools)
          <String, dynamic>{
            'type': 'function',
            'name': tool.name,
            'description': tool.description,
            'parameters': tool.parameters,
          },
        // 内置工具：端点**服务端执行**，形态就是 `{type:"web_search"}` 这一层
        // （不带 `name` / `parameters`，那是 function 才有的字段）。
        //
        // **绝不伪装成 `function`**：`{type:"function", name:"web_search"}`
        // 会被端点当成一个不存在于我们工具表里的自定义函数，直接 400。
        for (final String builtin in request.builtinTools)
          if (_builtinToolBody(builtin) case final Map<String, dynamic> wire)
            wire,
      ];
      // `tool_choice` 只在**显式配置**时才发（缺省 = 端点默认 `auto`）。
      // 内置工具与自定义函数的 choice 取值不通用，所以只在内置工具声明里发。
      final String choice = request.builtinToolChoice.trim();
      if (choice.isNotEmpty && request.builtinTools.isNotEmpty) {
        body['tool_choice'] = choice;
      }
    }
    final int? maxOutput = request.maxOutputTokens;
    if (maxOutput != null && maxOutput > 0) {
      body['max_output_tokens'] = maxOutput;
    }
    final String? effort = request.effectiveEffort;
    if ((effort != null && effort.trim().isNotEmpty) ||
        request.includeReasoning) {
      body['reasoning'] = <String, dynamic>{
        if (effort != null && effort.trim().isNotEmpty) 'effort': effort,
        // 只有要回传推理项时才要摘要：否则多花输出 token，且没有 item 可回传。
        if (request.includeReasoning) 'summary': 'auto',
      };
    }
    if (request.includeReasoning) {
      body['include'] = <String>['reasoning.encrypted_content'];
    }
    if (request.temperature != null) {
      body['temperature'] = request.temperature;
    }
    // 厂商自定义字段最后平铺：允许覆盖上面的缺省（与 chat 的 extra 同口径）。
    body.addAll(request.extra);
    return body;
  }

  /// 内置工具的线形态；不在白名单里返回 null（**静默跳过**而不是抛异常）。
  ///
  /// 为什么这里不再校验一遍：白名单校验在设置层（`normalizeBuiltinTools`）与
  /// 会话构造处各做一次，能走到这里的值已经合法。这里的 null 分支只是**兜底**——
  /// 万一有人手工塞了一个未知类型，宁可不声明（退化成"没勾"），也不能让整轮
  /// 请求 400（那会把一次对话彻底打断）。
  static Map<String, dynamic>? _builtinToolBody(String builtin) {
    final String value = builtin.trim();
    if (!kBuiltinToolTypes.contains(value)) return null;
    return <String, dynamic>{'type': value};
  }

  /// 把与厂商无关的消息翻译成 Responses 的 `input` 项。
  List<Map<String, dynamic>> _inputItems(List<LlmMessage> messages) {
    final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
    for (final LlmMessage message in messages) {
      switch (message.role) {
        case LlmRole.system:
        case LlmRole.user:
          out.add(<String, dynamic>{
            'role': message.role == LlmRole.system ? 'system' : 'user',
            'content': _messageContent(message),
          });
        case LlmRole.assistant:
          // 推理项必须排在它所属的正文 / 工具调用之前；服务端只认原样回传的 item。
          for (final Map<String, dynamic> item in message.reasoningItems) {
            if (_isReplayableReasoning(item)) out.add(item);
          }
          // 正文与工具调用在 Responses 里是**两个独立项**：先正文，再逐个调用。
          if (message.content.trim().isNotEmpty) {
            out.add(<String, dynamic>{
              'role': 'assistant',
              'content': message.content,
            });
          }
          for (final LlmToolCall call in message.toolCalls) {
            out.add(<String, dynamic>{
              'type': 'function_call',
              'call_id': call.id,
              'name': call.name,
              'arguments': call.arguments,
            });
          }
        case LlmRole.tool:
          out.add(<String, dynamic>{
            'type': 'function_call_output',
            'call_id': message.toolCallId ?? '',
            'output': _toolOutput(message),
          });
      }
    }
    return out;
  }

  /// user / system 的 content：无内容块时保持字符串，有块时用内容数组。
  Object _messageContent(LlmMessage message) {
    if (message.contentParts.isEmpty) return message.content;
    return <Map<String, dynamic>>[
      if (message.content.isNotEmpty)
        <String, dynamic>{'type': 'input_text', 'text': message.content},
      ...message.contentParts.map(_contentPart),
    ];
  }

  /// 工具结果的 output：字符串或"文本 + 图像 / 文件"内容数组。
  Object _toolOutput(LlmMessage message) {
    if (message.contentParts.isEmpty) return message.content;
    return <Map<String, dynamic>>[
      if (message.content.isNotEmpty)
        <String, dynamic>{'type': 'input_text', 'text': message.content},
      ...message.contentParts.map(_contentPart),
    ];
  }

  /// 内容块 → Responses 的输入内容项。
  Map<String, dynamic> _contentPart(LlmContentPart part) {
    switch (part.type) {
      case 'file':
        return <String, dynamic>{'type': 'input_file', 'file_id': part.fileId};
      case 'image_url':
        return <String, dynamic>{
          'type': 'input_image',
          'image_url': part.imageDataUrl,
          'detail': 'auto',
        };
      default:
        return <String, dynamic>{'type': 'input_text', 'text': part.text};
    }
  }

  @override
  List<LlmStreamEvent> decodeChunk(String payload) {
    if (payload.trim().isEmpty) return const <LlmStreamEvent>[];
    Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } catch (_) {
      // 单个坏分片不中断整轮生成（与 chat 同口径）
      return const <LlmStreamEvent>[];
    }
    if (decoded is! Map) return const <LlmStreamEvent>[];
    final Map<dynamic, dynamic> event = decoded;
    final String type = (event['type'] ?? '').toString();
    final List<LlmStreamEvent> events = <LlmStreamEvent>[];

    // 流中错误：`{"type":"error","message":...}` 或顶层 `{"error":{...}}`
    final Object? error = event['error'];
    if (type == 'error' || (error is Map && type.isEmpty)) {
      final Map<dynamic, dynamic> body = error is Map ? error : event;
      final String message = (body['message'] ?? body['code'] ?? '端点返回错误')
          .toString();
      events.add(LlmFailureEvent(message, retryable: false));
      return events;
    }

    switch (type) {
      case 'response.output_text.delta':
        final String delta = (event['delta'] ?? '').toString();
        if (delta.isNotEmpty) {
          _anyTextDelta = true;
          _textDeltaSent.add(_indexOf(event));
          events.add(LlmTextDelta(delta));
        }
        // 有的端点把引用**随 delta 一起**发（`content_part.annotations`）；
        // 没带就是空表，这里不发任何事件 ⇒ 零变化路径不受影响。
        _emitCitations(event['annotations'], _indexOf(event), events);
      case 'response.output_text.done':
        final int index = _indexOf(event);
        final String text = (event['text'] ?? '').toString();
        if (text.isNotEmpty && !_textDeltaSent.contains(index)) {
          _anyTextDelta = true;
          _textDeltaSent.add(index);
          events.add(LlmTextDelta(text));
        }
        _emitCitations(event['annotations'], index, events);
      case 'response.output_text.annotation.added':
        // 专门的引用事件：`annotation` 是**单条**引用（不是数组）。
        _emitCitations(<Object?>[event['annotation']], _indexOf(event), events);
      case 'response.reasoning_summary_text.delta':
        _thinkingDelta(event, 'summary', events);
      case 'response.reasoning_text.delta':
        _thinkingDelta(event, 'text', events);
      case 'response.output_item.added':
        _onOutputItem(event, done: false, events: events);
      case 'response.output_item.done':
        _onOutputItem(event, done: true, events: events);
      case 'response.function_call_arguments.delta':
        final int index = _indexOf(event);
        final String delta = (event['delta'] ?? '').toString();
        if (delta.isNotEmpty) {
          _argsDeltaSent.add(index);
          events.add(LlmToolCallDelta(index: index, argumentsDelta: delta));
        }
      case 'response.function_call_arguments.done':
        _emitArgumentsIfMissing(event, events);
      case 'response.completed':
      case 'response.incomplete':
        _onCompleted(event, events);
      case 'response.failed':
        _onFailed(event, events);
      default:
        // response.created / in_progress / content_part.* / 工具侧事件等：忽略
        break;
    }
    return events;
  }

  void _thinkingDelta(
    Map<dynamic, dynamic> event,
    String channel,
    List<LlmStreamEvent> events,
  ) {
    if (_reasoningChannel.isNotEmpty && _reasoningChannel != channel) return;
    _reasoningChannel = channel;
    final String delta = (event['delta'] ?? '').toString();
    if (delta.isNotEmpty) {
      _reasoningDeltaSeen = true;
      events.add(LlmThinkingDelta(delta));
    }
  }

  /// `output_item.added/done`：function_call 取分片；reasoning 只在 done 取完整项；
  /// 内置工具 item（`web_search_call` …）产出**一次** [LlmBuiltinToolEvent]。
  void _onOutputItem(
    Map<dynamic, dynamic> event, {
    required bool done,
    required List<LlmStreamEvent> events,
  }) {
    final Object? rawItem = event['item'];
    if (rawItem is! Map) return;
    final String type = (rawItem['type'] ?? '').toString();
    if (type == 'reasoning') {
      // added 阶段 encrypted_content 可能还没到齐（官方明确要求用 done 的那一份）。
      if (done) _emitReasoningItem(rawItem, events);
      return;
    }
    // 内置工具：**added 与 done 都看**，但同一个 id 只发一次——状态以后到的为准
    // 没有意义（流里 done 一定在 added 之后），所以按"首发即用、done 补一条可读
    // 细节"处理：done 时若状态变了（`in_progress` → `completed`）也照发，因为
    // 那不是重复而是进度（见 [_emitBuiltinToolItem]）。
    if (_isBuiltinItemType(type)) {
      _emitBuiltinToolItem(rawItem, event, done: done, events: events);
      return;
    }
    if (type != 'function_call') return;
    final int index =
        (event['output_index'] as num?)?.toInt() ??
        (rawItem['index'] as num?)?.toInt() ??
        0;
    _sawFunctionCall = true;
    if (!_callMetaSent.contains(index)) {
      _callMetaSent.add(index);
      events.add(
        LlmToolCallDelta(
          index: index,
          id: _callIdOf(rawItem),
          name: _nameOf(rawItem),
        ),
      );
    }
    if (done &&
        !_argsDeltaSent.contains(index) &&
        !_argsDoneSent.contains(index)) {
      final String arguments = (rawItem['arguments'] ?? '').toString();
      if (arguments.isNotEmpty) {
        _argsDoneSent.add(index);
        events.add(LlmToolCallDelta(index: index, argumentsDelta: arguments));
      }
    }
  }

  /// 这个 `item.type` 是不是我们认的内置工具（含 `mcp_approval_request`）。
  static bool _isBuiltinItemType(String type) =>
      _builtinItemTools.containsKey(type) || type == 'mcp_approval_request';

  /// 内置工具 item → [LlmBuiltinToolEvent] / [LlmBuiltinToolApprovalRequired]。
  ///
  /// **去重口径**：`added` 与 `done` 是同一个 item 的两帧，但只有 `done` 才有最终
  /// 状态与产出细节。所以：
  /// - added 且**没有 status** ⇒ 先立一行（用户能立刻看到"正在联网搜索"）；
  /// - done ⇒ 无论前面有没有发过，再发一条带最终状态 / 细节的（这是进度，不是重复）；
  /// - `completed` 里再出现同一个 item ⇒ 不重复（[_builtinItemIds] 已记）。
  void _emitBuiltinToolItem(
    Map<dynamic, dynamic> item,
    Map<dynamic, dynamic> event, {
    required bool done,
    required List<LlmStreamEvent> events,
  }) {
    final String type = (item['type'] ?? '').toString();
    final String id = (item['id'] ?? '').toString();
    final int index =
        (event['output_index'] as num?)?.toInt() ??
        (item['index'] as num?)?.toInt() ??
        0;
    final String status = (item['status'] ?? '').toString();

    // 审批请求：本期不做审批流，只如实降级成一条可读提示。
    if (type == 'mcp_approval_request') {
      if (id.isNotEmpty && !_builtinItemIds.add('approval:$id')) return;
      final String serverLabel = (item['server_label'] ?? '').toString();
      events.add(
        LlmBuiltinToolApprovalRequired(
          id: id,
          serverLabel: serverLabel,
          message:
              '端点要求批准一次 MCP 工具调用'
              '${serverLabel.isEmpty ? '' : '（服务端：$serverLabel）'}'
              '，但本版本还不支持审批流：这次调用不会被执行。'
              '需要这条链路时请在设置页取消勾选内置工具 `mcp`。',
        ),
      );
      return;
    }

    final String tool = _builtinItemTools[type]!;
    // 同一个 id 的最终态只发一次。
    if (done && id.isNotEmpty && !_builtinItemIds.add('done:$id')) return;
    // added 没有状态 = 只有"立起来"的作用；已经立过就不重复。
    if (!done) {
      if (id.isNotEmpty && !_builtinItemIds.add('added:$id')) return;
    }
    events.add(
      LlmBuiltinToolEvent(
        tool: tool,
        kind: type,
        id: id,
        status: status,
        index: index,
        detail: _builtinDetail(type, item),
      ),
    );
  }

  /// 内置工具 item 的一句可读补充（查询词 / 失败原因 / 生成结果条数）。
  ///
  /// 只取各 item 自带的**可读**字段，绝不去猜没有的：没有可说的时候就返回空串，
  /// 由展示层只显示"联网搜索"这一行。
  static String _builtinDetail(String type, Map<dynamic, dynamic> item) {
    switch (type) {
      case 'web_search_call':
        final Object? action = item['action'];
        if (action is Map) {
          final String query = (action['query'] ?? '').toString().trim();
          if (query.isNotEmpty) return '查询：$query';
        }
        return '';
      case 'file_search_call':
        final Object? results = item['results'];
        if (results is List && results.isNotEmpty) {
          return '命中 ${results.length} 条';
        }
        return '';
      case 'code_interpreter_call':
        final String code = (item['code'] ?? '').toString().trim();
        if (code.isNotEmpty) {
          final String firstLine = code.split('\n').first.trim();
          return firstLine.length > 80
              ? '${firstLine.substring(0, 80)}…'
              : firstLine;
        }
        return '';
      case 'image_generation_call':
        final String result = (item['result'] ?? '').toString();
        return result.isEmpty ? '' : '已生成图像';
      case 'mcp_call':
        final String name = (item['name'] ?? '').toString().trim();
        final String error = (item['error'] ?? '').toString().trim();
        if (error.isNotEmpty) return '失败：$error';
        return name.isEmpty ? '' : '工具：$name';
      default:
        return '';
    }
  }

  /// 一处 `message.content[].annotations` 里的引用。
  ///
  /// 引用可能出现在**三个**地方，三处都要读（端点行为不一致，漏一处就"有时有引用
  /// 有时没有"）：
  /// 1. `response.output_text.annotation.added`（流式，逐条）；
  /// 2. `response.output_text.done` 的 `annotations`（一次性）；
  /// 3. `response.completed` 的 `output[].content[].annotations`（兜底）。
  ///
  /// **零变化保证**：没有任何 `url_citation` 时这里一个事件都不发（`citations`
  /// 为空直接 return），改前后的输出因此逐字一致。
  void _emitCitations(
    Object? rawAnnotations,
    int index,
    List<LlmStreamEvent> events,
  ) {
    if (rawAnnotations is! List || rawAnnotations.isEmpty) return;
    final List<LlmUrlCitation> citations = <LlmUrlCitation>[];
    for (final Object? raw in rawAnnotations) {
      final LlmUrlCitation? citation = LlmUrlCitation.tryFromWire(raw);
      if (citation == null) continue;
      final String key =
          '${citation.url}|${citation.startIndex}|${citation.endIndex}';
      if (!_citationKeys.add(key)) continue;
      citations.add(citation);
    }
    if (citations.isEmpty) return;
    events.add(LlmAnnotationEvent(citations: citations, index: index));
  }

  void _emitReasoningItem(
    Map<dynamic, dynamic> item,
    List<LlmStreamEvent> events,
  ) {
    final Map<String, dynamic> copy = item.map(
      (dynamic k, dynamic v) => MapEntry(k.toString(), v),
    );
    if (!_isReplayableReasoning(copy)) return;
    final String id = (copy['id'] ?? '').toString();
    if (id.isNotEmpty && !_reasoningItemIds.add(id)) return;
    // **正文兜底**（2026-12-14 实测）：不同端点把思考正文放在三个不同位置，
    // 而只有 `response.reasoning_*_text.delta` 这一路会被实时渲染。
    // 若本跳没收到任何思考增量，就从 item 里把正文补发出来，否则用户看到的是
    // "这个模型不思考"：
    // - DeepSeek 官方：`content: [{type:"reasoning_text", text}]`，summary 恒空
    // - Together / DeepInfra：同上（文档明确 "reasoning text in content"）
    // - Moonshot / opencode：`summary: [{type:"summary_text", text}]`，无 content
    // 只在**本跳还没有思考增量**时补，避免与 delta 通道重复。
    if (!_reasoningDeltaSeen) {
      final String text = _reasoningTextOf(copy);
      if (text.isNotEmpty) events.add(LlmThinkingDelta(text));
    }
    events.add(LlmReasoningItem(copy));
  }

  /// 从一个 reasoning item 里取可读正文（`content[]` 优先，退回 `summary[]`）。
  static String _reasoningTextOf(Map<String, dynamic> item) {
    for (final String field in const <String>['content', 'summary']) {
      final Object? parts = item[field];
      if (parts is! List) continue;
      final StringBuffer buffer = StringBuffer();
      for (final Object? part in parts) {
        if (part is! Map) continue;
        final String text = (part['text'] ?? '').toString();
        if (text.isNotEmpty) buffer.write(text);
      }
      if (buffer.isNotEmpty) return buffer.toString();
    }
    return '';
  }

  /// 能回放的推理项：`type=reasoning` 且有 encrypted_content（或 content/summary）。
  static bool _isReplayableReasoning(Map<String, dynamic> item) {
    if ((item['type'] ?? '').toString() != 'reasoning') return false;
    final String encrypted = (item['encrypted_content'] ?? '').toString();
    if (encrypted.isNotEmpty) return true;
    for (final String field in const <String>['content', 'summary']) {
      final Object? parts = item[field];
      if (parts is List && parts.isNotEmpty) return true;
    }
    return false;
  }

  /// `function_call_arguments.done` 只带 arguments（没有 id/name）。
  void _emitArgumentsIfMissing(
    Map<dynamic, dynamic> event,
    List<LlmStreamEvent> events,
  ) {
    final int index = _indexOf(event);
    if (_argsDeltaSent.contains(index) || _argsDoneSent.contains(index)) return;
    final String arguments = (event['arguments'] ?? '').toString();
    if (arguments.isEmpty) return;
    _argsDoneSent.add(index);
    events.add(LlmToolCallDelta(index: index, argumentsDelta: arguments));
  }

  /// `response.completed` / `response.incomplete`：补发、用量、收尾。
  void _onCompleted(Map<dynamic, dynamic> event, List<LlmStreamEvent> events) {
    final Object? rawResponse = event['response'];
    final Map<dynamic, dynamic> response = rawResponse is Map
        ? rawResponse
        : const <dynamic, dynamic>{};
    _emitMissingOutput(response, events);
    final Object? usage = response['usage'];
    if (usage is Map) {
      final LlmUsage parsed = _decodeUsage(usage);
      if (!parsed.isEmpty) events.add(LlmUsageEvent(parsed));
    }
    if (_finished) return;
    _finished = true;
    final Object? details = response['incomplete_details'];
    final String incompleteReason = details is Map
        ? (details['reason'] ?? '').toString()
        : '';
    final String reason = incompleteReason == 'max_output_tokens'
        ? 'length'
        : (_sawFunctionCall ? 'tool_calls' : 'stop');
    // 响应 id 用于下一跳的 `previous_response_id`（只有成功收尾才带）。
    final String responseId = (response['id'] ?? '').toString().trim();
    events.add(LlmFinishEvent(reason, responseId: responseId));
  }

  /// 有些网关只在 completed 里给完整 output：这里补发缺失的正文 / 工具调用。
  void _emitMissingOutput(
    Map<dynamic, dynamic> response,
    List<LlmStreamEvent> events,
  ) {
    final Object? output = response['output'];
    if (output is! List) return;
    for (int index = 0; index < output.length; index++) {
      final Object? item = output[index];
      if (item is! Map) continue;
      final String type = (item['type'] ?? '').toString();
      if (type == 'reasoning') {
        _emitReasoningItem(item, events);
        continue;
      }
      if (type == 'function_call') {
        _sawFunctionCall = true;
        if (!_callMetaSent.contains(index)) {
          _callMetaSent.add(index);
          events.add(
            LlmToolCallDelta(
              index: index,
              id: _callIdOf(item),
              name: _nameOf(item),
            ),
          );
        }
        if (!_argsDeltaSent.contains(index) && !_argsDoneSent.contains(index)) {
          final String arguments = (item['arguments'] ?? '').toString();
          if (arguments.isNotEmpty) {
            _argsDoneSent.add(index);
            events.add(
              LlmToolCallDelta(index: index, argumentsDelta: arguments),
            );
          }
        }
        continue;
      }
      // 内置工具 item：有的网关只在 completed 里给（没有逐条 output_item 事件）。
      if (_isBuiltinItemType(type)) {
        _emitBuiltinToolItem(
          item,
          <String, dynamic>{'output_index': index},
          done: true,
          events: events,
        );
        continue;
      }
      if (type != 'message' || _anyTextDelta) continue;
      final Object? content = item['content'];
      if (content is! List) continue;
      for (final Object? part in content) {
        if (part is! Map) continue;
        if ((part['type'] ?? '').toString() != 'output_text') continue;
        final String text = (part['text'] ?? '').toString();
        if (text.isNotEmpty) {
          _anyTextDelta = true;
          events.add(LlmTextDelta(text));
        }
        // 引用兜底：正文已经流式发过时上面的 `continue` 会跳过整段，所以引用要
        // 在 `_anyTextDelta` 之前单独取一次（只取引用、不重复发正文）。
        _emitCitations(part['annotations'], index, events);
      }
    }
    // **引用兜底（第二遍）**：`_anyTextDelta == true` 的响应会在上面被整段跳过，
    // 但引用可能**只**出现在 completed 里（正文字节已经流式发完）。这一遍只读
    // `annotations`，一个正文字节都不碰 ⇒ 正文输出与改前逐字一致。
    if (_anyTextDelta) {
      for (int index = 0; index < output.length; index++) {
        final Object? item = output[index];
        if (item is! Map) continue;
        if ((item['type'] ?? '').toString() != 'message') continue;
        final Object? content = item['content'];
        if (content is! List) continue;
        for (final Object? part in content) {
          if (part is! Map) continue;
          if ((part['type'] ?? '').toString() != 'output_text') continue;
          _emitCitations(part['annotations'], index, events);
        }
      }
    }
  }

  void _onFailed(Map<dynamic, dynamic> event, List<LlmStreamEvent> events) {
    final Object? rawResponse = event['response'];
    final Map<dynamic, dynamic> response = rawResponse is Map
        ? rawResponse
        : const <dynamic, dynamic>{};
    final Object? rawError = response['error'] ?? event['error'];
    String message = 'Responses 端点返回失败';
    String code = '';
    if (rawError is Map) {
      message = (rawError['message'] ?? rawError['code'] ?? message).toString();
      code = (rawError['code'] ?? '').toString();
    }
    // 服务端 / 限流错误值得重试；参数类错误重试同一请求没有意义。
    final String lower = code.toLowerCase();
    final bool retryable =
        lower.contains('server') ||
        lower.contains('rate') ||
        lower.contains('overload') ||
        lower.contains('timeout');
    events.add(LlmFailureEvent(message, retryable: retryable));
  }

  static int _indexOf(Map<dynamic, dynamic> event) =>
      (event['output_index'] as num?)?.toInt() ?? 0;

  static String? _callIdOf(Map<dynamic, dynamic> item) {
    final String callId = (item['call_id'] ?? '').toString();
    if (callId.isNotEmpty) return callId;
    final String id = (item['id'] ?? '').toString();
    return id.isEmpty ? null : id;
  }

  static String? _nameOf(Map<dynamic, dynamic> item) {
    final String name = (item['name'] ?? '').toString();
    return name.isEmpty ? null : name;
  }

  /// Responses usage → 统一的 [LlmUsage]。
  static LlmUsage _decodeUsage(Map<dynamic, dynamic> usage) {
    int pick(List<String> keys) {
      for (final String key in keys) {
        final Object? value = usage[key];
        if (value is num) return value.toInt();
      }
      return 0;
    }

    final int prompt = pick(<String>['input_tokens', 'prompt_tokens']);
    final int completion = pick(<String>['output_tokens', 'completion_tokens']);
    final int total = pick(<String>['total_tokens']);
    int cached = pick(<String>['cached_tokens']);
    final Object? details = usage['input_tokens_details'];
    if (details is Map) {
      cached = (details['cached_tokens'] as num?)?.toInt() ?? cached;
    }
    final Map<String, int> builtin = decodeBuiltinToolUsage(usage);
    if (builtin.isEmpty) {
      // **零变化**：端点没报内置工具用量时，返回的就是改前那个对象形状。
      return LlmUsage(
        promptTokens: prompt,
        completionTokens: completion,
        totalTokens: total == 0 ? prompt + completion : total,
        cachedTokens: cached,
      );
    }
    return LlmUsage.withBuiltinTools(
      promptTokens: prompt,
      completionTokens: completion,
      totalTokens: total == 0 ? prompt + completion : total,
      cachedTokens: cached,
      builtinToolUsage: builtin,
    );
  }

  /// **内置工具用量**：把三家同族字段名归一到 `{工具名: 次数}`。
  ///
  /// 三个字段名说的是同一件事（"这个端点在一次请求里替我跑了几次内置工具"），只是
  /// 命名不同，所以三处都读、按工具名**求和**：
  ///
  /// | 来源 | 字段 | 形状 |
  /// | --- | --- | --- |
  /// | OpenAI Responses | `usage.tool_usage` | `{web_search: {num_requests: 2}, image_gen: {…}}` |
  /// | xAI | `usage.server_side_tool_usage_details` | `{…}` 同族 |
  /// | DeepSeek | `usage.server_tool_use` | `{web_search_requests: 2}` 的可读键 |
  ///
  /// 计数键的候选（逐个工具试）：`num_requests` / `count` / `requests` /
  /// `calls` / `<tool>_requests`（DeepSeek 的扁平写法）/ 值本身就是数字。
  ///
  /// 返回空表 = **端点压根没报**（不是"报了 0 次"）：调用方据此保持零变化路径。
  static Map<String, int> decodeBuiltinToolUsage(Map<dynamic, dynamic> usage) {
    const List<String> containers = <String>[
      'tool_usage',
      'server_side_tool_usage_details',
      'server_tool_use',
    ];
    const List<String> countKeys = <String>[
      'num_requests',
      'count',
      'requests',
      'calls',
      'num_calls',
    ];
    final Map<String, int> out = <String, int>{};
    for (final String containerKey in containers) {
      final Object? container = usage[containerKey];
      if (container is! Map) continue;
      container.forEach((dynamic rawName, dynamic rawValue) {
        final String name = _builtinUsageName(rawName.toString());
        if (name.isEmpty) return;
        int? count;
        if (rawValue is num) {
          count = rawValue.toInt();
        } else if (rawValue is Map) {
          for (final String key in countKeys) {
            final Object? value = rawValue[key];
            if (value is num) {
              count = value.toInt();
              break;
            }
          }
          // DeepSeek 的扁平写法：容器里直接是 `{web_search_requests: N}`，
          // 键名带结尾 _requests，值是数字 ⇒ 上面 `rawValue is num` 分支已接住。
        }
        if (count == null || count <= 0) return;
        out[name] = (out[name] ?? 0) + count;
      });
    }
    return out;
  }

  /// usage 里的工具名 → 账单口径的名字（`web_search_requests` → `web_search`）。
  ///
  /// 认不出来就原样返回（去掉结尾的 `_requests` / `_calls`）：**不丢数据**比"名字
  /// 好看"重要——将来端点加了新工具，用户至少能看到次数。
  static String _builtinUsageName(String raw) {
    String name = raw.trim();
    if (name.isEmpty) return '';
    for (final String suffix in const <String>['_requests', '_calls']) {
      if (name.length > suffix.length && name.endsWith(suffix)) {
        name = name.substring(0, name.length - suffix.length);
        break;
      }
    }
    // `image_gen` 是账单上的缩写，归一到我们声明的名字，展示才对得上。
    if (name == 'image_gen') return 'image_generation';
    return name;
  }
}
