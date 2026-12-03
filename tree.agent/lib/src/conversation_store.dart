import 'dart:convert';

import 'agent/question_store.dart';
import 'paths.dart';
import 'store/conversation_db.dart';
import 'store/tree_paths.dart';
import 'tool/question_channel.dart';

/// 会话历史单页上限（与核心 `CoreServer._historyPageMax` 同值）。
const int kHistoryPageMax = 2000;

/// 会话历史单页的**JSON 字节预算**（按行累加）。
///
/// 一页最多 2000 条显示行，长会话的正文足以把回包顶到核心 1 MiB 硬上限
/// （`delegateInlineBodyLimit`）。超预算就从页首丢行——`offset` 随之前移、
/// `has_more` 保持真，UI 的 `before` 补页不受影响；单条自己就超预算时保留它，
/// 由委派层走 `result_path` 流式回写。
const int kHistoryPageByteBudget = 768 * 1024;

/// 展开组员单页默认/上限（unit 端点只回摘要，组员按需拉）。
const int kRunMemberPageDefault = 200;
const int kRunMemberPageMax = 500;

/// `GET /api/conversations/{agentId}` 的分页实现。
///
/// **只读显示行**（messages_display store）：列表页一行卡片不再拖着
/// tool_arguments / tool_result 全量重负载——详细数据由
/// `GET /api/conversations/{agentId}/messages/{messageId}` 按点击即查。
///
/// 语义（与 jsonl 时代逐字对照）：
/// - `session_id=all`：该 agent **全部会话**合并；排序从 timestamp 换成
///   **seq**（会话库的 agent 全局单调键，落库顺序的显式化，规格 §3.1.2）；
/// - `limit` 取**末尾**一页；`before` 取该消息之前的一页；`from` 按下标；
///   `at` 以该消息为中心取一页；都找不到时按核心口径退回末尾一页；
/// - `view=main`（[mainOnly]）：只数/只回**主 agent 自己的行**（排掉
///   `subagent_id` 非空的临时员工行）。`total` / `offset` / `has_more` 与
///   `at` / `from` / `before` 全部在**过滤后的行集**上算——界面窗口要求连续
///   全局下标，过滤必须发生在数据面（见
///   `docs/subagent-out-of-main-feed-plan.md` §1.5/§3.1）；
/// - 响应 `offset` = 这一页第一条的全局下标；`has_more` = 前面还有没有。
Future<Map<String, dynamic>> conversationPage(
  ConversationDb db,
  AgentDataPaths paths,
  String agentId, {
  required String sessionId,
  int limit = 0,
  String before = '',
  int? from,
  String at = '',
  bool mainOnly = false,
}) async {
  final List<Map<String, dynamic>> rows = await db.displayRows(
    sessionId: sessionId == 'all' ? null : sessionId,
    mainOnly: mainOnly,
  );
  final List<Map<String, dynamic>> ordered = <Map<String, dynamic>>[
    for (final Map<String, dynamic> row in rows)
      displayRowToJson(row, agentId),
  ];

  final int pageSize = limit <= 0
      ? 0
      : (limit > kHistoryPageMax ? kHistoryPageMax : limit);
  final int total = ordered.length;
  int start;
  int end;
  if (at.isNotEmpty) {
    final int found = ordered.indexWhere(
      (Map<String, dynamic> m) => '${m['id']}' == at,
    );
    if (found < 0) {
      end = total;
      start = (pageSize > 0 && end > pageSize) ? end - pageSize : 0;
    } else {
      final int span = pageSize > 0 ? pageSize : total;
      start = (found - span ~/ 2).clamp(0, total);
      end = (start + span).clamp(0, total);
      if (end - start < span) start = (end - span).clamp(0, total);
      if (found < start) start = found;
      if (found >= end) end = found + 1;
    }
  } else if (from != null) {
    start = from.clamp(0, total);
    end = pageSize > 0 ? (start + pageSize).clamp(0, total) : total;
  } else {
    end = total;
    if (before.isNotEmpty) {
      final int index = ordered.indexWhere(
        (Map<String, dynamic> m) => '${m['id']}' == before,
      );
      if (index >= 0) end = index;
    }
    start = (pageSize > 0 && end > pageSize) ? end - pageSize : 0;
  }

  final FileQuestionStore questions = FileQuestionStore(
    TreePaths(paths.root),
  );
  // 旧数据回填（read/write 预览键名取错、thinking 未缓存首行）：只碰**这一页**
  // 里 `preview` 仍为空的行，算完写回库；新数据本来就有值，这里是零成本。
  final List<Map<String, dynamic>> pageRows = rows.sublist(start, end);
  await db.backfillPreviews(pageRows);
  final List<Map<String, dynamic>> page = <Map<String, dynamic>>[
    for (final Map<String, dynamic> row in pageRows)
      _withQuestionOverlay(displayRowToJson(row, agentId), questions),
  ];
  // 字节预算：从**末尾**往前累加（末尾一页才是默认口径），超预算丢页首。
  int keepFrom = page.length;
  int bytes = 0;
  while (keepFrom > 0) {
    final int size = utf8.encode(jsonEncode(page[keepFrom - 1])).length;
    if (bytes + size > kHistoryPageByteBudget && keepFrom < page.length) break;
    bytes += size;
    keepFrom--;
  }
  final List<Map<String, dynamic>> visible =
      keepFrom == 0 ? page : page.sublist(keepFrom);
  start += keepFrom;
  return <String, dynamic>{
    'agent_id': agentId,
    'session_id': sessionId,
    // 回显生效的视图口径：非法 / 缺省值一律按 `all`（等于改造前的行为），
    // 调用方据此能自证"我拿到的是哪个行集"，不用猜。
    'view': mainOnly ? 'main' : 'all',
    'messages': visible,
    'total': total,
    'offset': start,
    'has_more': start > 0,
  };
}

/// 一个显示单元：普通消息（1 行）或连续工具/思考折叠组（N 行）。
///
/// [start]/[end] 是**原始显示行**在 `ordered` 里的半开区间；unit 端点只把
/// 摘要发给 UI，组员显示行由 [conversationRunMembers] 按需返回。
class _DisplayUnit {
  const _DisplayUnit({
    required this.unitId,
    required this.start,
    required this.end,
    required this.isRun,
    required this.summary,
  });

  final String unitId;
  final int start;
  final int end;
  final bool isRun;
  final Map<String, dynamic> summary;
}

/// `GET /api/conversations/{agentId}/units` 的分页实现。
///
/// 与 [conversationPage] 的区别只有一层：**连续的工具/思考显示行合并成一条
/// `kind: run` 单元**，折叠态只回摘要（计数 + seq 区间），不回组员。
/// `total` / `offset` / `has_more` 都以**单元**计；`before` 用 unit id 寻址。
///
/// 旧 `/api/conversations/{agentId}` 仍按原始显示行分页，队友窗口/消息数继续用它。
Future<Map<String, dynamic>> conversationUnits(
  ConversationDb db,
  AgentDataPaths paths,
  String agentId, {
  required String sessionId,
  int limit = 0,
  String before = '',
  int? from,
  String at = '',
  bool mainOnly = false,
}) async {
  final List<Map<String, dynamic>> rows = await db.displayRows(
    sessionId: sessionId == 'all' ? null : sessionId,
    mainOnly: mainOnly,
  );
  final List<_DisplayUnit> units = _buildDisplayUnits(rows);

  final int pageSize = limit <= 0
      ? 0
      : (limit > kHistoryPageMax ? kHistoryPageMax : limit);
  final int total = units.length;
  int start;
  int end;
  if (at.isNotEmpty) {
    int found = -1;
    for (int u = 0; u < units.length && found < 0; u++) {
      final _DisplayUnit unit = units[u];
      for (int r = unit.start; r < unit.end; r++) {
        if ('${rows[r]['msg_id'] ?? ''}' == at) {
          found = u;
          break;
        }
      }
    }
    if (found < 0) {
      end = total;
      start = (pageSize > 0 && end > pageSize) ? end - pageSize : 0;
    } else {
      final int span = pageSize > 0 ? pageSize : total;
      start = (found - span ~/ 2).clamp(0, total);
      end = (start + span).clamp(0, total);
      if (end - start < span) start = (end - span).clamp(0, total);
      if (found < start) start = found;
      if (found >= end) end = found + 1;
    }
  } else if (from != null) {
    start = from.clamp(0, total);
    end = pageSize > 0 ? (start + pageSize).clamp(0, total) : total;
  } else {
    end = total;
    if (before.isNotEmpty) {
      final int index = units.indexWhere(
        (_DisplayUnit unit) => unit.unitId == before,
      );
      if (index >= 0) end = index;
    }
    start = (pageSize > 0 && end > pageSize) ? end - pageSize : 0;
  }

  final List<_DisplayUnit> pageUnits = units.sublist(start, end);
  // 旧数据回填只碰这一页的**普通消息行**；run 摘要不需要 preview。
  final List<Map<String, dynamic>> pageRows = <Map<String, dynamic>>[
    for (final _DisplayUnit unit in pageUnits)
      if (!unit.isRun) rows[unit.start],
  ];
  await db.backfillPreviews(pageRows);
  final FileQuestionStore questions = FileQuestionStore(TreePaths(paths.root));
  final List<Map<String, dynamic>> page = <Map<String, dynamic>>[
    for (final _DisplayUnit unit in pageUnits)
      if (unit.isRun)
        unit.summary
      else
        <String, dynamic>{
          'unit_id': unit.unitId,
          'kind': 'message',
          'message': _withQuestionOverlay(
            displayRowToJson(rows[unit.start], agentId),
            questions,
          ),
        },
  ];
  // 字节预算：从页尾往前累加，超预算丢页首（与 [conversationPage] 同口径）。
  int keepFrom = page.length;
  int bytes = 0;
  while (keepFrom > 0) {
    final int size = utf8.encode(jsonEncode(page[keepFrom - 1])).length;
    if (bytes + size > kHistoryPageByteBudget && keepFrom < page.length) break;
    bytes += size;
    keepFrom--;
  }
  final List<Map<String, dynamic>> visible = keepFrom == 0
      ? page
      : page.sublist(keepFrom);
  start += keepFrom;
  return <String, dynamic>{
    'agent_id': agentId,
    'session_id': sessionId,
    'view': mainOnly ? 'main' : 'all',
    'units': visible,
    'total': total,
    'offset': start,
    'has_more': start > 0,
  };
}

/// 解析 `run:<fromSeq>-<toSeq>`；非法返回 null（delegate 据此回 400）。
({int fromSeq, int toSeq})? parseRunRange(String runId) {
  final Match? match = RegExp(r'^run:(\d+)-(\d+)$').firstMatch(runId.trim());
  if (match == null) return null;
  final int fromSeq = int.tryParse(match.group(1)!) ?? -1;
  final int toSeq = int.tryParse(match.group(2)!) ?? -1;
  if (fromSeq < 0 || toSeq < fromSeq) return null;
  return (fromSeq: fromSeq, toSeq: toSeq);
}

/// `GET /api/conversations/{agentId}/runs/{runId}` 的实现：按 seq 区间分页返回
/// 组员**显示行**。参数/结果全文仍由详情端点按 id 即查，不进入本端点。
Future<Map<String, dynamic>> conversationRunMembers(
  ConversationDb db,
  AgentDataPaths paths,
  String agentId, {
  required String sessionId,
  required int fromSeq,
  required int toSeq,
  bool mainOnly = false,
  int offset = 0,
  int limit = 0,
}) async {
  final List<Map<String, dynamic>> rows = await db.displayRows(
    sessionId: sessionId == 'all' ? null : sessionId,
    mainOnly: mainOnly,
  );
  final List<Map<String, dynamic>> members = <Map<String, dynamic>>[];
  for (final Map<String, dynamic> row in rows) {
    final int seq = (row['seq'] as num?)?.toInt() ?? -1;
    if (seq < fromSeq || seq > toSeq) continue;
    final String kind = '${row['kind'] ?? 'text'}';
    // 只回组员；伪造/越界的区间不把文本消息混进展开组。
    if (kind != 'tool' && kind != 'thinking') continue;
    members.add(row);
  }
  final int total = members.length;
  final int pageSize = limit <= 0
      ? kRunMemberPageDefault
      : (limit > kRunMemberPageMax ? kRunMemberPageMax : limit);
  final int start = offset.clamp(0, total);
  final int end = (start + pageSize).clamp(0, total);
  final List<Map<String, dynamic>> pageRows = members.sublist(start, end);
  await db.backfillPreviews(pageRows);
  final FileQuestionStore questions = FileQuestionStore(TreePaths(paths.root));
  final List<Map<String, dynamic>> page = <Map<String, dynamic>>[
    for (final Map<String, dynamic> row in pageRows)
      _withQuestionOverlay(displayRowToJson(row, agentId), questions),
  ];
  return <String, dynamic>{
    'agent_id': agentId,
    'session_id': sessionId,
    'run_id': 'run:$fromSeq-$toSeq',
    'members': page,
    'offset': start,
    'total': total,
    'has_more': end < total,
  };
}

/// 把显示行合成单元：连续工具/思考（同一会话）合并成 run，其余各自成 message。
///
/// 单条工具/思考也成 run（与 UI 的 `读取×1 >` 口径一致）；run 摘要按整段计算，
/// 不按页截断，所以跨页时同一个 `unit_id` 与计数保持稳定。
List<_DisplayUnit> _buildDisplayUnits(List<Map<String, dynamic>> rows) {
  final List<_DisplayUnit> units = <_DisplayUnit>[];
  int i = 0;
  while (i < rows.length) {
    final Map<String, dynamic> row = rows[i];
    final String kind = '${row['kind'] ?? 'text'}';
    if (kind == 'tool' || kind == 'thinking') {
      final String sessionId = '${row['session_id'] ?? ''}';
      int j = i + 1;
      while (j < rows.length) {
        final Map<String, dynamic> next = rows[j];
        final String nextKind = '${next['kind'] ?? 'text'}';
        if (nextKind != 'tool' && nextKind != 'thinking') break;
        if ('${next['session_id'] ?? ''}' != sessionId) break;
        j++;
      }
      int toolCount = 0;
      int thinkingCount = 0;
      final Map<String, int> toolCountsByName = <String, int>{};
      for (int k = i; k < j; k++) {
        final Map<String, dynamic> member = rows[k];
        if ('${member['kind'] ?? ''}' == 'thinking') {
          thinkingCount++;
          continue;
        }
        toolCount++;
        final String name = '${member['tool_name'] ?? ''}';
        toolCountsByName[name] = (toolCountsByName[name] ?? 0) + 1;
      }
      final int fromSeq = (rows[i]['seq'] as num?)?.toInt() ?? 0;
      final int toSeq = (rows[j - 1]['seq'] as num?)?.toInt() ?? fromSeq;
      final String unitId = 'run:$fromSeq-$toSeq';
      units.add(
        _DisplayUnit(
          unitId: unitId,
          start: i,
          end: j,
          isRun: true,
          summary: <String, dynamic>{
            'unit_id': unitId,
            'kind': 'run',
            'from_seq': fromSeq,
            'to_seq': toSeq,
            'message_count': j - i,
            'tool_count': toolCount,
            'thinking_count': thinkingCount,
            'tool_counts_by_name': toolCountsByName,
            // 控制条钉在组尾（最旧一条），定位/展开都以它为准。
            'anchor_id': '${rows[i]['msg_id'] ?? ''}',
          },
        ),
      );
      i = j;
      continue;
    }
    final String id = '${row['msg_id'] ?? ''}';
    units.add(
      _DisplayUnit(
        unitId: 'msg:$id',
        start: i,
        end: i + 1,
        isRun: false,
        summary: const <String, dynamic>{},
      ),
    );
    i++;
  }
  return units;
}

/// 消息数：**非工具消息**（与核心 `messageCount` 同口径：排 `kind == tool`，
/// 排临时员工消息**除了**完成报告）。只扫显示行，不再全量读消息文件。
Future<int> messageCountOf(ConversationDb db, String sessionId) async {
  int count = 0;
  for (final Map<String, dynamic> row in await db.displayRows(
    sessionId: sessionId,
  )) {
    final String kind = '${row['kind'] ?? 'text'}';
    final String subagentId = '${row['subagent_id'] ?? ''}';
    if (kind == 'tool') continue;
    if (subagentId.isNotEmpty && kind != 'subagent_report') continue;
    count++;
  }
  return count;
}

/// 提问卡片的历史形态：用提问记录（真源）覆盖只追加消息里的旧状态。
///
/// 与核心 `_messageJson` 同一处、同一顺序赋值（已有键保持位置，新键追加）——
/// 这样 JSON 字节序也一致。
Map<String, dynamic> _withQuestionOverlay(
  Map<String, dynamic> message,
  QuestionStore questions,
) {
  final Map<String, dynamic> json = Map<String, dynamic>.of(message);
  if ('${json['kind']}' != 'ask_user_question') return json;
  final QuestionRecord? record = questions.byId('${json['id']}');
  if (record == null) return json;
  json['answered'] = !record.isPending;
  json['answer'] = record.answer;
  json['questions'] = <Map<String, dynamic>>[
    for (final AskedQuestion question in record.questions) question.toJson(),
  ];
  json['answers'] = record.answers;
  if (record.options.isNotEmpty) json['options'] = record.options;
  return json;
}
