/// 工具层与 LLM 层之间的契约。
///
/// 刻意**不引用 LLM 类型**：工具层只需要知道"工具有名字/说明/JSON Schema 参数"，
/// 由引擎在发请求时把它转成 `LlmToolSpec`。这样 M4 的真实工具实现（工作空间 IO
/// + 11 个内置工具）可以完全脱离 LLM 单测。
library;

/// 工具声明。
class ToolSpec {
  const ToolSpec({
    required this.name,
    required this.description,
    this.parameters = const <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{},
    },
  });

  final String name;
  final String description;

  /// JSON Schema（Object）。
  final Map<String, dynamic> parameters;
}

/// 一次工具调用请求。
class ToolInvocation {
  const ToolInvocation({
    required this.id,
    required this.name,
    required this.arguments,
    required this.agentId,
    required this.sessionId,
    this.rawArguments = '',
  });

  /// 引擎生成的调用 id（用于 UI 卡片与取消）。
  final String id;

  /// 工具名。
  final String name;

  /// 已解析的参数（解析失败为空 Map，原始文本见 [rawArguments]）。
  final Map<String, dynamic> arguments;

  /// 模型给的原始参数文本（JSON 解析失败时用于回灌错误说明）。
  final String rawArguments;

  /// 归属的 agent / 会话（工作空间与权限按此解析）。
  final String agentId;
  final String sessionId;
}

/// 工具读到的一张图像：**字节已经到手**，不只是一个路径。
///
/// 为什么带 base64 而不是只带路径：这张图要**落进会话库**——后面轮次回放历史时
/// 模型还得能看见它，而路径会被改 / 被删 / 换工作空间，字节不会。带不带得动由
/// 工具侧把关（超过内联上限就不带，并在正文里如实说明）。
class ToolImagePayload {
  const ToolImagePayload({
    required this.path,
    required this.mime,
    required this.base64,
  });

  /// 工作空间相对路径（给人看 / 给日志看）。
  final String path;

  /// `image/png` / `image/jpeg` / `image/gif` / `image/webp`。
  final String mime;

  /// 原始字节的 base64（**不带** `data:` 前缀）。
  final String base64;

  /// 内联图像内容块的 data URL。
  String get dataUrl => 'data:$mime;base64,$base64';

  Map<String, dynamic> toJson() => <String, dynamic>{
    'path': path,
    'mime': mime,
    'base64': base64,
  };

  /// 从落库形态恢复；缺 base64（老数据 / 被截断）= null，不猜。
  static ToolImagePayload? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String base64 = (raw['base64'] ?? '').toString();
    if (base64.isEmpty) return null;
    return ToolImagePayload(
      path: (raw['path'] ?? '').toString(),
      mime: (raw['mime'] ?? 'image/png').toString(),
      base64: base64,
    );
  }
}

/// 工具读到的一件**媒体**（音频 / 视频）：只记路径与类型，**不揣字节**。
///
/// 为什么与 [ToolImagePayload] 相反、不带 base64：音频 / 视频动辄几十 MB，写进
/// 会话库既顶大小上限，又会在每次历史回放时把整份字节重新塞进请求体。真正的字节
/// 由引擎在**出站时**按模型能力从工作空间现读并上传，拿到 `file_id` 后引用；这里
/// 只留可核对的路径、MIME 与字节数，失败时也够模型自己用 `read` 按块取。
class ToolMediaPayload {
  const ToolMediaPayload({
    required this.path,
    required this.mime,
    required this.kind,
    this.size = 0,
  });

  /// 工作空间相对路径。
  final String path;

  /// `audio/mpeg` / `video/mp4` 等。
  final String mime;

  /// `audio` 或 `video`：决定按模型的哪个能力位（`if_audio` / `if_video`）放行。
  final String kind;

  /// 字节数（0 = 未知）。
  final int size;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'path': path,
    'mime': mime,
    'kind': kind,
    if (size > 0) 'size': size,
  };

  /// 从落库形态恢复；缺路径或 kind 非法 = null，不猜。
  static ToolMediaPayload? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String path = (raw['path'] ?? '').toString();
    final String kind = (raw['kind'] ?? '').toString();
    if (path.isEmpty || (kind != 'audio' && kind != 'video')) return null;
    return ToolMediaPayload(
      path: path,
      mime: (raw['mime'] ?? 'application/octet-stream').toString(),
      kind: kind,
      size: (raw['size'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 工具执行结果。
class ToolOutcome {
  const ToolOutcome(
    this.content, {
    this.isError = false,
    this.images = const <ToolImagePayload>[],
    this.media = const <ToolMediaPayload>[],
  });

  /// 回灌给模型的结果文本（Markdown 或纯文本均可）。
  final String content;

  /// 是否为错误结果（不影响消息格式，仅用于日志/UI 着色）。
  final bool isError;

  /// 这次调用**顺手交给模型看的图像**（工作空间相对路径）。
  ///
  /// 为什么单独占一格：工具结果是纯文本（OpenAI 的 `role: tool` 只收文本），
  /// 模型看不见二进制。`read` 读到图片时把路径放这里，引擎在**这一批工具结果
  /// 全部回灌之后**把它解析成图像内容块追加进请求（见
  /// `llm_session.dart` 的 `toolImageMessages`）。工具层不认识端点的视觉协议，
  /// 引擎不认识工作空间——两边只在这一格上握手。空 = 这次调用没有图像。
  ///
  /// 载荷里**带字节**（`ToolImagePayload.base64`）：它随 `AgentToolEnd` 落进
  /// 会话库（`CoreMessage.toolResultImages`），后面轮次回放历史时模型仍能看见。
  final List<ToolImagePayload> images;

  /// 这次调用顺带读到的**音频 / 视频**（只记路径与 MIME，不揣字节）。
  ///
  /// 与 [images] 同一个握手位置，但送达方式不同：媒体必须在出站时按模型能力
  /// （`if_audio` / `if_video`）现读现传，拿不到就**如实说明**，绝不内联大 base64。
  final List<ToolMediaPayload> media;
}

/// 工具执行器。
abstract interface class ToolRunner {
  /// 本轮可用的工具声明（按 agent/会话可变，例如只有选中 Spec 时才挂 hook）。
  List<ToolSpec> specsFor({required String agentId, required String sessionId});

  /// 执行一次工具调用。
  Future<ToolOutcome> run(
    ToolInvocation invocation, {
    bool Function()? isCancelled,
  });

  /// 释放资源（幂等）。
  Future<void> close();
}

/// M3 的占位执行器：不声明任何工具。
///
/// 没有工具声明时模型不会请求工具，因此它只作为 `LlmSession` 的默认值存在；
/// 若模型仍然请求了工具（例如端点忽略 tools 字段），会回一条可读的错误结果，
/// 让工具循环正常收敛而不是卡死。
class EmptyToolRunner implements ToolRunner {
  const EmptyToolRunner();

  @override
  List<ToolSpec> specsFor({
    required String agentId,
    required String sessionId,
  }) => const <ToolSpec>[];

  @override
  Future<ToolOutcome> run(
    ToolInvocation invocation, {
    bool Function()? isCancelled,
  }) async => const ToolOutcome('工具执行器尚未接入（M4）：无法执行该工具', isError: true);

  @override
  Future<void> close() async {}
}
