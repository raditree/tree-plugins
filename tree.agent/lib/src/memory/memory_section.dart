/// 系统提示词的「记忆」注入段（AGENT-MEM M4 / D1 / D9）。
///
/// 口径（D1：只在快照重建时注入，异步更新不触发重建）：
/// - **L0**：score > `l0Threshold`（0.6）的全量注入，受 `l0BudgetTokens`（4k）预算；
///   超预算按 score 从低到高裁掉（裁掉的仍可 `memory.recall` 召回）。
/// - **L1**：按 score 取 TOP `topNL1`（默认 10）。
/// - **L2**：按 score 取 TOP `topNL2`（默认 10）。
/// - 每段为空则不出现；整段为空返回空串（不注入空标题）。
/// - 每条行首带记忆 id：模型 `forget` / `archive` / `restore` 的 id 从这里取。
/// - token 估算走 `util/tokens.dart` 的统一口径（D9）。
///
/// 纯函数 + 注入时钟：可用假数据单测，不触网/不依赖真实时间。
library;

import '../util/tokens.dart';
import 'memory_config.dart';
import 'memory_record.dart';

/// 生成记忆注入段。`tokenScale` 用于按模型口径折算 L0 预算。
String buildMemorySection({
  required List<MemoryRecord> records,
  required MemoryConfig config,
  required double tokenScale,
  DateTime? now,
  int Function()? clock,
}) {
  final List<MemoryRecord> active = records
      .where((MemoryRecord r) => r.status == MemoryStatus.active)
      .toList(growable: false);
  if (active.isEmpty) return '';

  double scoreOf(MemoryRecord r) => r.score(config, now: now, clock: clock);

  final List<MemoryRecord> l0 = active
      .where((MemoryRecord r) => r.level == MemoryLevel.l0 && scoreOf(r) > config.l0Threshold)
      .toList()
    ..sort((MemoryRecord a, MemoryRecord b) => scoreOf(b).compareTo(scoreOf(a)));
  final List<MemoryRecord> l1 = _topN(
    active.where((MemoryRecord r) => r.level == MemoryLevel.l1).toList(),
    config.topNL1,
    scoreOf,
  );
  final List<MemoryRecord> l2 = _topN(
    active.where((MemoryRecord r) => r.level == MemoryLevel.l2).toList(),
    config.topNL2,
    scoreOf,
  );

  // L0 预算裁剪（按 score 从低到高丢）。
  final List<MemoryRecord> l0Budgeted = _applyBudget(l0, config.l0BudgetTokens, tokenScale, scoreOf);

  final StringBuffer out = StringBuffer();
  void addSection(String title, List<MemoryRecord> list) {
    if (list.isEmpty) return;
    out.writeln('### $title');
    for (final MemoryRecord r in list) {
      out.writeln('- ${_oneLine(r)}');
    }
    out.writeln();
  }

  addSection('长期记忆（L0，显式）', l0Budgeted);
  addSection('共享记忆（L1，跨会话复用）', l1);
  addSection('会话记忆（L2）', l2);

  final String body = out.toString().trimRight();
  if (body.isEmpty) return '';
  return '\n\n## 记忆（本次快照，按 score 排序）\n\n$body';
}

/// 按 score 取 TOP N（已排序）。
List<MemoryRecord> _topN(
  List<MemoryRecord> list,
  int n,
  double Function(MemoryRecord) scoreOf,
) {
  if (list.isEmpty || n <= 0) return const <MemoryRecord>[];
  final List<MemoryRecord> sorted = list
    ..sort((MemoryRecord a, MemoryRecord b) => scoreOf(b).compareTo(scoreOf(a)));
  return sorted.take(n).toList(growable: false);
}

/// L0 预算裁剪：从最低分开始丢，直到估算 token ≤ 预算。
List<MemoryRecord> _applyBudget(
  List<MemoryRecord> sortedDesc,
  int budgetTokens,
  double tokenScale,
  double Function(MemoryRecord) scoreOf,
) {
  if (sortedDesc.isEmpty || budgetTokens <= 0) return const <MemoryRecord>[];
  // 从最低分（末尾）往回收，直到总 token 落进预算。
  final List<MemoryRecord> kept = List<MemoryRecord>.from(sortedDesc);
  int total = 0;
  for (final MemoryRecord r in kept) {
    total += estimateTokens(_oneLine(r), scale: tokenScale);
  }
  while (kept.length > 1 && total > budgetTokens) {
    final MemoryRecord dropped = kept.removeLast(); // 最低分
    total -= estimateTokens(_oneLine(dropped), scale: tokenScale);
  }
  return List<MemoryRecord>.unmodifiable(kept);
}

/// 已知的章节标题（按拼接顺序）——用于从钉住的完整提示词反推各段。
///
/// 与 `workspace_prompt.systemPromptWithWorkspace` 的章节顺序一致（基础段 +
/// 工作空间软约束 + Spec 索引 + 已选 Spec 全文 + 记忆段）。**只用于展示**，
/// 不参与拼装（拼装是 provider 的事）。
const List<String> kPromptSectionTitles = <String>[
  '## 工作空间（软约束）',
  '## Spec 索引（任务型规范）',
  '## 已选 Spec 全文（本会话挂的 hook）',
  '## 记忆（本次快照，按 score 排序）',
];

/// 记忆段的章节标题（单点引用：注入与查看器比对都从这里取）。
const String kMemorySectionTitle = '## 记忆（本次快照，按 score 排序）';

/// 章节标题 → 来源标签（§7.2 的 `sections[].source`，只用于展示）。
const Map<String, String> kPromptSectionSources = <String, String>{
  '## 工作空间（软约束）': '工作空间段',
  '## Spec 索引（任务型规范）': 'Spec 索引',
  '## 已选 Spec 全文（本会话挂的 hook）': '已选 Spec 全文',
  kMemorySectionTitle: '记忆（L0/L1/L2）',
};

/// 把钉住的完整系统提示词按已知章节标题切成 `[{name, chars}]`。
///
/// 第一个章节之前的文本归为「agent 提示词源（基础 + 自身）」——那是用户在 UI
/// 里能编辑的部分。找不到任何章节 ⇒ 整段都算提示词源。
List<Map<String, dynamic>> splitPromptSections(String prompt) {
  final List<Map<String, dynamic>> sections = <Map<String, dynamic>>[];
  final List<int> starts = <int>[];
  final List<String> names = <String>[];
  for (final String title in kPromptSectionTitles) {
    final int index = prompt.indexOf(title);
    if (index >= 0) {
      starts.add(index);
      names.add(title);
    }
  }
  if (starts.isEmpty) {
    return <Map<String, dynamic>>[
      if (prompt.trim().isNotEmpty)
        <String, dynamic>{
          'name': 'agent 提示词源（基础 + 自身）',
          'chars': prompt.length,
          'source': 'agent 提示词源',
        },
    ];
  }
  final List<int> order = List<int>.generate(starts.length, (int i) => i)
    ..sort((int a, int b) => starts[a].compareTo(starts[b]));
  final int firstStart = starts[order.first];
  if (firstStart > 0) {
    sections.add(<String, dynamic>{
      'name': 'agent 提示词源（基础 + 自身）',
      'chars': firstStart,
      'source': 'agent 提示词源',
    });
  }
  for (int k = 0; k < order.length; k++) {
    final int i = order[k];
    final int start = starts[i];
    final int end = k + 1 < order.length ? starts[order[k + 1]] : prompt.length;
    sections.add(<String, dynamic>{
      'name': names[i].replaceFirst('## ', '').trim(),
      'chars': end - start,
      'source': kPromptSectionSources[names[i]] ?? 'prompt',
    });
  }
  return sections;
}

/// 从**已钉住**的完整提示词里取出记忆段（含标题，去尾空白）；没有则空串。
///
/// 查看器的 dirty 判据用它做"同口径提取后比对"，而不是 `pinned.contains(...)`：
/// 后者在记忆段变短 / 为空时会误判，也分不清"段在但内容变了"与"段根本没有"。
String memorySectionOfPrompt(String prompt) {
  final int start = prompt.indexOf(kMemorySectionTitle);
  if (start < 0) return '';
  return prompt.substring(start).trim();
}

/// 一条记忆压成单行注入文本：`<id>（时间） [tag] title — content`（content 截断防超长条目）。
///
/// 为什么行首带 id：模型从这里看到既有记忆，而 `forget` / `archive` / `restore` /
/// `update` / `merge` 只认 id。不带 id 的话模型只能再猜一次 recall 的 query 去换 id。
/// 为什么带时间（D16）：模型需要判断"这条记忆有多旧"，避免把过期结论当现状；
/// 时间未知（0）时不编造，保持原格式。
String _oneLine(MemoryRecord r) {
  final String tags = r.tag.isEmpty ? '' : '[${r.tag.join('/')}] ';
  final String content = r.content.replaceAll(RegExp(r'\s+'), ' ').trim();
  final String clipped =
      content.length <= 200 ? content : '${content.substring(0, 200)}…';
  final String title = r.title.trim();
  final String body = title.isEmpty
      ? clipped
      : (clipped.isEmpty ? title : '$title — $clipped');
  final String time = memoryTimeLabel(r);
  final String head = time.isEmpty ? r.id : '${r.id}（$time）';
  return '$head $tags$body'.trim();
}
