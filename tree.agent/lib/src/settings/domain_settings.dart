import 'dart:io';

import '../llm/llm_types.dart' show
    kBuiltinToolTypes,
    normalizeBuiltinTools,
    validateBuiltinToolChoice;
import '../paths.dart';
import '../store/atomic_file.dart';
import '../store/yaml_codec.dart';
import '../yaml_utils.dart';
import 'provider_settings.dart';

/// `token_scale` 的默认值（与核心 `defaultTokenScale` 同值）。
const double kDefaultTokenScale = 2.0;

/// 模型类型（MP 系列 / D33）：三类模型协议不同，**禁止串用**。
const String kModelKindChat = 'chat';
const String kModelKindEmbedding = 'embedding';
const String kModelKindDecision = 'decision';
const List<String> kModelKinds = <String>[
  kModelKindChat,
  kModelKindEmbedding,
  kModelKindDecision,
];

/// 模型协议：chat 可走 OpenAI chat/completions 或 Responses，embedding 走
/// `/embeddings`，decision 走 JEV。
const String kModelProtocolOpenai = 'openai';

/// OpenAI Responses 协议：`{base_url}/responses`（请求体与流式事件见
/// `llm/responses_codec.dart`）。失败时由传输层回退到 [kModelProtocolOpenai]。
const String kModelProtocolResponses = 'responses';
const String kModelProtocolJev = 'jev';
const List<String> kModelProtocols = <String>[
  kModelProtocolOpenai,
  kModelProtocolResponses,
  kModelProtocolJev,
];

/// 某类型的默认协议（旧文件缺 `protocol` 时按它补，不回写文件）。
String defaultProtocolFor(String kind) =>
    kind == kModelKindDecision ? kModelProtocolJev : kModelProtocolOpenai;

/// 模型没配 `max_seqlen` 时的兜底上下文长度（与核心 `CoreSettings.fallbackMaxSeqlen` 同值）。
const int kFallbackMaxSeqlen = 128000;

/// 自定义模型配置（从核心 `CoreModelConfig` 平移；含密钥，只活在插件进程内）。
///
/// **api_key 永不回显**：`toApiJson` 剥离密钥并把 `base_url` 脱敏。
/// `PATCH` 时空的 `base_url`/`api_key` 表示"保留原值"。
class CoreModelConfig {
  CoreModelConfig({
    required this.modelId,
    this.provider = '',
    this.name = '',
    String kind = kModelKindChat,
    String protocol = '',
    this.dimensions = 0,
    this.maxInputTokens = 0,
    this.confidenceThreshold = 0,
    this.baseUrl = '',
    this.apiKey = '',
    this.thinking = false,
    this.ifVision = false,
    this.ifAudio = false,
    this.ifVideo = false,
    this.ifResponseChain = false,
    this.reasoningEffort = '',
    List<String>? reasoningEffortOptions,
    this.maxSeqlen = 0,
    this.maxOutputTokens = 0,
    this.tokenScale = kDefaultTokenScale,
    this.longestSessionTokens = 0,
    List<String>? builtinTools,
    this.builtinToolChoice = '',
  }) : kind = _readKind(kind),
       protocol = _readProtocol(protocol, kind),
       reasoningEffortOptions =
           reasoningEffortOptions ?? List<String>.of(defaultReasoningEfforts),
       // 白名单之外的存量值**丢弃**（而不是让整份配置读不出来）：老文件被手改坏时，
       // 少一个内置工具比"这个模型完全用不了"更容易恢复。
       builtinTools = <String>[
         for (final String tool in builtinTools ?? const <String>[])
           if (kBuiltinToolTypes.contains(tool.trim())) tool.trim(),
       ];

  /// token_scale 的可接受区间（超出区间的"学习样本"一律不采纳）。
  static const double minTokenScale = 0.2;
  static const double maxTokenScale = 20;

  /// 端点支持的思考强度档位兜底。
  static const List<String> defaultReasoningEfforts = <String>[
    'low',
    'high',
    'max',
  ];

  final String modelId;

  /// 所属 provider 的 id（旧文件为 [kLegacyProviderId]；空 = 未归组）。
  String provider;

  /// 模型池唯一键：`provider/model_id`（provider 为空时就是 `model_id`）。
  String get key => provider.isEmpty ? modelId : '$provider/$modelId';

  /// 由 provider 配置解析出的端点根（**不落盘**；模型级 `base_url` 非空时不用它）。
  String providerBaseUrl = '';

  /// 由 provider 配置解析出的密钥（**不落盘**；模型级 `api_key` 非空时不用它）。
  String providerApiKey = '';

  /// 该模型落盘的文件路径（装载时记下；新建为空 ⇒ 按 `provider__model_id` 推导）。
  ///
  /// 旧文件必须记住原路径：否则编辑一次旧模型会写到新命名上、留下同名两份。
  String storageFile = '';

  /// 请求时真正使用的端点：模型级覆盖优先，其次 provider。
  String get effectiveBaseUrl {
    final String own = baseUrl.trim();
    return own.isNotEmpty ? own : providerBaseUrl.trim();
  }

  /// 请求时真正使用的密钥：模型级覆盖优先，其次 provider（含环境变量解析）。
  String get effectiveApiKey {
    final String own = apiKey.trim();
    return own.isNotEmpty ? own : providerApiKey.trim();
  }

  String name;

  /// 模型类型：`chat` / `embedding` / `decision`（创建后不可改，见 MP-2）。
  String kind;

  /// 协议：`openai` / `jev`（默认由 [kind] 推导）。
  String protocol;

  /// embedding 维度（必填校验在 MP-2；这里 0 = 未设置）。
  int dimensions;

  /// embedding / decision 的输入上下文上限（**不复用** [maxSeqlen]，两者口径不同）。
  int maxInputTokens;

  /// decision 的置信度阈值（(0,1)；0 = 未设置，MP-6 用）。
  double confidenceThreshold;

  String baseUrl;
  String apiKey;
  bool thinking;
  bool ifVision;

  /// 端点声明的模态能力（D7 自动填充、用户可改；`false` = 不假装支持）。
  bool ifAudio;
  bool ifVideo;

  /// **Responses 增量上下文**（`previous_response_id`）：默认关。
  ///
  /// 打开后，连续未压缩的轮次只发新增 input，服务端沿用上一轮上下文；
  /// 压缩 / handover / 历史修复 / 换模型 / 回退 chat 都会自动新开一条链并重发全量。
  /// 只对 `protocol=responses` 生效。
  bool ifResponseChain;

  String reasoningEffort;
  List<String> reasoningEffortOptions;
  int maxSeqlen;
  int maxOutputTokens;

  /// **内置工具**（`web_search` / `file_search` / `code_interpreter` /
  /// `image_generation` / `mcp`）：勾了就由 Responses 端点在**服务端**执行。
  ///
  /// **加法键**：老配置没有 `builtin_tools` 这个键 ⇒ 空表（= 一个都不声明），
  /// 行为与改动前**逐字一致**（请求体里不会多出 `tools` 项，也不会多出 `tool_choice`）。
  ///
  /// 只在 `protocol=responses` 下真正生效；chat 协议会**显式降级**（丢掉这些声明
  /// 并给用户一句可读说明，见 `builtinToolsUnavailableNote`），绝不因此 400。
  List<String> builtinTools;

  /// 内置工具的 `tool_choice`（空串 = 不发这个字段，用端点默认）。
  ///
  /// 只在 [builtinTools] 非空时有意义：一个都没声明时发 `tool_choice` 是无效参数。
  String builtinToolChoice;

  /// 逐模型的 字符→token 换算比例（学习状态，不参与 [merge]）。
  double tokenScale;

  /// 学到 [tokenScale] 那次请求的真实 prompt_tokens（"最长会话"水位线）。
  int longestSessionTokens;

  /// 学习状态变更后的落盘回调（由 [DomainSettings] 放入模型池时挂上）。
  void Function(CoreModelConfig model)? onChanged;

  /// 用一次真实 usage 学习 字符/token 比例：只有更长的请求才有资格刷新水位线。
  bool learnTokenScale({required int contextChars, required int promptTokens}) {
    if (contextChars <= 0 || promptTokens <= 0) return false;
    if (promptTokens <= longestSessionTokens) return false;
    final double ratio = contextChars / promptTokens;
    if (ratio < minTokenScale || ratio > maxTokenScale) return false;
    longestSessionTokens = promptTokens;
    tokenScale = (ratio * 100).round() / 100;
    onChanged?.call(this);
    return true;
  }

  /// 持久化形态（含密钥）。
  ///
  /// `kind` / `protocol` 等新键**只在与缺省值不同时写**：旧 chat 模型保存后仍逐键
  /// 保持原样（旧 YAML 无新键 ⇒ 读补默认值、不回写文件，TC-MP-01）。
  Map<String, dynamic> toJson() => <String, dynamic>{
    if (provider.isNotEmpty) 'provider': provider,
    'model_id': modelId,
    'name': name,
    if (kind != kModelKindChat) 'kind': kind,
    if (protocol != defaultProtocolFor(kind)) 'protocol': protocol,
    if (dimensions > 0) 'dimensions': dimensions,
    if (maxInputTokens > 0) 'max_input_tokens': maxInputTokens,
    if (confidenceThreshold > 0) 'confidence_threshold': confidenceThreshold,
    'base_url': baseUrl,
    'api_key': apiKey,
    'thinking': thinking,
    'if_vision': ifVision,
    if (ifAudio) 'if_audio': ifAudio,
    if (ifVideo) 'if_video': ifVideo,
    if (ifResponseChain) 'if_response_chain': ifResponseChain,
    // 加法键：一个都没勾就**不写这个键**——老文件保存后仍逐键保持原样（TC-MP-01 口径）。
    if (builtinTools.isNotEmpty) 'builtin_tools': builtinTools,
    if (builtinTools.isNotEmpty && builtinToolChoice.trim().isNotEmpty)
      'builtin_tool_choice': builtinToolChoice.trim(),
    'reasoning_effort': reasoningEffort,
    'reasoning_effort_options': reasoningEffortOptions,
    'max_seqlen': maxSeqlen,
    'max_output_tokens': maxOutputTokens,
    'token_scale': tokenScale,
    'longest_session_tokens': longestSessionTokens,
  };

  /// 前端形态：无密钥、base_url 脱敏；`kind` / `protocol` 始终下发（旧 UI 忽略）。
  Map<String, dynamic> toApiJson() => <String, dynamic>{
    'provider': provider,
    'key': key,
    'model_id': modelId,
    'name': name.isEmpty ? modelId : name,
    'kind': kind,
    'protocol': protocol,
    'dimensions': dimensions > 0 ? dimensions : null,
    'max_input_tokens': maxInputTokens > 0 ? maxInputTokens : null,
    'confidence_threshold': confidenceThreshold > 0
        ? confidenceThreshold
        : null,
    'base_url': maskBaseUrl(baseUrl),
    // 只回"是否配置"，密钥本身永不出插件。
    'has_api_key': apiKey.trim().isNotEmpty,
    'thinking': thinking,
    'if_vision': ifVision,
    'if_audio': ifAudio,
    'if_video': ifVideo,
    'if_response_chain': ifResponseChain,
    'builtin_tools': builtinTools,
    'builtin_tool_choice': builtinToolChoice.trim(),
    'reasoning_effort': reasoningEffort,
    'reasoning_effort_options': reasoningEffortOptions,
    'max_seqlen': maxSeqlen,
    'max_output_tokens': maxOutputTokens,
    'token_scale': tokenScale,
    'longest_session_tokens': longestSessionTokens,
  };

  static CoreModelConfig fromJson(Map<String, dynamic> json) {
    return CoreModelConfig(
      modelId: json['model_id'] as String? ?? '',
      provider: json['provider'] as String? ?? '',
      name: json['name'] as String? ?? '',
      kind: json['kind'] as String? ?? kModelKindChat,
      protocol: json['protocol'] as String? ?? '',
      dimensions: (json['dimensions'] as num?)?.toInt() ?? 0,
      maxInputTokens: (json['max_input_tokens'] as num?)?.toInt() ?? 0,
      confidenceThreshold: _readThreshold(json['confidence_threshold']),
      baseUrl: json['base_url'] as String? ?? '',
      apiKey: json['api_key'] as String? ?? '',
      thinking: json['thinking'] as bool? ?? false,
      ifVision: json['if_vision'] as bool? ?? false,
      ifAudio: json['if_audio'] as bool? ?? false,
      ifVideo: json['if_video'] as bool? ?? false,
      ifResponseChain: json['if_response_chain'] as bool? ?? false,
      builtinTools: (json['builtin_tools'] as List<dynamic>?)
          ?.map((dynamic e) => e.toString())
          .toList(),
      builtinToolChoice: json['builtin_tool_choice'] as String? ?? '',
      reasoningEffort: json['reasoning_effort'] as String? ?? '',
      reasoningEffortOptions:
          (json['reasoning_effort_options'] as List<dynamic>?)
              ?.map((dynamic e) => e.toString())
              .toList(),
      maxSeqlen: (json['max_seqlen'] as num?)?.toInt() ?? 0,
      maxOutputTokens: (json['max_output_tokens'] as num?)?.toInt() ?? 0,
      tokenScale: _readScale(json['token_scale']),
      longestSessionTokens:
          (json['longest_session_tokens'] as num?)?.toInt() ?? 0,
    );
  }

  /// 用请求体合并字段；`base_url`/`api_key` 为空串表示保留原值。
  ///
  /// `kind` 变更而未同时给 `protocol` 时，协议回到新类型的默认值（创建 embedding /
  /// decision 模型不必重复写协议）；改动是否合法由 MP-2 的 API 校验负责。
  void merge(Map<String, dynamic> payload) {
    if (payload.containsKey('provider')) {
      final String value = (payload['provider'] as String? ?? '').trim();
      if (value.isNotEmpty) provider = value;
    }
    if (payload.containsKey('name')) name = payload['name'] as String? ?? name;
    if (payload.containsKey('kind')) {
      final String value = _readKind(payload['kind'] as String? ?? '');
      if (value != kind) {
        kind = value;
        if (!payload.containsKey('protocol')) {
          protocol = defaultProtocolFor(kind);
        }
      }
    }
    if (payload.containsKey('protocol')) {
      protocol = _readProtocol(payload['protocol'] as String? ?? '', kind);
    }
    if (payload.containsKey('dimensions')) {
      dimensions = (payload['dimensions'] as num?)?.toInt() ?? dimensions;
    }
    if (payload.containsKey('max_input_tokens')) {
      maxInputTokens =
          (payload['max_input_tokens'] as num?)?.toInt() ?? maxInputTokens;
    }
    if (payload.containsKey('confidence_threshold')) {
      confidenceThreshold = _readThreshold(payload['confidence_threshold']);
    }
    if (payload.containsKey('base_url')) {
      final String value = (payload['base_url'] as String? ?? '').trim();
      if (value.isNotEmpty) baseUrl = value;
    }
    if (payload.containsKey('api_key')) {
      final String value = (payload['api_key'] as String? ?? '').trim();
      if (value.isNotEmpty) apiKey = value;
    }
    if (payload.containsKey('thinking')) {
      thinking = payload['thinking'] as bool? ?? thinking;
    }
    if (payload.containsKey('if_vision')) {
      ifVision = payload['if_vision'] as bool? ?? ifVision;
    }
    if (payload.containsKey('if_audio')) {
      ifAudio = payload['if_audio'] as bool? ?? ifAudio;
    }
    if (payload.containsKey('if_video')) {
      ifVideo = payload['if_video'] as bool? ?? ifVideo;
    }
    if (payload.containsKey('if_response_chain')) {
      ifResponseChain =
          payload['if_response_chain'] as bool? ?? ifResponseChain;
    }
    if (payload.containsKey('builtin_tools')) {
      final Object? raw = payload['builtin_tools'];
      final List<String> requested = raw is List
          ? <String>[for (final Object? item in raw) '${item ?? ''}']
          : const <String>[];
      // 白名单校验在 [validateModelKindFields] 里先做过一遍（给用户可读错误）；
      // 这里再兜一次：能走到 merge 的值必须是干净的，未知值**丢掉**而不是透传。
      builtinTools = <String>[
        for (final String tool in normalizeBuiltinTools(requested).tools)
          tool,
      ];
      if (builtinTools.isEmpty) builtinToolChoice = '';
    }
    if (payload.containsKey('builtin_tool_choice')) {
      final String choice =
          (payload['builtin_tool_choice'] as String? ?? '').trim();
      builtinToolChoice = builtinTools.isEmpty ? '' : choice;
    }
    if (payload.containsKey('reasoning_effort')) {
      reasoningEffort = payload['reasoning_effort'] as String? ?? '';
    }
    final List<dynamic>? options =
        payload['reasoning_effort_options'] as List<dynamic>?;
    if (options != null && options.isNotEmpty) {
      final List<String> normalized = options
          .map((dynamic e) => e.toString().trim())
          .where((String e) => e.isNotEmpty)
          .toList();
      if (normalized.isNotEmpty) {
        reasoningEffortOptions = normalized;
        if (reasoningEffort.isNotEmpty &&
            !reasoningEffortOptions.contains(reasoningEffort)) {
          reasoningEffort = reasoningEffortOptions.first;
        }
      }
    }
    if (payload.containsKey('max_seqlen')) {
      maxSeqlen = (payload['max_seqlen'] as num?)?.toInt() ?? maxSeqlen;
    }
    if (payload.containsKey('max_output_tokens')) {
      maxOutputTokens =
          (payload['max_output_tokens'] as num?)?.toInt() ?? maxOutputTokens;
    }
  }

  /// `base_url` 脱敏：仅保留协议 + 主机（+ 非默认端口）。
  static String maskBaseUrl(String raw) => maskEndpointUrl(raw);

  /// 应用成员级模型参数覆盖（只覆盖非空项，返回副本；学习状态一起带走）。
  ///
  /// 新字段必须在这里逐个复制：固定字段列表漏一个，成员级覆盖后 `kind` 就会回退成
  /// chat（TC-MP-13）。
  CoreModelConfig withOverrides(Map<String, Object?> overrides) {
    if (overrides.isEmpty) return this;
    final CoreModelConfig copy = CoreModelConfig(
      modelId: modelId,
      provider: provider,
      name: name,
      kind: kind,
      protocol: protocol,
      dimensions: dimensions,
      maxInputTokens: maxInputTokens,
      confidenceThreshold: confidenceThreshold,
      baseUrl: baseUrl,
      apiKey: apiKey,
      thinking: thinking,
      ifVision: ifVision,
      ifAudio: ifAudio,
      ifVideo: ifVideo,
      ifResponseChain: ifResponseChain,
      builtinTools: List<String>.of(builtinTools),
      builtinToolChoice: builtinToolChoice,
      reasoningEffort: reasoningEffort,
      reasoningEffortOptions: reasoningEffortOptions,
      maxSeqlen: maxSeqlen,
      maxOutputTokens: maxOutputTokens,
      tokenScale: tokenScale,
      longestSessionTokens: longestSessionTokens,
    )
      // provider 解析出的端点/密钥也要带走，否则成员级覆盖后会退回"未配置 base_url"。
      ..providerBaseUrl = providerBaseUrl
      ..providerApiKey = providerApiKey;

    final Object? effort = overrides['reasoning_effort'];
    if (effort is String && effort.trim().isNotEmpty) {
      copy.reasoningEffort = effort.trim();
    }
    final Object? seqlen = overrides['max_seqlen'];
    if (seqlen is num && seqlen.toInt() > 0) copy.maxSeqlen = seqlen.toInt();
    final Object? output = overrides['max_output_tokens'];
    if (output is num && output.toInt() > 0) {
      copy.maxOutputTokens = output.toInt();
    }
    final Object? reasoning = overrides['thinking'];
    if (reasoning is bool) copy.thinking = reasoning;
    // 内置工具（agent 级覆盖，用户 2026-12-13）：与 tool_policy 同一处配置。
    //
    // 语义与模型池那份一致（null = 不声明任何内置工具），只是**来源换成 agent**：
    // 同一模型，主 agent 可以联网、只许读代码的子 agent 不必。
    // 空表要能表达"显式全关"，所以这里判的是"键在不在"，不是"列表空不空"。
    final Object? builtin = overrides['builtin_tools'];
    if (builtin is List) {
      copy.builtinTools = <String>[
        for (final Object? item in builtin)
          if (item != null && item.toString().trim().isNotEmpty)
            item.toString().trim(),
      ];
    } else if (overrides.containsKey('builtin_tools')) {
      copy.builtinTools = <String>[];
    }
    final Object? builtinChoice = overrides['builtin_tool_choice'];
    if (builtinChoice is String) copy.builtinToolChoice = builtinChoice.trim();
    return copy;
  }

  /// 模型上下文长度（前端进度条分母）；未配置时给保守兜底。
  int get effectiveMaxSeqlen => maxSeqlen > 0 ? maxSeqlen : kFallbackMaxSeqlen;

  /// 宽容读 kind（缺失 ⇒ chat；未知值原样保留，由 MP-2 的 API 校验拒绝）。
  static String _readKind(Object? raw) {
    final String value = (raw ?? '').toString().trim();
    return value.isEmpty ? kModelKindChat : value;
  }

  /// 宽容读 protocol（缺失 ⇒ 按 kind 的默认协议）。
  static String _readProtocol(Object? raw, Object? kindRaw) {
    final String value = (raw ?? '').toString().trim();
    return value.isEmpty ? defaultProtocolFor(_readKind(kindRaw)) : value;
  }

  /// 读置信度阈值（num / 数字字符串；不在 (0,1) 内 ⇒ 0 = 未设置）。
  static double _readThreshold(Object? raw) {
    double? value;
    if (raw is num) {
      value = raw.toDouble();
    } else if (raw is String) {
      value = double.tryParse(raw.trim());
    }
    if (value == null || value <= 0 || value >= 1) return 0;
    return value;
  }

  /// 宽容读取 token_scale（数字或纯数字字符串都能生效，非法值回初值）。
  static double _readScale(Object? raw) {
    double? value;
    if (raw is num) {
      value = raw.toDouble();
    } else if (raw is String) {
      value = double.tryParse(raw.trim());
    }
    if (value == null || value < minTokenScale || value > maxTokenScale) {
      return kDefaultTokenScale;
    }
    return value;
  }
}

/// 模型配置的落盘出口（插件侧暂为只读；写端点在 A3 后续切片接入）。
abstract interface class DomainSettingsSink {
  void saveModel(CoreModelConfig model);

  void deleteModel(CoreModelConfig model);

  /// provider 变更（写 `config/providers/<id>.yaml`）。
  void saveProvider(ProviderConfig provider);

  void deleteProvider(String providerId);

  /// token 速率变更（写 `config/agent_settings.yaml` 的 `token_acquisition_rate`）。
  void saveTokenRate(int rate);

  /// 会话自动命名设置变更（写 `config/agent_settings.yaml` 的三个 `auto_title*` 键）。
  void saveAutoTitle({
    required bool enabled,
    required bool refine,
    required String model,
  });
}

/// 一次模型解析的结果（模型池身份是 `provider/model_id`，旧绑定是裸 `model_id`）。
class ModelResolution {
  const ModelResolution.found(CoreModelConfig this.model)
    : ambiguous = false,
      candidates = const <String>[];

  const ModelResolution.notFound()
    : model = null,
      ambiguous = false,
      candidates = const <String>[];

  const ModelResolution.ambiguous(this.candidates)
    : model = null,
      ambiguous = true;

  final CoreModelConfig? model;

  /// 裸 `model_id` 命中多个 provider 时为 true（调用方应提示"绑定有歧义，请重新选择"）。
  final bool ambiguous;

  /// 歧义时的候选键（`provider/model_id`）。
  final List<String> candidates;

  bool get found => model != null;
}

/// 领域设置（模型池 + provider 池 + token 速率）——从核心 `CoreSettings` 拆出的**领域半边**。
///
/// 核心的 `CoreSettings` 混装平台开关与领域配置；插件只保留后者。存储位置按
/// L-22 乙方案分文件：模型池 `config/models/*.yaml`、provider 池
/// `config/providers/*.yaml`、token 速率 `config/agent_settings.yaml`
/// （旧核心的 `settings.yaml` 只在迁移期兜底读）。
class DomainSettings {
  DomainSettings({this.sink});

  static const int tokenRateMin = 20;
  static const int tokenRateMax = 1000;

  /// 落盘出口；为 null 时只改内存（测试 / 只读期）。
  DomainSettingsSink? sink;

  final Map<String, CoreModelConfig> _models = <String, CoreModelConfig>{};

  final Map<String, ProviderConfig> _providers = <String, ProviderConfig>{};

  int _tokenAcquisitionRate = tokenRateMax;

  // ── 会话自动命名（TITLE-AUTO）─────────────────────────────────────
  /// 总开关：关掉后规则段与 LLM 精修都不执行。
  bool _autoTitle = true;

  /// LLM 精修开关：关掉后只保留规则标题。
  bool _autoTitleRefine = true;

  /// 精修专用模型（空 = 用该 agent 主模型）。
  String _titleLlmModel = '';

  /// 模型列表（按 `provider/model_id` 升序）。
  List<CoreModelConfig> models() {
    final List<CoreModelConfig> list = _models.values.toList()
      ..sort((CoreModelConfig a, CoreModelConfig b) => a.key.compareTo(b.key));
    return list;
  }

  /// 按 `provider/model_id` 或裸 `model_id` 精确取模型（歧义时返回 null，见 [resolveModel]）。
  CoreModelConfig? model(String idOrKey) => resolveModel(idOrKey).model;

  /// 解析模型身份（D7）：
  /// 1. `provider/model_id` 全等；
  /// 2. 否则按裸 `model_id` 唯一匹配（旧绑定零迁移）；
  /// 3. 多个 provider 下同名 ⇒ 歧义，调用方要求用户重新选择。
  ///
  /// 解析顺序必须先全等再裸 id：否则旧库里出现 `x` 与 `a/x` 后，精确绑定 `x`
  /// 会被误判成歧义。
  ModelResolution resolveModel(String idOrKey) {
    final String key = idOrKey.trim();
    if (key.isEmpty) return const ModelResolution.notFound();
    final CoreModelConfig? direct = _models[key];
    if (direct != null) return ModelResolution.found(direct);
    final List<CoreModelConfig> matches = <CoreModelConfig>[
      for (final CoreModelConfig model in _models.values)
        if (model.modelId == key) model,
    ];
    if (matches.isEmpty) return const ModelResolution.notFound();
    if (matches.length == 1) return ModelResolution.found(matches.first);
    final List<String> candidates = <String>[
      for (final CoreModelConfig model in matches) model.key,
    ]..sort();
    return ModelResolution.ambiguous(candidates);
  }

  /// 直接放入模型（装载用；不触发落盘）。
  void putModel(CoreModelConfig model) => _attach(model);

  void _attach(CoreModelConfig model) {
    model.onChanged = (CoreModelConfig changed) => sink?.saveModel(changed);
    _models[model.key] = model;
    _applyProviderToModel(model);
  }

  /// provider 列表（按 id 升序）。
  List<ProviderConfig> providers() {
    final List<ProviderConfig> list = _providers.values.toList()
      ..sort((ProviderConfig a, ProviderConfig b) => a.id.compareTo(b.id));
    return list;
  }

  ProviderConfig? provider(String providerId) =>
      _providers[providerId.trim()];

  /// 直接放入 provider（装载用；不触发落盘）。
  void putProvider(ProviderConfig provider) => _putProvider(provider);

  void _putProvider(ProviderConfig provider) {
    _providers[provider.id] = provider;
    for (final CoreModelConfig model in _models.values) {
      _applyProviderToModel(model);
    }
  }

  void _applyProviderToModel(CoreModelConfig model) {
    final ProviderConfig? provider = _providers[model.provider];
    model.providerBaseUrl = provider?.resolvedBaseUrl ?? '';
    model.providerApiKey = provider?.resolveApiKey() ?? '';
  }

  /// 绑在某个 provider 上的模型键（删除 provider 前的守卫）。
  List<String> boundModelKeys(String providerId) {
    final List<String> keys = <String>[
      for (final CoreModelConfig model in _models.values)
        if (model.provider == providerId) model.key,
    ]..sort();
    return keys;
  }

  /// 新建 provider；`id` 缺省按显示名 slug 生成，冲突自动加 `-2` / `-3`。
  ProviderConfig? createProvider(Map<String, dynamic> payload) {
    final String name = (payload['name'] as String? ?? '').trim();
    final String explicitId = (payload['id'] as String? ?? '').trim();
    final ProviderConfig provider = ProviderConfig(
      id: _uniqueProviderId(
        ProviderConfig.slugOf(explicitId.isEmpty ? name : explicitId),
      ),
      createdAt: DateTime.now().toIso8601String(),
    );
    provider.merge(payload);
    provider.name = name.isEmpty ? provider.id : name;
    provider.updatedAt = provider.createdAt;
    _putProvider(provider);
    sink?.saveProvider(provider);
    return provider;
  }

  /// 更新 provider；不存在返回 null。
  ProviderConfig? updateProvider(
    String providerId,
    Map<String, dynamic> payload,
  ) {
    final ProviderConfig? provider = _providers[providerId.trim()];
    if (provider == null) return null;
    provider.merge(payload);
    provider.updatedAt = DateTime.now().toIso8601String();
    _putProvider(provider);
    sink?.saveProvider(provider);
    return provider;
  }

  /// 删除 provider；还有模型绑定时拒绝（调用方回 409 + [boundModelKeys]）。
  bool deleteProvider(String providerId) {
    final String id = providerId.trim();
    if (_providers[id] == null || boundModelKeys(id).isNotEmpty) return false;
    _providers.remove(id);
    sink?.deleteProvider(id);
    return true;
  }

  String _uniqueProviderId(String base) {
    if (!_providers.containsKey(base)) return base;
    int index = 2;
    while (_providers.containsKey('$base-$index')) {
      index++;
    }
    return '$base-$index';
  }

  /// 新建模型；同 `provider/model_id` 已存在时返回 null（调用方回 409）。
  ///
  /// 显示名不做唯一校验：同一模型允许挂多个别名（STAB-PL-8 的拍板）。
  CoreModelConfig? createModel(Map<String, dynamic> payload) {
    final String modelId = (payload['model_id'] as String? ?? '').trim();
    if (modelId.isEmpty) return null;
    final String provider = (payload['provider'] as String? ?? '').trim();
    if (provider.isNotEmpty && !_providers.containsKey(provider)) return null;
    final CoreModelConfig model = CoreModelConfig(
      modelId: modelId,
      provider: provider,
    );
    if (_models.containsKey(model.key)) return null;
    model.merge(payload);
    _attach(model);
    sink?.saveModel(model);
    return model;
  }

  /// 更新模型（`idOrKey` 支持 `provider/model_id` 与裸 `model_id`）；不存在返回 null。
  CoreModelConfig? updateModel(String idOrKey, Map<String, dynamic> payload) {
    final CoreModelConfig? existing = model(idOrKey);
    if (existing == null) return null;
    existing.merge(payload);
    sink?.saveModel(existing);
    return existing;
  }

  /// 删除模型；返回是否真的删除了条目。
  bool deleteModel(String idOrKey) {
    final CoreModelConfig? model = this.model(idOrKey);
    if (model == null) return false;
    _models.remove(model.key);
    sink?.deleteModel(model);
    return true;
  }

  /// 校验新增模型必填项与 kind/protocol 组合。
  ///
  /// 归到 provider 下的模型不需要重复填 `base_url` / `api_key`（由 provider 提供）；
  /// 裸模型（旧式 / 独立端点）仍与核心一致：两者必填。
  static String? validateNewModel(Map<String, dynamic> payload) {
    final String modelId = (payload['model_id'] as String? ?? '').trim();
    if (modelId.isEmpty) return 'model_id 不能为空';
    final String provider = (payload['provider'] as String? ?? '').trim();
    if (provider.isEmpty) {
      final String baseUrl = (payload['base_url'] as String? ?? '').trim();
      if (baseUrl.isEmpty) return 'base_url 不能为空';
      final String apiKey = (payload['api_key'] as String? ?? '').trim();
      if (apiKey.isEmpty) return 'api_key 不能为空';
    }
    return validateModelKindFields(payload);
  }

  /// 校验 PATCH 后的模型形态：kind/protocol 不可改，组合与类型必填项仍成立（MP-2）。
  ///
  /// 存量条目若被手改成未知 kind/protocol，PATCH 其他字段也拒绝（不替用户猜），
  /// 用户应删除后按合法类型重建。
  static String? validateModelChange(
    CoreModelConfig existing,
    Map<String, dynamic> payload,
  ) {
    if (!kModelKinds.contains(existing.kind)) {
      return '模型类型未知：${existing.kind}（请删除后按合法类型重建）';
    }
    if (!kModelProtocols.contains(existing.protocol)) {
      return '模型协议未知：${existing.protocol}（请删除后按合法类型重建）';
    }
    final String provider = (payload['provider'] as String? ?? '').trim();
    if (provider.isNotEmpty && provider != existing.provider) {
      return 'provider 创建后不可修改（当前 ${existing.provider}）';
    }
    final String modelId = (payload['model_id'] as String? ?? '').trim();
    if (modelId.isNotEmpty && modelId != existing.modelId) {
      return 'model_id 创建后不可修改（当前 ${existing.modelId}）';
    }
    return validateModelKindFields(payload, base: existing);
  }

  /// `kind` / `protocol` 组合与类型必填字段（MP-2 的唯一判据）。
  ///
  /// 规则来自 model-pool-kinds-recon §3：
  /// - `chat` 可用 `openai` / `responses`，`embedding` 只能用 `openai`，
  ///   `decision` 只能用 `jev`；
  /// - `embedding` 必须 `dimensions > 0`，`decision` 必须 `confidence_threshold ∈ (0,1)`；
  /// - 未知 kind/protocol ⇒ 拒绝，不猜。
  /// [base] 非空表示更新：`kind` / `protocol` 一律不可改。
  static String? validateModelKindFields(
    Map<String, dynamic> payload, {
    CoreModelConfig? base,
  }) {
    String kind;
    if (payload.containsKey('kind')) {
      kind = (payload['kind'] ?? '').toString().trim();
      if (kind.isEmpty) return 'kind 不能为空';
      if (!kModelKinds.contains(kind)) {
        return '未知模型类型：$kind（可选：${kModelKinds.join(' / ')}）';
      }
      if (base != null && kind != base.kind) {
        return 'kind 创建后不可修改（当前 ${base.kind}）';
      }
    } else {
      kind = base?.kind ?? kModelKindChat;
    }

    String protocol;
    if (payload.containsKey('protocol')) {
      protocol = (payload['protocol'] ?? '').toString().trim();
      if (protocol.isEmpty) protocol = defaultProtocolFor(kind);
      if (!kModelProtocols.contains(protocol)) {
        return '未知模型协议：$protocol（可选：${kModelProtocols.join(' / ')}）';
      }
      if (base != null && protocol != base.protocol) {
        return 'protocol 创建后不可修改（当前 ${base.protocol}）';
      }
    } else {
      protocol = base?.protocol ?? defaultProtocolFor(kind);
    }
    // chat 允许两个 OpenAI 生态协议；embedding / decision 仍只认各自默认协议。
    final Set<String> allowed = kind == kModelKindChat
        ? const <String>{kModelProtocolOpenai, kModelProtocolResponses}
        : <String>{defaultProtocolFor(kind)};
    if (!allowed.contains(protocol)) {
      return 'kind=$kind 只能使用 protocol=${allowed.join(' / ')}（收到 $protocol）';
    }

    int dimensions;
    if (payload.containsKey('dimensions')) {
      final int? parsed = _intOrNull(payload['dimensions']);
      if (payload['dimensions'] != null && parsed == null) {
        return 'dimensions 必须是整数';
      }
      dimensions = parsed ?? 0;
      if (parsed != null && parsed < 0) return 'dimensions 不能为负数';
    } else {
      dimensions = base?.dimensions ?? 0;
    }

    double threshold;
    if (payload.containsKey('confidence_threshold')) {
      final Object? raw = payload['confidence_threshold'];
      if (raw == null) {
        threshold = 0;
      } else {
        threshold = CoreModelConfig._readThreshold(raw);
        if (threshold <= 0) {
          return 'confidence_threshold 必须是 (0,1) 之间的数';
        }
      }
    } else {
      threshold = base?.confidenceThreshold ?? 0;
    }

    if (kind == kModelKindEmbedding && dimensions <= 0) {
      return 'embedding 模型必须配置 dimensions（>0）';
    }
    if (kind == kModelKindDecision && threshold <= 0) {
      return 'decision 模型必须配置 confidence_threshold（(0,1)）';
    }
    // 内置工具（B2）：只接受白名单，未知类型给**可读错误**而不是静默透传——
    // 静默透传的后果是端点 400，错误文案只指向 `tools[0].type`，用户看不出该填什么。
    final List<String> builtinTools = <String>[
      ...?base?.builtinTools,
      if (payload.containsKey('builtin_tools'))
        for (final Object? item
            in (payload['builtin_tools'] is List
                ? payload['builtin_tools'] as List<dynamic>
                : const <dynamic>[]))
          '${item ?? ''}',
    ];
    final ({List<String> tools, String error}) normalized =
        normalizeBuiltinTools(builtinTools);
    if (normalized.error.isNotEmpty) return normalized.error;
    // 内置工具只由 Responses 端点在服务端执行；chat 协议下声明它们是无效的——
    // 这里**不拒绝**（用户可能先勾工具再改协议），只要求真正声明时协议对得上，
    // 免得"勾了却没生效"没人解释。
    if (normalized.tools.isNotEmpty && protocol != kModelProtocolResponses) {
      return '内置工具（${normalized.tools.join('、')}）只在 protocol=responses 下可用'
          '（当前 $protocol）；请先改协议，或取消勾选这些工具';
    }
    if (payload.containsKey('builtin_tool_choice')) {
      final String choice =
          (payload['builtin_tool_choice'] as String? ?? '').trim();
      final String error = validateBuiltinToolChoice(choice, normalized.tools);
      if (error.isNotEmpty) return error;
    }
    return null;
  }

  /// 非对话模型的绑定错误（Agent / 团队成员只允许 `kind=chat`）。
  static String? modelKindError(
    CoreModelConfig model, {
    String role = '对话模型',
  }) {
    if (model.kind == kModelKindChat) return null;
    return '该模型是 ${model.kind}，不能作为$role（需要 kind=chat）';
  }

  static int? _intOrNull(Object? raw) {
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }


  int get tokenAcquisitionRate => _tokenAcquisitionRate;

  /// token 获取帧率（夹取到 20~1000）；有 sink 时同步排队落盘。
  int setTokenAcquisitionRate(int value) {
    _tokenAcquisitionRate = value < tokenRateMin
        ? tokenRateMin
        : (value > tokenRateMax ? tokenRateMax : value);
    sink?.saveTokenRate(_tokenAcquisitionRate);
    return _tokenAcquisitionRate;
  }

  bool get autoTitle => _autoTitle;

  bool get autoTitleRefine => _autoTitleRefine;

  /// 全局标题精修兜底模型；局部优先：该 agent 的后台异步处理模型若非空，
  /// 它不做覆盖（再空则 agent 主模型）。
  String get titleLlmModel => _titleLlmModel;

  /// 改自动命名设置；无变化不落盘。返回是否有变化。
  bool setAutoTitle({bool? enabled, bool? refine, String? model}) {
    final bool nextEnabled = enabled ?? _autoTitle;
    final bool nextRefine = refine ?? _autoTitleRefine;
    final String nextModel = (model ?? _titleLlmModel).trim();
    if (nextEnabled == _autoTitle &&
        nextRefine == _autoTitleRefine &&
        nextModel == _titleLlmModel) {
      return false;
    }
    _autoTitle = nextEnabled;
    _autoTitleRefine = nextRefine;
    _titleLlmModel = nextModel;
    sink?.saveAutoTitle(
      enabled: _autoTitle,
      refine: _autoTitleRefine,
      model: _titleLlmModel,
    );
    return true;
  }
}

/// 读 `config/models/*.yaml`（含密钥的完整模型配置）。
///
/// 与核心 `FileSettingsSink.load` 同口径：逐文件解析、坏文件跳过、`model_id` 为空
/// 跳过、同键后读覆盖先读；调用方自行按 `key` 排序（[DomainSettings.models]）。
///
/// 旧文件没有 `provider` 键 ⇒ 归到 [kLegacyProviderId]（不移动文件、不改绑定）；
/// 同时在 `storageFile` 里记下原路径，编辑保存时仍写回同一份文件。
List<CoreModelConfig> readModelConfigs(AgentDataPaths paths) {
  final Directory dir = Directory(paths.modelsDir);
  if (!dir.existsSync()) return <CoreModelConfig>[];
  final Map<String, CoreModelConfig> byKey = <String, CoreModelConfig>{};
  for (final FileSystemEntity entity in dir.listSync()) {
    if (entity is! File || !entity.path.endsWith('.yaml')) continue;
    final Map<String, dynamic>? json = readYamlMap(entity);
    if (json == null) continue;
    try {
      final CoreModelConfig model = CoreModelConfig.fromJson(json);
      if (model.modelId.isEmpty) continue;
      if (model.provider.isEmpty) model.provider = kLegacyProviderId;
      model.storageFile = entity.path;
      byKey[model.key] = model;
    } catch (_) {
      continue; // 字段类型不符：与核心同一取舍（跳过该文件）
    }
  }
  return byKey.values.toList();
}

/// 从磁盘装载领域设置（provider 池 + 模型池 + token 速率）。
///
/// L-22 乙方案（阶段 1）：优先读 `config/agent_settings.yaml`；不存在则回退读平台
/// `settings.yaml` 的旧键，并**当场原子写一份新文件**（"写完即可见"的同步语义，
/// 让核心下一次启动就能安全删旧键，且与两侧启动顺序无关）。缺失 = 默认 1000。
DomainSettings loadDomainSettings(AgentDataPaths paths) {
  final DomainSettings settings = DomainSettings();
  // provider 先装载：模型装载时要拿它解析端点与密钥（`provider/model_id` 身份）。
  for (final ProviderConfig provider in readProviderConfigs(paths)) {
    settings.putProvider(provider);
  }
  for (final CoreModelConfig model in readModelConfigs(paths)) {
    settings.putModel(model);
  }
  // 自动命名设置与 token 速率同在 `agent_settings.yaml`，但彼此独立：
  // 文件里没有 `token_acquisition_rate` 时也要能读到三个 auto_title 键。
  final Map<String, dynamic>? agentSettings =
      readYamlMap(File(paths.agentSettingsFile));
  if (agentSettings != null) {
    settings.setAutoTitle(
      enabled: _boolOrNull(agentSettings['auto_title']),
      refine: _boolOrNull(agentSettings['auto_title_refine']),
      model: (agentSettings['title_llm_model'] as String?)?.trim(),
    );
  }
  final int? rate = _readTokenRate(paths.agentSettingsFile);
  if (rate != null) {
    settings.setTokenAcquisitionRate(rate);
    return settings;
  }
  final int? legacy = _readTokenRate(paths.platformSettingsFile);
  if (legacy != null) {
    settings.setTokenAcquisitionRate(legacy);
    // 镜像到领域文件：只写这一个键，不碰平台 settings.yaml 的其它内容。
    AtomicFile.writeStringAtomicSync(
      paths.agentSettingsFile,
      YamlCodec.encode(<String, dynamic>{
        'token_acquisition_rate': settings.tokenAcquisitionRate,
      }, header: 'Tree 领域设置（tree.agent）：可直接手改。'),
    );
  }
  return settings;
}

/// 读某个 yaml 文件里的有效 token 速率（文件不存在 / 坏值 ⇒ null）。
int? _readTokenRate(String path) {
  final Map<String, dynamic>? map = readYamlMap(File(path));
  if (map == null) return null;
  final Object? raw = map['token_acquisition_rate'];
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw.trim());
  return null;
}

/// 布尔配置的宽容解析（yaml 手写可能是 `true` / `"false"` / `0`）。
bool? _boolOrNull(Object? raw) {
  if (raw is bool) return raw;
  if (raw is num) return raw != 0;
  if (raw is String) {
    switch (raw.trim().toLowerCase()) {
      case 'true':
      case '1':
      case 'yes':
      case 'on':
        return true;
      case 'false':
      case '0':
      case 'no':
      case 'off':
        return false;
    }
  }
  return null;
}
