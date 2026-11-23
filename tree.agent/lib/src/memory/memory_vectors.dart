/// 记忆聚类用的相似度工具（AGENT-MEM D8/D10）：余弦 / Jaccard / tag 重叠。
///
/// 为什么单独成文件：管道（memory_pipeline）与 REST 检索都要用同一套判据，
/// 分叉会让"UI 搜到的"与"管道去重掉的"口径不一致。全部是纯函数，易测。
library;

import 'dart:math' as math;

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
