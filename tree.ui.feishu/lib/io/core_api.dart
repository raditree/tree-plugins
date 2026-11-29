import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../remote/ports.dart';

/// 核心 REST 调用失败（statusCode = 0 表示网络 / 解析层失败）。
class CoreApiException implements Exception {
  const CoreApiException(this.message, [this.statusCode = 0]);

  final String message;
  final int statusCode;

  @override
  String toString() => message;
}

/// `GET /api/plugin/configs` 里的一条**UI 类**插件。
class UiPluginEntry {
  const UiPluginEntry({
    required this.id,
    required this.name,
    required this.enabled,
    required this.running,
    required this.health,
    required this.command,
  });

  final String id;
  final String name;

  /// 持久态开关（磁盘上写的值）。
  final bool enabled;

  /// 运行态（来自 `runtime[id].running`）。
  final bool running;

  /// 健康度（`alive` / `degraded` / `unavailable` …）。
  final String health;

  final String command;

  /// 从 `GET /api/plugin/configs` 的响应体里挑出 `runtime == 'ui'` 的条目。
  ///
  /// 只读 `configs[].runtime`（UI 插件安装时由安装流程写入），**不猜**：
  /// headless 条目通常没有这个键，按缺失即非 UI 处理。
  static List<UiPluginEntry> listFromConfigs(Map<String, dynamic> body) {
    final Object? rawConfigs = body['configs'];
    if (rawConfigs is! List) return const <UiPluginEntry>[];
    final Map<String, dynamic> runtime = _asMap(body['runtime']);
    final List<UiPluginEntry> out = <UiPluginEntry>[];
    for (final Object? item in rawConfigs) {
      if (item is! Map) continue;
      final Map<String, dynamic> config = _asMap(item);
      if ('${config['runtime'] ?? ''}'.trim() != 'ui') continue;
      final String id = '${config['id'] ?? ''}'.trim();
      if (id.isEmpty) continue;
      final Map<String, dynamic> state = _asMap(runtime[id]);
      out.add(
        UiPluginEntry(
          id: id,
          name: '${config['name'] ?? id}'.trim(),
          enabled: config['enabled'] != false,
          running: state['running'] == true,
          health: '${state['health'] ?? ''}',
          command: '${config['command'] ?? ''}',
        ),
      );
    }
    return out;
  }

  static Map<String, dynamic> _asMap(Object? value) {
    if (value is! Map) return <String, dynamic>{};
    return value.map((Object? k, Object? v) => MapEntry(k.toString(), v));
  }
}

/// `GET /api/agents` 的只读摘要（S1 只需要选择项）。
class AgentSummary {
  const AgentSummary({
    required this.id,
    required this.name,
    required this.modelId,
    required this.hasSsh,
  });

  final String id;
  final String name;
  final String modelId;
  final bool hasSsh;

  static List<AgentSummary> listFromAgents(Map<String, dynamic> body) {
    final Object? raw = body['agents'];
    if (raw is! List) return const <AgentSummary>[];
    final List<AgentSummary> out = <AgentSummary>[];
    for (final Object? item in raw) {
      if (item is! Map) continue;
      final Map<String, dynamic> agent = item.map(
        (Object? k, Object? v) => MapEntry(k.toString(), v),
      );
      final String id = '${agent['id'] ?? ''}'.trim();
      if (id.isEmpty) continue;
      out.add(
        AgentSummary(
          id: id,
          name: '${agent['name'] ?? id}'.trim(),
          modelId: '${agent['model_id'] ?? ''}',
          hasSsh: agent['has_ssh'] == true,
        ),
      );
    }
    return out;
  }
}

/// `GET /api/agents/{id}/sessions` 里的一条会话（选择器只需要这几个字段）。
class AgentSessionSummary {
  const AgentSessionSummary({
    required this.id,
    required this.title,
    required this.updatedAt,
    required this.messageCount,
  });

  final String id;
  final String title;

  /// 最近更新时间（毫秒时间戳；0 = 核心没给）。
  final int updatedAt;
  final int messageCount;

  static List<AgentSessionSummary> listFromSessions(Map<String, dynamic> body) {
    final Object? raw = body['sessions'];
    if (raw is! List) return const <AgentSessionSummary>[];
    final List<AgentSessionSummary> out = <AgentSessionSummary>[];
    for (final Object? item in raw) {
      if (item is! Map) continue;
      final Map<String, dynamic> session = item.map(
        (Object? k, Object? v) => MapEntry(k.toString(), v),
      );
      final String id = '${session['session_id'] ?? ''}'.trim();
      if (id.isEmpty) continue;
      out.add(
        AgentSessionSummary(
          id: id,
          title: '${session['title'] ?? ''}'.trim(),
          updatedAt: _timeOf(session['updated_at']),
          messageCount: (session['message_count'] as num?)?.toInt() ?? 0,
        ),
      );
    }
    // 核心已按 updated_at 降序；这里再排一次，避免别的插件/旧核心给别的顺序
    // （「最近 10 个」这个口径不能靠上游心情）。
    out.sort(
      (AgentSessionSummary a, AgentSessionSummary b) =>
          b.updatedAt.compareTo(a.updatedAt),
    );
    return out;
  }

  static int _timeOf(Object? value) {
    if (value is num) return value.toInt();
    if (value is String && value.isNotEmpty) {
      final int? asInt = int.tryParse(value.trim());
      if (asInt != null) return asInt;
      return DateTime.tryParse(value)?.millisecondsSinceEpoch ?? 0;
    }
    return 0;
  }

  /// [_timeOf] 的公开别名（消息行的 `timestamp` 是 ISO 字符串，会话行是毫秒数，
  /// 两处解析口径必须一致，所以共用一份）。
  static int timeOf(Object? value) => _timeOf(value);
}

/// 一条会话历史（显示行口径）。
///
/// 只取「切到某个会话后，一眼看清它上次干到哪」需要的字段：角色、正文、时间。
/// 数据来自 `GET /api/conversations/{agentId}`（**显示行**，不含工具参数/结果等
/// 重负载，见 tree.agent 的 `displayRowToJson`）。
class SessionHistoryEntry {
  const SessionHistoryEntry({
    required this.id,
    required this.role,
    required this.kind,
    required this.text,
    required this.timestamp,
    required this.hidden,
    this.toolName = '',
    this.preview = '',
  });

  final String id;

  /// `user` / `agent` / `system`（tree.agent 的口径，不是 OpenAI 的 `assistant`）。
  final String role;

  /// `text` / `tool` / …（工具行不是"消息"，不拿来做状态摘要）。
  final String kind;
  final String text;

  /// 毫秒时间戳（0 = 核心没给）。
  final int timestamp;

  /// `llm_hidden`：只喂模型、不在界面显示的行（注入的提示等），不该被当成状态。
  final bool hidden;

  /// 工具行的工具名（`kind == 'tool'` 时有值）。
  final String toolName;

  /// 工具行的一行摘要（核心算好的 `preview`）。
  final String preview;

  /// 适合作为「上次干到哪」的摘要行：agent 自己说的、纯文本、有内容、可见。
  bool get isAgentText =>
      role == 'agent' && kind == 'text' && !hidden && text.trim().isNotEmpty;

  /// 兜底：任何有正文的可见行。
  bool get hasVisibleText => kind == 'text' && !hidden && text.trim().isNotEmpty;

  static List<SessionHistoryEntry> listFromPage(Map<String, dynamic> body) {
    final Object? raw = body['messages'];
    if (raw is! List) return const <SessionHistoryEntry>[];
    final List<SessionHistoryEntry> out = <SessionHistoryEntry>[];
    for (final Object? item in raw) {
      if (item is! Map) continue;
      final Map<String, dynamic> row = item.map(
        (Object? k, Object? v) => MapEntry(k.toString(), v),
      );
      out.add(
        SessionHistoryEntry(
          id: '${row['id'] ?? ''}'.trim(),
          role: '${row['role'] ?? ''}'.trim(),
          kind: '${row['kind'] ?? 'text'}'.trim(),
          text: '${row['content'] ?? ''}',
          timestamp: AgentSessionSummary.timeOf(row['timestamp']),
          hidden: row['llm_hidden'] == true,
          toolName: '${row['tool_name'] ?? ''}'.trim(),
          preview: '${row['preview'] ?? ''}'.trim(),
        ),
      );
    }
    return out;
  }
}

/// 对核心的 REST 封装（`Authorization: Bearer <一次性 token>`）。
class CoreApi implements AgentGateway {
  CoreApi({
    required this.baseUrl,
    required this.token,
    HttpClient? client,
  }) : _client = client ?? HttpClient();

  /// 核心 REST 基址（`http://127.0.0.1:<port>`）。
  final String baseUrl;

  /// 核心一次性本地 token。
  final String token;

  final HttpClient _client;

  static const Duration _timeout = Duration(seconds: 8);

  /// UI 类插件清单（已过滤，只留 `runtime == 'ui'`）。
  Future<List<UiPluginEntry>> uiPlugins() async {
    final Map<String, dynamic> body = await _getJson('/api/plugin/configs');
    return UiPluginEntry.listFromConfigs(body);
  }

  /// 启用 / 停用一个插件（核心按 `{enabled: bool}` 做热应用）。
  Future<void> setPluginEnabled(String pluginId, bool enabled) async {
    await _sendJson(
      'PATCH',
      '/api/plugin/configs/${Uri.encodeComponent(pluginId)}',
      <String, dynamic>{'enabled': enabled},
    );
  }

  /// 申请一次性引导票据，返回**绝对地址**（相对路径由核心返回 `/bootstrap?t=`）。
  Future<String> bootstrapUrl() async {
    final Map<String, dynamic> body = await _sendJson(
      'POST',
      '/api/bootstrap/ticket',
      <String, dynamic>{},
    );
    final String path = '${body['url'] ?? ''}'.trim();
    if (path.isEmpty) {
      throw const CoreApiException('核心没有返回引导地址（url 为空）');
    }
    return path.startsWith('http') ? path : '$baseUrl$path';
  }

  /// agent 列表（只读）。
  @override
  Future<List<AgentSummary>> agents() async {
    final Map<String, dynamic> body = await _getJson('/api/agents');
    return AgentSummary.listFromAgents(body);
  }

  /// 某个 agent 的会话列表（只读；核心按 `updated_at` 降序）。
  @override
  Future<List<AgentSessionSummary>> sessions(String agentId) async {
    final Map<String, dynamic> body = await _getJson(
      '/api/agents/${Uri.encodeComponent(agentId)}/sessions',
    );
    return AgentSessionSummary.listFromSessions(body);
  }

  /// 会话末尾若干条历史（显示行）。
  ///
  /// `view=main`：排掉临时员工（subagent）的行 —— "这个会话上次干到哪"说的是主
  /// agent 自己。`limit` 取**末尾**一页，正好是「最近」。
  @override
  Future<List<SessionHistoryEntry>> recentHistory(
    String agentId,
    String sessionId, {
    int limit = 20,
  }) async {
    final String path =
        '/api/conversations/${Uri.encodeComponent(agentId)}'
        '?session_id=${Uri.encodeComponent(sessionId)}'
        '&limit=$limit'
        '&view=main';
    final Map<String, dynamic> body = await _getJson(path);
    return SessionHistoryEntry.listFromPage(body);
  }

  /// 新建会话，返回 `session_id`。
  @override
  Future<String> createSession(String agentId, {String title = ''}) async {
    final Map<String, dynamic> body = await _sendJson(
      'POST',
      '/api/agents/${Uri.encodeComponent(agentId)}/sessions',
      <String, dynamic>{if (title.isNotEmpty) 'title': title},
    );
    final Object? session = body['session'];
    final String sessionId = session is Map
        ? '${session['session_id'] ?? ''}'.trim()
        : '';
    if (sessionId.isEmpty) {
      throw const CoreApiException('核心没有返回新会话 id');
    }
    return sessionId;
  }

  /// 给 agent 发一条消息（异步执行）。返回核心实际使用的 `session_id`
  /// （传空时会话由核心创建，必须用返回值回写）。
  @override
  Future<String> sendMessage(
    String agentId,
    String content, {
    String sessionId = '',
  }) async {
    final Map<String, dynamic> body = await _sendJson(
      'POST',
      '/api/agents/${Uri.encodeComponent(agentId)}/messages',
      <String, dynamic>{
        'content': content,
        if (sessionId.isNotEmpty) 'session_id': sessionId,
      },
    );
    return '${body['session_id'] ?? ''}'.trim();
  }

  /// 停止当前会话正在跑的一轮。
  @override
  Future<void> cancel(String agentId, String sessionId) async {
    await _sendJson(
      'POST',
      '/api/agents/${Uri.encodeComponent(agentId)}/cancel',
      <String, dynamic>{if (sessionId.isNotEmpty) 'session_id': sessionId},
    );
  }

  /// 回答 agent 的 `ask_user_question`。
  @override
  Future<void> answerQuestion(String questionId, List<String> answers) async {
    await _sendJson(
      'POST',
      '/api/questions/${Uri.encodeComponent(questionId)}/answer',
      <String, dynamic>{'answers': answers},
    );
  }

  void close() => _client.close(force: true);

  Future<Map<String, dynamic>> _getJson(String path) =>
      _request('GET', path, null);

  Future<Map<String, dynamic>> _sendJson(
    String method,
    String path,
    Map<String, dynamic> body,
  ) => _request(method, path, body);

  Future<Map<String, dynamic>> _request(
    String method,
    String path,
    Map<String, dynamic>? body,
  ) async {
    final Uri uri = Uri.parse('$baseUrl$path');
    try {
      final HttpClientRequest request = await _client
          .openUrl(method, uri)
          .timeout(_timeout);
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      request.headers.contentType = ContentType.json;
      if (body != null) request.write(jsonEncode(body));
      final HttpClientResponse response = await request.close().timeout(
        _timeout,
      );
      final String text = await utf8.decoder.bind(response).join();
      final Map<String, dynamic> json = text.isEmpty
          ? <String, dynamic>{}
          : _decodeObject(text);
      if (response.statusCode >= 400) {
        throw CoreApiException(
          '${json['detail'] ?? '请求失败（HTTP ${response.statusCode}）'}',
          response.statusCode,
        );
      }
      return json;
    } on CoreApiException {
      rethrow;
    } on TimeoutException {
      throw const CoreApiException('核心请求超时');
    } catch (error) {
      throw CoreApiException('核心请求失败：$error');
    }
  }

  static Map<String, dynamic> _decodeObject(String text) {
    try {
      final Object? decoded = jsonDecode(text);
      if (decoded is Map) {
        return decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v));
      }
    } catch (_) {
      // 落到下面的统一异常
    }
    throw const CoreApiException('核心返回的不是 JSON 对象');
  }
}
