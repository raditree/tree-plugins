import 'dart:io';

import 'paths.dart';
import 'store/records.dart';
import 'yaml_utils.dart';

/// agent 配置视图（models-info 需要的字段子集）。
///
/// 只解析本视图要用的键：其余键**故意不读**——它们分别属于工作空间 / 团队 /
/// SSH（各自的域在后续批次搬）；这也意味着"名册无关字段写坏了"时核心可能报错、
/// 本视图仍能返回，属于可接受的退化差异（正常文件不受影响）。
class AgentConfigView {
  const AgentConfigView({
    required this.id,
    required this.modelId,
    required this.systemPrompt,
    required this.reasoningEffort,
    required this.maxSeqlenOverride,
    required this.maxOutputTokens,
    required this.compressThreshold,
    required this.thinkingOverride,
    required this.toolPolicy,
    this.builtinTools,
    this.builtinToolChoice = '',
  });

  final String id;
  final String modelId;
  final String systemPrompt;
  final String reasoningEffort;
  final int maxSeqlenOverride;
  final int maxOutputTokens;
  final double compressThreshold;
  final bool? thinkingOverride;

  /// 工具白名单：null = 未配置（全量默认）；[] = 显式全关。
  final List<String>? toolPolicy;

  /// **本 agent 声明的内置工具**（`web_search` / `file_search` /
  /// `code_interpreter` / `image_generation` / `mcp`）。
  ///
  /// 用户 2026-12-13：内置工具归 **agent 配置 → 工具配置**（与 `tool_policy` 同一处），
  /// 不跟模型池走——同一个模型，主 agent 可以联网、某个只许读代码的子 agent 不必。
  ///
  /// null = 未配置（= 一个都不声明，与改动前逐字一致）；[] = 显式全关。
  /// 只在 `protocol=responses` 下真正下发；chat 协议会显式降级（丢掉 + 可读说明）。
  final List<String>? builtinTools;

  /// 内置工具的 `tool_choice`：空 = 不指定（auto）；见 `kBuiltinToolChoices`。
  final String builtinToolChoice;
}

/// 读 `agents/<id>.yaml`。
///
/// 与核心 `FileTreeStore.agent` 同口径：文件不存在 / YAML 坏 / 字段类型不符
/// ⇒ null（核心把该 agent 当不存在 → 端点 404）。
///
/// `id` 缺失时核心会生成一个新 id；这里回落到请求的 agentId（正常文件都带 id）。
AgentConfigView? readAgentConfig(
  AgentDataPaths paths,
  String agentId,
) {
  final File file = File(paths.agentFile(agentId));
  final Map<String, dynamic>? json = readYamlMap(file);
  if (json == null) return null;
  try {
    final String id = json['id'] as String? ?? '';
    return AgentConfigView(
      id: id.isEmpty ? agentId : id,
      modelId: json['model_id'] as String? ?? '',
      systemPrompt: json['system_prompt'] as String? ?? '',
      reasoningEffort: json['reasoning_effort'] as String? ?? '',
      maxSeqlenOverride:
          (json['max_seqlen_override'] as num?)?.toInt() ?? 0,
      maxOutputTokens: (json['max_output_tokens'] as num?)?.toInt() ?? 0,
      compressThreshold:
          (json['compress_threshold'] as num?)?.toDouble() ?? 0,
      thinkingOverride: json['thinking_override'] as bool?,
      toolPolicy: toolPolicyListOf(json['tool_policy']),
      // 内置工具（加法键）：老 agents/<id>.yaml 没有这两个键 ⇒ null / ''，
      // 行为与改动前逐字一致（不声明任何内置工具）。
      builtinTools: toolPolicyListOf(json['builtin_tools']),
      builtinToolChoice: '${json['builtin_tool_choice'] ?? ''}'.trim(),
    );
  } catch (_) {
    return null;
  }
}

/// 成员级模型参数覆盖（只含真正设置过的键，与核心 `memberOverrides` 同口径）。
Map<String, Object?> memberOverridesOf(AgentConfigView agent) =>
    <String, Object?>{
      if (agent.reasoningEffort.trim().isNotEmpty)
        'reasoning_effort': agent.reasoningEffort,
      if (agent.maxSeqlenOverride > 0) 'max_seqlen': agent.maxSeqlenOverride,
      if (agent.maxOutputTokens > 0)
        'max_output_tokens': agent.maxOutputTokens,
      if (agent.compressThreshold > 0)
        'compress_threshold': agent.compressThreshold,
      if (agent.thinkingOverride != null) 'thinking': agent.thinkingOverride,
      // 内置工具（用户 2026-12-13）：与 tool_policy 同源，都是 agent 级配置。
      // null = 未配置 ⇒ **不下发**这个键（不是下发空表）：空表是"显式全关"，
      // 两者语义不同，混了会让"没配过"变成"全关"。
      if (agent.builtinTools != null) 'builtin_tools': agent.builtinTools,
      if (agent.builtinToolChoice.trim().isNotEmpty)
        'builtin_tool_choice': agent.builtinToolChoice.trim(),
    };
