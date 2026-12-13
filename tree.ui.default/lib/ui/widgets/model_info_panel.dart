import 'package:flutter/material.dart';

import '../../io/api_service.dart';
import '../../io/memory_api.dart';
import '../app_radius.dart';
import '../services/model_pool.dart';
import 'app_toast.dart';
import 'builtin_tools_picker.dart';

/// agent 配置页里本面板负责的段（AGENT-MEM M5）。
///
/// 模型与工具原本挤在同一个「模型信息」页里、共用一次 PATCH；拆成两个 tab 后
/// 每段只保存自己的字段（模型段 = 模型 / 参数覆盖 / 后台异步处理模型；工具段 = `tool_policy`），
/// 避免在 A tab 保存把 B tab 的旧值覆盖回去。
enum ModelInfoSection { model, tools }

/// agent 模型配置面板（右栏「agent 配置 → 模型配置 / 工具配置」）
///
/// - 模型段：模型下拉 + 记忆用 embedding / 后台异步处理模型选择器 + 模型参数覆盖 + 模型 info 卡片
/// - 工具段：工具白名单勾选（按后端 tool_groups 分组）
///
/// 数据源：`GET /api/agents/{id}/models-info`、`PATCH /api/agents/{id}`；
/// 记忆用模型选择器读写 `GET/PATCH /api/agents/{id}/memory-config`。
class ModelInfoPanel extends StatefulWidget {
  /// 所属顶层 agent ID
  final String agentId;

  /// 本面板只渲染哪一段（默认模型段）。
  final ModelInfoSection section;

  const ModelInfoPanel({
    super.key,
    required this.agentId,
    this.section = ModelInfoSection.model,
  });

  @override
  State<ModelInfoPanel> createState() => _ModelInfoPanelState();
}

class _ModelInfoPanelState extends State<ModelInfoPanel> {
  /// 可用模型池
  List<Map<String, dynamic>> _models = <Map<String, dynamic>>[];

  /// 当前选中的模型 id
  String? _selectedModelId;

  /// 是否正在加载
  bool _loading = true;

  /// 没有选中 Agent（空态，不发请求）。
  bool _needsAgent = false;

  /// 加载失败信息
  String? _loadError;

  /// 是否正在保存
  bool _saving = false;

  /// 模型池全量（含 embedding / decision），记忆用模型选择器按 kind 过滤。
  List<Map<String, dynamic>> _allModels = <Map<String, dynamic>>[];

  /// 记忆配置里的 embedding 模型（裸 `model_id`，空 = 不启用向量）。
  String _embeddingModelId = '';

  /// 后台异步处理模型（裸 `model_id`，空 = 跟随 agent 主模型）。
  ///
  /// 记忆提取/摘要与会话标题精修共用；不影响前台对话模型。
  String _asyncLlmModelId = '';

  /// 记忆配置是否已读到（读失败时只显示提示，不阻塞模型配置）。
  bool _memoryConfigLoaded = false;

  /// 记忆配置读取失败原因（空 = 没失败）。
  String _memoryConfigError = '';

  /// 模型参数覆盖控制器（留空 = 不覆盖，用模型默认）
  final TextEditingController _maxSeqlenController = TextEditingController();
  final TextEditingController _maxOutputController = TextEditingController();

  /// 思考强度覆盖（'' = 不覆盖）
  String _reasoningEffort = '';

  /// 已保存的思考强度覆盖**不在当前模型可选档位内**（如模型换成了档位更少的
  /// 那个，旧覆盖值 `xhigh` 不再合法）。非空时在控件下给出提示，并在保存时
  /// 不下发该值——否则后端校验会拒绝整个 PATCH。
  String _staleReasoningEffort = '';

  /// 上下文压缩阈值覆盖（null = 不覆盖 = 用模型默认，通常 0.8）
  double? _compressThreshold;

  /// 可选工具目录（`models-info` 下发：内置 + spec/tool_runs + 插件申报 + MCP）。
  List<Map<String, dynamic>> _toolCatalog = <Map<String, dynamic>>[];

  /// 分组顺序与显示名（后端 `tool_groups`；缺省时按目录出现顺序兜底）。
  List<Map<String, dynamic>> _toolGroups = <Map<String, dynamic>>[];

  /// 当前勾选的工具名（加载时按 `tool_catalog[].enabled` 回填）。
  Set<String> _toolsSelected = <String>{};

  /// 是否改动过勾选。没改就不下发 `tool_policy`——保持"未配置 = 全量默认"，
  /// 这样以后新增的工具对老 agent 依然默认可用。
  bool _toolsTouched = false;
  /// 是否点过「恢复默认（全开）」：保存时显式下发 `tool_policy: null`。
  bool _toolsResetToDefault = false;

  /// 本 agent 声明的**内置工具**（`web_search` 等，服务端执行）。
  ///
  /// 用户 2026-12-13：归这里（工具配置 tab），与 `tool_policy` 同处——「本 agent 能调
  /// 什么工具」是一个整体问题，不该一半在这页、一半在模型池。
  ///
  /// null = 未配置（一个都不声明，旧 agent 的默认）；空集合 = 显式全关。
  /// **只在 responses 协议下真正下发**：chat 协议后端会丢掉并给一条可读说明（不 400）。
  Set<String>? _builtinTools;
  String _builtinToolChoice = '';

  /// 是否改动过内置工具（没改就不下发该键，保持"未配置"与"显式全关"的区别）。
  bool _builtinTouched = false;

  /// 是否回传历史思考的本 Agent 覆盖：'' = 不覆盖（跟随模型），'true' / 'false' = 覆盖。
  ///
  /// 用三态（而不是 bool）是因为"不设置"与"显式关掉模型默认开启"必须能区分；
  /// [_thinkingInitial] 记录进入面板时的值，用来判断用户是否改动过这一项——
  /// 没动就不下发（后端保持原值），改成"不覆盖"则显式下发 null 清除。
  String _thinkingOverride = '';
  String _thinkingInitial = '';

  @override
  void initState() {
    super.initState();
    // 未选 Agent 时直接渲染空态：不要拿空 id 去拼 `/api/agents//models-info`
    // （那会被核心当成未知接口并显示成"加载失败"，STAB-PL-4）。
    if (widget.agentId.trim().isEmpty) {
      _loading = false;
      _needsAgent = true;
      return;
    }
    _load();
  }

  @override
  void dispose() {
    _maxSeqlenController.dispose();
    _maxOutputController.dispose();
    super.dispose();
  }

  /// 当前选中的模型池条目（详情卡片的数据源）。
  ///
  /// 从 [_models] 中按 [_selectedModelId] 查找：后端 `models-info` 的
  /// `agent` 对象不含模型详情字段，模型详情只在 `models[]` 里。
  Map<String, dynamic>? get _selectedModel {
    final String? id = _selectedModelId;
    if (id == null || id.isEmpty) return null;
    for (final Map<String, dynamic> m in _models) {
      if (modelKeyOf(m) == id) return m;
    }
    return null;
  }

  /// 思考强度可选档位（D8）：只来自模型声明（`reasoning_effort_options`）。
  ///
  /// 端点没声明就返回空列表，下拉只留「不覆盖」——**不再回退 low/high/max**：
  /// 那是兜底值，不是端点真实支持的档位。
  List<String> _reasoningEffortOptions() {
    final List<dynamic>? raw =
        _selectedModel?['reasoning_effort_options'] as List<dynamic>?;
    if (raw == null) return const <String>[];
    return <String>[
      for (final dynamic e in raw)
        if (e.toString().trim().isNotEmpty) e.toString().trim(),
    ];
  }

  /// 加载模型池与当前模型信息
  Future<void> _load() async {
    try {
      final Map<String, dynamic> data = await ApiService.getAgentModelsInfo(
        widget.agentId,
      );
      final List<dynamic> rawModels =
          data['models'] as List<dynamic>? ?? <dynamic>[];
      // 后端返回结构为 {"agent": {id, model_id, system_prompt}, "models": [...]}
      // （注意：后端字段名为 agent，前端此前误读 current 导致永远取不到当前模型，
      //  模型下拉始终回退到模型池第一个 —— 已修正为 agent）
      final Map<String, dynamic>? current =
          (data['agent'] as Map<String, dynamic>?)?.cast<String, dynamic>();
      final List<Map<String, dynamic>> rawList = <Map<String, dynamic>>[
        for (final dynamic e in rawModels)
          Map<String, dynamic>.from(e as Map<dynamic, dynamic>),
      ];
      if (!mounted) return;
      setState(() {
        // 模型信息面板只列 chat 模型：embedding/decision 不能作为 Agent 主模型。
        _allModels = rawList;
        _models = chatModelsOf(rawList);
        // 当前 agent 绑定的模型优先；无则回退模型池第一个。
        // 资源身份用 `provider/model_id`（裸 id 跨 provider 重名时不再唯一）。
        final String? boundModelId = current?['model_id'] as String?;
        final bool boundInPool =
            boundModelId != null &&
            _models.any((m) => modelKeyOf(m) == boundModelId);
        _selectedModelId = boundInPool
            ? boundModelId
            : (_models.isNotEmpty ? modelKeyOf(_models.first) : null);
        // 回填该 agent 的模型参数覆盖（null / 空 = 未覆盖 → 控件留空）
        final Map<String, dynamic> overrides =
            (data['overrides'] as Map<String, dynamic>?)
                ?.cast<String, dynamic>() ??
            <String, dynamic>{};
        _reasoningEffort = (overrides['reasoning_effort'] as String?) ?? '';
        // 库里的覆盖值可能已不在当前模型的档位内（模型换过/档位声明改过）。
        // 这里就清掉并提示，而不是把非法值留在下拉里 —— DropdownButtonFormField
        // 的 value 不在 items 中会直接断言失败，且保存时必被后端 400 拒绝。
        _staleReasoningEffort = '';
        if (_reasoningEffort.isNotEmpty &&
            !_reasoningEffortOptions().contains(_reasoningEffort)) {
          _staleReasoningEffort = _reasoningEffort;
          _reasoningEffort = '';
        }
        final int? ovSeq = (overrides['max_seqlen'] as num?)?.toInt();
        _maxSeqlenController.text = ovSeq != null ? '$ovSeq' : '';
        final int? ovOut = (overrides['max_output_tokens'] as num?)?.toInt();
        _maxOutputController.text = ovOut != null ? '$ovOut' : '';
        final num? ovThreshold = overrides['compress_threshold'] as num?;
        _compressThreshold = ovThreshold?.toDouble();
        _thinkingInitial = (overrides['thinking'] as bool?)?.toString() ?? '';
        _thinkingOverride = _thinkingInitial;
        // 工具目录与已选（P2）：enabled 已按生效策略算好，直接回填勾选状态。
        _toolCatalog = <Map<String, dynamic>>[
          for (final dynamic entry
              in (data['tool_catalog'] as List<dynamic>?) ?? const <dynamic>[])
            if (entry is Map)
              entry.map(
                (dynamic k, dynamic v) => MapEntry(k.toString(), v),
              ),
        ];
        _toolGroups = <Map<String, dynamic>>[
          for (final dynamic entry
              in (data['tool_groups'] as List<dynamic>?) ?? const <dynamic>[])
            if (entry is Map)
              entry.map(
                (dynamic k, dynamic v) => MapEntry(k.toString(), v),
              ),
        ];
        final Set<String> catalogNames = <String>{
          for (final Map<String, dynamic> tool in _toolCatalog) '${tool['name']}',
        };
        final Object? rawPolicy = data['tool_policy'];
        _toolsSelected = <String>{
          for (final Map<String, dynamic> tool in _toolCatalog)
            if (tool['enabled'] == true) '${tool['name']}',
          // 插件临时离线时目录里没有它，但清单里保存过——别在下次保存时悄悄丢掉。
          if (rawPolicy is List)
            for (final Object? name in rawPolicy)
              if (name != null &&
                  name.toString().trim().isNotEmpty &&
                  !catalogNames.contains(name.toString().trim()))
                name.toString().trim(),
        };
        _toolsTouched = false;
        _toolsResetToDefault = false;
        // 内置工具（加法键）：老 agent yaml 没有这两个键 ⇒ null / ''。
        final Object? rawBuiltin = data['builtin_tools'];
        _builtinTools = rawBuiltin is List
            ? <String>{
                for (final Object? t in rawBuiltin)
                  if (t != null && t.toString().trim().isNotEmpty)
                    t.toString().trim(),
              }
            : null;
        _builtinToolChoice = '${data['builtin_tool_choice'] ?? ''}'.trim();
        _builtinTouched = false;
        _loading = false;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '$e';
      });
      return;
    }
    // 记忆用模型（embedding / 提取 LLM）只在模型段展示：读失败给可读提示，
    // 不阻塞模型本身的配置（选择器回退为"未配置"）。
    if (widget.section == ModelInfoSection.model) {
      await _loadMemoryConfig();
    }
  }

  /// 读记忆配置里的两个模型选择（`GET .../memory-config`）。
  Future<void> _loadMemoryConfig() async {
    try {
      final Map<String, dynamic> data = await MemoryApi.getConfig(
        widget.agentId,
      );
      final Map<String, dynamic> cfg =
          (data['config'] as Map<dynamic, dynamic>?)?.map(
            (dynamic k, dynamic v) => MapEntry(k.toString(), v),
          ) ??
          <String, dynamic>{};
      if (!mounted) return;
      setState(() {
        _embeddingModelId = '${cfg['embedding_model'] ?? ''}'.trim();
        _asyncLlmModelId = '${cfg['async_llm_model'] ?? cfg['extract_llm_model'] ?? ''}'.trim();
        _memoryConfigLoaded = true;
        _memoryConfigError = '';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _memoryConfigLoaded = false;
        _memoryConfigError = '$e';
      });
    }
  }

  /// 保存模型段（含记忆用模型）或工具段（各自只 PATCH 自己负责的字段）。
  ///
  /// 覆盖语义：控件留空 = 不修改该项（后端 `null` = 保留原值）。需要把某项
  /// 恢复为模型默认时，用「清除自定义参数」按钮整体重置（[clearOverrides]）。
  Future<void> _save({bool clearOverrides = false}) async {
    if (_saving) return;
    setState(() {
      _saving = true;
    });
    if (widget.section == ModelInfoSection.tools) {
      try {
        await ApiService.updateAgent(
          widget.agentId,
          // 工具白名单：没动过 = 不下发（保持"未配置 = 全量默认"）；
          // 点过「恢复默认」= 下 null；否则下发勾选清单（空清单 = 全关）。
          toolPolicy: _toolsTouched && !_toolsResetToDefault
              ? (_toolsSelected.toList()..sort())
              : null,
          clearToolPolicy: _toolsResetToDefault,
          // 内置工具（用户 2026-12-13）：没改就不下发该键。
          //
          // 三态必须分清：null = 未配置（不下发）；[] = 显式全关（下发空数组）；
          // 非空 = 声明这几个。混了会让"没配过"变成"全关"。
          builtinTools: _builtinTouched
              ? ((_builtinTools ?? const <String>{}).toList()..sort())
              : null,
          builtinToolChoice: _builtinTouched ? _builtinToolChoice : null,
        );
        if (!mounted) return;
        _toast('工具配置已保存');
        _load();
      } catch (e) {
        if (!mounted) return;
        _toast('保存失败：$e');
      } finally {
        if (mounted) {
          setState(() {
            _saving = false;
          });
        }
      }
      return;
    }
    try {
      // 思考回传是三态：没改就不下发；改成"跟随模型"要显式清除覆盖
      final bool thinkingChanged = _thinkingOverride != _thinkingInitial;
      await ApiService.updateAgent(
        widget.agentId,
        modelId: _selectedModelId,
        reasoningEffort: _reasoningEffort.isEmpty ? null : _reasoningEffort,
        maxSeqlen: clearOverrides
            ? null
            : int.tryParse(_maxSeqlenController.text.trim()),
        maxOutputTokens: clearOverrides
            ? null
            : int.tryParse(_maxOutputController.text.trim()),
        compressThreshold: clearOverrides ? null : _compressThreshold,
        thinking:
            clearOverrides || !thinkingChanged || _thinkingOverride.isEmpty
            ? null
            : _thinkingOverride == 'true',
        clearThinking:
            !clearOverrides && thinkingChanged && _thinkingOverride.isEmpty,
        clearOverrides: clearOverrides,
      );
      // 记忆用模型属 `memory-config`（不是 agent 字段）：只在读到配置后整份回写
      // 这两个键——管道下一次 tick 生效（D11）。
      if (_memoryConfigLoaded) {
        await MemoryApi.updateConfig(widget.agentId, <String, dynamic>{
          'embedding_model': _embeddingModelId,
          'async_llm_model': _asyncLlmModelId,
        });
      }
      if (!mounted) return;
      _toast(clearOverrides ? '已恢复模型默认参数' : '保存成功');
      _load();
    } catch (e) {
      if (!mounted) return;
      _toast('保存失败：$e');
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
        });
      }
    }
  }

  /// 统一的轻量提示（右下角 Toast，见 [AppToast]）。
  void _toast(String message) {
    if (!mounted) return;
    AppToast.auto(context, message, duration: const Duration(seconds: 2));
  }

  /// base_url 脱敏：去掉协议前缀，便于展示
  String _maskUrl(String url) {
    String s = url;
    if (s.startsWith('https://')) s = s.substring(8);
    if (s.startsWith('http://')) s = s.substring(7);
    return s.isEmpty ? url : s;
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: <Widget>[
        _buildHeader(),
        Divider(height: 1, thickness: 1, color: Theme.of(context).dividerColor),
        Expanded(child: _buildBody()),
      ],
    );
  }

  /// 头部：标题 + 保存按钮
  Widget _buildHeader() {
    final cs = Theme.of(context).colorScheme;
    return Container(
      height: 40,
      padding: const EdgeInsets.only(left: 12, right: 4),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              widget.section == ModelInfoSection.tools ? '工具配置' : '模型配置',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
          ),
          if (!_loading && _loadError == null)
            FilledButton.icon(
              key: ValueKey<String>('model-save-${widget.section.name}'),
              onPressed: _saving ? null : _save,
              icon: _saving
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save_outlined, size: 16),
              label: Text(_saving ? '保存中' : '保存'),
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10),
              ),
            ),
        ],
      ),
    );
  }

  /// 主体：加载中 / 出错 / 内容（模型段或工具段）
  Widget _buildBody() {
    if (_needsAgent) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            '请先在左侧选择或创建一个 Agent，再配置模型信息',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }
    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (_loadError != null) {
      return _buildError();
    }
    return widget.section == ModelInfoSection.tools
        ? _buildToolsBody(Theme.of(context).colorScheme)
        : _buildModelBody(Theme.of(context).colorScheme);
  }

  Widget _buildModelBody(ColorScheme cs) {
    return ListView(
      padding: const EdgeInsets.all(10),
      children: <Widget>[
        // 模型下拉
        const Text(
          '模型',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        _buildModelDropdown(),
        const SizedBox(height: 14),
        // 记忆用模型（D11：落在 memory-config，不占 agent 字段）
        const Text(
          '记忆用模型',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        _buildMemoryModelsSection(cs),
        const SizedBox(height: 14),
        // 模型参数覆盖（思考强度 / 输入长度 / 输出长度 / 压缩阈值）
        Row(
          children: <Widget>[
            const Expanded(
              child: Text(
                '模型参数（本 Agent）',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
            TextButton(
              onPressed: _saving ? null : () => _save(clearOverrides: true),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: const Text('恢复默认', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
        const SizedBox(height: 6),
        _buildOverridesSection(cs),
        const SizedBox(height: 14),
        // 当前模型信息卡片
        const Text(
          '模型详情',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        _buildInfoCard(cs),
      ],
    );
  }

  /// 工具段：白名单勾选（按后端 tool_groups 分组）。
  Widget _buildToolsBody(ColorScheme cs) {
    return ListView(
      padding: const EdgeInsets.all(10),
      children: <Widget>[
        Row(
          children: <Widget>[
            const Expanded(
              child: Text(
                '工具（本 Agent）',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
            TextButton(
              onPressed: _saving ? null : _resetTools,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: const Text('恢复默认（全开）', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
        Text(
          '未勾选的工具不会出现在模型的工具表里，强行调用也会被拒绝；'
          '临时员工继承本清单并去掉协作类工具（不能再召员工 / 建团队 / 发消息）。',
          style: TextStyle(fontSize: 11, color: cs.outline),
        ),
        const SizedBox(height: 6),
        _buildToolSection(cs),
        const SizedBox(height: 18),
        // 内置工具（用户 2026-12-13：归这一页，与上面那份工具白名单同处）。
        //
        // 与上面的**区别必须说清**：上面是"我们下发给模型的函数"（客户端执行、
        // 每次调用要再发一次请求）；这里是"**服务端自己跑**的工具"（同一请求内
        // 可连用多个 ⇒ 请求数不增加，但按次计费）。
        Text(
          '内置工具（服务端执行）',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: cs.onSurface,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          '这些工具由 Responses 端点在**服务端**跑完，不用我们下发函数、也不多一次请求；'
          '账单按调用次数另计。只在模型协议为 responses 时生效——'
          'chat 协议会丢掉它们并给一句说明，不会报错。',
          style: TextStyle(fontSize: 11, color: cs.outline, height: 1.4),
        ),
        const SizedBox(height: 4),
        BuiltinToolsPicker(
          key: const ValueKey<String>('agent-config-builtin-tools'),
          value: (_builtinTools ?? const <String>{}).toList()..sort(),
          onChanged: (List<String> tools) => setState(() {
            _builtinTools = tools.toSet();
            _builtinTouched = true;
            // 取消全部声明时 tool_choice 一并清掉：没有工具可强制，留着是无效参数。
            if (tools.isEmpty) _builtinToolChoice = '';
          }),
        ),
        if ((_builtinTools ?? const <String>{}).isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: DropdownButtonFormField<String>(
              key: const ValueKey<String>('agent-config-builtin-tool-choice'),
              initialValue: _builtinToolChoice,
              isDense: true,
              decoration: const InputDecoration(
                labelText: '工具选择（tool_choice）',
                helperText:
                    '不指定 = 让模型自己决定要不要用；指定某个工具 = 强制它先用那个。'
                    '「必须用工具」要求至少声明一个内置工具或自定义函数。',
                isDense: true,
              ),
              items: <DropdownMenuItem<String>>[
                const DropdownMenuItem<String>(
                  value: '',
                  child: Text('不指定（auto）'),
                ),
                const DropdownMenuItem<String>(
                  value: 'required',
                  child: Text('必须用工具（required）'),
                ),
                for (final String tool
                    in ((_builtinTools ?? const <String>{}).toList()..sort()))
                  DropdownMenuItem<String>(
                    value: tool,
                    child: Text('强制用 $tool'),
                  ),
              ],
              onChanged: (String? v) => setState(() {
                _builtinToolChoice = v ?? '';
                _builtinTouched = true;
              }),
            ),
          ),
      ],
    );
  }

  /// 记忆用模型选择器：embedding（kind=embedding）与提取 / 摘要 LLM（kind=chat）。
  ///
  /// 值用**裸 `model_id`**：后端 `DomainSettings.model(id)` 按裸 id 查池
  /// （`memory_pipeline_wiring.dart`），传 `provider/model_id` 会查不到。
  Widget _buildMemoryModelsSection(ColorScheme cs) {
    if (_memoryConfigError.isNotEmpty) {
      return Text(
        '记忆配置读取失败：$_memoryConfigError（保存时不会覆盖记忆配置）',
        style: TextStyle(fontSize: 11, color: cs.error),
      );
    }
    if (!_memoryConfigLoaded) {
      return const SizedBox(
        height: 20,
        child: Align(
          alignment: Alignment.centerLeft,
          child: SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _buildKindModelDropdown(
          label: 'embedding 模型（向量检索；空 = 不启用，降级 lexical）',
          value: _embeddingModelId,
          emptyLabel: '不启用（lexical 降级）',
          kind: kModelKindEmbedding,
          onChanged: (String value) =>
              setState(() => _embeddingModelId = value),
        ),
        const SizedBox(height: 10),
        _buildKindModelDropdown(
          label: '后台异步处理模型（记忆提取/摘要 + 会话标题精修；空 = 跟随 agent 主模型）',
          value: _asyncLlmModelId,
          emptyLabel: '跟随 agent 主模型',
          kind: kModelKindChat,
          onChanged: (String value) =>
              setState(() => _asyncLlmModelId = value),
        ),
        const SizedBox(height: 4),
        Text(
          '保存后写入该 agent 的记忆配置（memory-config），下一次管道 tick / '
          '快照重建生效——已钉住的快照不会被追溯改写。',
          style: TextStyle(fontSize: 11, color: cs.outline),
        ),
      ],
    );
  }

  /// 按 kind 过滤的模型下拉（值 = 裸 `model_id`，按 id 去重）。
  Widget _buildKindModelDropdown({
    required String label,
    required String value,
    required String emptyLabel,
    required String kind,
    required ValueChanged<String> onChanged,
  }) {
    final Map<String, Map<String, dynamic>> byId =
        <String, Map<String, dynamic>>{};
    for (final Map<String, dynamic> m in _allModels) {
      if (modelKindOf(m) != kind) continue;
      final String id = (m['model_id'] as String? ?? '').trim();
      if (id.isNotEmpty) byId.putIfAbsent(id, () => m);
    }
    final List<String> ids = byId.keys.toList();
    // 配置里的值可能已不在模型池（模型被删 / 改了 kind）：保留为一项并提示，
    // 否则 Dropdown 的 value 不在 items 里会直接断言失败。
    final bool stale = value.isNotEmpty && !ids.contains(value);
    return DropdownButtonFormField<String>(
      key: ValueKey<String>('memory-model-$kind'),
      initialValue: value,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: label,
        isDense: true,
        border: const OutlineInputBorder(),
      ),
      items: <DropdownMenuItem<String>>[
        DropdownMenuItem<String>(value: '', child: Text(emptyLabel)),
        for (final String id in ids)
          DropdownMenuItem<String>(
            value: id,
            child: Text(
              '${byId[id]?['name'] ?? id}',
              overflow: TextOverflow.ellipsis,
            ),
          ),
        if (stale)
          DropdownMenuItem<String>(
            value: value,
            child: Text('$value（不在模型池）'),
          ),
      ],
      onChanged: (String? next) => onChanged(next ?? ''),
    );
  }

  /// 模型参数覆盖控件组
  ///
  /// 留空 = 不覆盖（用模型默认值）。压缩阈值只在**主动设置过**时提交
  /// （[_compressThreshold] 非 null），留空不会覆盖模型默认。
  Widget _buildOverridesSection(ColorScheme cs) {
    // 取非空引用：Dart 在 `mod == null || ...` 之类判断后会把 `mod?` 之后的
    // 访问判定为非空，继续用 `?.` 反而触发 invalid_null_aware_operator
    final Map<String, dynamic> mod =
        _selectedModel ?? const <String, dynamic>{};
    final num? rawSeq = mod['max_seqlen'] as num?;
    final String defaultSeq = rawSeq == null ? '—' : '${rawSeq.toInt()}';
    final num? rawOut = mod['max_output_tokens'] as num?;
    final String defaultOut = rawOut == null ? '未设置' : '${rawOut.toInt()}';
    final num? defaultThreshold = mod['compress_threshold'] as num?;
    final String defaultThresholdText = defaultThreshold != null
        ? '${(defaultThreshold * 100).toStringAsFixed(0)}%'
        : '80%';
    final String defaultEffort =
        ((mod['reasoning_effort'] as String?) ?? '').trim().isEmpty
        ? '不设置'
        : (mod['reasoning_effort'] as String).trim();
    // 思考强度可选档位（由当前模型声明；切模型后随之变化）
    final List<String> effortOptions = _reasoningEffortOptions();
    // 回传思考：不覆盖（跟随模型）/ 开启 / 关闭
    final bool defaultThinking = (mod['thinking'] as bool?) ?? false;

    InputDecoration deco(String hint) => InputDecoration(
      hintText: hint,
      isDense: true,
      border: const OutlineInputBorder(),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        // 思考强度：档位由当前模型声明（后端 reasoning_effort_options），
        // 不硬编码 —— 硬编码会在模型只支持少数档位时给出选起来无差别的假选项，
        // 也会让"模型换档位后旧覆盖值非法"无法被发现。
        DropdownButtonFormField<String>(
          initialValue: _reasoningEffort.isEmpty ? '' : _reasoningEffort,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: '思考强度（模型默认：$defaultEffort）',
            isDense: true,
            border: const OutlineInputBorder(),
          ),
          items: <DropdownMenuItem<String>>[
            const DropdownMenuItem<String>(value: '', child: Text('不覆盖')),
            ...effortOptions.map(
              (String e) => DropdownMenuItem<String>(value: e, child: Text(e)),
            ),
          ],
          onChanged: (String? value) {
            setState(() {
              _reasoningEffort = value ?? '';
            });
          },
        ),
        if (_staleReasoningEffort.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '原覆盖档位 "$_staleReasoningEffort" 不在当前模型的可选档位内，'
              '已重置为「不覆盖」；点保存即生效',
              style: TextStyle(fontSize: 11, color: cs.error),
            ),
          ),
        const SizedBox(height: 10),
        // 总上下文上限（max_seqlen：输入 + 输出共享的窗口总预算）
        TextField(
          controller: _maxSeqlenController,
          keyboardType: TextInputType.number,
          decoration: deco('总上下文上限 max_seqlen（模型默认 $defaultSeq）'),
        ),
        const SizedBox(height: 10),
        // 最大输出（只限生成侧；总窗口仍是上面的 max_seqlen）
        TextField(
          controller: _maxOutputController,
          keyboardType: TextInputType.number,
          decoration: deco('最大输出 tokens（模型默认 $defaultOut）'),
        ),
        const SizedBox(height: 10),
        // 是否回传历史思考（DeepSeek 的 reasoning_content）
        DropdownButtonFormField<String>(
          initialValue: _thinkingOverride,
          isExpanded: true,
          decoration: InputDecoration(
            labelText:
                '回传思考 reasoning_content（模型默认：${defaultThinking ? '开启' : '关闭'}）',
            isDense: true,
            border: const OutlineInputBorder(),
          ),
          items: <DropdownMenuItem<String>>[
            DropdownMenuItem<String>(
              value: '',
              child: Text('跟随模型（${defaultThinking ? '开启' : '关闭'}）'),
            ),
            const DropdownMenuItem<String>(
              value: 'true',
              child: Text('开启：思考随历史回传（DeepSeek 带 tools 时要求）'),
            ),
            const DropdownMenuItem<String>(
              value: 'false',
              child: Text('关闭：不回传（省输入 token）'),
            ),
          ],
          onChanged: (String? value) {
            setState(() {
              _thinkingOverride = value ?? '';
            });
          },
        ),
        const SizedBox(height: 2),
        Text(
          '开启后历史思考会作为 reasoning_content 回传端点：复用思考链能让后续思考更短、'
          '成功率更高，代价是输入 token 增加（上下文估算与压缩阈值按同一开关计口径）。',
          style: TextStyle(fontSize: 11, color: cs.outline),
        ),
        const SizedBox(height: 10),
        // 上下文压缩阈值
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '上下文压缩阈值',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ),
            Text(
              _compressThreshold == null
                  ? '不覆盖（默认 $defaultThresholdText）'
                  : '${(_compressThreshold! * 100).toStringAsFixed(0)}%',
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
            ),
          ],
        ),
        Slider(
          value: _compressThreshold ?? 0.8,
          min: 0.1,
          max: 0.95,
          divisions: 17,
          label: '${((_compressThreshold ?? 0.8) * 100).toStringAsFixed(0)}%',
          onChanged: (double value) {
            setState(() {
              _compressThreshold = value;
            });
          },
        ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            onPressed: _compressThreshold == null
                ? null
                : () {
                    setState(() {
                      _compressThreshold = null;
                    });
                  },
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            child: const Text('设为不覆盖', style: TextStyle(fontSize: 12)),
          ),
        ),
        Text(
          '留空表示不覆盖（用模型默认值）；「恢复默认」清除本 Agent 的全部覆盖。'
          '压缩阈值越小越早压缩上下文。',
          style: TextStyle(fontSize: 11, color: cs.outline),
        ),
      ],
    );
  }

  /// 切换一个工具的勾选状态（改过勾选才会下发 `tool_policy`）。
  void _toggleTool(String name, bool selected) {
    setState(() {
      if (selected) {
        _toolsSelected.add(name);
      } else {
        _toolsSelected.remove(name);
      }
      // 点过「恢复默认」后再勾选 = 重新进入显式清单模式。
      _toolsResetToDefault = false;
      _toolsTouched = true;
    });
  }

  /// 恢复默认：保存时下发 `tool_policy: null`（未配置 = 全量默认）。
  void _resetTools() {
    setState(() {
      _toolsSelected = <String>{
        for (final Map<String, dynamic> tool in _toolCatalog)
          tool['name'].toString(),
      };
      _toolsTouched = true;
      _toolsResetToDefault = true;
    });
  }

  /// 工具目录（按后端分组顺序渲染；每组显示"已选/总数"）。
  Widget _buildToolSection(ColorScheme cs) {
    if (_toolCatalog.isEmpty) {
      return Text(
        '暂无工具目录（由后端汇总内置、插件与 MCP）；请确认插件已启动。',
        style: TextStyle(fontSize: 11, color: cs.outline),
      );
    }
    final Map<String, List<Map<String, dynamic>>> byGroup =
        <String, List<Map<String, dynamic>>>{};
    for (final Map<String, dynamic> tool in _toolCatalog) {
      final String group = '${tool['group'] ?? 'plugin'}';
      (byGroup[group] ??= <Map<String, dynamic>>[]).add(tool);
    }
    final List<MapEntry<String, String>> groups = <MapEntry<String, String>>[
      for (final Map<String, dynamic> group in _toolGroups)
        MapEntry('${group['key']}', '${group['label'] ?? group['key']}'),
      // 目录里出现、但后端没登记的分组（旧后端 / 新插件）按出现顺序追加。
      for (final String key in byGroup.keys)
        if (!_toolGroups.any((Map<String, dynamic> g) => '${g['key']}' == key))
          MapEntry(key, key),
    ];
    int selectedCount(List<Map<String, dynamic>> tools) {
      int count = 0;
      for (final Map<String, dynamic> tool in tools) {
        if (_toolsSelected.contains(tool['name'].toString())) count++;
      }
      return count;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        for (final MapEntry<String, String> group in groups)
          if (byGroup[group.key] != null) ...<Widget>[
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 2),
              child: Row(
                children: <Widget>[
                  Text(
                    group.value,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '${selectedCount(byGroup[group.key]!)}/'
                    '${byGroup[group.key]!.length}',
                    style: TextStyle(fontSize: 11, color: cs.outline),
                  ),
                ],
              ),
            ),
            for (final Map<String, dynamic> tool in byGroup[group.key]!)
              CheckboxListTile(
                value: _toolsSelected.contains(tool['name'].toString()),
                onChanged: _saving
                    ? null
                    : (bool? checked) => _toggleTool(
                        tool['name'].toString(),
                        checked == true,
                      ),
                dense: true,
                visualDensity: VisualDensity.compact,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(
                  tool['name'].toString(),
                  style: const TextStyle(fontSize: 12),
                ),
                subtitle: '${tool['description'] ?? ''}'.trim().isEmpty
                    ? null
                    : Text(
                        '${tool['description']}'.trim(),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10.5, color: cs.outline),
                      ),
              ),
          ],
      ],
    );
  }

  /// 模型下拉控件
  Widget _buildModelDropdown() {
    if (_models.isEmpty) {
      return const Text(
        '没有可用的对话模型，请先在设置页新增 chat 模型',
        style: TextStyle(fontSize: 12, color: Colors.grey),
      );
    }
    return DropdownButtonFormField<String>(
      initialValue: _selectedModelId,
      isExpanded: true,
      decoration: const InputDecoration(
        isDense: true,
        border: OutlineInputBorder(),
      ),
      items: _models.map((Map<String, dynamic> m) {
        final String modelKey = modelKeyOf(m);
        final String modelId = m['model_id'] as String? ?? modelKey;
        final String name = (m['name'] as String? ?? '').trim();
        final String displayName = name.isEmpty ? modelId : name;
        return DropdownMenuItem<String>(
          value: modelKey,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Flexible(
                child: Text(displayName, overflow: TextOverflow.ellipsis),
              ),
              // provider/model_id：同名模型不同端点时靠它区分（键即资源身份）。
              if (modelKey != displayName) ...<Widget>[
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    modelKey,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: Theme.of(context).colorScheme.outline,
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      }).toList(),
      onChanged: (String? value) {
        setState(() {
          _selectedModelId = value;
          // 切模型后可选档位随模型声明变化：旧选择可能已非法，
          // 清掉并提示（否则保存时被后端 400 拒绝整个 PATCH）
          if (_reasoningEffort.isNotEmpty &&
              !_reasoningEffortOptions().contains(_reasoningEffort)) {
            _staleReasoningEffort = _reasoningEffort;
            _reasoningEffort = '';
          } else {
            _staleReasoningEffort = '';
          }
        });
      },
    );
  }

  /// 当前模型详情卡片
  ///
  /// 数据源必须是 **模型池条目**（`data['models'][i]`，含 name/base_url/
  /// max_seqlen/thinking/if_vision），而不是 `data['agent']`（该对象只有
  /// id/model_id/system_prompt）。此前误传 `_current`（agent 记录）导致
  /// 「最大上下文」恒「—」、「思考模型」「支持视觉」恒「否」、「服务地址」
  /// 恒「—」。
  Widget _buildInfoCard(ColorScheme cs) {
    final Map<String, dynamic>? model = _selectedModel;
    if (model == null) {
      return Text(
        '暂无模型信息',
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      );
    }
    final String modelId = modelKeyOf(model);
    final String name = model['name'] as String? ?? modelId;
    final String baseUrl = _maskUrl(model['base_url'] as String? ?? '');
    final int? maxSeqLen = (model['max_seqlen'] as num?)?.toInt();
    final bool thinking = model['thinking'] as bool? ?? false;
    final bool ifVision = model['if_vision'] as bool? ?? false;
    final String reasoningEffort = model['reasoning_effort'] as String? ?? '';
    final int? maxOutputTokens = (model['max_output_tokens'] as num?)?.toInt();
    final num? compressThreshold = model['compress_threshold'] as num?;

    // **本 Agent 的生效总上下文上限**：本 Agent 覆盖优先，否则模型默认；
    // 两者都没有时运行时按 128000 兜底（与压缩/进度条同一口径，显式标注而不是显示 —）。
    final int? overrideSeq = int.tryParse(_maxSeqlenController.text.trim());
    final int? effectiveSeq = (overrideSeq != null && overrideSeq > 0)
        ? overrideSeq
        : maxSeqLen;
    final bool seqFromOverride = overrideSeq != null && overrideSeq > 0;

    Widget row(String label, String value, {Color? valueColor}) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SizedBox(
              width: 84,
              child: Text(
                label,
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ),
            Expanded(
              child: Text(
                value,
                style: TextStyle(
                  fontSize: 12,
                  color: valueColor ?? cs.onSurface,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: cs.outlineVariant, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          row('名称', name),
          row('Model ID', modelId.isEmpty ? '—' : modelId),
          // 用户要的「总上下文上限」：本 Agent 真正生效的那个值（覆盖优先）
          row(
            '总上下文上限',
            effectiveSeq != null
                ? '$effectiveSeq tokens${seqFromOverride ? '（本 Agent 覆盖）' : '（模型默认）'}'
                : '未配置（运行时按 128000 兜底）',
            valueColor: effectiveSeq == null ? cs.error : null,
          ),
          row('模型默认上下文', maxSeqLen != null ? '$maxSeqLen tokens' : '未配置'),
          row('思考模型', thinking ? '是' : '否'),
          // 本 Agent 真正生效的「是否回传思考」：覆盖优先
          row(
            '回传思考',
            _thinkingOverride.isNotEmpty
                ? '${_thinkingOverride == 'true' ? '开启' : '关闭'}（本 Agent 覆盖）'
                : '${thinking ? '开启' : '关闭'}（模型默认）',
          ),
          row('支持视觉', ifVision ? '是' : '否'),
          row('思考强度', reasoningEffort.isEmpty ? '默认' : reasoningEffort),
          row(
            '最大输出',
            maxOutputTokens != null ? '$maxOutputTokens tokens' : '默认',
          ),
          row(
            '压缩阈值',
            compressThreshold != null
                ? '${(compressThreshold * 100).toStringAsFixed(0)}%'
                : '默认 80%',
          ),
          row('服务地址', baseUrl.isEmpty ? '—' : baseUrl),
        ],
      ),
    );
  }

  /// 加载失败视图（含重试）
  Widget _buildError() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.cloud_off_outlined,
              size: 40,
              color: Theme.of(context).colorScheme.outline,
            ),
            const SizedBox(height: 8),
            Text(
              '模型信息加载失败',
              style: TextStyle(
                fontSize: 13,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '$_loadError',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.outline,
              ),
            ),
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: () {
                setState(() {
                  _loading = true;
                  _loadError = null;
                });
                _load();
              },
              icon: const Icon(Icons.refresh, size: 16),
              label: const Text('重试', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
      ),
    );
  }
}
