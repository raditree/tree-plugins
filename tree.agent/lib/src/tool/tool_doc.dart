/// **工具描述三段式**的唯一实现（契约见 `docs/architecture.md` §8.2）。
///
/// 用户 2026-12-12 定稿：每份 `ToolSpec.description` 固定三段——
///
/// ```
/// [域] 一句话功能综述（说清"这是什么 / 给谁用"，不写参数、不列字段）
///
/// 目的 → 字段组合
/// - <目的短语>：field_a + field_b          ← 要达成这个目的，这几个字段必须一起给
/// - <目的短语>：field_c
///
/// 特殊情况与技巧
/// - …
/// ```
///
/// 三条硬口径里最要紧的是**映射表形态**：写「目的 → 所需字段的组合」，不是参数取值枚举
/// （`a=…`）。为什么：模型决策的顺序是「我要干什么」→「哪些字段得一起给」；把"要不要给"
/// 与"能填什么"混成取值枚举，模型得自己反推组合，反而容易漏字段。
///
/// 这一点由**类型**保证，而不是靠自觉：[toolDoc] 的 `routes` 只收 `(目的, [字段名…])`，
/// 参数里根本没有"值"的位置——想写 `a=…` 都写不出来。这是刻意的：契约一旦能靠自觉绕开，
/// 迟早会被绕开（第一次瘦身时就是这么漂掉的）。
///
/// **体积不设上限**（用户定稿）：省 token 靠不写废话，不靠字数硬顶。见 [check] 的注释。
library;

/// 一条映射：某个目的需要哪些字段一起给。
class ToolRoute {
  const ToolRoute(this.goal, this.fields);

  /// 目的短语（"要做成什么事"，不是参数名）。
  final String goal;

  /// 达成该目的必须一起给的**字段名**（与 `parameters.properties` 的键逐字一致）。
  final List<String> fields;

  /// 渲染成 `- <目的>：field_a + field_b`。
  String render() => '- $goal：${fields.join(' + ')}';
}

/// 三段式描述器。用 [toolDoc] 构造，不要直接 `new`（保持唯一入口）。
class ToolDoc {
  const ToolDoc._({
    required this.domain,
    required this.summary,
    required this.routes,
    required this.tips,
  });

  /// 域标签（如 `[团队协作-通信域]`）；空串表示不带域前缀。
  final String domain;

  /// 一句话功能综述（"这是什么 / 给谁用"）。
  final String summary;

  /// 目的 → 字段组合。
  final List<ToolRoute> routes;

  /// 特殊情况与技巧（只写"不做就会踩坑"的）。
  final List<String> tips;

  /// 拼成最终描述（三段，段间空行分隔；空段整段省略）。
  String render() {
    final StringBuffer out = StringBuffer();
    final String head = domain.trim().isEmpty
        ? summary.trim()
        : '${domain.trim()} ${summary.trim()}';
    out.write(head);
    if (routes.isNotEmpty) {
      out.write('\n\n目的 → 字段组合');
      for (final ToolRoute route in routes) {
        out.write('\n${route.render()}');
      }
    }
    if (tips.isNotEmpty) {
      out.write('\n\n特殊情况与技巧');
      for (final String tip in tips) {
        out.write('\n- ${tip.trim()}');
      }
    }
    return out.toString();
  }

  /// 结构自检（**不校验体积**——契约明确"不限体积"）。
  ///
  /// 返回错误清单（空 = 通过）。刻意返回列表而不是抛异常：测试要把所有问题一次打印出来，
  /// 抛异常只能看到第一条。
  ///
  /// 检查四件事：
  /// 1. 三段齐全（综述非空、映射表非空、tips 非空）；
  /// 2. 映射表每条的 `fields` 非空（"某目的：什么都不用给"是没信息量的条目）；
  /// 3. 每个字段名都在 [propertyKeys] 里（描述写的键 schema 里没有 ⇒ 模型照着填会报错）；
  /// 4. 综述里不出现字段名（那是第二段的事；综述写参数就是三段式退化成一段的起点）。
  ///
  /// [propertyKeys] 传该工具 `parameters.properties` 的键集合。
  List<String> check(Set<String> propertyKeys) {
    final List<String> errors = <String>[];
    if (summary.trim().isEmpty) {
      errors.add('第一段（功能综述）为空');
    }
    if (routes.isEmpty) {
      errors.add('第二段（目的 → 字段组合）为空');
    }
    if (tips.isEmpty) {
      errors.add('第三段（特殊情况与技巧）为空');
    }
    for (final ToolRoute route in routes) {
      if (route.goal.trim().isEmpty) {
        errors.add('映射表有一条缺目的短语');
      }
      if (route.fields.isEmpty) {
        errors.add('映射表「${route.goal}」没给字段（没信息量）');
      }
      for (final String field in route.fields) {
        if (!propertyKeys.contains(field)) {
          errors.add(
            '映射表「${route.goal}」引用了 schema 里不存在的字段 `$field`'
            '（该工具实际字段：${propertyKeys.join(', ')}）',
          );
        }
      }
    }
    for (final String field in propertyKeys) {
      if (RegExp(r'(^|[^A-Za-z0-9_])' + RegExp.escape(field) + r'([^A-Za-z0-9_]|$)')
          .hasMatch(summary)) {
        errors.add('第一段（综述）里出现了字段名 `$field`：字段归第二段写');
      }
    }
    return errors;
  }
}

/// 构造一份三段式描述。参数名与契约三段一一对应。
///
/// ```dart
/// static final String description = toolDoc(
///   domain: '[文件]',
///   summary: '读取工作空间内的文本文件。',
///   routes: const <ToolRoute>[
///     ToolRoute('读整个文件', <String>['path']),
///     ToolRoute('只读其中一段', <String>['path', 'start_line', 'line_count']),
///   ],
///   tips: const <String>['二进制文件不返回内容。'],
/// ).render();
/// ```
ToolDoc toolDoc({
  String domain = '',
  required String summary,
  required List<ToolRoute> routes,
  required List<String> tips,
}) => ToolDoc._(domain: domain, summary: summary, routes: routes, tips: tips);

/// 从 `parameters` 里取 `properties` 的键集合（[ToolDoc.check] 的入参）。
///
/// 单独给个 helper 是为了调用点短：`doc.check(propertyKeysOf(spec.parameters))`。
Set<String> propertyKeysOf(Map<String, dynamic> parameters) {
  final Object? props = parameters['properties'];
  if (props is! Map) return const <String>{};
  return props.keys.map((Object? k) => '$k').toSet();
}
