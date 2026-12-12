import 'dart:convert';

import 'package:test/test.dart';
import 'package:tree_agent_loop/src/memory/memory_tool.dart';
import 'package:tree_agent_loop/src/tool/spec_tool.dart';
import 'package:tree_agent_loop/src/tool/station_tool_runner.dart';
import 'package:tree_agent_loop/src/tool/tool_runner.dart';

/// 内置工具表的**体积门禁**（用户 2026-12-12：第一刀——只压描述、不改行为）。
///
/// 为什么要有它：工具表**每轮随请求重新下发**（不进消息前缀缓存，见
/// `docs/architecture.md` §4）⇒ 描述每长 1 字，工具循环的**每一跳**都多烧一次
/// token。一次 10 跳的活，工具表就被发 10 遍。
///
/// 这一刀只做两件事：
/// 1. 删 `terminal.timeout`（模型填了也到不了执行器——`_terminal` 只下发
///    `timeout_seconds` / `hook` / `hook_action` / `task_id` / `output_file`）；
/// 2. 压 `terminal` / `spec` / `memory` 三个大户的描述文字（行为一条不改）。
///
/// 门禁口径（超了就红，防止以后又长回去）：
/// - 单个工具（描述 + 参数 JSON）≤ [kMaxToolChars]；
/// - **例外**：`memory` 单独给 [kMaxMemoryChars]——它 19 个字段的 JSON 结构开销
///   本身就约 1100 字符（键名 + `{"type":"array","items":{…}}` 这类骨架），
///   想再压只能删字段，那是"第二刀（动结构）"，用户 2026-12-12 明确只做第一刀；
/// - 内置工具表（不过滤白名单时的全量）≤ [kMaxBuiltinTableChars]。
///
/// 阈值取"第一刀之后的水位 + 少量余量"，不是拍脑袋的理想值：门禁的作用是
/// **挡住回涨**，不是逼着把每个工具压到某个理论下限。
const int kMaxToolChars = 1000;
const int kMaxMemoryChars = 1600;
const int kMaxBuiltinTableChars = 5300;

/// 参数 schema 里所有 `description` 的字符数（拆"文字"与"结构"两笔账用）。
int schemaDescriptionChars(Object? node) {
  if (node is Map) {
    int sum = 0;
    node.forEach((Object? key, Object? value) {
      if (key == 'description' && value is String) {
        sum += value.length;
      } else {
        sum += schemaDescriptionChars(value);
      }
    });
    return sum;
  }
  if (node is List) {
    return node.fold<int>(0, (int a, Object? v) => a + schemaDescriptionChars(v));
  }
  return 0;
}

/// 一个工具的"每轮成本"= 工具描述 + 参数 JSON 的字符数。
int toolChars(ToolSpec spec) =>
    spec.description.length + jsonEncode(spec.parameters).length;

void main() {
  StationToolRunner runner() => StationToolRunner(
        client: (
          String command,
          Map<String, dynamic> arguments,
          Map<String, dynamic> scope,
        ) async =>
            <String, dynamic>{},
        scopeFor: (String agentId, String sessionId) => <String, dynamic>{},
        // 四个可选工具都接线，才能量到"全量工具表"（未接线时它们不进表）。
        specRunner: (ToolInvocation invocation) async => const ToolOutcome(''),
        memoryRunner: (ToolInvocation invocation) async =>
            const ToolOutcome(''),
        handoverRunner: (ToolInvocation invocation) async =>
            const ToolOutcome(''),
        toolRunsRunner: (ToolInvocation invocation) async =>
            const ToolOutcome(''),
      );

  group('体积门禁', () {
    test('单个内置工具 ≤ $kMaxToolChars 字符（memory 见下条）', () {
      final List<ToolSpec> specs = runner().specsFor(
        agentId: 'agt',
        sessionId: 'session_default',
      );
      expect(specs, isNotEmpty);
      for (final ToolSpec spec in specs) {
        if (spec.name == 'memory') continue; // 单独一条：19 字段的结构开销不同量级
        final int chars = toolChars(spec);
        expect(
          chars,
          lessThanOrEqualTo(kMaxToolChars),
          reason: '工具 `${spec.name}` 每轮成本 $chars 字符，超过上限 '
              '$kMaxToolChars（工具表每跳重发一次，见 docs/architecture.md §4）',
        );
      }
    });

    test('memory ≤ $kMaxMemoryChars 字符（结构开销约 1100，再压要删字段）', () {
      final ToolSpec memory = runner()
          .specsFor(agentId: 'agt', sessionId: 'session_default')
          .firstWhere((ToolSpec s) => s.name == 'memory');
      final int chars = toolChars(memory);
      expect(
        chars,
        lessThanOrEqualTo(kMaxMemoryChars),
        reason: 'memory 每轮成本 $chars 字符；它的 19 个字段是能力（不是冗余），'
            '要再降只能删字段——那是"第二刀（动结构）"，需另行拍板',
      );
    });

    test('内置工具表全量 ≤ $kMaxBuiltinTableChars 字符', () {
      final List<ToolSpec> specs = runner().specsFor(
        agentId: 'agt',
        sessionId: 'session_default',
      );
      final int total =
          specs.fold<int>(0, (int a, ToolSpec s) => a + toolChars(s));
      expect(
        total,
        lessThanOrEqualTo(kMaxBuiltinTableChars),
        reason: '内置工具表全量 $total 字符（10 个工具），超过上限 '
            '$kMaxBuiltinTableChars——新增字段前先想清楚它是否改变调用决策',
      );
    });
  });

  group('第一刀：删死字段与压描述（行为不变）', () {
    test('terminal 不再声明 timeout（模型填了也到不了执行器）', () {
      final ToolSpec terminal = runner().specsFor(
        agentId: 'agt',
        sessionId: 'session_default',
      ).firstWhere((ToolSpec s) => s.name == 'terminal');
      final Map<String, dynamic> properties =
          (terminal.parameters['properties'] as Map).cast<String, dynamic>();
      expect(
        properties.containsKey('timeout'),
        isFalse,
        reason: '`_terminal` 只下发 timeout_seconds / hook / hook_action / '
            'task_id / output_file；声明一个填了没用的字段只会白烧 token',
      );
      expect(properties.containsKey('timeout_seconds'), isTrue);
      expect(terminal.parameters['required'], containsAll(<String>[
        'purpose',
        'command',
      ]));
    });

    test('terminal 描述仍写明三条会改变调用决策的约束', () {
      final ToolSpec terminal = runner().specsFor(
        agentId: 'agt',
        sessionId: 'session_default',
      ).firstWhere((ToolSpec s) => s.name == 'terminal');
      // 压文字不等于删约束：这三条必须还在。
      expect(terminal.description, contains('purpose'));
      expect(terminal.description, contains('hook'));
      expect(terminal.description, contains('插入点'));
      // 事故叙事与平台回退链是纯冗余（不改变任何一次调用）。
      expect(terminal.description, isNot(contains('2026-11-29')));
      expect(terminal.description, isNot(contains('Windows PowerShell')));
    });

    test('spec / memory 的动作词表完整（压的是描述，不是能力）', () {
      final ToolSpec spec = SpecTool.spec();
      expect(
        ((spec.parameters['properties'] as Map)['action'] as Map)['enum'],
        SpecTool.actions,
      );
      final ToolSpec memory = memoryToolSpec();
      final List<dynamic> memoryActions =
          ((memory.parameters['properties'] as Map)['action']
              as Map)['enum'] as List<dynamic>;
      expect(memoryActions, containsAll(<String>[
        'in',
        'recall',
        'update',
        'merge',
        'merge_show',
        'forget',
        'archive',
        'restore',
        'overview',
      ]));
    });

    test('spec / memory 的字段一个没少（只删了字段描述）', () {
      final ToolSpec spec = SpecTool.spec();
      final Map<String, dynamic> specProps =
          (spec.parameters['properties'] as Map).cast<String, dynamic>();
      expect(specProps.keys, containsAll(<String>[
        'action',
        'spec_id',
        'spec_ids',
        'title',
        'task_type',
        'description',
        'classification',
        'risk',
        'when',
        'workflow',
        'rules',
        'notes',
      ]));
      final ToolSpec memory = memoryToolSpec();
      final Map<String, dynamic> memoryProps =
          (memory.parameters['properties'] as Map).cast<String, dynamic>();
      expect(memoryProps.length, 19, reason: '19 个字段全部保留');
      // 最容易被用错的那两条必须还带说明。
      expect(
        (memoryProps['content'] as Map)['description'],
        contains('merge'),
      );
      expect((memoryProps['ids'] as Map)['description'], contains('merge'));
    });
  });
}
