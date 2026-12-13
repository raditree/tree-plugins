import 'dart:convert';

import 'package:test/test.dart';
import 'package:tree_agent_loop/src/memory/memory_tool.dart';
import 'package:tree_agent_loop/src/tool/spec_tool.dart';
import 'package:tree_agent_loop/src/tool/station_tool_runner.dart';
import 'package:tree_agent_loop/src/tool/tool_doc.dart';
import 'package:tree_agent_loop/src/tool/tool_runner.dart';

/// 内置工具描述的**三段式结构门禁** + 第一刀遗留的能力门禁。
///
/// 口径（用户 2026-12-12 定稿，见 `docs/architecture.md` §8.2）：
/// - **不限体积**：省 token 靠"不写废话"，不靠字数硬顶。原先的三条体积上限
///   （单工具 ≤1000 / memory ≤1600 / 全表 ≤5300）已按拍板**删掉**——
///   它们会逼着删掉真正影响调用决策的约束。
/// - 断言的是**结构**：三段齐全、映射表给的是"目的 → 字段组合"（不是 `a=…`
///   参数取值枚举）、引用的字段名都在 schema 里、综述里不写字段名。
///
/// 第二件事是**能力回归**：第一刀删的是文字，不是能力——`terminal.timeout`
/// 那个死字段不许回来、`terminal` 三条改变调用决策的约束要还在、`spec`/`memory`
/// 的动作词表与字段一个不能少。
///
/// 背景：工具表**每轮随请求重新下发**（不进消息前缀缓存，见 `docs/architecture.md` §4）
/// ⇒ 描述里每个字都是每跳的固定成本。第一刀删死字段与冗余叙事赚了 -15.6%，
/// 这个方向继续做，但**不设天花板**。
///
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
///
/// 现在**不再拿来断言上限**，只用来在失败时打印出真实读数（定位"哪个工具又长回去了"）。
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

  group('三段式结构门禁（docs/architecture.md §8.2）', () {
    // 口径（用户 2026-12-12 定稿）：**不限体积**；靠"不写废话"省 token，不靠字数硬顶。
    // 所以这里断言的全是"结构对不对"，一条体积上限都没有。
    List<ToolSpec> allSpecs() =>
        runner().specsFor(agentId: 'agt', sessionId: 'session_default');

    test('每个内置工具的描述都有三段（综述 / 目的 → 字段组合 / 特殊情况）', () {
      for (final ToolSpec spec in allSpecs()) {
        expect(spec.description, contains('目的 → 字段组合'),
            reason: '`${spec.name}` 缺第二段（映射表）');
        expect(spec.description, contains('特殊情况与技巧'),
            reason: '`${spec.name}` 缺第三段（特殊情况与技巧）');
        // 三段之间空行分隔：没有空行就不是三段式，是挤成一段。
        expect(spec.description, contains('\n\n目的 → 字段组合'),
            reason: '`${spec.name}` 第二段前没有空行');
        expect(spec.description, contains('\n\n特殊情况与技巧'),
            reason: '`${spec.name}` 第三段前没有空行');
      }
    });

    test('映射表每行给的是**字段组合**，不是参数取值枚举', () {
      // 契约的核心：`- <目的>：field_a + field_b`。退化的写法是把它写成**字段赋值**：
      // `- 写入：action=in, content=…`（先说参数名，再说能填什么）。
      // 所以判据是"冒号后那段里有没有 `<字段名> = <值>` 这种赋值形态"，
      // 而不是见 `=` 就红——目的短语里解释 `level` 含义（`L0 = 用户明确要求`）
      // 是说明，不是取值枚举。
      final RegExp route = RegExp(r'^- .+：.+$');
      final RegExp fieldAssignment =
          RegExp(r'[A-Za-z_][A-Za-z0-9_]*\s*=`?[^`\s]');
      for (final ToolSpec spec in allSpecs()) {
        final List<String> lines = _routeLines(spec.description);
        expect(lines, isNotEmpty, reason: '`${spec.name}` 映射表一条都没有');
        for (final String line in lines) {
          expect(route.hasMatch(line), isTrue,
              reason: '`${spec.name}` 映射表行不是「- 目的：字段」形态：$line');
          final String tail = line.substring(line.indexOf('：') + 1);
          expect(fieldAssignment.hasMatch(tail), isFalse,
              reason: '`${spec.name}` 的映射表写成字段赋值（取值枚举）了，'
                  '契约要求「目的 → 所需字段的组合」：$line');
        }
      }
    });

    test('映射表只出现字段名（冒号后那段按 ` + ` 切开，每段都是一个裸字段名）', () {
      // 比上一条更硬的形态约束：冒号后的每段必须是**纯标识符**。
      // 一旦有人写 `action=in` / `[action]` / `action（必填）`，这条当场红。
      final RegExp bareField = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
      for (final ToolSpec spec in allSpecs()) {
        for (final String line in _routeLines(spec.description)) {
          final String tail = line.substring(line.indexOf('：') + 1);
          for (final String raw in tail.split('+')) {
            final String field = raw.trim();
            expect(bareField.hasMatch(field), isTrue,
                reason: '`${spec.name}` 映射表里 `$field` 不是裸字段名'
                    '（只写字段名，值的说明归第三段）：$line');
          }
        }
      }
    });

    test('映射表引用的字段名都在该工具 schema 里（写了不存在的键 = 模型照着填会报错）', () {
      for (final ToolSpec spec in allSpecs()) {
        final Set<String> keys = propertyKeysOf(spec.parameters);
        for (final String line in _routeLines(spec.description)) {
          final String tail = line.substring(line.indexOf('：') + 1);
          for (final String raw in tail.split('+')) {
            final String field = raw.trim();
            if (field.isEmpty) continue;
            expect(keys, contains(field),
                reason: '`${spec.name}` 的描述引用了 schema 里没有的字段 `$field`'
                    '（实际字段：${keys.join(', ')}）');
          }
        }
      }
    });

    test('综述里不出现字段名（字段归第二段写）', () {
      for (final ToolSpec spec in allSpecs()) {
        final String summary = _summaryOf(spec.description);
        for (final String key in propertyKeysOf(spec.parameters)) {
          expect(
            RegExp(r'(^|[^A-Za-z0-9_])' + RegExp.escape(key) + r'([^A-Za-z0-9_]|$)')
                .hasMatch(summary),
            isFalse,
            reason: '`${spec.name}` 的第一段里出现了字段名 `$key`：'
                '"这是什么/给谁用"不该写参数',
          );
        }
      }
    });

    test('toolDoc().check() 对真实工具全部通过（helper 与用例同一口径）', () {
      // 这条防的是 helper 自己漂：`check()` 说没问题、上面的用例说有问题，两者矛盾。
      // 字段名要拿该工具**真实**的 schema 键去校验（这正是 check 的第 3 条检查）。
      for (final ToolSpec spec in allSpecs()) {
        final List<String> errors =
            _docOf(spec.description).check(propertyKeysOf(spec.parameters));
        expect(errors, isEmpty, reason: '`${spec.name}`：${errors.join('；')}');
      }
    });

    test('check() 会抓住四类问题（否则它只是个摆设）', () {
      final ToolDoc bad = toolDoc(
        summary: '读文件（path 要填）', // ← 综述里写了字段名
        routes: const <ToolRoute>[
          ToolRoute('', <String>['path']), // ← 缺目的
          ToolRoute('只给字段名就够了', <String>['nope']), // ← schema 里没有 nope
        ],
        tips: const <String>[], // ← 第三段为空
      );
      final List<String> errors = bad.check(<String>{'path'});
      expect(errors.any((String e) => e.contains('功能综述）为空')), isFalse);
      expect(errors.any((String e) => e.contains('缺目的短语')), isTrue);
      expect(errors.any((String e) => e.contains('schema 里不存在')), isTrue);
      expect(errors.any((String e) => e.contains('第三段')), isTrue);
      expect(errors.any((String e) => e.contains('综述）里出现了字段名')), isTrue);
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

/// 取映射表各行（`- ` 开头，且在第一段与第三段之间）。
List<String> _routeLines(String description) {
  final int start = description.indexOf('目的 → 字段组合');
  if (start < 0) return const <String>[];
  final int end = description.indexOf('特殊情况与技巧');
  final String block =
      description.substring(start, end < 0 ? description.length : end);
  return block
      .split('\n')
      .where((String l) => l.trimLeft().startsWith('- '))
      .map((String l) => l.trim())
      .toList();
}

/// 取第一段（综述，含域前缀）。
String _summaryOf(String description) {
  final int end = description.indexOf('目的 → 字段组合');
  return (end < 0 ? description : description.substring(0, end)).trim();
}

/// 把真实描述反解回 `ToolDoc`（供 `check()` 校验；字段名由调用方另传）。
///
/// 为什么能反解：三段式的行形态是固定的（`- 目的：field_a + field_b`）。
/// 拆不出来就以一条"缺「：」"的形式留在 routes 里，`check()` 会把它报出来。
ToolDoc _docOf(String description) {
  final String summary = _summaryOf(description);
  final int tipsAt = description.indexOf('特殊情况与技巧');
  final List<ToolRoute> routes = <ToolRoute>[];
  for (final String line in _routeLines(description)) {
    final int colon = line.indexOf('：');
    if (colon < 0) {
      // 拆不出「目的：字段」形态 ⇒ 把原始行整体塞进目的位，`check()` 会报缺字段。
      routes.add(ToolRoute(line, const <String>[]));
      continue;
    }
    final String goal = line.substring(2, colon).trim();
    final List<String> fields = line
        .substring(colon + 1)
        .split('+')
        .map((String f) => f.trim())
        .where((String f) => f.isNotEmpty)
        .toList();
    routes.add(ToolRoute(goal, fields));
  }
  final List<String> tips = tipsAt < 0
      ? const <String>[]
      : description
          .substring(tipsAt)
          .split('\n')
          .where((String l) => l.trimLeft().startsWith('- '))
          .map((String l) => l.trim().substring(2).trim())
          .toList();
  // 域前缀（`[域] `）从综述里剥掉，交给 domain 参数（否则综述里会带 `[` 干扰校验）。
  String domain = '';
  String pure = summary;
  if (summary.startsWith('[')) {
    final int close = summary.indexOf(']');
    if (close > 0) {
      domain = summary.substring(0, close + 1);
      pure = summary.substring(close + 1).trim();
    }
  }
  return toolDoc(
    domain: domain,
    summary: pure,
    routes: routes,
    tips: tips,
  );
}
