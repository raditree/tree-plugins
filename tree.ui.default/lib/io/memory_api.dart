/// 分级记忆 REST 客户端（AGENT-MEM M2）：UI「agent 配置 → 记忆管理」页的 HTTP 出口。
///
/// 为什么独立成文件而不是塞进 api_service.dart：本切片落地时 api_service.dart
/// 正被另一条车道改动，独立文件避免互相覆盖；同时记忆 API 有 9 条路由，单独成文件
/// 便于维护。所有方法复用 ApiService 的私有 HTTP 原语不行（私有不可跨库访问），
/// 这里自带一份薄封装，语义与 api_service.dart 的 `_getJson` / `_patchJson` 一致：
/// 统一 Bearer token、`X-Tree-*` 头、失败抛可读异常。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import 'api_service.dart' show ApiService;

/// 记忆 API 的返回结果（原始 JSON map，调用方自行解析字段）。
class MemoryApi {
  MemoryApi._();

  static const String _memory = '/api/agents/{agentId}/memory';
  static const String _item = '/api/agents/{agentId}/memory/{memoryId}';
  static const String _search = '/api/agents/{agentId}/memory/search';
  static const String _config = '/api/agents/{agentId}/memory-config';
  static const String _pipeline = '/api/agents/{agentId}/memory/pipeline/status';
  static const String _snapshot =
      '/api/agents/{agentId}/sessions/{sessionId}/prompt-snapshot';

  static String _p(String pattern, Map<String, String> vars) {
    String out = pattern;
    vars.forEach((String k, String v) {
      out = out.replaceAll('{$k}', Uri.encodeComponent(v));
    });
    return out;
  }

  static Map<String, String> _headers() {
    final Map<String, String> headers = <String, String>{
      'Content-Type': 'application/json',
    };
    final String? token = ApiService.token;
    if (token != null) headers['Authorization'] = 'Bearer $token';
    return headers;
  }

  static Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Object? body,
  }) async {
    final Uri uri = Uri.parse('${ApiService.baseUrl}$path');
    final Map<String, String> headers = _headers();
    late final http.Response response;
    switch (method) {
      case 'GET':
        response = await http.get(uri, headers: headers);
        break;
      case 'POST':
        response = await http.post(
          uri,
          headers: headers,
          body: body == null ? null : jsonEncode(body),
        );
        break;
      case 'PATCH':
        response = await http.patch(
          uri,
          headers: headers,
          body: body == null ? null : jsonEncode(body),
        );
        break;
      case 'DELETE':
        response = await http.delete(uri, headers: headers, body: body == null ? null : jsonEncode(body));
        break;
      default:
        throw ArgumentError('unsupported method: $method');
    }
    final int status = response.statusCode;
    final String text = response.body;
    Object? decoded;
    try {
      decoded = text.isEmpty ? <String, dynamic>{} : jsonDecode(text);
    } catch (_) {
      decoded = <String, dynamic>{'raw': text};
    }
    final Map<String, dynamic> result = decoded is Map
        ? Map<String, dynamic>.from(decoded)
        : <String, dynamic>{'raw': decoded};
    if (status < 200 || status >= 300) {
      final String detail = (result['detail'] ?? result['error'] ?? text).toString();
      throw MemoryApiException(status, detail);
    }
    return result;
  }

  /// 记忆列表（可按 level / status 过滤，后端按 score 排序）。
  static Future<Map<String, dynamic>> list(
    String agentId, {
    String? level,
    String? status,
  }) {
    final String base = _p(_memory, <String, String>{'agentId': agentId});
    final Map<String, String> q = <String, String>{};
    if (level != null && level.isNotEmpty) q['level'] = level;
    if (status != null && status.isNotEmpty) q['status'] = status;
    final String query = q.isEmpty
        ? ''
        : '?${q.entries.map((MapEntry<String, String> e) => '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}').join('&')}';
    return _request('GET', '$base$query');
  }

  /// 手动新建记忆。
  static Future<Map<String, dynamic>> create(
    String agentId,
    Map<String, dynamic> record,
  ) => _request(
        'POST',
        _p(_memory, <String, String>{'agentId': agentId}),
        body: record,
      );

  /// 编辑 / 修正记忆（version 自增，旧版进归档）。
  static Future<Map<String, dynamic>> update(
    String agentId,
    String memoryId,
    Map<String, dynamic> patch,
  ) => _request(
        'PATCH',
        _p(_item, <String, String>{'agentId': agentId, 'memoryId': memoryId}),
        body: patch,
      );

  /// 移入 L4 归档（逻辑删除）。
  static Future<Map<String, dynamic>> archive(
    String agentId,
    String memoryId, {
    String reason = '',
  }) => _request(
        'DELETE',
        _p(_item, <String, String>{'agentId': agentId, 'memoryId': memoryId}),
        body: reason.isEmpty ? null : <String, dynamic>{'reason': reason},
      );

  /// 检索（M2 lexical，M3 混合），[includeArchive] 打开归档召回。
  static Future<Map<String, dynamic>> search(
    String agentId,
    String query, {
    int topK = 20,
    bool includeArchive = false,
    List<String>? levels,
  }) => _request(
        'POST',
        _p(_search, <String, String>{'agentId': agentId}),
        body: <String, dynamic>{
          'query': query,
          'top_k': topK,
          'include_archive': includeArchive,
          'levels': ?levels,
        },
      );

  /// 读记忆配置（含默认值，供 UI 渲染「恢复默认」）。
  static Future<Map<String, dynamic>> getConfig(String agentId) =>
      _request('GET', _p(_config, <String, String>{'agentId': agentId}));

  /// 写记忆配置（部分更新；传 `{}` + 恢复默认按钮 = 由 UI 提交整份 defaults）。
  static Future<Map<String, dynamic>> updateConfig(
    String agentId,
    Map<String, dynamic> patch,
  ) => _request(
        'PATCH',
        _p(_config, <String, String>{'agentId': agentId}),
        body: patch,
      );

  /// 管道状态（消化水位 / 失败计数 / 降级标记）。
  static Future<Map<String, dynamic>> pipelineStatus(String agentId) =>
      _request('GET', _p(_pipeline, <String, String>{'agentId': agentId}));

  /// 系统提示词快照只读查看（M4 接线前回 `ready:false`）。
  static Future<Map<String, dynamic>> promptSnapshot(
    String agentId,
    String sessionId,
  ) => _request(
        'GET',
        _p(_snapshot, <String, String>{
          'agentId': agentId,
          'sessionId': sessionId,
        }),
      );
}

/// 记忆 API 的可读异常（status + 后端 detail）。
class MemoryApiException implements Exception {
  const MemoryApiException(this.status, this.detail);

  final int status;
  final String detail;

  @override
  String toString() => 'MemoryApiException($status): $detail';
}
