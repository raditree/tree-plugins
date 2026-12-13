/// 工具描述三段式的**插件侧实现**（契约见 `docs/architecture.md` §8.2）。
///
/// 为什么不复用 `tree.agent` 的 `tool_doc.dart`：插件包刻意**零核心依赖**
/// （见 `pubspec.yaml` 与 `plugin_methods.dart` 的注释），`tree.agent` 也不发布成包。
/// 协议规定"插件声明的工具描述由插件自己保证格式"，所以这里是一份**独立实现**——
/// 但三段形态、`routes` 只收字段名的类型约束与 agent 侧逐字一致。
///
/// 用户 2026-12-12 定稿：每份工具描述固定三段——
///
/// ```
/// [域] 一句话功能综述（说清"这是什么 / 给谁用"，不写参数、不列字段）
///
/// 目的 → 字段组合
/// - <目的短语>：field_a + field_b          ← 要达成这个目的，这几个字段必须一起给
///
/// 特殊情况与技巧
/// - …
/// ```
///
/// **映射表写「目的 → 所需字段的组合」，不是参数取值枚举（`a=…`）**：
/// 模型决策的顺序是「我要干什么」→「哪些字段得一起给」。这一点由**类型**保证——
/// [ToolRoute] 的第二个参数是字段名列表，根本没有"值"的位置。
///
/// **体积不设上限**：省 token 靠不写废话，不靠字数硬顶。
library;

/// 一条映射：某个目的需要哪些字段一起给。
class ToolRoute {
  const ToolRoute(this.goal, this.fields);

  /// 目的短语（"要做成什么事"，不是参数名）。
  final String goal;

  /// 达成该目的必须一起给的**字段名**（与 schema 的键逐字一致）。
  final List<String> fields;

  String render() => '- $goal：${fields.join(' + ')}';
}

/// 三段式描述器（用 [toolDoc] 构造）。
class ToolDoc {
  const ToolDoc._({
    required this.domain,
    required this.summary,
    required this.routes,
    required this.tips,
  });

  final String domain;
  final String summary;
  final List<ToolRoute> routes;
  final List<String> tips;

  /// 拼成最终描述（三段，段间空行；空段整段省略）。
  String render() {
    final StringBuffer out = StringBuffer();
    final String head =
        domain.trim().isEmpty ? summary.trim() : '${domain.trim()} ${summary.trim()}';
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

  /// 结构自检（**不校验体积**）。返回错误清单，空 = 通过。
  ///
  /// [propertyKeys] 传该工具参数 schema 的 `properties` 键集合。
  List<String> check(Set<String> propertyKeys) {
    final List<String> errors = <String>[];
    if (summary.trim().isEmpty) errors.add('第一段（功能综述）为空');
    if (routes.isEmpty) errors.add('第二段（目的 → 字段组合）为空');
    if (tips.isEmpty) errors.add('第三段（特殊情况与技巧）为空');
    for (final ToolRoute route in routes) {
      if (route.goal.trim().isEmpty) errors.add('映射表有一条缺目的短语');
      if (route.fields.isEmpty) {
        errors.add('映射表「${route.goal}」没给字段（没信息量）');
      }
      for (final String field in route.fields) {
        if (!propertyKeys.contains(field)) {
          errors.add('映射表「${route.goal}」引用了 schema 里不存在的字段 `$field`'
              '（该工具实际字段：${propertyKeys.join(', ')}）');
        }
      }
    }
    return errors;
  }
}

/// 构造一份三段式描述。
ToolDoc toolDoc({
  String domain = '',
  required String summary,
  required List<ToolRoute> routes,
  required List<String> tips,
}) => ToolDoc._(domain: domain, summary: summary, routes: routes, tips: tips);

/// 从 `parameters` 里取 `properties` 的键集合（[ToolDoc.check] 的入参）。
Set<String> propertyKeysOf(Map<String, dynamic> parameters) {
  final Object? props = parameters['properties'];
  if (props is! Map) return const <String>{};
  return props.keys.map((Object? k) => '$k').toSet();
}
