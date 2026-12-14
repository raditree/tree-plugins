/// LLM 层的**与厂商无关**的数据类型：消息、工具声明、请求、流式事件。
///
/// 为什么自己定义而不用 `openai_dart` 的模型（M3 spike 结论）：
/// 1. 核心进程要保持依赖极简（当前仅 path/yaml 两个 Dart 官方包），
///    `openai_dart` 会引入一整套 HTTP/模型依赖；
/// 2. 我们需要**精确控制**流式增量语义：tool_call 参数是按 index 分片到达的
///    字符串片段、thinking 的字段名各厂商不同（`reasoning_content` /
///    `reasoning`）、usage 只在最后一帧出现；第三方封装往往只暴露"最终的
///    工具调用对象"，会丢掉增量与中间态；
/// 3. 目标是"任意 OpenAI 兼容端点"（OpenAI / DeepSeek / 本地 vLLM / Ollama…），
///    自己拼请求体反而更稳。
///
/// 结论：**手写 SSE 传输**（见 sse_transport.dart），并把与厂商相关的部分全部
/// 收敛在 [OpenAiCodec]（请求体构造 + 流式分片解码）。若将来需要换成
/// `openai_dart`，只需再实现一个 [LlmTransport]。
library;

import 'dart:convert';

import '../util/tokens.dart';

/// OpenCode 网关的会话标识请求头（Go / Zen 的路由键）。
///
/// 缺了它会直接 400：`{"type":"error","error":{"type":"MissingSessionID",
/// "message":"Request is missing x-opencode-session and cannot be routed
/// efficiently."}}`（2026-11-14 真机现场：provider `go` →
/// `https://opencode.ai/zen/go/v1`）。
///
/// 它属于**传输层头部**，不进 [LlmRequest.toWire] 的请求体；每个会话用稳定值
/// （`LlmRequest.sessionId`）才可能命中网关的前缀缓存。
const String kLlmSessionHeader = 'x-opencode-session';

/// host 通配匹配（`*` 匹配任意字符，大小写不敏感）。
///
/// 端点规则用通配而不是精确域名：`opencode.ai` 与 `*.opencode.ai` 两类都写进
/// [kEndpointSessionHeaderRules]，以后接入别的网关只加一行规则，不动传输层。
bool matchEndpointHost(String pattern, String host) {
  final String p = pattern.trim().toLowerCase();
  final String h = host.trim().toLowerCase();
  if (p.isEmpty || h.isEmpty) return false;
  final String regex = p.split('*').map(RegExp.escape).join('.*');
  return RegExp('^$regex\$').hasMatch(h);
}

/// 一条**端点级会话亲和头**规则：host 命中 [hostPattern] ⇒ 请求带 [header]。
class EndpointSessionHeaderRule {
  const EndpointSessionHeaderRule({
    required this.hostPattern,
    required this.header,
  });

  /// host 通配模式（支持 `*`；不含端口，见 [Uri.host]）。
  final String hostPattern;

  /// 要发送的请求头名（值 = [LlmRequest.sessionId]）。
  final String header;

  bool matchesHost(String host) => matchEndpointHost(hostPattern, host);
}

/// 已知的会话亲和头规则表（**新增 provider 只加一行**）。
///
/// 目前只有 OpenCode 的 Go / Zen 网关要求；OpenAI / DeepSeek / vLLM / Ollama
/// 等不会有任何额外请求头。
const List<EndpointSessionHeaderRule> kEndpointSessionHeaderRules =
    <EndpointSessionHeaderRule>[
      EndpointSessionHeaderRule(
        hostPattern: 'opencode.ai',
        header: kLlmSessionHeader,
      ),
      EndpointSessionHeaderRule(
        hostPattern: '*.opencode.ai',
        header: kLlmSessionHeader,
      ),
    ];

/// 这个端点要带的会话亲和头（host 通配匹配；可返回多个）。
List<String> sessionHeadersForEndpoint(String baseUrl) {
  final String host = (Uri.tryParse(baseUrl.trim())?.host ?? '').toLowerCase();
  if (host.isEmpty) return const <String>[];
  return <String>{
    for (final EndpointSessionHeaderRule rule in kEndpointSessionHeaderRules)
      if (rule.matchesHost(host)) rule.header,
  }.toList();
}

/// 对话消息角色。
enum LlmRole {
  system,
  user,
  assistant,
  tool;

  /// 发往端点的 `role` 字面量。
  String get wire => name;
}

/// 一次工具调用（模型请求调用、参数是 JSON 字符串）。
class LlmToolCall {
  const LlmToolCall({
    required this.id,
    required this.name,
    required this.arguments,
  });

  /// 端点给的调用 id（回填 `role: tool` 消息时必须原样带回）。
  final String id;

  /// 函数名。
  final String name;

  /// 参数的 JSON 文本（可能为空串或坏 JSON，由上层容错）。
  final String arguments;

  Map<String, dynamic> toWire() => <String, dynamic>{
    'id': id,
    'type': 'function',
    'function': <String, dynamic>{'name': name, 'arguments': arguments},
  };

  /// 从线协议恢复（**有损单向的逆**：插件改写请求体时用，见 [LlmRequest.tryFromWire]）。
  ///
  /// 结构不对返回 null——调用方一律**放行原请求**（fail-open），绝不拿半成品投 LLM。
  static LlmToolCall? tryFromWire(Object? raw) {
    if (raw is! Map) return null;
    final Object? fn = raw['function'];
    final Map<dynamic, dynamic> body = fn is Map ? fn : raw;
    final String name = (body['name'] ?? '').toString();
    if (name.trim().isEmpty) return null;
    return LlmToolCall(
      id: (raw['id'] ?? '').toString(),
      name: name,
      arguments: (body['arguments'] ?? '').toString(),
    );
  }
}

/// 工具参数被 max_tokens 截断时，补全用的**特殊标记**（用户 2026-10-15：
/// 「截断未生成部分用特殊标记，发回继续生成」）。
///
/// 它同时是给模型看的"洞"：续写指引会告诉模型从这里替换续写，不要重复前文。
const String kToolArgsTruncatedMarker = '【⚠️TRUNCATED_BY_MAX_TOKENS⚠️】';

/// [jsonDecode] 是否接受（宽松判定，坏串不抛异常）。空串视为非法。
bool isValidToolArguments(String raw) {
  if (raw.trim().isEmpty) return false;
  try {
    jsonDecode(raw);
    return true;
  } on FormatException {
    return false;
  } on Object {
    return false;
  }
}

/// 修复被 max_tokens 截断的半截 tool_call arguments，返回补全后的合法 JSON；
/// 输入本来合法或修不出来都返回 **null**（调用方据此区分"无需修/修好了/救不了"）。
///
/// 为什么必须修：llama.cpp 端点在历史请求里渲染 chat template 时要 jsonDecode
/// 每条 tool_calls 的 arguments，半截串会炸出 HTTP 500（parse_error.101）——
/// **整个会话从此每轮都 500**（中毒）。真机现场：模型往 write 参数里塞超长正文，
/// 65536 token 生成到底也没写完，端点 200 透传半截 arguments，下一轮就再也没起来。
///
/// 算法（单次状态机扫描 + 有限次回退）：
/// 1. 逐字符扫：字符串外追踪容器栈（`{[`）与"字符串外的逗号位"；字符串内处理
///    反斜杠转义；
/// 2. 截断点若落在**字符串内**：去掉悬反斜杠 / 悬高代理，追加 [marker]，闭引号；
///    截断点若落在**结构位**（悬 key、冒号、逗号等坏尾巴），或补串后仍非法 JSON，
///    就逐个回退到最近的"串外逗号位"砍掉尾巴——每退一步都用该步记录的容器栈
///    补全闭合括号；最多回退 8 次；一个逗号位都没有则退到串首（等价 `{}` 之外全弃）；
/// 3. 每个候选都过 [isValidToolArguments] 才放行——修出来的串必须真的能解析。
///
/// [marker] 可注入（默认 [kToolArgsTruncatedMarker]；测试用短标记避免干扰长度断言）。
String? repairTruncatedToolArguments(
  String raw, {
  String marker = kToolArgsTruncatedMarker,
}) {
  if (raw.isEmpty || isValidToolArguments(raw)) return null;

  // 扫描：栈与逗号位都记录"截断点之前"的状态，回退时直接复用。
  final List<String> stack = <String>[]; // 只装 '{' / '['
  final List<int> commaPoints = <int>[]; // 串外逗号的下标
  final List<List<String>> stackAtComma = <List<String>>[];
  bool inStr = false;
  bool esc = false;
  for (int i = 0; i < raw.length; i++) {
    final int c = raw.codeUnitAt(i);
    if (inStr) {
      if (esc) {
        esc = false;
      } else if (c == 0x5C) {
        esc = true; // '\'
      } else if (c == 0x22) {
        inStr = false; // '"'
      }
      continue;
    }
    if (c == 0x22) {
      inStr = true;
    } else if (c == 0x7B || c == 0x5B) {
      // '{' / '['
      stack.add(c == 0x7B ? '}' : ']');
    } else if (c == 0x7D || c == 0x5D) {
      if (stack.isNotEmpty) stack.removeLast();
    } else if (c == 0x2C) {
      // ','：只有身处容器里才是"可回退的字段边界"
      if (stack.isNotEmpty) {
        commaPoints.add(i);
        stackAtComma.add(List<String>.of(stack));
      }
    }
  }

  String closeFrom(int cut, List<String> open) {
    String prefix = raw.substring(0, cut);
    if (inStr && cut == raw.length) {
      // 截断在字符串内：先清掉会把闭引号吃掉的悬尾巴
      if (prefix.endsWith('\\')) prefix = prefix.substring(0, prefix.length - 1);
      // 悬高代理（低半边连同 marker 一起就完整了，但砍掉更干净）
      if (prefix.isNotEmpty &&
          prefix.codeUnitAt(prefix.length - 1) >= 0xD800 &&
          prefix.codeUnitAt(prefix.length - 1) <= 0xDBFF) {
        prefix = prefix.substring(0, prefix.length - 1);
      }
      final String trimmed = prefix.trimRight();
      prefix = trimmed.isEmpty || trimmed.endsWith(marker) ? trimmed : '$trimmed$marker';
      open = <String>[...open, '"'];
    }
    return '$prefix${open.reversed.join()}';
  }

  // 候选 0：原位补全（截断在字符串内或恰好停在合法结构边界）
  String candidate = closeFrom(raw.length, stack);
  if (isValidToolArguments(candidate)) return candidate;

  // 回退：砍到最近的串外逗号位，弃掉坏尾巴再闭合
  for (int k = commaPoints.length - 1; k >= 0 && k >= commaPoints.length - 8; k--) {
    candidate = closeFrom(commaPoints[k], stackAtComma[k]);
    if (isValidToolArguments(candidate)) return candidate;
  }
  if (commaPoints.isNotEmpty) {
    // 逗号位全部试尽：退到串首（只剩根容器的空壳）
    candidate = closeFrom(0, const <String>[]);
    if (isValidToolArguments(candidate)) return candidate;
  }
  return null;
}

/// 一条消息里的**内容块**（OpenAI 兼容 `content` 数组的元素）。
///
/// 为什么需要它：图像这类二进制内容塞不进 `content: String`。图像有**两条**送达
/// 路径（见 `vision_files.dart`）：
/// 1. **首选**：先把文件上传到端点拿到 `file_id`，再在请求里引用 —— 可跨轮复用，
///    单文件可到 64 MiB，且不占请求体；
/// 2. **回退**：端点不支持 Files API / 上传失败时，内联 base64 图像 —— 每轮都要
///    重新编码，且受 48 MiB 请求体 / 32 MiB 单图限制，但"端点不认 file 块"时它是
///    唯一还能让模型看见像素的形态。
///
/// 目前用到三型：`text`（正文）、`file`（端点文件引用）、`image_url`（内联图像）。
class LlmContentPart {
  /// 正文块。
  const LlmContentPart.text(this.text)
    : type = 'text',
      fileId = '',
      imageDataUrl = '';

  /// 端点文件引用块（`file_id` 来自 Files API 上传响应）。
  const LlmContentPart.file(this.fileId)
    : type = 'file',
      text = '',
      imageDataUrl = '';

  /// **内联图像块**：base64 data URL（`data:image/png;base64,…`）。
  ///
  /// 这是 Files API 走不通时的回退形态（端点不支持 / 上传非 2xx / 网络错 /
  /// 响应里没有 `id` / 缺 `base_url`·`api_key`），由
  /// `vision_files.dart` 的 `VisionImageRef.inline` 产出。
  ///
  /// **形状依据**（当时的核实，别再猜一遍）：
  /// - DeepSeek 官方 Vision 文档口径：Chat Completions 的 user 消息 `content` 数组
  ///   用 `{"type":"image_url","image_url":{"url": …}}` 携带 **http(s) URL 或
  ///   base64 data URL**（`data:image/jpeg;base64,…`，与 OpenAI 同形）；
  /// - 仓内旧 Python 后端（留档 `.output/head_llm.py`）用的就是这个形状；
  /// - **不用** `{"type":"file","file_data":…}`：真端点 400 文案里确实提过
  ///   `file_data`，但它的取值形态没有任何文档依据，形状猜错会把"只给路径"
  ///   升级成"整轮请求 400"——不值得赌。
  ///
  /// 上限：官方内联口径是单张 ≤ 32 MiB、请求体 ≤ 48 MiB，由 `vision_files.dart` 的
  /// `visionMaxInlineBytes` 把关（超限就退回"只发路径"，绝不把整轮请求撑爆）。
  const LlmContentPart.imageUrl(this.imageDataUrl)
    : type = 'image_url',
      text = '',
      fileId = '';

  /// 线协议类型：`text` / `file` / `image_url`。
  final String type;

  /// 正文（[type] == `text` 时有值）。
  final String text;

  /// 端点文件 id（[type] == `file` 时有值）。
  final String fileId;

  /// 内联图像的 data URL（[type] == `image_url` 时有值）。
  final String imageDataUrl;

  /// 线协议形状：**`file_id` / `image_url` 都是内容块的同级字段**。
  ///
  /// 实测（2026-10-01，真实端点 + 真图，逐形状探针）：
  /// - `{"type":"file","file":{"file_id":…}}` ⇒ **400**：
  ///   `file must have a file_id or file_data`（外层 `file` 对象被判成"没有 file_id"）；
  /// - `{"type":"file","file_id":…}` ⇒ **200**，且模型**真的看得见图**
  ///   （让它转写图中文字，逐字正确）。
  ///
  /// 也就是说 OpenAI 那套「`file` 里再放 `file_id`」的嵌套在 DeepSeek 端点是**错的**；
  /// 之前"upload 成功但 chat 一直 400"的根因就在这里——与密钥、上传、缓存都无关。
  ///
  /// 内联图像则相反：**要**套一层 `image_url` 对象（`{"url": …}`）——那是 OpenAI /
  /// DeepSeek 文档里 vision 内容块的标准形状（见 [LlmContentPart.imageUrl]）。
  Map<String, dynamic> toWire() => switch (type) {
    'file' => <String, dynamic>{'type': 'file', 'file_id': fileId},
    'image_url' => <String, dynamic>{
      'type': 'image_url',
      'image_url': <String, dynamic>{'url': imageDataUrl},
    },
    _ => <String, dynamic>{'type': 'text', 'text': text},
  };

  /// 从线协议恢复；未知类型返回 null（调用方放行原请求）。
  ///
  /// `image_url` 字段既可能是对象（`{"url": …}`，标准形状），也可能是裸字符串
  /// （少数网关的宽松写法）：两种都认，免得插件改写过的请求体在这里被判成未知块。
  static LlmContentPart? tryFromWire(Object? raw) {
    if (raw is! Map) return null;
    final String type = (raw['type'] ?? 'text').toString();
    return switch (type) {
      'file' => LlmContentPart.file((raw['file_id'] ?? '').toString()),
      'image_url' => LlmContentPart.imageUrl(_urlOf(raw['image_url'])),
      'text' => LlmContentPart.text((raw['text'] ?? '').toString()),
      _ => null,
    };
  }

  /// 取 `image_url` 里的 url（对象取 `url`，字符串直接用）。
  static String _urlOf(Object? raw) =>
      raw is Map ? (raw['url'] ?? '').toString() : (raw ?? '').toString();
}

/// 一条对话消息。
class LlmMessage {
  const LlmMessage({
    required this.role,
    this.content = '',
    this.toolCalls = const <LlmToolCall>[],
    this.toolCallId,
    this.name,
    this.reasoningContent = '',
    this.reasoningItems = const <Map<String, dynamic>>[],
    this.thinkingTurn = false,
    this.contentParts = const <LlmContentPart>[],
  });

  /// 便捷构造。
  const LlmMessage.system(this.content)
    : role = LlmRole.system,
      toolCalls = const <LlmToolCall>[],
      toolCallId = null,
      name = null,
      reasoningContent = '',
      reasoningItems = const <Map<String, dynamic>>[],
      thinkingTurn = false,
      contentParts = const <LlmContentPart>[];

  /// 便捷构造。
  const LlmMessage.user(this.content)
    : role = LlmRole.user,
      toolCalls = const <LlmToolCall>[],
      toolCallId = null,
      name = null,
      reasoningContent = '',
      reasoningItems = const <Map<String, dynamic>>[],
      thinkingTurn = false,
      contentParts = const <LlmContentPart>[];

  /// 便捷构造（[reasoningContent] 只在"回传思考"开启时才有值，见 [toWire]）。
  const LlmMessage.assistant(
    this.content, {
    this.reasoningContent = '',
    this.thinkingTurn = false,
  }) : role = LlmRole.assistant,
       toolCalls = const <LlmToolCall>[],
       toolCallId = null,
       name = null,
       reasoningItems = const <Map<String, dynamic>>[],
       contentParts = const <LlmContentPart>[];

  /// 便捷构造（工具执行结果）。
  ///
  /// [contentParts] 只在 Responses 协议下使用：`function_call_output.output` 允许
  /// 直接携带图像 / 文件内容块（chat 的 `role: tool` 只能收文本，会忽略它们）。
  const LlmMessage.toolResult({
    required this.content,
    required String this.toolCallId,
    this.contentParts = const <LlmContentPart>[],
  }) : role = LlmRole.tool,
       toolCalls = const <LlmToolCall>[],
       name = null,
       reasoningContent = '',
       reasoningItems = const <Map<String, dynamic>>[],
       thinkingTurn = false;

  final LlmRole role;
  final String content;
  final List<LlmToolCall> toolCalls;
  final String? toolCallId;
  final String? name;

  /// 正文之外的**内容块**（"已上传到端点的文件引用"或"内联 base64 图像"）。
  ///
  /// 非空时 [toWire] 把 `content` 输出成**数组**（`[{type:text},{type:file}...]`），
  /// 这是 OpenAI 兼容端点表达多模态内容的方式；空（默认）时仍是字符串，与改动前
  /// 逐字一致。**只对 user / system 生效**（两者共用同一条线形态）：assistant 与
  /// tool 恒为字符串——assistant 回灌的是历史正文，tool 回灌的是工具结果文本。
  ///
  /// 这些块**不计入** [charCount] / [estimatedTokens]：图片占多少 token 没有官方
  /// 口径（DeepSeek 未公布），凭空加一个常数只会让"本地估算"与真实 usage 打架。
  final List<LlmContentPart> contentParts;

  /// 思考（推理）正文：DeepSeek 的 `reasoning_content`，与 `content` **同级**
  /// 放在 assistant 消息上。
  ///
  /// **只有"回传思考"开启（模型配置的 `thinking`）时才有值**：官方文档与实测都表明
  /// 请求带 `tools` 时历史中的 `reasoning_content` 必须原样回传，否则同会话后续请求
  /// 会持续 400；参考实现（`server/llm/llm.py`）也是这么写的。关闭时留空 = 不回传
  /// 思考**正文**（能显著省输入 token）——但**键本身仍要发**，见 [thinkingTurn]。
  final String reasoningContent;

  /// **Responses 的推理项**（`type: "reasoning"`，通常带 `encrypted_content`）。
  ///
  /// 与 [reasoningContent] 是两套协议：chat 回传思考**正文**，Responses 只能回传
  /// 服务端推理项（带 `include: ["reasoning.encrypted_content"]`）。这里原样保存，
  /// 下次请求时按 Responses 的 input item 形态插在对应 assistant / function_call
  /// 之前；chat 的 `toWire` 会忽略它。
  final List<Map<String, dynamic>> reasoningItems;

  /// 这条 assistant 属于**思考回合**：线形态**必须带** `reasoning_content` 这个键，
  /// 哪怕它没有思考正文（那就是**空串**）。
  ///
  /// 真端点对照实验（2026-10-03，`.output/probe_thinking_empty.ps1`，模型
  /// `deepseek-flash` @ `api.deepseek.com`，请求带 `tools`）：
  ///
  /// | 形状 | `reasoning_content` | 结果 |
  /// | --- | --- | --- |
  /// | 末尾 assistant(text) | `""` | **200**（H1） |
  /// | 末尾 assistant(tool_calls) + tool | `""` | **200**（H2） |
  /// | 末尾 assistant(text) | **整个键不给** | **400**（H3，与现场报错逐字一致） |
  /// | 末尾 assistant(tool_calls) + tool | `"先读文件"` | 200（H4） |
  ///
  /// ⇒ 端点只检查**键在不在**，不检查内容。所以"这一跳没有思考可回传"的正确表达是
  /// **空串**，而不是省略键：省略会在"模型这一跳没产出思考"时把整轮打成 400
  /// （真机现场：2026-10-03 10:10:41 契门会话，模型最后一段正文没有思考卡，正好落在
  /// 请求末尾）。由引擎在**翻译历史时统一打标**（模型是思考模型就打），会话在途那一跳
  /// （[LlmSession]）同样打——两处的字节必须一致，否则前缀缓存从这条起落空。
  final bool thinkingTurn;

  /// 是否为工具结果消息。
  bool get isToolResult => role == LlmRole.tool;

  /// 发往端点的形态（OpenAI chat/completions）。
  Map<String, dynamic> toWire() {
    final Map<String, dynamic> out = <String, dynamic>{'role': role.wire};
    switch (role) {
      case LlmRole.tool:
        out['content'] = content;
        out['tool_call_id'] = toolCallId ?? '';
        return out;
      case LlmRole.assistant:
        // 纯工具调用轮次里 content 可能为空串，端点要求显式给 null 或空串
        out['content'] = content.isEmpty ? null : content;
        // DeepSeek 思考模式：带 tools 的请求必须回传历史 reasoning_content，
        // 且字段就在 assistant 消息顶层、与 content 同级（不能嵌套）。
        // **键必须出现**（[thinkingTurn]）：没有思考正文时给空串——省略键会被端点
        // 当成"没回传"而 400（实测见 [thinkingTurn] 的表）。
        if (reasoningContent.isNotEmpty || thinkingTurn) {
          out['reasoning_content'] = reasoningContent;
        }
        if (toolCalls.isNotEmpty) {
          out['tool_calls'] = toolCalls
              .map((LlmToolCall c) => c.toWire())
              .toList();
        }
        return out;
      case LlmRole.system:
      case LlmRole.user:
        // 有内容块时 `content` 变成数组（多模态表达）；没有时保持字符串——
        // 这是"不开启视觉时请求体与改动前逐字一致"的关键。
        // 首块固定是正文（若有），其后按附件顺序排列，端点是按顺序解释的。
        out['content'] = contentParts.isEmpty
            ? content
            : <Map<String, dynamic>>[
                if (content.isNotEmpty)
                  <String, dynamic>{'type': 'text', 'text': content},
                ...contentParts.map(
                  (LlmContentPart part) => part.toWire(),
                ),
              ];
        if (name != null) out['name'] = name;
        return out;
    }
  }

  /// 该消息的**字符数**（token 换算与 token_scale 学习共用同一口径）。
  ///
  /// 只算正文与工具调用的名字/参数：JSON 外壳、role 之类的固定开销由端点侧承担，
  /// 本地估算刻意不去模拟它们（真要精确就该以端点 usage 为准）。
  int get charCount =>
      content.length +
      reasoningContent.length +
      toolCalls.fold<int>(
        0,
        (int sum, LlmToolCall call) =>
            sum + call.name.length + call.arguments.length,
      );

  /// 估算该消息占用的 token（口径见 util/tokens.dart：`ceil(字符数 / scale)`）。
  ///
  /// 工具调用额外加 8 token 的协议外壳（id/type/function 这些字段本身要约 20~30
  /// 字符，按 2.0 的比例折算即可）。
  int estimatedTokens({double scale = defaultTokenScale}) {
    int tokens =
        estimateTokens(content, scale: scale) +
        estimateTokens(reasoningContent, scale: scale);
    for (final LlmToolCall call in toolCalls) {
      tokens += 8 + estimateTokens(call.name + call.arguments, scale: scale);
    }
    return tokens;
  }

  /// 从线协议恢复一条消息（**有损单向的逆**；插件改写请求体时用）。
  ///
  /// **有损之处（必须知道）**：
  /// - `content` 在线协议里可能是数组（多模态）：这里把文本块拼回 [content]、
  ///   文件块还原成 [contentParts]——与 [toWire] 的分块顺序一致，往返不丢信息；
  /// - `role` 认不出返回 null（调用方放行原请求）；
  /// - assistant 的 `content: null` 还原成空串（与 [toWire] 的"空串 ⇄ null"对称）。
  static LlmMessage? tryFromWire(Object? raw) {
    if (raw is! Map) return null;
    final String role = (raw['role'] ?? '').toString();
    final LlmRole? parsed = switch (role) {
      'system' => LlmRole.system,
      'user' => LlmRole.user,
      'assistant' => LlmRole.assistant,
      'tool' => LlmRole.tool,
      _ => null,
    };
    if (parsed == null) return null;
    String content = '';
    final List<LlmContentPart> parts = <LlmContentPart>[];
    final Object? rawContent = raw['content'];
    if (rawContent is String) {
      content = rawContent;
    } else if (rawContent is List) {
      final StringBuffer text = StringBuffer();
      for (final Object? item in rawContent) {
        final LlmContentPart? part = LlmContentPart.tryFromWire(item);
        if (part == null) return null;
        // 只有 text 块拼回正文；file / image_url 都是"二进制内容"，原样收进
        // contentParts（否则内联图像的 data URL 会被当成正文拼进去、还拼错位）。
        if (part.type == 'text') {
          text.write(part.text);
        } else {
          parts.add(part);
        }
      }
      content = text.toString();
    } else if (rawContent != null) {
      return null;
    }
    final List<LlmToolCall> calls = <LlmToolCall>[];
    final Object? rawCalls = raw['tool_calls'];
    if (rawCalls is List) {
      for (final Object? item in rawCalls) {
        final LlmToolCall? call = LlmToolCall.tryFromWire(item);
        if (call == null) return null;
        calls.add(call);
      }
    }
    return LlmMessage(
      role: parsed,
      content: content,
      toolCalls: calls,
      toolCallId: raw['tool_call_id']?.toString(),
      name: raw['name']?.toString(),
      reasoningContent: (raw['reasoning_content'] ?? '').toString(),
      // 键在 = 它是一条思考回合的消息（哪怕是空串）：往返必须保住这个事实，
      // 否则插件改写一次请求体就把"必须带键"的标记丢了。
      thinkingTurn: raw.containsKey('reasoning_content'),
      contentParts: parts,
    );
  }
}

/// 工具声明（M4 提供具体工具；M3 只负责把它发给端点并回灌结果）。
class LlmToolSpec {
  const LlmToolSpec({
    required this.name,
    required this.description,
    this.parameters = const <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{},
    },
  });

  final String name;
  final String description;

  /// JSON Schema。
  final Map<String, dynamic> parameters;

  Map<String, dynamic> toWire() => <String, dynamic>{
    'type': 'function',
    'function': <String, dynamic>{
      'name': name,
      'description': description,
      'parameters': parameters,
    },
  };

  /// 从线协议恢复（插件改写请求体时用）；结构不对返回 null（调用方放行原请求）。
  static LlmToolSpec? tryFromWire(Object? raw) {
    if (raw is! Map) return null;
    final Object? fn = raw['function'];
    final Map<dynamic, dynamic> body = fn is Map ? fn : raw;
    final String name = (body['name'] ?? '').toString();
    if (name.trim().isEmpty) return null;
    final Object? parameters = body['parameters'];
    return LlmToolSpec(
      name: name,
      description: (body['description'] ?? '').toString(),
      parameters: parameters is Map
          ? parameters.map(
              (dynamic k, dynamic v) => MapEntry(k.toString(), v),
            )
          : const <String, dynamic>{},
    );
  }
}

/// **内置工具**（Responses 的 `tools[].type`）：由**端点在服务端执行**，不经过我们的
/// 工具循环，因此没有 `function_call` / `function_call_output` 那一对。
///
/// 为什么单独列白名单（而不是把用户输入原样透传）：`tools[].type` 写错一个名字，
/// 端点会直接 **400**，而错误文案往往只指向 `tools[0].type`，用户看不出该填什么。
/// 白名单让"填错"在设置页就变成一句可读错误（见 [normalizeBuiltinTools]）。
const List<String> kBuiltinToolTypes = <String>[
  'web_search',
  'file_search',
  'code_interpreter',
  'image_generation',
  'mcp',
];

/// 已知但**本期明确不落地**的内置工具：识别出来给一句可读错误，而不是"未知类型"。
///
/// `computer` 要用起来必须做动作回放（B3），本期拍板不做；把它报成"未知类型"
/// 会让人以为是拼写问题，去改拼写、再改、再 400。
const List<String> kBuiltinToolTypesNotSupported = <String>[
  'computer',
  'computer_use_preview',
];

/// [tool_choice] 的通用取值（其余取值必须是一个已声明的内置工具名）。
const List<String> kBuiltinToolChoiceValues = <String>[
  'auto',
  'none',
  'required',
];

/// 白名单校验 + 归一：去空白、去重、保持声明顺序。
///
/// 返回 `(tools, error)`：`error` 非空时 `tools` 为空——调用方**不要**带着半份
/// 声明继续（少一个工具比报错更难查）。
({List<String> tools, String error}) normalizeBuiltinTools(
  Iterable<String> raw,
) {
  final List<String> out = <String>[];
  for (final String item in raw) {
    final String value = item.trim();
    if (value.isEmpty) continue;
    if (kBuiltinToolTypes.contains(value)) {
      if (!out.contains(value)) out.add(value);
      continue;
    }
    if (kBuiltinToolTypesNotSupported.contains(value)) {
      return (
        tools: const <String>[],
        error:
            '内置工具 `$value` 本期不支持：它需要动作回放（审批 / 屏幕操作），'
            '不在当前支持范围内。可用的内置工具：${kBuiltinToolTypes.join(' / ')}',
      );
    }
    return (
      tools: const <String>[],
      error:
          '未知内置工具：`$value`（可选：${kBuiltinToolTypes.join(' / ')}）',
    );
  }
  return (tools: out, error: '');
}

/// 校验 [tool_choice]：空串（= 不发这个字段）、通用取值、或一个已声明的内置工具。
///
/// 返回空串 = 合法；非空 = 可读错误。
String validateBuiltinToolChoice(String choice, List<String> declared) {
  final String value = choice.trim();
  if (value.isEmpty) return '';
  if (kBuiltinToolChoiceValues.contains(value)) return '';
  if (declared.contains(value)) return '';
  return '未知 tool_choice：`$value`（可选：'
      '${<String>[...kBuiltinToolChoiceValues, ...declared].join(' / ')}）';
}

/// **chat 协议下内置工具不可用**时给用户看的一句话（显式降级，不是错误）。
///
/// 为什么必须说出来：内置工具在 chat/completions 里**根本没有对应形态**（把
/// `{"type":"web_search"}` 混进 `tools` 会被端点 400）。正确做法是丢掉它们照常
/// 请求——但用户勾了 `web_search` 却什么都没发生，会以为是自己没勾上或程序坏了。
/// 这句话把"为什么没生效"与"怎么办"一次说清。
String builtinToolsUnavailableNote(List<String> tools) {
  if (tools.isEmpty) return '';
  return '本模型走 chat/completions 协议，内置工具（${tools.join('、')}）不可用：'
      '它们由 Responses 端点在服务端执行，chat 协议没有对应形态，'
      '已按「不声明」继续本次请求（不影响对话）。'
      '要用它们请把该模型的协议改成 responses。';
}

/// 一次补全请求（与厂商无关；由 codec 转成具体请求体）。
class LlmRequest {
  const LlmRequest({
    required this.model,
    required this.messages,
    this.tools = const <LlmToolSpec>[],
    this.maxOutputTokens,
    this.reasoningEffort,
    this.temperature,
    this.extra = const <String, dynamic>{},
    this.sessionId = '',
    this.includeReasoning = false,
    this.declaredEfforts = const <String>[],
    this.previousResponseId = '',
    this.inputStart = 0,
    this.builtinTools = const <String>[],
    this.builtinToolChoice = '',
  });

  final String model;

  /// **完整**的本地上下文（永远是全量，不是增量）。
  ///
  /// 即使启用了 `previous_response_id` 增量传输，这里也保留全量：chat 回退、
  /// 插件改写、压缩估算都依赖它。真正发给 Responses 端点的增量由
  /// [previousResponseId] + [inputStart] 决定（见 [chainInput]）。
  final List<LlmMessage> messages;
  final List<LlmToolSpec> tools;
  final int? maxOutputTokens;
  final String? reasoningEffort;
  final double? temperature;

  /// 透传端点自定义字段（如厂商专用开关）。
  final Map<String, dynamic> extra;

  /// **会话亲和标识**（不是请求体）：端点规则命中时由传输层写成对应请求头
  /// （见 [kEndpointSessionHeaderRules]）。
  ///
  /// 不进 [toWire]、也不参与 [tryFromWire]——中转站改写的是请求体，标识由
  /// 会话在**所有改写点之后**重新挂上（见 `LlmSession.run`）。
  final String sessionId;

  /// 是否向 Responses 端点请求**可回传的推理项**（`reasoning.encrypted_content`）。
  ///
  /// 由会话按模型 `thinking` 开关设置；chat/completions 忽略。
  final bool includeReasoning;

  /// 端点**声明的**可选思考档位（空 = 端点未声明，不做裁剪）。
  ///
  /// 为什么要裁（2026-12-14 实测三家，行为三种）：
  /// - Moonshot：`none` / `ultra` 直接 **400**（`not a Responses wire value`）；
  /// - opencode 的 grok：越界 400，`max` 被**静默降成** `xhigh`；
  /// - DeepSeek 官方：什么都收、原样回显（等于没校验）。
  ///
  /// 也就是说同一个注入值在不同端点上可能是"硬失败 / 悄悄降级 / 无效果"。
  /// 有了声明就能在**发出前**把档位对齐到端点真认的值，避免这三种情况。
  ///
  /// 它不是线协议字段（`toWire` / [tryFromWire] 都不认它）：由会话从模型元数据
  /// 缓存挂上，与 [includeReasoning] 同一个处理口径。
  final List<String> declaredEfforts;

  /// **Responses 增量上下文**：上一轮响应的 `id`（空 = 不用增量，发全量）。
  ///
  /// 只有链仍可信时（本地前 [inputStart] 条与上次发出的逐字同源）才会填；
  /// 压缩 / handover / 历史修复 / 换模型 / 回退 chat 后一律清空。
  final String previousResponseId;

  /// 增量输入在 [messages] 里的起点：发往 Responses 的 `input` 是
  /// `messages.sublist(inputStart)`。
  ///
  /// **chat 永远用全量 [messages]**（chat 没有服务端上下文），所以回退 chat 时
  /// 不会丢历史。`0` = 全量。
  final int inputStart;

  /// **要声明的内置工具**（Responses 的 `tools[].type`；空 = 一个都不声明）。
  ///
  /// 只放白名单里的值（见 [kBuiltinToolTypes]）：responses 的 codec 直接拼进
  /// `tools`，chat 的 codec **忽略**它（chat 没有对应形态，混进去会 400）。
  ///
  /// 它不是线协议字段（`toWire` / [tryFromWire] 都不认它）：插件改写请求体时它
  /// 由会话在改写点之后重新挂回来，与 [includeReasoning] 同一个处理口径。
  final List<String> builtinTools;

  /// 内置工具的 `tool_choice`（空串 = 不发这个字段）。
  ///
  /// 取值 = [kBuiltinToolChoiceValues] 之一，或一个已声明的内置工具名（让它强制）。
  final String builtinToolChoice;

  /// 真正要发往 Responses 的输入消息（增量或全量）。
  List<LlmMessage> get chainInput {
    final int start = inputStart.clamp(0, messages.length);
    if (previousResponseId.trim().isEmpty || start == 0) return messages;
    return messages.sublist(start);
  }

  /// 实际要发的档位：端点声明了就对齐到声明值，否则原样。
  ///
  /// 对齐规则（宁保守不冒险）：
  /// 1. 未配置档位 ⇒ null（一个字节都不发，行为与改动前一致）；
  /// 2. 端点未声明（[declaredEfforts] 为空）⇒ 原样发（无从判断，不能瞎猜）；
  /// 3. 声明的值里**有**该档位（忽略大小写）⇒ 原样发，但用**声明里的写法**；
  /// 4. 声明里**没有** ⇒ 退到 [preferredFallback]，仍不在声明里就取声明的第一个。
  ///
  /// 为什么是"退"而不是"报错"：档位是优化项，让它把整轮对话打断不划算；
  /// 而 Moonshot 对未声明值直接 400、grok 会静默降级——两者都不该发生。
  /// [preferredFallback] 缺省 `max`：本产品里"最高档"是用户的常态选择，
  /// 而多数端点把 `max` 当最高档（Moonshot 显式支持，grok 降成 xhigh 也是它的最高）。
  String? get effectiveEffort {
    final String? wanted = reasoningEffort?.trim();
    if (wanted == null || wanted.isEmpty) return null;
    final List<String> declared = <String>[
      for (final String item in declaredEfforts)
        if (item.trim().isNotEmpty) item.trim(),
    ];
    if (declared.isEmpty) return wanted;
    for (final String item in declared) {
      if (item.toLowerCase() == wanted.toLowerCase()) return item;
    }
    final String fallback = preferredFallback.trim();
    if (fallback.isNotEmpty) {
      for (final String item in declared) {
        if (item.toLowerCase() == fallback.toLowerCase()) return item;
      }
    }
    return declared.first;
  }

  /// [effectiveEffort] 越界时的回落档位（空串 = 直接取声明的第一个）。
  ///
  /// 它不是线协议字段，与 [declaredEfforts] 同为一个处理口径。
  String get preferredFallback => 'max';

  /// 复制一份请求并换一个会话亲和标识。
  ///
  /// [includeReasoning] 非空时一并覆盖：中转站 / 插件重建请求（`tryFromWire`）
  /// 不认这个非线协议字段，会话在改写点之后必须把它重新挂回去。
  LlmRequest withSessionId(String sessionId, {bool? includeReasoning}) =>
      LlmRequest(
        model: model,
        messages: messages,
        tools: tools,
        maxOutputTokens: maxOutputTokens,
        reasoningEffort: reasoningEffort,
        temperature: temperature,
        extra: extra,
        sessionId: sessionId,
        includeReasoning: includeReasoning ?? this.includeReasoning,
        previousResponseId: previousResponseId,
        inputStart: inputStart,
        builtinTools: builtinTools,
        builtinToolChoice: builtinToolChoice,
      );

  /// 挂上 / 清掉 Responses 增量链（[inputStart] 只在链有效时有意义）。
  LlmRequest withResponseChain(String previousResponseId, {int inputStart = 0}) =>
      LlmRequest(
        model: model,
        messages: messages,
        tools: tools,
        maxOutputTokens: maxOutputTokens,
        reasoningEffort: reasoningEffort,
        temperature: temperature,
        extra: extra,
        sessionId: sessionId,
        includeReasoning: includeReasoning,
        previousResponseId: previousResponseId,
        inputStart: previousResponseId.isEmpty ? 0 : inputStart,
        builtinTools: builtinTools,
        builtinToolChoice: builtinToolChoice,
      );

  /// 估算输入 token（用于上下文裁剪与 usage 兜底）。
  ///
  /// [scale] 是逐模型 token_scale：估算点必须用**同一个**比例，否则进度条、
  /// 裁剪预算与压缩阈值会互相打架（见 util/tokens.dart）。
  int estimatedPromptTokens({double scale = defaultTokenScale}) =>
      messages.fold<int>(
        0,
        (int sum, LlmMessage m) => sum + m.estimatedTokens(scale: scale),
      );

  /// 本次请求上下文的**字符数**（token_scale 学习的分子口径：见 [LlmMessage.charCount]；
  /// 分母是端点回的真实 prompt_tokens）。
  int contextChars() =>
      messages.fold<int>(0, (int sum, LlmMessage m) => sum + m.charCount);

  /// 发往端点的**请求体形状**（`extra` 平铺，与 [OpenAiCodec.requestBody] 同口径）。
  ///
  /// 中转站「投入 LLM 前」把这个交给插件改写；`extra` 也一并给出（插件能改
  /// `response_format` 这类厂商专用字段）。
  Map<String, dynamic> toWire({bool stream = false}) => <String, dynamic>{
    'model': model,
    'messages': messages.map((LlmMessage m) => m.toWire()).toList(),
    if (tools.isNotEmpty)
      'tools': tools.map((LlmToolSpec t) => t.toWire()).toList(),
    if (maxOutputTokens != null) 'max_tokens': maxOutputTokens,
    if (reasoningEffort != null) 'reasoning_effort': reasoningEffort,
    if (temperature != null) 'temperature': temperature,
    ...extra,
    'stream': stream,
  };

  /// 从线协议恢复一个请求（**有损单向的逆**；插件改写请求体后重建用）。
  ///
  /// 解析规则（任何一处结构不对就返回 null ⇒ 调用方**放行原请求**）：
  /// - `model` 必须非空（它决定打哪个端点模型）；
  /// - `messages` 必须是数组且每条都能还原（见 [LlmMessage.tryFromWire]）；
  /// - `tools` 可选；`max_tokens` / `reasoning_effort` / `temperature` 可选；
  /// - **未识别的字段进 [extra]**（例如插件加的 `response_format`）——不静默丢弃，
  ///   否则"插件改了但没生效"会变成最难查的一类问题。
  static LlmRequest? tryFromWire(Object? raw) {
    if (raw is! Map) return null;
    final String model = (raw['model'] ?? '').toString().trim();
    if (model.isEmpty) return null;
    final Object? rawMessages = raw['messages'];
    if (rawMessages is! List) return null;
    final List<LlmMessage> messages = <LlmMessage>[];
    for (final Object? item in rawMessages) {
      final LlmMessage? message = LlmMessage.tryFromWire(item);
      if (message == null) return null;
      messages.add(message);
    }
    if (messages.isEmpty) return null;
    final List<LlmToolSpec> tools = <LlmToolSpec>[];
    final Object? rawTools = raw['tools'];
    if (rawTools is List) {
      for (final Object? item in rawTools) {
        final LlmToolSpec? spec = LlmToolSpec.tryFromWire(item);
        if (spec == null) return null;
        tools.add(spec);
      }
    }
    num? number(Object? value) =>
        value is num ? value : num.tryParse(value?.toString() ?? '');
    final num? maxTokens = number(raw['max_tokens']);
    final num? temperature = number(raw['temperature']);
    final String reasoning = (raw['reasoning_effort'] ?? '').toString().trim();
    const Set<String> known = <String>{
      'model',
      'messages',
      'tools',
      'max_tokens',
      'temperature',
      'reasoning_effort',
      'stream',
      'stream_options',
    };
    final Map<String, dynamic> extra = <String, dynamic>{
      for (final MapEntry<dynamic, dynamic> entry in raw.entries)
        if (!known.contains(entry.key.toString()))
          entry.key.toString(): entry.value,
    };
    return LlmRequest(
      model: model,
      messages: messages,
      tools: tools,
      maxOutputTokens: maxTokens?.toInt(),
      reasoningEffort: reasoning.isEmpty ? null : reasoning,
      temperature: temperature?.toDouble(),
      extra: extra,
    );
  }
}

/// token 用量（端点返回；缺失时上层用估算值兜底）。
class LlmUsage {
  const LlmUsage({
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.totalTokens = 0,
    this.cachedTokens = 0,
    this.builtinToolCalls = 0,
  }) : _builtinToolUsage = const <String, int>{};

  final int promptTokens;
  final int completionTokens;
  final int totalTokens;

  /// 命中前缀缓存的输入 token（部分厂商提供，仅作展示）。
  final int cachedTokens;

  /// **内置工具调用次数**（账单上的"工具费"口径，**不是** HTTP 请求数）。
  ///
  /// 一次 `/responses` 请求里端点可以跑多次内置工具（web search 每检索一次算一次），
  /// 所以它与"我们发了几个请求"**不成比例**——这正是三口径要分开的原因：
  /// `usage.jsonl` 一行 = ① 一次 HTTP 请求；本字段 = ② 该次请求内的工具调用次数；
  /// `prompt/completion` = ③ 计费 token。
  ///
  /// `0` = 端点没报这个字段 **或** 确实没用内置工具（两者在展示上等价：
  /// "没有可记的工具费"）。要区分"没报"与"报了 0"请看 [builtinToolUsage] 是否为空。
  final int builtinToolCalls;

  /// 明细（工具名 → 次数），例如 `{web_search: 2, file_search: 1}`。
  ///
  /// 空 = 端点没报（不是"报了 0 次"）：展示层据此显示 `—` 而不是 `0`。
  /// 字段是常量空表时不可变，所以这里也用 `const` 兜底。
  Map<String, int> get builtinToolUsage => _builtinToolUsage;
  final Map<String, int> _builtinToolUsage;

  /// 端点是否报过内置工具用量（判据：明细非空）。
  bool get hasBuiltinToolUsage => _builtinToolUsage.isNotEmpty;

  bool get isEmpty =>
      promptTokens == 0 && completionTokens == 0 && totalTokens == 0;

  /// 带内置工具明细的构造（[builtinToolCalls] 缺省由明细求和得出）。
  ///
  /// 刻意**不是 const**：缺省值要算明细之和，那是一个表达式而不是常量。
  LlmUsage.withBuiltinTools({
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.totalTokens = 0,
    this.cachedTokens = 0,
    Map<String, int> builtinToolUsage = const <String, int>{},
    int? builtinToolCalls,
  }) : _builtinToolUsage = builtinToolUsage,
       builtinToolCalls = builtinToolCalls ?? _sumOrZero(builtinToolUsage);

  static int _sumOrZero(Map<String, int> usage) =>
      usage.values.fold<int>(0, (int sum, int value) => sum + value);

  /// 在当前用量上挂内置工具明细（其余字段原样）。
  LlmUsage withBuiltinUsage(Map<String, int> usage) {
    if (usage.isEmpty) return this;
    final Map<String, int> merged = <String, int>{
      ..._builtinToolUsage,
      for (final MapEntry<String, int> entry in usage.entries)
        entry.key: (_builtinToolUsage[entry.key] ?? 0) + entry.value,
    };
    return LlmUsage.withBuiltinTools(
      promptTokens: promptTokens,
      completionTokens: completionTokens,
      totalTokens: totalTokens,
      cachedTokens: cachedTokens,
      builtinToolUsage: merged,
      builtinToolCalls: builtinToolCalls + _sumOrZero(usage),
    );
  }
}

/// 传输层流式事件。
sealed class LlmStreamEvent {
  const LlmStreamEvent();
}

/// 正文增量。
final class LlmTextDelta extends LlmStreamEvent {
  const LlmTextDelta(this.text);

  final String text;
}

/// 推理（thinking）增量。
final class LlmThinkingDelta extends LlmStreamEvent {
  const LlmThinkingDelta(this.text);

  final String text;
}

/// **Responses 的推理项**（`response.output_item.done` 里 `item.type=="reasoning"`）。
///
/// 它不是可读正文，而是下一轮要原样带回服务端的 item（通常含
/// `encrypted_content`）；会话把它交给存储层，重建历史时再插回请求。
final class LlmReasoningItem extends LlmStreamEvent {
  const LlmReasoningItem(this.item);

  final Map<String, dynamic> item;
}

/// 工具调用增量：同一 [index] 的分片需要按到达顺序拼接。
final class LlmToolCallDelta extends LlmStreamEvent {
  const LlmToolCallDelta({
    required this.index,
    this.id,
    this.name,
    this.argumentsDelta = '',
  });

  final int index;
  final String? id;
  final String? name;
  final String argumentsDelta;
}

/// **内置工具被执行了一次**（Responses 的 `web_search_call` / `file_search_call` /
/// `code_interpreter_call` / `image_generation_call` / `mcp_call`）。
///
/// 与 [LlmToolCallDelta] 的**本质区别**（也是三口径的由来）：
/// - [LlmToolCallDelta] = 模型请**我们**执行一个工具：执行完还要再发一次 HTTP 请求，
///   所以 ① 请求数会增加；
/// - 本事件 = **端点自己**跑完了一个工具：这一次请求里跑了几次都不会再多一次 HTTP，
///   账单上的工具费却按次叠加 ⇒ ① 与 ② 不成比例。
///
/// 它**不是**对话内容：不拼正文、不进请求历史（内置工具没有 `function_call_output`
/// 那一半），只用来渲染一行"联网搜索 / 代码解释器…"并记一次工具费。
final class LlmBuiltinToolEvent extends LlmStreamEvent {
  const LlmBuiltinToolEvent({
    required this.tool,
    required this.kind,
    this.id = '',
    this.status = '',
    this.index = 0,
    this.detail = '',
  });

  /// 归一名：`web_search` / `file_search` / `code_interpreter` / `image_generation` /
  /// `mcp` / `mcp_approval`（**取内置工具名，不是 item.type**：`web_search_call`
  /// 去掉 `_call` 才是账单上的名字）。
  final String tool;

  /// 端点的原始 `item.type`（`web_search_call` …）：排查时用它对照协议文档。
  final String kind;

  /// 端点给的 item id（`ws_…` / `fs_…`）；空 = 这个 item 没带。
  final String id;

  /// 端点报告的执行状态（`in_progress` / `completed` / `failed` / `searching`…）。
  final String status;

  /// 该 item 在 `output` 里的下标（同一响应里多次调用按它排序）。
  final int index;

  /// 一句**可读**补充（查询词、失败原因、审批提示…）；空 = 没有可说的。
  ///
  /// 它只给人看，绝不拼进请求上下文。
  final String detail;

  /// 是否已经跑完（`completed` 或端点压根没给 status）。
  bool get done => status.isEmpty || status == 'completed';

  /// 是否失败（`failed` / `incomplete`）。
  bool get failed => status == 'failed' || status == 'incomplete';
}

/// **`mcp_approval_request`：端点要求人来批准一次 MCP 调用**。
///
/// 本期**不做审批流**（B3 明确不做），所以这里只做一件事：把"端点正在等人批准"
/// 这件事**如实**变成一条可读提示，而不是静默丢弃——静默丢弃的表现是"模型停住了，
/// 界面什么都没有"，用户只会以为卡死。说明文案见 [message]。
final class LlmBuiltinToolApprovalRequired extends LlmStreamEvent {
  const LlmBuiltinToolApprovalRequired({
    required this.message,
    this.id = '',
    this.serverLabel = '',
  });

  /// 可读说明（直接可展示给用户）。
  final String message;

  /// 审批请求的 id（本期只用于日志/去重，不做回执）。
  final String id;

  /// 服务端名字（`item.server_label`，可能为空）。
  final String serverLabel;
}

/// **`message.content[].annotations` 里的 `url_citation`**：联网结果的出处。
///
/// 官方要求"展示网络结果时必须给出可点引用"，所以这些数据**不能丢**：它挂在
/// 本轮正文上（[LlmAnnotationEvent.index] = 该正文 item 的 output_index）。
///
/// 与正文增量分开的原因：正文是逐片到达的，引用是**检索完成后一次性**给的；
/// 混进 [LlmTextDelta] 会让"用户看到的正文"与"端点发的正文"不再逐字一致。
final class LlmAnnotationEvent extends LlmStreamEvent {
  const LlmAnnotationEvent({
    required this.citations,
    this.index = 0,
  });

  /// 该正文 item 上的引用（去重后）。
  final List<LlmUrlCitation> citations;

  /// 正文 item 的 output_index。
  final int index;
}

/// 一条 `url_citation`（字段照协议：`url` / `title` / `start_index` / `end_index`）。
class LlmUrlCitation {
  const LlmUrlCitation({
    required this.url,
    this.title = '',
    this.startIndex = -1,
    this.endIndex = -1,
  });

  final String url;
  final String title;

  /// 引用在正文里的起止字符（端点可能不给 ⇒ -1）。
  final int startIndex;
  final int endIndex;

  bool get hasRange => startIndex >= 0 && endIndex > startIndex;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'url': url,
    if (title.isNotEmpty) 'title': title,
    if (hasRange) 'start_index': startIndex,
    if (hasRange) 'end_index': endIndex,
  };

  /// 从线协议解析；`url` 为空返回 null（没有 url 的引用点不开，不算引用）。
  static LlmUrlCitation? tryFromWire(Object? raw) {
    if (raw is! Map) return null;
    final String type = (raw['type'] ?? '').toString();
    if (type.isNotEmpty && type != 'url_citation') return null;
    final String url = (raw['url'] ?? '').toString().trim();
    if (url.isEmpty) return null;
    return LlmUrlCitation(
      url: url,
      title: (raw['title'] ?? '').toString(),
      startIndex: (raw['start_index'] as num?)?.toInt() ?? -1,
      endIndex: (raw['end_index'] as num?)?.toInt() ?? -1,
    );
  }
}

/// 用量（通常只在最后一帧出现）。
final class LlmUsageEvent extends LlmStreamEvent {
  const LlmUsageEvent(this.usage);

  final LlmUsage usage;
}

/// 本轮流结束（`finish_reason`）。
final class LlmFinishEvent extends LlmStreamEvent {
  const LlmFinishEvent(this.reason, {this.responseId = ''});

  final String reason;

  /// Responses 的响应 id（`response.id`）；chat 与未给 id 的端点为空白。
  ///
  /// 它只会在**成功收尾**时带上：会话据此把 `previous_response_id` 链推进一格；
  /// 失败 / 取消 / 回退 chat 都不会带，链随之失效。
  final String responseId;
}

/// **重试进度**：这次尝试失败了、即将退避重试（说给用户听的一句话）。
///
/// 它不是模型输出，也**不影响**"这一跳是否已经产出内容"的判定——传输层在它之后
/// 照样可以重试（它被排除在"已交给上层的事件"之外，见 HttpSseTransport.stream）；
/// 上层（LlmSession）把它翻成 `AgentNotice`，落库时带 `llm_hidden`。
final class LlmRetryNotice extends LlmStreamEvent {
  const LlmRetryNotice(
    this.message, {
    required this.attempt,
    required this.total,
  });

  /// 可读文案（含失败原因与等待时长）。
  final String message;

  /// 这是第几次重试（从 1 起）。
  final int attempt;

  /// 一共允许几次重试。
  final int total;
}

/// 失败（HTTP 错误、流中错误帧、网络异常、超时、取消）。
final class LlmFailureEvent extends LlmStreamEvent {
  const LlmFailureEvent(
    this.message, {
    this.statusCode,
    this.cancelled = false,
    this.livenessLost = false,
    this.retryable = true,
  });

  final String message;
  final int? statusCode;

  /// 是否因用户取消而中断（不算错误，UI 不报错）。
  final bool cancelled;

  /// 是否因**心跳丢失（链路失活）**而失败。
  ///
  /// 与普通端点错误区分开：这一类的正确反应是**重连 / 提示用户链路已断**，而不是
  /// 让用户去改模型配置。判据见 HttpSseTransport：工具表为空的请求按"连续 N 次
  /// 心跳未达"判死；**声明了工具的请求不按字节静默判死**（工具调用参数 / 长
  /// prefill 期间零字节是正常的，只认 I/O 错误与显式取消）。
  final bool livenessLost;

  /// 是否【值得重试】（默认 true；口径见 HttpSseTransport 的「重试口径」一节）。
  ///
  /// 传输层按它 + [statusCode] 一起判定。显式置 false 的是【端点已经把话说完了】
  /// 的那一类：流中 error 帧（HTTP 200 但正文是错误对象，例如余额不足、密钥无效）
  /// ——重试只是把同一句拒绝听 5 遍，白花 5 次配额与几分钟等待。
  final bool retryable;
}
