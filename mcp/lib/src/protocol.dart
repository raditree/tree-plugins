import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'config.dart';
import 'methods.dart';

/// MCP 协议版本（客户端声明；服务端可回自己支持的版本）。
const String kMcpProtocolVersion = '2025-06-18';

/// 建连握手窗口：进程起得来但一直不回 `initialize` 时不无限等待。
///
/// **为什么是 60s 而不是 20s**（2026-11-25 现场回归）：一次握手要盖住「起子进程 +
/// npm/npx 解析 + 远端 OAuth 发现 + initialize + 三轮 */*list 分页」。实测
/// `npx -y mcp-remote https://search.parallel.ai/mcp` 在**同一台机器**上第一次
/// 8s、第二次 10s、核心目录做 cwd 时 14s，冷缓存还能更久——20s 上界正好卡在
/// 分布尾部，于是"偶发"其实是"经常"。超时不再是灾难（见 [McpService] 的失败
/// 后台重试），但把上界放在分布尾部之外才是对的做法。
///
/// 需要更紧/更宽的口径时用 `TREE_MCP_HANDSHAKE_TIMEOUT_MS` 覆盖（部署/调试用）。
const Duration kMcpHandshakeTimeout = Duration(seconds: 60);

/// 握手超时的环境变量名（毫秒）。
const String kHandshakeTimeoutEnv = 'TREE_MCP_HANDSHAKE_TIMEOUT_MS';

/// 解析握手窗口：环境变量给了正数毫秒就用它，否则用 [kMcpHandshakeTimeout]。
///
/// 非法值（非数字 / ≤0）按下限处理而不是报错：一个写错的部署变量不该让 MCP
/// 整个不可用；日志由调用方决定是否记。
Duration mcpHandshakeTimeoutOf(Map<String, String> env) {
  final int? ms = int.tryParse((env[kHandshakeTimeoutEnv] ?? '').trim());
  if (ms == null || ms <= 0) return kMcpHandshakeTimeout;
  return Duration(milliseconds: ms);
}

class McpException implements Exception {
  McpException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 服务端 initialize 声明的能力。
class McpCapabilities {
  const McpCapabilities({
    this.tools = false,
    this.resources = false,
    this.resourceSubscriptions = false,
    this.prompts = false,
    this.logging = false,
  });

  final bool tools;
  final bool resources;
  final bool resourceSubscriptions;
  final bool prompts;
  final bool logging;

  factory McpCapabilities.fromJson(Map<String, dynamic>? json) {
    final Map<String, dynamic> caps = json ?? <String, dynamic>{};
    final Map<String, dynamic> resources =
        (caps['resources'] as Map<dynamic, dynamic>? ?? const <dynamic, dynamic>{})
            .map((dynamic k, dynamic v) => MapEntry(k.toString(), v));
    return McpCapabilities(
      tools: caps['tools'] != null,
      resources: caps['resources'] != null,
      resourceSubscriptions: resources['subscribe'] == true,
      prompts: caps['prompts'] != null,
      logging: caps['logging'] != null,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    if (tools) 'tools': <String, dynamic>{},
    if (resources)
      'resources': <String, dynamic>{
        if (resourceSubscriptions) 'subscribe': true,
      },
    if (prompts) 'prompts': <String, dynamic>{},
    if (logging) 'logging': <String, dynamic>{},
  };
}

class McpToolInfo {
  const McpToolInfo({
    required this.name,
    this.description = '',
    this.inputSchema = const <String, dynamic>{},
  });
  final String name;
  final String description;
  final Map<String, dynamic> inputSchema;
  factory McpToolInfo.fromJson(Map<String, dynamic> json) => McpToolInfo(
    name: (json['name'] ?? '').toString(),
    description: (json['description'] ?? '').toString(),
    inputSchema: (json['inputSchema'] as Map<dynamic, dynamic>? ??
            const <dynamic, dynamic>{})
        .map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
  );
}

class McpResourceInfo {
  const McpResourceInfo({
    required this.uri,
    this.name = '',
    this.description = '',
    this.mimeType = '',
  });
  final String uri;
  final String name;
  final String description;
  final String mimeType;
  factory McpResourceInfo.fromJson(Map<String, dynamic> json) => McpResourceInfo(
    uri: (json['uri'] ?? '').toString(),
    name: (json['name'] ?? '').toString(),
    description: (json['description'] ?? '').toString(),
    mimeType: (json['mimeType'] ?? '').toString(),
  );
}

class McpResourceTemplate {
  const McpResourceTemplate({
    required this.uriTemplate,
    this.name = '',
    this.description = '',
    this.mimeType = '',
  });
  final String uriTemplate;
  final String name;
  final String description;
  final String mimeType;
  factory McpResourceTemplate.fromJson(Map<String, dynamic> json) =>
      McpResourceTemplate(
        uriTemplate: (json['uriTemplate'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        description: (json['description'] ?? '').toString(),
        mimeType: (json['mimeType'] ?? '').toString(),
      );
}

class McpPromptInfo {
  const McpPromptInfo({
    required this.name,
    this.description = '',
    this.arguments = const <Map<String, dynamic>>[],
  });
  final String name;
  final String description;
  final List<Map<String, dynamic>> arguments;
  factory McpPromptInfo.fromJson(Map<String, dynamic> json) => McpPromptInfo(
    name: (json['name'] ?? '').toString(),
    description: (json['description'] ?? '').toString(),
    arguments: <Map<String, dynamic>>[
      for (final Object? arg in (json['arguments'] as List<dynamic>? ?? const <dynamic>[]))
        if (arg is Map)
          arg.map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
    ],
  );
}

class McpRoot {
  const McpRoot({required this.uri, this.name = ''});
  final String uri;
  final String name;
  Map<String, dynamic> toJson() => <String, dynamic>{'uri': uri, 'name': name};
}

/// 一次 tools/call 的结果（content 拼成模型可读文本，图像 / 音频单独保留）。
class McpCallResult {
  const McpCallResult({
    required this.text,
    this.isError = false,
    this.raw = const <String, dynamic>{},
    this.media = const <Map<String, dynamic>>[],
  });
  final String text;
  final bool isError;
  final Map<String, dynamic> raw;

  /// 结构化媒体：`{type: image|audio, mime, base64, name}`。
  ///
  /// MCP 的 `content` 里 `type=image/audio` 是 base64 + mimeType；这里原样保留，
  /// 供插件宿主转成 Agent 工具结果里的图像，而不是被拼成一大段 base64 文本。
  final List<Map<String, dynamic>> media;
}

/// 一次 resources/read 的结果。
class McpReadResult {
  const McpReadResult(this.contents);
  final List<Map<String, dynamic>> contents;
  String get text => <String>[
    for (final Map<String, dynamic> item in contents)
      (item['text'] ?? item['blob'] ?? '').toString(),
  ].where((String value) => value.isNotEmpty).join('\n');
}

/// 一次 prompts/get 的结果。
class McpPromptResult {
  const McpPromptResult({this.description = '', this.messages = const <Map<String, dynamic>>[]});
  final String description;
  final List<Map<String, dynamic>> messages;
  String get text => <String>[
    if (description.isNotEmpty) description,
    for (final Map<String, dynamic> message in messages)
      '[${message['role'] ?? 'user'}] ${_contentText(message['content'])}',
  ].join('\n');
}

String _contentText(Object? content) {
  if (content is String) return content;
  if (content is Map) {
    return (content['text'] ?? content['data'] ?? jsonEncode(content)).toString();
  }
  return content?.toString() ?? '';
}

/// MCP stdio 客户端：JSON-RPC 2.0、逐行传输。
///
/// 覆盖 initialize / initialized、tools/resources/prompts 自发现（分页）、
/// list_changed、resources/read、prompts/get、roots/list 与关闭。
class McpProtocolClient {
  McpProtocolClient._(this.config, this._process) {
    _stdoutSub = _process!.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onLine);
    _stderrSub = _process.stderr.transform(utf8.decoder).listen((String chunk) {
      _stderr.write(chunk);
      if (_stderr.length > 8192) {
        final String all = _stderr.toString();
        _stderr
          ..clear()
          ..write(all.substring(all.length - 8192));
      }
    });
  }

  final McpServerConfig config;
  final Process? _process;
  late final StreamSubscription<String> _stdoutSub;
  late final StreamSubscription<String> _stderrSub;
  final StringBuffer _stderr = StringBuffer();
  final Map<int, Completer<Map<String, dynamic>>> _pending =
      <int, Completer<Map<String, dynamic>>>{};
  int _nextId = 0;
  bool _closed = false;

  Map<String, dynamic> serverInfo = <String, dynamic>{};
  String protocolVersion = '';
  McpCapabilities capabilities = const McpCapabilities();
  final List<McpToolInfo> tools = <McpToolInfo>[];
  final List<McpResourceInfo> resources = <McpResourceInfo>[];
  final List<McpResourceTemplate> resourceTemplates = <McpResourceTemplate>[];
  final List<McpPromptInfo> prompts = <McpPromptInfo>[];
  List<McpRoot> roots = const <McpRoot>[];
  void Function()? onChanged;
  final List<String> logMessages = <String>[];

  /// 启动服务、握手并完成首轮自发现。
  ///
  /// [timeout] 是**整个建连**（起进程 → initialize → 首轮自发现）的上界；不给时
  /// 取 [mcpHandshakeTimeoutOf]（`TREE_MCP_HANDSHAKE_TIMEOUT_MS` 可覆盖）。
  static Future<McpProtocolClient> connect(
    McpServerConfig config, {
    Duration? timeout,
  }) async {
    if (config.command.trim().isEmpty) {
      throw McpException('MCP 服务 ${config.name} 未配置 command');
    }
    final Duration budget = timeout ?? mcpHandshakeTimeoutOf(Platform.environment);
    final Process process;
    try {
      process = await Process.start(
        config.command,
        config.args,
        environment: config.env.isEmpty ? null : config.env,
        runInShell: Platform.isWindows,
      );
    } catch (error) {
      throw McpException('启动 MCP 服务 ${config.name} 失败：$error');
    }
    final McpProtocolClient client = McpProtocolClient._(config, process);
    bool timedOut = false;
    // 进程起得来却一直不回 initialize 时，不能让一次注册 / 列表把委派队列
    // 永远挂住：握手有界，超时即关进程。
    //
    // **不用 `Future.timeout`**：它只让调用方不再等，`_initialize()` 还在后台跑，
    // 关闭之后那些 `await` 会把异常抛成"未捕获"——日志里只剩一句没有上下文的
    // 报错，真正的原因（子进程 stderr）反而看不到。这里到点先**关进程**，让在途
    // 请求以"已关闭"立刻失败，再统一翻译成可读错误。
    final Timer watchdog = Timer(budget, () {
      timedOut = true;
      unawaited(client.close());
    });
    try {
      await client._initialize();
    } catch (error) {
      // 关之前先把 stderr 尾巴取出来：子进程的报错（"npx 不是内部或外部命令"、
      // 远端 401、OAuth 失败……）是唯一能解释这次失败的东西，丢了就只剩
      // "TimeoutException"，排查只能靠手工复现。
      final String tail = _stderrTailOf(client);
      await client.close();
      throw McpException(
        'MCP 服务 ${config.name} 连接失败：'
        '${timedOut ? '${budget.inSeconds}s 内没有完成握手与工具自发现' : '$error'}'
        '${tail.isEmpty ? '' : '\n子进程 stderr（末段）：\n$tail'}',
      );
    } finally {
      watchdog.cancel();
    }
    return client;
  }

  /// 子进程 stderr 的末段（最多 [lines] 行），用作失败原因里的诊断信息。
  static String _stderrTailOf(McpProtocolClient client, {int lines = 20}) {
    final List<String> all = client.stderrTail
        .split('\n')
        .map((String line) => line.trimRight())
        .where((String line) => line.trim().isNotEmpty)
        .toList(growable: false);
    if (all.isEmpty) return '';
    final List<String> tail = all.length <= lines
        ? all
        : all.sublist(all.length - lines);
    return tail.join('\n');
  }

  bool get isClosed => _closed;
  String get stderrTail => _stderr.toString();

  Future<void> _initialize() async {
    final Map<String, dynamic> result = await request(
      McpMethods.initialize,
      <String, dynamic>{
        'protocolVersion': kMcpProtocolVersion,
        'capabilities': <String, dynamic>{
          'roots': <String, dynamic>{'listChanged': true},
        },
        'clientInfo': <String, dynamic>{'name': 'tree-mcp', 'version': '0.1.0'},
      },
    );
    serverInfo = (result['serverInfo'] as Map<dynamic, dynamic>? ??
            const <dynamic, dynamic>{})
        .map((dynamic k, dynamic v) => MapEntry(k.toString(), v));
    protocolVersion = (result['protocolVersion'] ?? '').toString();
    capabilities = McpCapabilities.fromJson(
      (result['capabilities'] as Map<dynamic, dynamic>? ?? const <dynamic, dynamic>{})
          .map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
    );
    notify(McpMethods.initialized, <String, dynamic>{});
    await refreshAll();
  }

  /// 拉取三类能力清单（服务端声明了才拉；分页一次拉全）。
  Future<void> refreshAll() async {
    if (capabilities.tools) {
      final List<McpToolInfo> next = <McpToolInfo>[];
      for (final Map<String, dynamic> raw in await _listAll(McpMethods.toolsList, 'tools')) {
        next.add(McpToolInfo.fromJson(raw));
      }
      tools
        ..clear()
        ..addAll(next);
    }
    if (capabilities.resources) {
      final List<McpResourceInfo> nextResources = <McpResourceInfo>[];
      for (final Map<String, dynamic> raw
          in await _listAll(McpMethods.resourcesList, 'resources')) {
        nextResources.add(McpResourceInfo.fromJson(raw));
      }
      resources
        ..clear()
        ..addAll(nextResources);
      try {
        final List<McpResourceTemplate> nextTemplates = <McpResourceTemplate>[];
        for (final Map<String, dynamic> raw
            in await _listAll(McpMethods.resourceTemplatesList, 'resourceTemplates')) {
          nextTemplates.add(McpResourceTemplate.fromJson(raw));
        }
        resourceTemplates
          ..clear()
          ..addAll(nextTemplates);
      } on McpException {
        // 老服务端可能没有 templates/list：保留已有清单，不阻断握手。
      }
    }
    if (capabilities.prompts) {
      final List<McpPromptInfo> nextPrompts = <McpPromptInfo>[];
      for (final Map<String, dynamic> raw in await _listAll(McpMethods.promptsList, 'prompts')) {
        nextPrompts.add(McpPromptInfo.fromJson(raw));
      }
      prompts
        ..clear()
        ..addAll(nextPrompts);
    }
    onChanged?.call();
  }

  Future<List<Map<String, dynamic>>> _listAll(
    String method,
    String key,
  ) async {
    final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
    String cursor = '';
    for (int page = 0; page < 32; page++) {
      final Map<String, dynamic> result = await request(
        method,
        <String, dynamic>{if (cursor.isNotEmpty) 'cursor': cursor},
      );
      final Object? items = result[key];
      if (items is List) {
        for (final Object? item in items) {
          if (item is Map) {
            out.add(item.map((dynamic k, dynamic v) => MapEntry(k.toString(), v)));
          }
        }
      }
      cursor = (result['nextCursor'] ?? '').toString();
      if (cursor.isEmpty) break;
    }
    return out;
  }

  Future<Map<String, dynamic>> request(
    String method,
    Map<String, dynamic> params, {
    Duration? timeout,
  }) {
    if (_closed) {
      return Future<Map<String, dynamic>>.error(
        McpException('MCP 服务 ${config.name} 已关闭'),
      );
    }
    final int id = ++_nextId;
    final Completer<Map<String, dynamic>> completer =
        Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _write(<String, dynamic>{
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params,
    });
    final Future<Map<String, dynamic>> future = completer.future;
    return timeout == null ? future : future.timeout(timeout);
  }

  void notify(String method, Map<String, dynamic> params) {
    if (_closed) return;
    _write(<String, dynamic>{
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
    });
  }

  void _write(Map<String, dynamic> message) {
    try {
      _process?.stdin.writeln(jsonEncode(message));
    } catch (error) {
      _failPending('MCP 服务 ${config.name} 写入失败：$error');
    }
  }

  void _onLine(String line) {
    if (line.trim().isEmpty) return;
    Map<String, dynamic> message;
    try {
      message = (jsonDecode(line) as Map<dynamic, dynamic>)
          .map((dynamic k, dynamic v) => MapEntry(k.toString(), v));
    } catch (_) {
      return;
    }
    final Object? id = message['id'];
    final String method = (message['method'] ?? '').toString();
    if (method.isNotEmpty) {
      if (id != null) {
        _handleServerRequest(id, method, message['params']);
      } else {
        _handleNotification(method);
      }
      return;
    }
    if (id is int) {
      final Completer<Map<String, dynamic>>? pending = _pending.remove(id);
      if (pending == null || pending.isCompleted) return;
      final Object? error = message['error'];
      if (error is Map) {
        pending.completeError(
          McpException('MCP $method 失败：${error['message'] ?? ''}'),
        );
      } else {
        pending.complete(
          (message['result'] as Map<dynamic, dynamic>? ?? const <dynamic, dynamic>{})
              .map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
        );
      }
    }
  }

  void _handleNotification(String method) {
    switch (method) {
      case McpMethods.toolsListChanged:
        unawaited(_refreshTools());
      case McpMethods.resourcesListChanged:
        unawaited(_refreshResources());
      case McpMethods.promptsListChanged:
        unawaited(_refreshPrompts());
      case McpMethods.logMessage:
        // logging 通知只入队，供上下文/诊断读取。
      default:
        break;
    }
  }

  Future<void> _refreshTools() async {
    if (!capabilities.tools) return;
    final List<McpToolInfo> next = <McpToolInfo>[];
    for (final Map<String, dynamic> raw in await _listAll('tools/list', 'tools')) {
      next.add(McpToolInfo.fromJson(raw));
    }
    tools
      ..clear()
      ..addAll(next);
    onChanged?.call();
  }

  Future<void> _refreshResources() async {
    if (!capabilities.resources) return;
    final List<McpResourceInfo> next = <McpResourceInfo>[];
    for (final Map<String, dynamic> raw in await _listAll('resources/list', 'resources')) {
      next.add(McpResourceInfo.fromJson(raw));
    }
    resources
      ..clear()
      ..addAll(next);
    onChanged?.call();
  }

  Future<void> _refreshPrompts() async {
    if (!capabilities.prompts) return;
    final List<McpPromptInfo> next = <McpPromptInfo>[];
    for (final Map<String, dynamic> raw in await _listAll('prompts/list', 'prompts')) {
      next.add(McpPromptInfo.fromJson(raw));
    }
    prompts
      ..clear()
      ..addAll(next);
    onChanged?.call();
  }

  void _handleServerRequest(Object id, String method, Object? _) {
    switch (method) {
      case McpMethods.rootsList:
        _write(<String, dynamic>{
          'jsonrpc': '2.0',
          'id': id,
          'result': <String, dynamic>{
            'roots': <Map<String, dynamic>>[
              for (final McpRoot root in roots) root.toJson(),
            ],
          },
        });
      case McpMethods.ping:
        _write(<String, dynamic>{'jsonrpc': '2.0', 'id': id, 'result': <String, dynamic>{}});
      default:
        _write(<String, dynamic>{
          'jsonrpc': '2.0',
          'id': id,
          'error': <String, dynamic>{
            'code': -32601,
            'message': '客户端不支持 $method',
          },
        });
    }
  }

  void setRoots(List<McpRoot> next) {
    roots = List<McpRoot>.unmodifiable(next);
    notify(McpMethods.rootsListChanged, <String, dynamic>{});
  }

  Future<McpCallResult> callTool(
    String name,
    Map<String, dynamic> arguments,
  ) async {
    final Map<String, dynamic> result = await request(McpMethods.toolsCall, <String, dynamic>{
      'name': name,
      'arguments': arguments,
    });
    final Object? content = result['content'];
    final List<String> parts = <String>[];
    final List<Map<String, dynamic>> media = <Map<String, dynamic>>[];
    if (content is List) {
      for (int i = 0; i < content.length; i++) {
        final Object? item = content[i];
        if (item is! Map) {
          if (item != null) parts.add(item.toString());
          continue;
        }
        _appendContent(item, parts, media, name: '$name#${i + 1}');
      }
    } else if (result['content'] != null) {
      parts.add(result['content'].toString());
    }
    return McpCallResult(
      text: parts.join('\n'),
      isError: result['isError'] == true,
      raw: result,
      media: media,
    );
  }

  /// 按 MCP `content` 的类型拆分：文本进正文，图像 / 音频进媒体，其余给出可读描述。
  static void _appendContent(
    Map<dynamic, dynamic> item,
    List<String> parts,
    List<Map<String, dynamic>> media, {
    required String name,
  }) {
    final String type = (item['type'] ?? '').toString();
    switch (type) {
      case 'text':
        final String text = (item['text'] ?? '').toString();
        if (text.isNotEmpty) parts.add(text);
      case 'image':
      case 'audio':
        final String data = (item['data'] ?? '').toString();
        final String mime = (item['mimeType'] ?? '').toString();
        if (data.isEmpty) {
          parts.add('（$type 内容为空）');
          return;
        }
        media.add(<String, dynamic>{
          'type': type,
          'mime': mime.isEmpty
              ? (type == 'image' ? 'image/png' : 'application/octet-stream')
              : mime,
          'base64': data,
          'name': name,
        });
        parts.add(
          '（$type：${mime.isEmpty ? type : mime}，约 ${(data.length * 3 / 4).round()} 字节）',
        );
      case 'resource_link':
        final String uri = (item['uri'] ?? '').toString();
        final String label = (item['name'] ?? '').toString();
        final String mime = (item['mimeType'] ?? '').toString();
        parts.add(
          '[资源链接] ${label.isEmpty ? uri : '$label ($uri)'}'
          '${mime.isEmpty ? '' : ' $mime'}',
        );
      case 'resource':
        final Object? raw = item['resource'];
        if (raw is! Map) {
          parts.add('[嵌入资源] ${jsonEncode(item)}');
          return;
        }
        final String uri = (raw['uri'] ?? '').toString();
        final String mime = (raw['mimeType'] ?? '').toString();
        final String text = (raw['text'] ?? '').toString();
        if (text.isNotEmpty) {
          parts.add(text);
          return;
        }
        final String blob = (raw['blob'] ?? '').toString();
        if (blob.isEmpty) {
          parts.add('[嵌入资源] $uri');
          return;
        }
        if (mime.startsWith('image/')) {
          media.add(<String, dynamic>{
            'type': 'image',
            'mime': mime,
            'base64': blob,
            'name': name,
          });
          parts.add('（嵌入图像：$mime，约 ${(blob.length * 3 / 4).round()} 字节）'
              '${uri.isEmpty ? '' : ' $uri'}');
          return;
        }
        parts.add(
          '[嵌入资源] ${uri.isEmpty ? name : uri} $mime'
          '（blob 约 ${(blob.length * 3 / 4).round()} 字节，未内联）',
        );
      default:
        // 未识别的类型：保留可读文本，绝不把 base64 当正文拼进去。
        if (item['text'] != null) {
          parts.add(item['text'].toString());
        } else {
          parts.add(jsonEncode(item));
        }
    }
  }

  Future<McpReadResult> readResource(String uri) async {
    final Map<String, dynamic> result = await request(
      McpMethods.resourcesRead,
      <String, dynamic>{'uri': uri},
    );
    final List<Map<String, dynamic>> contents = <Map<String, dynamic>>[
      for (final Object? item in (result['contents'] as List<dynamic>? ?? const <dynamic>[]))
        if (item is Map)
          item.map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
    ];
    return McpReadResult(contents);
  }

  Future<McpPromptResult> getPrompt(
    String name, [
    Map<String, dynamic> arguments = const <String, dynamic>{},
  ]) async {
    final Map<String, dynamic> result = await request(McpMethods.promptsGet, <String, dynamic>{
      'name': name,
      'arguments': arguments,
    });
    return McpPromptResult(
      description: (result['description'] ?? '').toString(),
      messages: <Map<String, dynamic>>[
        for (final Object? item in (result['messages'] as List<dynamic>? ?? const <dynamic>[]))
          if (item is Map)
            item.map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
      ],
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _failPending('MCP 服务 ${config.name} 已关闭');
    try {
      await _process?.stdin.close();
    } catch (_) {}
    await _stdoutSub.cancel();
    await _stderrSub.cancel();
    _process?.kill();
  }

  void _failPending(String reason) {
    for (final Completer<Map<String, dynamic>> pending in _pending.values) {
      if (!pending.isCompleted) pending.completeError(McpException(reason));
    }
    _pending.clear();
  }
}