/// OpenAI 兼容端点的模型目录客户端（P8）：探测价格与思考强度档位。
///
/// 只走 `GET {base_url}/models`：OpenRouter 等聚合网关会在条目里带
/// `pricing` / `supported_parameters` / `reasoning`，部分自建网关只回 id——
/// 那种情况按"未声明"处理（UI 回退兜底档位），**不报错**。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../model_meta.dart';
import '../settings/domain_settings.dart';
import 'llm_types.dart' show matchEndpointHost;

/// 一条**端点路径规则**：host 命中 [hostPattern] 时，模型目录的真实路径是
/// `[{prefix}]/models`（[prefix] 为空表示 base_url 就是 OpenAI 兼容根）。
///
/// 为什么需要它（2026-12-14 实测）：各家"OpenAI 兼容"的 base_url **并不同构**。
/// 同一段 `{base_url}/models` 的朴素拼接，在这些端点上全部 404：
/// - 智谱：真实是 `open.bigmodel.cn/api/paas/v4/models`（`/api` 只是前缀，不是根）
/// - 阿里百炼：`{workspace}.{region}.maas.aliyuncs.com/compatible-mode/v1/models`
/// - 月之暗面 / 银河令牌等中转站：`/v1/models`
/// 而 404 会被上层当成"端点未声明档位"**静默降级**——所以用户看到的是
/// "档位永远取不到"，而不是一个显眼的报错。这张表把"已知网关 → 真实路径"钉住，
/// 与 [kEndpointSessionHeaderRules] 同一思路：接入新网关只加一行规则。
class ModelsPathRule {
  const ModelsPathRule({required this.hostPattern, this.prefix = ''});

  /// host 通配模式（支持 `*`；不含端口）。
  final String hostPattern;

  /// 兼容前缀（如 `/api/paas/v4`、`/v1`、`/compatible-mode/v1`）。
  ///
  /// 空串 = 不强制：沿用用户填的 base_url 路径。**只有在用户填的 base_url
  /// 本身已经带对前缀时才有意义**，所以下面每条规则都写实前缀，
  /// 由 [modelsPathPrefixFor] 按"用户已写的路径是否已包含它"决定要不要补。
  final String prefix;

  bool matchesHost(String host) => matchEndpointHost(hostPattern, host);
}

/// 已知网关的模型目录路径规则（**新增 provider 只加一行**）。
///
/// 只收录"base_url 与 `/models` 不同根"的情况；标准 `.../v1` 端点不在此表
/// （走通用拼接即可）。all-路径都以 `/models` 结尾。
const List<ModelsPathRule> kModelsPathRules = <ModelsPathRule>[
  // 智谱 GLM：/api 只是前缀，真正的 OpenAI 兼容根是 /api/paas/v4
  ModelsPathRule(hostPattern: 'open.bigmodel.cn', prefix: '/api/paas/v4'),
  ModelsPathRule(hostPattern: 'api.z.ai', prefix: '/api/paas/v4'),
  // 阿里百炼 / DashScope：compatible-mode/v1
  ModelsPathRule(hostPattern: 'dashscope.aliyuncs.com', prefix: '/compatible-mode/v1'),
  ModelsPathRule(hostPattern: 'dashscope-intl.aliyuncs.com', prefix: '/compatible-mode/v1'),
  ModelsPathRule(hostPattern: '*.maas.aliyuncs.com', prefix: '/compatible-mode/v1'),
  // 月之暗面 / MiniMax / 硅基流动 / 阶跃 / 小米：标准 /v1
  ModelsPathRule(hostPattern: 'api.moonshot.cn', prefix: '/v1'),
  ModelsPathRule(hostPattern: 'api.moonshot.ai', prefix: '/v1'),
  ModelsPathRule(hostPattern: 'api.minimax.chat', prefix: '/v1'),
  ModelsPathRule(hostPattern: 'api.minimaxi.com', prefix: '/v1'),
  ModelsPathRule(hostPattern: 'api.siliconflow.cn', prefix: '/v1'),
  ModelsPathRule(hostPattern: 'api.siliconflow.com', prefix: '/v1'),
  ModelsPathRule(hostPattern: 'api.stepfun.com', prefix: '/v1'),
  ModelsPathRule(hostPattern: 'api.stepfun.ai', prefix: '/v1'),
  ModelsPathRule(hostPattern: 'api.xiaomimimo.com', prefix: '/v1'),
  // 火山方舟（豆包）：/api/v3
  ModelsPathRule(hostPattern: '*.volces.com', prefix: '/api/v3'),
  // 百度千帆：/v2
  ModelsPathRule(hostPattern: 'qianfan.baidubce.com', prefix: '/v2'),
  // 讯飞星火：/v1
  ModelsPathRule(hostPattern: 'spark-api-open.xf-yun.com', prefix: '/v1'),
  // 无问芯穹：/maas/v1
  ModelsPathRule(hostPattern: 'cloud.infini-ai.com', prefix: '/maas/v1'),
  // Groq：/openai/v1（不是 /v1）
  ModelsPathRule(hostPattern: 'api.groq.com', prefix: '/openai/v1'),
  // Fireworks：/inference/v1
  ModelsPathRule(hostPattern: 'api.fireworks.ai', prefix: '/inference/v1'),
  // DeepInfra：/v1/openai
  ModelsPathRule(hostPattern: 'api.deepinfra.com', prefix: '/v1/openai'),
  // Gemini 的 OpenAI 兼容层
  ModelsPathRule(
    hostPattern: 'generativelanguage.googleapis.com',
    prefix: '/v1beta/openai',
  ),
  // 阿里百炼的 MaaS 域名（千问 MaaS）：/compatible-mode/v1
  ModelsPathRule(hostPattern: '*.qianwenaiapi.com', prefix: '/compatible-mode/v1'),
  // New-API 一类中转站（含 token.ai-galaxy.com）：控制台在根，API 在 /v1
  ModelsPathRule(hostPattern: 'token.ai-galaxy.com', prefix: '/v1'),
];

/// 该 base_url 的模型目录前缀（空串 = 不补前缀）。
///
/// 判定顺序：
/// 1. host 命中规则；
/// 2. 用户已写的路径**已经包含**该前缀 ⇒ 不重复补（`/v1` 与 `/v1/` 都算）；
/// 3. 否则返回规则前缀，由调用方替换掉用户写的"只是个前缀"的路径
///    （如 `open.bigmodel.cn/api` ⇒ 变成 `/api/paas/v4`，而不是 `/api/api/paas/v4`）。
String modelsPathPrefixFor(String baseUrl) {
  final Uri? uri = Uri.tryParse(baseUrl.trim());
  final String host = (uri?.host ?? '').toLowerCase();
  if (host.isEmpty) return '';
  for (final ModelsPathRule rule in kModelsPathRules) {
    if (!rule.matchesHost(host)) continue;
    final String current = uri!.path;
    final String trimmed = current.endsWith('/')
        ? current.substring(0, current.length - 1)
        : current;
    // 已带正确前缀（含子路径，如 /v1beta/openai/xxx）：保持原样
    if (trimmed == rule.prefix || trimmed.startsWith('${rule.prefix}/')) {
      return '';
    }
    return rule.prefix;
  }
  return '';
}

/// 模型目录端点：把用户填的 base_url（可能已带路径前缀或 `/chat/completions`）
/// 归一到该端点真实的 `/models`。
///
/// 归一顺序：
/// 1. 去掉末尾 `/`；
/// 2. 去掉 `/chat/completions` / `/completions`（用户常把完整路径填进来）；
/// 3. 已知网关（[kModelsPathRules]）按规则**替换**路径前缀——这一步必须有，
///    否则智谱那类 `/api` 前缀会被拼成 `/api/models` 而静默 404；
/// 4. 拼 `/models`。
String modelsEndpointFor(String baseUrl) {
  String base = baseUrl.trim();
  if (base.isEmpty) {
    throw ModelMetaFailure('模型未配置 base_url', code: 'invalid_model');
  }
  while (base.endsWith('/')) {
    base = base.substring(0, base.length - 1);
  }
  for (final String suffix in const <String>[
    '/chat/completions',
    '/completions',
  ]) {
    if (base.endsWith(suffix)) {
      base = base.substring(0, base.length - suffix.length);
      break;
    }
  }
  if (base.isEmpty) {
    throw ModelMetaFailure('base_url 不能只有路径后缀：$baseUrl', code: 'invalid_model');
  }
  final Uri? uri = Uri.tryParse(base);
  if (uri != null && uri.host.isNotEmpty) {
    final String prefix = modelsPathPrefixFor(base);
    if (prefix.isNotEmpty) {
      final String origin =
          '${uri.scheme}://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}';
      base = '$origin$prefix';
    }
  }
  return '$base/models';
}


class ModelCatalogClient {
  ModelCatalogClient({
    HttpClient? client,
    this.timeout = const Duration(seconds: 15),
  }) : _client = client ?? HttpClient();

  final HttpClient _client;
  final Duration timeout;

  /// 拉取端点模型目录，并挑出目标模型条目（回包必须是 JSON 对象）。
  Future<Map<String, Object?>> fetchModelEntry({
    required String baseUrl,
    required String apiKey,
    required String modelId,
  }) async {
    final Map<String, Object?> payload = await _fetchModelsPayload(
      baseUrl: baseUrl,
      apiKey: apiKey,
    );
    return selectOpenAiModelEntry(payload, modelId);
  }

  /// 拉取端点声明的**全部**模型条目（provider 池的目录缓存用，D7）。
  ///
  /// 回包不是列表（单模型对象）时返回只含该对象的一项；条目缺少 id/name 的跳过。
  Future<List<Map<String, Object?>>> fetchCatalog({
    required String baseUrl,
    required String apiKey,
  }) async {
    final Map<String, Object?> payload = await _fetchModelsPayload(
      baseUrl: baseUrl,
      apiKey: apiKey,
    );
    final Object? data = payload['data'];
    final Object? models = payload['models'];
    final Object? rawList = data is List
        ? data
        : (models is List ? models : null);
    if (rawList == null) {
      final List<Map<String, Object?>> single = <Map<String, Object?>>[];
      if (modelEntryId(payload).isNotEmpty) single.add(payload);
      if (single.isEmpty) {
        throw ModelMetaFailure(
          '端点回包没有 data / models 列表（也不像单模型对象）',
          code: 'model_meta_shape',
        );
      }
      return single;
    }
    return <Map<String, Object?>>[
      for (final Object? item in rawList as List<Object?>)
        if (item is Map)
          <String, Object?>{
            for (final MapEntry<Object?, Object?> entry in item.entries)
              entry.key.toString(): entry.value,
          },
    ];
  }

  Future<Map<String, Object?>> _fetchModelsPayload({
    required String baseUrl,
    required String apiKey,
  }) async {
    final Uri uri = Uri.parse(modelsEndpointFor(baseUrl));
    if (apiKey.trim().isEmpty) {
      throw ModelMetaFailure('模型未配置 api_key', code: 'invalid_model');
    }
    final HttpClientRequest request;
    try {
      request = await _client.getUrl(uri).timeout(timeout);
    } catch (error) {
      throw ModelMetaFailure(
        '连接模型目录失败（$uri）：$error',
        code: 'model_meta_network',
      );
    }
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${apiKey.trim()}');
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final HttpClientResponse response;
    final String text;
    try {
      response = await request.close().timeout(timeout);
      text = await utf8.decoder.bind(response).join().timeout(timeout);
    } catch (error) {
      throw ModelMetaFailure(
        '读取模型目录失败（$uri）：$error',
        code: 'model_meta_network',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ModelMetaFailure(
        '模型目录返回 ${response.statusCode}：${_clip(text)}',
        code: 'model_meta_http',
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      throw ModelMetaFailure(
        '模型目录回包不是 JSON：${_clip(text)}',
        code: 'model_meta_shape',
      );
    }
    if (decoded is! Map) {
      throw ModelMetaFailure(
        '模型目录回包不是对象：${_clip(text)}',
        code: 'model_meta_shape',
      );
    }
    return <String, Object?>{
      for (final MapEntry<Object?, Object?> entry in decoded.entries)
        entry.key.toString(): entry.value,
    };
  }

  /// 探测一个模型的元数据（价格 / 思考档位 / 上下文长度）。
  Future<ModelMeta> probe(
    CoreModelConfig model, {
    DateTime Function()? clock,
  }) async {
    if (model.protocol != kModelProtocolOpenai &&
        model.protocol != kModelProtocolResponses) {
      throw ModelMetaFailure(
        '只有 OpenAI 兼容端点支持元数据探测（当前协议：${model.protocol}）',
        code: 'model_meta_unsupported',
      );
    }
    final Map<String, Object?> entry = await fetchModelEntry(
      baseUrl: model.effectiveBaseUrl,
      apiKey: model.effectiveApiKey,
      modelId: model.modelId,
    );
    final DateTime now = (clock ?? DateTime.now)();
    return parseModelMetaEntry(
      entry,
      modelId: model.modelId,
      fetchedAt: now.toIso8601String(),
    );
  }

  void close() => _client.close(force: true);

  static String _clip(String text) =>
      text.length <= 240 ? text : '${text.substring(0, 240)}…';
}
