import 'package:flutter/material.dart';

/// **模型的内置工具多选**（Responses 协议的 `tools[]` 声明）。
///
/// 为什么单独抽成一个 widget（而不是直接写进设置页的模型卡片）：设置页正由别人
/// 改动，接线只需要一行——把参数传进来、把 [onChanged] 接回模型的 `builtin_tools`
/// 字段即可：
///
/// ```dart
/// BuiltinToolsPicker(
///   value: model.builtinTools,
///   protocol: model.protocol,
///   onChanged: (List<String> tools) => patchModel(builtin_tools: tools),
/// )
/// ```
///
/// ## 三条口径（与后端 `normalizeBuiltinTools` 一一对应）
///
/// 1. **只列白名单**：[kBuiltinToolChoices] 就是 `llm_types.dart` 的
///    `kBuiltinToolTypes` 的界面副本。不在表里的类型**不出现**，用户因此没有
///    "填一个端点不认的名字、请求 400"这条路径。
/// 2. **chat 协议下禁用而不是隐藏**：走 chat/completions 时内置工具在服务端没有
///    对应形态，勾了也不会生效。禁用 + 一句说明，比"藏起来"更诚实（用户的配置
///    还在，改成 responses 就生效）。
/// 3. **纯受控组件**：自己不持有状态，`value` 变了就跟着变（设置页保存后回读一致）。
class BuiltinToolsPicker extends StatelessWidget {
  const BuiltinToolsPicker({
    super.key,
    required this.value,
    required this.onChanged,
    this.protocol = 'responses',
    this.enabled = true,
    this.dense = false,
  });

  /// 当前勾选的内置工具（`web_search` 这类**账单口径**的名字）。
  ///
  /// 传进来之前请先过白名单（后端 `normalizeBuiltinTools` 会做）：这里只负责展示，
  /// 不负责清洗；未知值会被忽略但仍然**不显示**（点不掉的东西不该出现）。
  final List<String> value;

  /// 勾选变化（**保持声明顺序**：勾选顺序 = 发给端点的顺序，便于对比日志）。
  final ValueChanged<List<String>> onChanged;

  /// 模型协议：只有 `responses` 才真的生效（其它值 ⇒ 禁用 + 说明）。
  final String protocol;

  /// 整体禁用（保存中 / 只读模式）。
  final bool enabled;

  /// 紧凑形态（塞在模型卡片的行内时用）。
  final bool dense;

  /// 协议是否支持内置工具。
  bool get _protocolSupported => protocol.trim() == 'responses';

  bool get _interactive => enabled && _protocolSupported;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final List<String> selected = <String>[
      for (final String tool in value)
        if (_known(tool)) tool,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Wrap(
          spacing: dense ? 4 : 8,
          runSpacing: dense ? 4 : 8,
          children: <Widget>[
            for (final BuiltinToolChoice choice in kBuiltinToolChoices)
              Tooltip(
                message: _tooltip(choice),
                waitDuration: const Duration(milliseconds: 500),
                child: FilterChip(
                  key: ValueKey<String>('builtin-tool-${choice.type}'),
                  label: Text(
                    choice.label,
                    style: TextStyle(fontSize: dense ? 11 : 12),
                  ),
                  selected: selected.contains(choice.type),
                  onSelected: _interactive
                      ? (bool on) => _toggle(choice.type, on)
                      : null,
                  visualDensity: dense ? VisualDensity.compact : null,
                  labelPadding: dense
                      ? const EdgeInsets.symmetric(horizontal: 2)
                      : null,
                ),
              ),
          ],
        ),
        if (!_protocolSupported)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(Icons.info_outline, size: 13, color: cs.tertiary),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '当前协议是 ${protocol.isEmpty ? 'openai' : protocol}：'
                    '内置工具只在 responses 协议下生效，勾了也不会被使用。'
                    '要用它们请先把该模型的协议改成 responses。',
                    key: const ValueKey<String>('builtin-tools-protocol-hint'),
                    style: TextStyle(
                      fontSize: 10.5,
                      height: 1.35,
                      color: cs.tertiary,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// 勾 / 取消（保持勾选顺序，取消时从原位置移除）。
  void _toggle(String type, bool on) {
    final List<String> next = <String>[
      for (final String tool in value)
        if (_known(tool)) tool,
    ];
    if (on) {
      if (!next.contains(type)) next.add(type);
    } else {
      next.remove(type);
    }
    onChanged(next);
  }

  static bool _known(String tool) =>
      kBuiltinToolChoices.any((BuiltinToolChoice c) => c.type == tool);

  static String _tooltip(BuiltinToolChoice choice) =>
      '${choice.description}\n（协议字段：{"type": "${choice.type}"}）';
}

/// 一个可选的内置工具（**界面侧的副本**，与后端 `kBuiltinToolTypes` 对齐）。
class BuiltinToolChoice {
  const BuiltinToolChoice({
    required this.type,
    required this.label,
    required this.description,
  });

  /// 线协议里的 `tools[].type`（也是存进 `builtin_tools` 的值）。
  final String type;

  /// 界面上的短名。
  final String label;

  /// 一句话说明（tooltip 用）。
  final String description;
}

/// 可选的内置工具全集（顺序 = 界面顺序 = 建议的声明顺序）。
///
/// **与 `plugins/tree.agent/lib/src/llm/llm_types.dart` 的 `kBuiltinToolTypes`
/// 必须一致**：那边加一个、这边也要加一个（两侧各有测试钉住自己的表，跨仓一致性
/// 靠这条注释 + 上线前的联调核对）。`computer` 一期**不做**（需要动作回放 / 审批，
/// B3），所以这里也不出现。
const List<BuiltinToolChoice> kBuiltinToolChoices = <BuiltinToolChoice>[
  BuiltinToolChoice(
    type: 'web_search',
    label: '联网搜索',
    description: '由端点在服务端检索网页，并把出处以可点引用返回（按检索次数计费）',
  ),
  BuiltinToolChoice(
    type: 'file_search',
    label: '文件检索',
    description: '在端点侧托管的向量库（vector store）里检索（按调用次数计费）',
  ),
  BuiltinToolChoice(
    type: 'code_interpreter',
    label: '代码解释器',
    description: '端点在沙箱里执行 Python 并返回结果（按容器会话时长计费）',
  ),
  BuiltinToolChoice(
    type: 'image_generation',
    label: '图像生成',
    description: '端点直接生成图像并随响应返回',
  ),
  BuiltinToolChoice(
    type: 'mcp',
    label: 'MCP 工具',
    description: '端点连接的 MCP 服务；需要人工批准的那类调用本版本不会执行',
  ),
];
