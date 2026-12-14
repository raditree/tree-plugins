import 'dart:convert';

import 'paths.dart';
import 'model_meta.dart';
import 'settings/domain_settings.dart';
import 'settings/provider_settings.dart';

/// 端点声明的思考档位（供 `LlmRequest.declaredEfforts` 用）。
///
/// 两个来源，按顺序：
/// 1. `config/provider_models/<providerId>.json`（设置页拉 `/models` 的池缓存，
///    含每个条目的 `reasoning_effort_options`）——这是**多模型**口径，最准；
/// 2. `config/model_meta.json`（单模型探测缓存）。
///
/// 为什么必须走缓存而不是现场探测：请求是热路径，每跳去 HTTP 取一次 `/models`
/// 既慢又会打爆端点配额（Moonshot RPM=3，实测几秒就 429）。
///
/// 返回空列表 = 未声明（调用方不做裁剪，保持零变化）。
List<String> declaredEffortsFor(
  AgentDataPaths paths,
  CoreModelConfig config,
) {
  final String modelId = config.modelId.trim();
  if (modelId.isEmpty) return const <String>[];

  // ① provider 池缓存
  final String provider = config.provider.trim();
  if (provider.isNotEmpty) {
    final ProviderModelCache? cache = readProviderModelCache(paths, provider);
    if (cache != null) {
      for (final ProviderModelEntry entry in cache.models) {
        if (!_sameModel(entry.modelId, modelId)) continue;
        if (entry.reasoningEffortOptions.isNotEmpty) {
          return entry.reasoningEffortOptions;
        }
      }
    }
  }

  // ② 单模型探测缓存（键是 `provider/modelId` 或裸 `modelId`，两种都试）
  for (final String key in <String>[
    if (provider.isNotEmpty) '$provider/$modelId',
    modelId,
  ]) {
    final ModelMeta? meta = readModelMeta(paths, key);
    if (meta != null && meta.reasoningEffortOptions.isNotEmpty) {
      return meta.reasoningEffortOptions;
    }
  }
  return const <String>[];
}

/// 模型 id 归一比较：全等 / 忽略大小写 / 末段互认（`moonshotai/Kimi` 与 `Kimi`）。
bool _sameModel(String candidate, String wanted) {
  final String a = candidate.trim();
  final String b = wanted.trim();
  if (a.isEmpty || b.isEmpty) return false;
  if (a == b || a.toLowerCase() == b.toLowerCase()) return true;
  return a.split('/').last.toLowerCase() == b.split('/').last.toLowerCase();
}

/// 只为测试与调试：把一份 provider 缓存直接转成声明（不碰磁盘）。
List<String> declaredEffortsFromCache(
  ProviderModelCache cache,
  String modelId,
) {
  for (final ProviderModelEntry entry in cache.models) {
    if (_sameModel(entry.modelId, modelId)) return entry.reasoningEffortOptions;
  }
  return const <String>[];
}

/// 读 provider 缓存并做 JSON 解析（测试注入用；失败回 null）。
ProviderModelCache? providerCacheFromJson(String text) {
  try {
    return ProviderModelCache.fromJson(jsonDecode(text));
  } catch (_) {
    return null;
  }
}
