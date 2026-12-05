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
    if (request.tools.isNotEmpty) {
      body['tools'] = <Map<String, dynamic>>[
        for (final LlmToolSpec tool in request.tools)
          <String, dynamic>{
            'type': 'function',
            'name': tool.name,
            'description': tool.description,
            'parameters': tool.parameters,
          },
      ];
    }
    final int? maxOutput = request.maxOutputTokens;
    if (maxOutput != null && maxOutput > 0) {
      body['max_output_tokens'] = maxOutput;
    }
    final String? effort = request.reasoningEffort;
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
      case 'response.output_text.done':
        final int index = _indexOf(event);
        final String text = (event['text'] ?? '').toString();
        if (text.isNotEmpty && !_textDeltaSent.contains(index)) {
          _anyTextDelta = true;
          _textDeltaSent.add(index);
          events.add(LlmTextDelta(text));
        }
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
    if (delta.isNotEmpty) events.add(LlmThinkingDelta(delta));
  }

  /// `output_item.added/done`：function_call 取分片；reasoning 只在 done 取完整项。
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
    events.add(LlmReasoningItem(copy));
  }

  /// 能回放的推理项：`type=reasoning` 且有 encrypted_content（或 content）。
  static bool _isReplayableReasoning(Map<String, dynamic> item) {
    if ((item['type'] ?? '').toString() != 'reasoning') return false;
    final String encrypted = (item['encrypted_content'] ?? '').toString();
    if (encrypted.isNotEmpty) return true;
    final Object? content = item['content'];
    return content is List && content.isNotEmpty;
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
    return LlmUsage(
      promptTokens: prompt,
      completionTokens: completion,
      totalTokens: total == 0 ? prompt + completion : total,
      cachedTokens: cached,
    );
  }
}
