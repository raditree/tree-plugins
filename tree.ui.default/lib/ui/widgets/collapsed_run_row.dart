import 'package:flutter/material.dart';

import '../app_radius.dart';

/// 折叠组的一行控制条（RENDER M1：纯文本口径）。
///
/// 文案（用户 2026-11-26 定稿）：`运行命令×12 · 编辑×8 · 读取×3 · 思考×13 >`
/// - 工具类别沿用 [toolLabel] 的中文短名，按条数降序保留前 4 类，其余合并成 `等×k`；
/// - **思考不参与类别归并**，固定以 `思考×n` 追加在末尾（R-D5）；
/// - 行尾 `>` = 可点开、`V` = 已展开（M2 起展开后组员按 `│` 缩进摊在下面）。
///
/// 不画底色块、不画边框：悬停用一行 `hoverColor` 提示"这里可以点"。
/// 计数由渲染层对 run 内显示行现算（`tool_name` 本来就在显示数据里），零后端成本。
class CollapsedRunRow extends StatelessWidget {
  const CollapsedRunRow({
    super.key,
    required this.toolCount,
    required this.thinkingCount,
    required this.toolCountsByLabel,
    required this.expanded,
    required this.onTap,
  });

  /// 组内已完成工具条数
  final int toolCount;

  /// 组内思考段条数（只计数、不分型）
  final int thinkingCount;

  /// 按 `toolLabel` 分类的工具计数（渲染层现算）
  final Map<String, int> toolCountsByLabel;

  /// 当前组是否处于展开态（决定行尾是 `V` 还是 `>`）
  final bool expanded;

  final VoidCallback onTap;

  /// 类型简述：按条数降序保留前 4 类，其余并入「等×k」。
  String get _typeSummary {
    if (toolCountsByLabel.isEmpty) return '';
    final List<MapEntry<String, int>> entries =
        toolCountsByLabel.entries.toList()
          ..sort((MapEntry<String, int> a, MapEntry<String, int> b) {
            final int byCount = b.value.compareTo(a.value);
            return byCount != 0 ? byCount : a.key.compareTo(b.key);
          });
    const int keep = 4;
    final List<String> parts = <String>[
      for (final MapEntry<String, int> e in entries.take(keep))
        '${e.key}×${e.value}',
    ];
    if (entries.length > keep) {
      final int rest = entries
          .skip(keep)
          .fold<int>(0, (int s, MapEntry<String, int> e) => s + e.value);
      parts.add('等×$rest');
    }
    return parts.join(' · ');
  }

  /// 控制条正文（不含行尾标记）。
  String get _text {
    final String tools = _typeSummary;
    final List<String> parts = <String>[
      if (tools.isNotEmpty) tools,
      if (thinkingCount > 0) '思考×$thinkingCount',
    ];
    return parts.join(' · ');
  }

  /// 行尾标记：`>` 可展开 / `V` 已展开。
  String get _marker => expanded ? 'V' : '>';

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        hoverColor: cs.primary.withValues(alpha: 0.07),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  _text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                _marker,
                key: const ValueKey<String>('collapsed-run-marker'),
                style: TextStyle(
                  fontSize: 12,
                  height: 1.1,
                  fontWeight: FontWeight.w600,
                  color: expanded ? cs.primary : cs.outline,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
