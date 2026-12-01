/// 记忆聚类用的相似度工具（AGENT-MEM D8/D10）：余弦 / Jaccard / tag 重叠。
///
/// 为什么单独成文件：管道（memory_pipeline）与 REST 检索都要用同一套判据，
/// 分叉会让"UI 搜到的"与"管道去重掉的"口径不一致。全部是纯函数，易测。
library;

import 'dart:math' as math;

import 'memory_record.dart';

/// 两条向量的余弦相似度；任一为零向量 / 维度不等 ⇒ 0（视为不相似）。
double cosine(List<double> a, List<double> b) {
  if (a.isEmpty || b.isEmpty || a.length != b.length) return 0;
  double dot = 0;
  double na = 0;
  double nb = 0;
  for (int i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  if (na == 0 || nb == 0) return 0;
  return dot / (math.sqrt(na) * math.sqrt(nb));
}

/// 文本词集合的 Jaccard（无向量时的降级口径，D8）。
///
/// 分词：按非字母数字切分 + 小写 + 去空；中文按字符切（每个汉字一个 token），
/// 与 `tree.docnorm` 的 lexical 降级同口径（避免两处判据漂移）。
Set<String> tokensOf(String text) {
  final String lower = text.toLowerCase();
  final Set<String> tokens = <String>{};
  final StringBuffer ascii = StringBuffer();
  void flush() {
    if (ascii.isNotEmpty) {
      tokens.add(ascii.toString());
      ascii.clear();
    }
  }

  for (final int rune in lower.runes) {
    final String ch = String.fromCharCode(rune);
    final bool isAsciiAlnum = rune < 128 &&
        ((rune >= 48 && rune <= 57) ||
            (rune >= 97 && rune <= 122) ||
            (rune >= 65 && rune <= 90));
    if (isAsciiAlnum) {
      ascii.write(ch);
    } else {
      flush();
      // CJK 等非 ASCII 字符按单字成 token（长度 1 的 token 也有区分力）。
      if (rune > 127 && ch.trim().isNotEmpty) tokens.add(ch);
    }
  }
  flush();
  return tokens;
}

double jaccard(String a, String b) => jaccardSets(tokensOf(a), tokensOf(b));

double jaccardSets(Set<String> a, Set<String> b) {
  if (a.isEmpty || b.isEmpty) return 0;
  int inter = 0;
  for (final String t in a) {
    if (b.contains(t)) inter++;
  }
  final int union = a.length + b.length - inter;
  return union == 0 ? 0 : inter / union;
}

/// 归一化文本：小写 + 去掉空白与标点（只留字母 / 数字 / 汉字）。
///
/// 2-gram 与"完全相等"判据都基于它，于是"换标点 / 加空格 / 大小写"这类
/// 无信息量的差异不会让重复条目逃过合并。
String normalizeText(String text) {
  final StringBuffer out = StringBuffer();
  for (final int rune in text.toLowerCase().runes) {
    if (_isWordRune(rune)) out.write(String.fromCharCode(rune));
  }
  return out.toString();
}

/// 汉字 / 字母 / 数字 → 保留；空白与中英标点 → 丢掉。
bool _isWordRune(int rune) {
  if (rune < 128) {
    return (rune >= 48 && rune <= 57) ||
        (rune >= 97 && rune <= 122) ||
        (rune >= 65 && rune <= 90);
  }
  const String punctuation = '，。、；：！？“”‘’（）《》【】〈〉—…·「」『』';
  final String ch = String.fromCharCode(rune);
  if (ch.trim().isEmpty) return false;
  return !punctuation.contains(ch);
}

/// 归一化文本的 2-gram 集合（相邻两字滑窗）。
Set<String> bigramsOf(String text) {
  final String normalized = normalizeText(text);
  final List<int> runes = normalized.runes.toList(growable: false);
  if (runes.length < 2) {
    return normalized.isEmpty ? <String>{} : <String>{normalized};
  }
  return <String>{
    for (int i = 0; i + 1 < runes.length; i++)
      '${String.fromCharCode(runes[i])}${String.fromCharCode(runes[i + 1])}',
  };
}

/// 2-gram Dice：`2|A∩B| / (|A|+|B|)`。
///
/// 补 Jaccard 的盲区：Jaccard 的分母是**并集**，长短句一对比就被撑大——
/// 同一件事换个说法（中文短句很常见）会掉到 0.5 以下漏判。Dice 只看两边的
/// 总量，对"几乎逐字相同"更敏感，正好覆盖管道重复写入的典型形态。
double dice(String a, String b) => diceSets(bigramsOf(a), bigramsOf(b));

double diceSets(Set<String> a, Set<String> b) {
  if (a.isEmpty || b.isEmpty) return 0;
  int inter = 0;
  for (final String t in a) {
    if (b.contains(t)) inter++;
  }
  final int total = a.length + b.length;
  return total == 0 ? 0 : 2 * inter / total;
}

/// 词法相似度（D20）：`max(Jaccard, 2-gram Dice)`，阈值仍用
/// [ClusterConfig.lexicalJaccard]，不新增配置项。
double lexicalSimilarity(String a, String b) =>
    math.max(jaccard(a, b), dice(a, b));

/// 两个 tag 列表的交集大小（D8 聚类前置筛选）。
int tagOverlap(List<String> a, List<String> b) {
  if (a.isEmpty || b.isEmpty) return 0;
  final Set<String> sa = a.map((String s) => s.toLowerCase()).toSet();
  final Set<String> sb = b.map((String s) => s.toLowerCase()).toSet();
  return sa.intersection(sb).length;
}

/// 混合检索排序（D13）：余弦为主、lexical 与 score 为辅。
///
/// 三个分量都先归一到 [0,1]；`score` 已是 [0,1]（D12）。没有查询向量 / 条目向量时
/// 调用方应改用 [memoryLexicalRank]，不要把缺失的余弦当 0 参与加权（会压低分）。
double memoryHybridRank({
  required double cosineSimilarity,
  required double lexical,
  required double score,
}) {
  final double c = cosineSimilarity.clamp(0.0, 1.0);
  final double l = lexical.clamp(0.0, 1.0);
  final double s = score.clamp(0.0, 1.0);
  return c * 0.55 + l * 0.25 + s * 0.20;
}

/// 纯词法排序（无查询向量时的回退）：lexical 为主、score 为辅。
double memoryLexicalRank({required double lexical, required double score}) {
  final double l = lexical.clamp(0.0, 1.0);
  final double s = score.clamp(0.0, 1.0);
  return l * 0.60 + s * 0.40;
}

// ── 相似判定与相似簇（D8 / D17）────────────────────────────────────────────

/// 两条记忆的相似度：同模型向量优先 cosine，缺向量回退正文 Jaccard（D8）。
///
/// `vector` 标记实际走的是哪条路径，调用方据此选阈值（`cluster.similarity`
/// vs `cluster.lexicalJaccard`）并在回包里说明，避免"看着像词法却按余弦阈值"。
({double value, bool vector}) memorySimilarity(
  MemoryRecord a,
  MemoryRecord b,
  String embeddingModelId,
) {
  if (embeddingModelId.isNotEmpty) {
    final List<double>? va = a.embeddingFor(embeddingModelId);
    final List<double>? vb = b.embeddingFor(embeddingModelId);
    if (va != null && vb != null && va.length == vb.length && va.isNotEmpty) {
      return (value: cosine(va, vb), vector: true);
    }
  }
  return (
    value: lexicalSimilarity(_similarText(a), _similarText(b)),
    vector: false,
  );
}

/// 相似度用的正文口径：标题 + 正文 + 关键词（与检索的 lexical 字段大体同源）。
String _similarText(MemoryRecord r) =>
    '${r.title}\n${r.content}\n${r.keywords.join(' ')}';

/// 一条相似命中（`in` 回包提示 / 相似簇成员共用）。
class MemorySimilarHit {
  const MemorySimilarHit({
    required this.record,
    required this.similarity,
    required this.vector,
  });

  final MemoryRecord record;
  final double similarity;

  /// true = 余弦，false = Jaccard。
  final bool vector;
}

/// 以 [reference] 为基准，从 [records] 里找最相似的 Top N（只读，不改库）。
///
/// 排除自身与非 active 条目；阈值按实际走的路径取（向量 / 词法）。
List<MemorySimilarHit> similarMemories({
  required MemoryRecord reference,
  required List<MemoryRecord> records,
  required String embeddingModelId,
  required double vectorThreshold,
  required double lexicalThreshold,
  int topK = 3,
}) {
  final List<MemorySimilarHit> hits = <MemorySimilarHit>[];
  for (final MemoryRecord r in records) {
    if (r.id == reference.id || r.status != MemoryStatus.active) continue;
    final ({double value, bool vector}) sim =
        memorySimilarity(reference, r, embeddingModelId);
    final double threshold = sim.vector ? vectorThreshold : lexicalThreshold;
    if (sim.value < threshold) continue;
    hits.add(MemorySimilarHit(
      record: r,
      similarity: sim.value,
      vector: sim.vector,
    ));
  }
  hits.sort((MemorySimilarHit a, MemorySimilarHit b) =>
      b.similarity.compareTo(a.similarity));
  return hits.take(topK).toList(growable: false);
}

/// 一个相似簇（`merge_show` 的输出单元）。
class MemorySimilarGroup {
  const MemorySimilarGroup({
    required this.records,
    required this.topSimilarity,
    required this.vector,
  });

  final List<MemoryRecord> records;

  /// 簇内最高的一对相似度。
  final double topSimilarity;

  /// 该最高相似度是否来自向量。
  final bool vector;
}

/// 全量两两扫描，按相似度阈值聚成簇（并查集），只回 ≥2 条的簇。
///
/// [minSimilarity] 非空时覆盖两档默认阈值（人工整理时想放宽/收紧）。
/// 纯函数：不调 embedding、不读写库；[embeddingModelId] 缺向量时自动回退词法。
List<MemorySimilarGroup> groupSimilarMemories({
  required List<MemoryRecord> records,
  required String embeddingModelId,
  required double vectorThreshold,
  required double lexicalThreshold,
  double? minSimilarity,
}) {
  final List<MemoryRecord> active = records
      .where((MemoryRecord r) => r.status == MemoryStatus.active)
      .toList(growable: false);
  if (active.length < 2) return const <MemorySimilarGroup>[];

  final List<int> parent = List<int>.generate(active.length, (int i) => i);
  int find(int x) {
    while (parent[x] != x) {
      parent[x] = parent[parent[x]];
      x = parent[x];
    }
    return x;
  }

  final List<({int i, int j, double sim, bool vector})> links =
      <({int i, int j, double sim, bool vector})>[];
  for (int i = 0; i < active.length; i++) {
    for (int j = i + 1; j < active.length; j++) {
      final ({double value, bool vector}) sim =
          memorySimilarity(active[i], active[j], embeddingModelId);
      final double threshold =
          minSimilarity ?? (sim.vector ? vectorThreshold : lexicalThreshold);
      if (sim.value < threshold) continue;
      links.add((i: i, j: j, sim: sim.value, vector: sim.vector));
      final int ri = find(i);
      final int rj = find(j);
      if (ri != rj) parent[rj] = ri;
    }
  }
  if (links.isEmpty) return const <MemorySimilarGroup>[];

  final Map<int, List<int>> members = <int, List<int>>{};
  for (int i = 0; i < active.length; i++) {
    members.putIfAbsent(find(i), () => <int>[]).add(i);
  }
  final Map<int, double> best = <int, double>{};
  final Map<int, bool> bestVector = <int, bool>{};
  for (final ({int i, int j, double sim, bool vector}) link in links) {
    final int root = find(link.i);
    if (link.sim > (best[root] ?? -1)) {
      best[root] = link.sim;
      bestVector[root] = link.vector;
    }
  }

  final List<MemorySimilarGroup> groups = <MemorySimilarGroup>[];
  for (final MapEntry<int, List<int>> entry in members.entries) {
    if (entry.value.length < 2) continue;
    groups.add(MemorySimilarGroup(
      records: <MemoryRecord>[
        for (final int i in entry.value) active[i],
      ]..sort((MemoryRecord a, MemoryRecord b) =>
          b.updatedAt.compareTo(a.updatedAt)),
      topSimilarity: best[entry.key] ?? 0,
      vector: bestVector[entry.key] ?? false,
    ));
  }
  groups.sort((MemorySimilarGroup a, MemorySimilarGroup b) {
    final int bySize = b.records.length.compareTo(a.records.length);
    return bySize != 0
        ? bySize
        : b.topSimilarity.compareTo(a.topSimilarity);
  });
  return groups;
}

