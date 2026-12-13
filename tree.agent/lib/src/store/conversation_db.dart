import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sembast/sembast_io.dart';

import 'atomic_file.dart';
import 'records.dart';
import 'tree_paths.dart';

/// 会话数据库（**每 agent 一库**，Sembast 纯 Dart）：
/// `<dataRoot>/data/<agent_id>/conversation.semdb`，内含两张 store。
///
/// 规格见 docs/conversation-sembast-and-collapse-recon.md §3.1（拍板口径）：
/// - `messages_display`：key = `seq`（int，**agent 全局单调** ⇒ 会话内单调，排序
///   唯一依据，替代 timestamp 排序），记录只放"渲染一行卡片头"的轻字段；
///   `content` 只对**气泡类**消息存正文（tool / thinking 置空——thinking 正文是
///   详细数据，点开才查）；`preview` 存**一行摘要**（tool 的关键参数、thinking 的
///   首行截断），切 agent / 重载历史后卡片仍能显示那一行。
/// - `messages_detail`：key = `msg_id`，value = `{seq, session_id, payload}`，
///   payload 是整份 `CoreMessage.toJson()`（tool_arguments / tool_result /
///   thinking 正文 / attachments / questions / usage 等重负载全在这里）。
///
/// 崩溃模型与 jsonl 同构：Sembast 自身是追加日志 + 检查点，硬杀最多丢末条写入。
/// 单写者成立：一个 agent 的消息写者只有它的 runtime 进程（核心有单实例约束）。
class ConversationDb {
  ConversationDb(this.database, this.path);

  /// 已打开的底层库。
  final Database database;

  /// 库文件路径（注册表键）。
  final String path;

  static const String storeDisplay = 'messages_display';
  static const String storeDetail = 'messages_detail';

  /// 显示行库指针（key = seq int；value = 轻字段记录）。
  static final StoreRef<int, Map<String, Object?>> _display =
      StoreRef<int, Map<String, Object?>>(storeDisplay);

  /// 详细行库指针（key = msg_id；value = `{seq, session_id, payload}`）。
  static final StoreRef<String, Map<String, Object?>> _detail =
      StoreRef<String, Map<String, Object?>>(storeDetail);

  static Finder _bySeqDesc() =>
      Finder(sortOrders: <SortOrder>[SortOrder('seq', false)]);

  // ── 写 ──────────────────────────────────────────────────────────────

  /// 同事务追加一条消息：seq = display store 当前最大 seq + 1（事务内取，保证单调）。
  Future<int> appendMessage(CoreMessage message) async {
    return database.transaction<int>((Transaction txn) async {
      final RecordSnapshot<int, Map<String, Object?>>? tail =
          await _display.findFirst(txn, finder: _bySeqDesc());
      final int seq = ((tail?.value['seq'] as num?) ?? 0).toInt() + 1;
      await _display.record(seq).put(txn, buildDisplayRecord(message, seq));
      await _detail.record(message.id).put(
        txn,
        <String, Object?>{
          'seq': seq,
          'session_id': message.sessionId,
          'payload': message.toJson(),
        },
      );
      return seq;
    });
  }

  /// 迁移导入：把一个会话的消息按序整批接到库尾（单事务）。
  ///
  /// seq 从库当前最大 seq 续号；会话内按 jsonl 行序 = 原 append 序。
  Future<void> appendMigrated(List<CoreMessage> messages) async {
    await database.transaction((Transaction txn) async {
      final RecordSnapshot<int, Map<String, Object?>>? tail =
          await _display.findFirst(txn, finder: _bySeqDesc());
      int seq = ((tail?.value['seq'] as num?) ?? 0).toInt();
      for (final CoreMessage message in messages) {
        seq++;
        await _display.record(seq).put(txn, buildDisplayRecord(message, seq));
        await _detail.record(message.id).put(
          txn,
          <String, Object?>{
            'seq': seq,
            'session_id': message.sessionId,
            'payload': message.toJson(),
          },
        );
      }
    });
  }

  /// 修理历史（自动修复工具结果）：只更新 detail payload 的对应键。
  ///
  /// display 行不含 tool_result（工具行只显示 preview 一行关键值），无需动。
  Future<bool> updateDetailResult(
    String msgId, {
    required String toolResult,
    required String toolResultForModel,
  }) async {
    final Map<String, Object?>? stored = await _detail.record(msgId).get(
      database,
    );
    if (stored == null) return false;
    final Map<String, dynamic> payload = Map<String, dynamic>.from(
      stored['payload'] as Map,
    );
    payload['tool_result'] = toolResult;
    payload['tool_result_for_model'] = toolResultForModel;
    await _detail.record(msgId).put(database, <String, Object?>{
      'seq': stored['seq'],
      'session_id': stored['session_id'],
      'payload': payload,
    });
    return true;
  }

  /// 删除某会话的全部显示行与详细行（clearMessages / deleteSession 用）。
  Future<void> deleteSession(String sessionId) async {
    await database.transaction((Transaction txn) async {
      await _display.delete(
        txn,
        finder: Finder(filter: Filter.equals('session_id', sessionId)),
      );
      await _detail.delete(
        txn,
        finder: Finder(filter: Filter.equals('session_id', sessionId)),
      );
    });
  }

  // ── 读 ──────────────────────────────────────────────────────────────

  /// 显示行（按 seq 升序）。[sessionId] 为 null = 全部会话合并。
  ///
  /// [mainOnly] = **主消息流口径**：排掉临时员工（`subagent_id` 非空）的行。
  /// 界面那边"渲染成零高度"的可见性谓词挪到数据面之后，中栏窗口里就没有
  /// "看不见但会断组"的行（折叠组因此不再被切碎），每页也少传约 1/5 的行——
  /// 见 `docs/subagent-out-of-main-feed-plan.md` §3.1。
  ///
  /// 口径与界面逐字一致：`subagent_id == ''`（`ChatMessage.isSubagentMessage`
  /// 的否定）。`kind == subagent_report` 也带标记 ⇒ 同样排掉（现状如此）。
  Future<List<Map<String, dynamic>>> displayRows({
    String? sessionId,
    bool mainOnly = false,
  }) async {
    final Filter? mainFilter = mainOnly
        ? Filter.equals('subagent_id', '')
        : null;
    final Filter? filter;
    if (sessionId == null) {
      filter = mainFilter;
    } else if (mainFilter == null) {
      filter = Filter.equals('session_id', sessionId);
    } else {
      filter = Filter.and(<Filter>[
        Filter.equals('session_id', sessionId),
        mainFilter,
      ]);
    }
    final Finder finder = Finder(
      filter: filter,
      sortOrders: <SortOrder>[SortOrder('seq')],
    );
    final List<RecordSnapshot<int, Map<String, Object?>>> records =
        await _display.find(database, finder: finder);
    return <Map<String, dynamic>>[
      for (final RecordSnapshot<int, Map<String, Object?>> r in records)
        Map<String, dynamic>.from(r.value),
    ];
  }

  /// 某会话显示行的条数（迁移幂等判断用；"有效消息数"谓词计数在调用方做）。
  Future<int> displayCount(String sessionId) async {
    return _display.count(
      database,
      filter: Filter.equals('session_id', sessionId),
    );
  }

  /// 单条详细记录（`{seq, session_id, payload}`）；不存在返回 null。
  Future<Map<String, dynamic>?> detailRow(String msgId) async {
    final Map<String, Object?>? stored = await _detail.record(msgId).get(
      database,
    );
    if (stored == null) return null;
    return Map<String, dynamic>.from(stored);
  }

  /// 某会话全部详细记录（按 seq 升序；hydration 与"整份历史"端点用）。
  Future<List<Map<String, dynamic>>> detailRows(String sessionId) async {
    final List<RecordSnapshot<String, Map<String, Object?>>> records =
        await _detail.find(
      database,
      finder: Finder(
        filter: Filter.equals('session_id', sessionId),
        sortOrders: <SortOrder>[SortOrder('seq')],
      ),
    );
    return <Map<String, dynamic>>[
      for (final RecordSnapshot<String, Map<String, Object?>> r in records)
        Map<String, dynamic>.from(r.value),
    ];
  }

  /// 该 agent 最后一条 **agent 文本消息**的显示行（列表页预览用）；无则 null。
  ///
  /// 口径与旧 `_previewFor` / `lastTextPreview` 一致：排 tool、排非 agent 角色、
  /// 排临时员工消息（`subagent_id` 非空）。
  Future<Map<String, dynamic>?> lastTextDisplayRow() async {
    final RecordSnapshot<int, Map<String, Object?>>? row =
        await _display.findFirst(
      database,
      finder: Finder(
        filter: Filter.and(<Filter>[
          Filter.notEquals('kind', 'tool'),
          Filter.equals('role', 'agent'),
          Filter.equals('subagent_id', ''),
        ]),
        sortOrders: <SortOrder>[SortOrder('seq', false)],
        limit: 1,
      ),
    );
    if (row == null) return null;
    return Map<String, dynamic>.from(row.value);
  }

  Future<void> close() => database.close();

  // ── 记录构造 ────────────────────────────────────────────────────────

  /// 附件在显示行里的**摘要形态**：每项只留 `name` / `size` / `type` / `path`。
  ///
  /// 为什么要把附件投影到显示行：中栏的附件卡以前只在详细 payload 里，而列表端点
  /// 回的是显示行（`displayRowToJson` 曾把 `attachments` 写死成 null）⇒ 用户消息
  /// 的附件卡切会话 / 重启就消失，非点开详情才出得来（用户 2026-12 报的现象）。
  /// 卡片要显示的东西恰好就是这四个字段（`tree.ui.default` 的
  /// `Attachment.fromJson` 只读这四个键）。
  ///
  /// **文件内容一律不进显示行**：附件可能带内联图像（base64 几十 KB ~ MB），
  /// 写进显示行就把"列表页只读轻字段"这条不变量破了，还会顶爆分页字节预算
  /// （`kHistoryPageByteBudget`）。内容留在详细 payload，点开详情才取。
  ///
  /// 入参是 `Object?`：写入侧给 `CoreMessage.attachments`，读取 / 回填侧给 sembast
  /// 读回来的 JSON 值。非 List、非 Map 的脏元素一律跳过，缺键按空串 / 0 兜底——
  /// 老库什么形状都可能有，这里**不能抛**（一抛整个分页端点就 500）。
  static List<Map<String, dynamic>>? attachmentSummaries(Object? raw) {
    if (raw is! List) return null;
    final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
    for (final Object? entry in raw) {
      if (entry is! Map) continue;
      out.add(<String, dynamic>{
        'name': '${entry['name'] ?? ''}',
        'size': _attachmentSize(entry['size']),
        'type': '${entry['type'] ?? ''}',
        'path': '${entry['path'] ?? ''}',
      });
    }
    // 空列表 ≡ 没有附件：统一回 null（不写空列表），这样"有没有附件"只有一种否定
    // 形态，前端 `attachments == null` 一个判断就够，也保住了老行的形状。
    return out.isEmpty ? null : out;
  }

  /// 附件字节数：真实数据里 `size` 是 int，但老数据 / 手工调用可能是字符串或缺失，
  /// 一律兜成 int（与界面 `Attachment._parseInt` 同口径，宁可 0 也不抛）。
  static int _attachmentSize(Object? raw) {
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw.trim()) ?? 0;
    return 0;
  }

  /// 由消息生成显示行（seq 由调用方在事务内分配）。
  ///
  /// `content` 只对**气泡类**存正文：tool 的正文本来就是空壳、thinking 的正文是
  /// 详细数据（点开才查），其余 kind（text / notice / subagent_report /
  /// ask_user_question…）都是中栏直接渲染的气泡文本。
  static Map<String, Object?> buildDisplayRecord(CoreMessage m, int seq) {
    final bool isBubble = !m.isTool && !m.isThinking;
    return <String, Object?>{
      'seq': seq,
      'session_id': m.sessionId,
      'msg_id': m.id,
      'role': m.role,
      'kind': m.kind,
      'timestamp': m.timestamp,
      'tool_name': m.toolName ?? '',
      'tool_call_id': m.toolCallId ?? '',
      'preview': m.isTool
          ? toolLinePreview(m)
          : (m.isThinking ? thinkingLinePreview(m.content) : ''),
      // 行尾增量（`+44 -0`）**落库**：用户 2026-12-06 报「「+x -x」要点开看一次详情才会
      // 被缓存」——增量本来只算得出来一次（参数只在全量消息里），而列表端点回的是显示行，
      // 于是切会话就没了、非要点开详情才补上。写在显示行里 ⇒ 任何一次历史加载都带着它。
      'diff': m.isTool ? toolDiffStatFromParts(m.toolName ?? '', m.toolArguments) : '',
      // 附件摘要（同样只有这四键）：用户消息的附件卡要随显示行一起回来，否则切会话
      // / 重启就消失（见 [attachmentSummaries]）。没有附件时**写 null**而不是空列表，
      // 老行没有这个键 —— 两种"没有"在读侧同归一为 null。
      'attachments': attachmentSummaries(m.attachments),
      'content': isBubble ? m.content : '',
      'answered': m.answered,
      'llm_hidden': m.llmHidden,
      'subagent_id': m.subagentId,
      'subagent_name': m.subagentName,
      'subagent_level': m.subagentLevel,
    };
  }

  // ── 工具行一行关键值（toolLineValue 的写入侧前移，规格 §5.1.2）────────

  /// 与主仓 `lib/ui/widgets/tool_call_card.dart` 的 `toolLineValue` 同口径：
  /// 这条工具调用最关键的那个参数（路径 / 命令 / 查询词…）；取不到退回结果摘要。
  static String toolLinePreview(CoreMessage m) => toolLinePreviewFromParts(
    m.toolName ?? '',
    m.toolArguments,
    m.toolResult,
  );

  /// 行尾增量（`+44 -0`）的**写入侧**版本：口径与主仓
  /// `lib/ui/services/tool_row_facts.dart` 的 `toolDiffStat` 逐字一致。
  ///
  /// - `edit`：`old_text` / `new_text` 的行数 → `+N -M`（只给一侧就只报那一侧）；
  /// - `write`：`content` 的行数 → `+N`；
  /// - 其余工具 / 参数不全 ⇒ 空串（宁缺勿假，`+0 -0` 是假信息）；
  /// - 行数与核心 `_write` 的 `LineSplitter` 同口径：末尾换行不多算一行。
  static String toolDiffStatFromParts(
    String name,
    Map<String, dynamic>? arguments,
  ) {
    final Map<String, dynamic> args = arguments ?? <String, dynamic>{};
    String arg(String key) => (args[key] ?? '').toString();
    switch (name) {
      case 'edit':
        final String oldText = arg('old_text');
        final String newText = arg('new_text');
        final bool hasOld = oldText.isNotEmpty;
        final bool hasNew = args.containsKey('new_text');
        if (!hasOld && !hasNew) return '';
        final int removed = hasOld ? countPreviewLines(oldText) : 0;
        final int added = hasNew ? countPreviewLines(newText) : 0;
        if (added == 0 && removed == 0) return '';
        if (!hasNew) return '-$removed';
        if (!hasOld) return '+$added';
        return '+$added -$removed';
      case 'write':
        if (!args.containsKey('content')) return '';
        final int added = countPreviewLines(arg('content'));
        return added == 0 ? '' : '+$added';
      default:
        return '';
    }
  }

  /// 文本行数（与核心 `LineSplitter` 同口径：空串 0 行、末尾换行不多算一行、
  /// CRLF / CR 与 LF 同权）。与主仓 `countTextLines` 同一份实现。
  static int countPreviewLines(String text) {
    if (text.isEmpty) return 0;
    int lines = 1;
    for (int i = 0; i < text.length; i++) {
      final int c = text.codeUnitAt(i);
      if (c == 0x0A) {
        lines++;
      } else if (c == 0x0D) {
        lines++;
        if (i + 1 < text.length && text.codeUnitAt(i + 1) == 0x0A) i++;
      }
    }
    final int last = text.codeUnitAt(text.length - 1);
    if (last == 0x0A || last == 0x0D) lines--;
    return lines;
  }

  /// [toolLinePreview] 的纯字段形态：旧数据回填时只有详细 payload（没有
  /// `CoreMessage` 实例），也要能按同一口径重算。
  static String toolLinePreviewFromParts(
    String name,
    Map<String, dynamic>? arguments,
    String toolResult,
  ) {
    final Map<String, dynamic> args = arguments ?? <String, dynamic>{};
    String arg(String key) => (args[key] ?? '').toString();

    switch (name) {
      case 'read':
      case 'write':
      case 'edit':
        // read / write 的 schema 键是 `path`，edit 是 `file_path`（见
        // `station_tool_runner.dart` 的工具声明）；两边都认，别再让卡片空着。
        final String filePath = arg('file_path');
        return filePath.isNotEmpty ? filePath : arg('path');
      case 'grep':
        final String pattern = arg('pattern');
        final String path = arg('path');
        if (pattern.isEmpty) return path;
        return path.isEmpty ? pattern : '$pattern  ·  $path';
      case 'terminal':
        // 行里优先给 purpose（模型自述这段命令在做什么）；旧调用没有 purpose 时退回命令原文。
        final String purpose = arg('purpose');
        if (purpose.isNotEmpty) return purpose;
        return arg('cmd').isEmpty ? arg('command') : arg('cmd');
      case 'set':
        return arg('key').isEmpty ? arg('param') : arg('key');
      case 'set_todo_list':
        return arg('content').isEmpty ? arg('action') : arg('content');
      case 'team':
        return arg('description').isEmpty ? arg('action') : arg('description');
      case 'mcp':
        final String tool =
            arg('tool_name').isEmpty ? arg('tool') : arg('tool_name');
        final Object? rawNested = args['arguments'];
        final Map<String, dynamic> nested = rawNested is Map
            ? rawNested.cast<String, dynamic>()
            : <String, dynamic>{};
        final String inner = (nested['cmd'] ??
                nested['command'] ??
                nested['path'] ??
                nested['query'] ??
                '')
            .toString();
        return inner.isEmpty ? tool : '$tool  ·  $inner';
      case 'subagent':
        final String task = arg('task');
        final String reuse = arg('subagent_id');
        final String head = <String>[
          if (reuse.isNotEmpty) '复用 $reuse',
          if (args['background'] == true) '后台',
        ].join(' · ');
        if (task.isEmpty) return head;
        return head.isEmpty ? task : '$head · $task';
      case 'ask_user_question':
        final List<dynamic>? questions = args['questions'] as List<dynamic>?;
        String textOf(dynamic item) => item is Map
            ? (item['question'] ?? '').toString()
            : (item?.toString() ?? '');
        if (questions != null && questions.length > 1) {
          return '共 ${questions.length} 题：${textOf(questions.first)}';
        }
        if (questions != null && questions.length == 1) {
          return textOf(questions.first);
        }
        return arg('question');
      case 'embed_search':
        return arg('query');
      default:
        if (args.isNotEmpty) {
          final Object? first = args.values.first;
          final String text = first?.toString() ?? '';
          if (text.isNotEmpty) return text;
        }
        return _resultPreview(toolResult);
    }
  }

  /// 思考段的一行摘要：**首行**去 markdown 标记后截断 40 字。
  ///
  /// thinking 正文属详细数据（显示行 `content` 置空），但卡片行仍要看得见
  /// 「想了什么」；以前只在内存里留，切一次 agent 就只剩「点击查看详情」。
  static String thinkingLinePreview(String content) {
    // 巨型 thinking 实测单段 10 万+ 字：只看头部窗口，别为 40 字扫全文。
    const int window = 512;
    final String head = content.length > window
        ? content.substring(0, window)
        : content;
    final String line = head
        .split('\n')
        .firstWhere(
          (String l) => l.trim().isNotEmpty,
          orElse: () => head,
        )
        .trim();
    final String cleaned = line
        .replaceAll(RegExp(r'[#*`>|-]'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    const int maxChars = 40;
    return cleaned.length > maxChars
        ? cleaned.substring(0, maxChars)
        : cleaned;
  }

  /// 旧数据回填：给历史显示行补上 `preview` / `diff` / `attachments` 三样摘要。
  ///
  /// 三个来源都曾漏写过：read / write 的键名取错（写进库里的是空串）、thinking
  /// 从未缓存摘要、附件（2026-12）根本就没投影到显示行。补页读到这一页时按详细
  /// 数据重算一次并写回库，之后就是常数；不回填的话，用户切 agent 后看到的历史
  /// 卡片永远空着、用户消息的附件卡永远出不来。
  ///
  /// [limit] 是单次最多补多少条：一页可能有两千行，全部逐条查详细库会拖慢补页；
  /// 没补到的下一页继续（每次只挑出真正为空的，补过就不会再命中）。
  Future<void> backfillPreviews(
    List<Map<String, dynamic>> rows, {
    int limit = 500,
  }) async {
    final List<({int seq, Map<String, Object?> row})> updates =
        <({int seq, Map<String, Object?> row})>[];
    for (final Map<String, dynamic> row in rows) {
      if (updates.length >= limit) break;
      final String kind = '${row['kind'] ?? ''}';
      final bool isTool = kind == 'tool';
      final bool isThinking = kind == 'thinking';
      // 工具行还要看增量（`diff`）有没有：老库只有 preview、没有 diff——
      // 不回填的话那些历史的 `+N -M` 永远缺着（用户 2026-12-06 报的正是这个）
      final bool needPreview =
          (isTool || isThinking) && '${row['preview'] ?? ''}'.isEmpty;
      final bool needDiff = isTool && '${row['diff'] ?? ''}'.isEmpty;
      // 附件只补**气泡类**行：tool / thinking 行由引擎产出，本来就不带附件
      // （附件只挂在用户 / 系统入站那一侧），拿它们去查详细库只是白花一次读。
      //
      // 「缺」按**键不存在或值为 null** 算（任务口径，也是兼容口径）：老版本写的行
      // 根本没有这个键，中间版本 / 只读路径可能留下显式的 null——两种都要能修复。
      // 已知代价：确实没附件的气泡行查完也没有可写的形态（写 null 等于没写），于是
      // 每次补页都会为它们再查一次详细库。实测可接受：500 条无附件老行 10ms、
      // 2000 条 48ms（`detailRow` 是按 id 的键查，不是全文扫描，整轮又被 [limit] 封住）。
      final bool needAttachments =
          !isTool && !isThinking && row['attachments'] == null;
      if (!needPreview && !needDiff && !needAttachments) continue;
      final String id = '${row['msg_id'] ?? ''}';
      if (id.isEmpty) continue;
      final Map<String, dynamic>? detail = await detailRow(id);
      if (detail == null) continue;
      final Map<String, dynamic> payload = Map<String, dynamic>.from(
        detail['payload'] as Map,
      );
      final Map<String, dynamic>? args = (payload['tool_arguments'] as Map?)
          ?.map((Object? k, Object? v) => MapEntry(k.toString(), v));
      bool changed = false;
      if (needPreview) {
        final String preview = isThinking
            ? thinkingLinePreview(payload['content'] as String? ?? '')
            : toolLinePreviewFromParts(
                payload['tool_name'] as String? ?? '',
                args,
                payload['tool_result'] as String? ?? '',
              );
        if (preview.isNotEmpty) {
          row['preview'] = preview;
          changed = true;
        }
      }
      if (needDiff) {
        final String diff = toolDiffStatFromParts(
          payload['tool_name'] as String? ?? '',
          args,
        );
        if (diff.isNotEmpty) {
          row['diff'] = diff;
          changed = true;
        }
      }
      if (needAttachments) {
        // 只回**摘要**（四键、无内容），与写入侧同一个投影；详细 payload 里的
        // 附件本来就可能带内联图像，整份塞进显示行会顶爆分页字节预算。
        final List<Map<String, dynamic>>? attachments =
            attachmentSummaries(payload['attachments']);
        if (attachments != null) {
          row['attachments'] = attachments;
          changed = true;
        }
      }
      if (!changed) continue;
      final num? seq = row['seq'] as num?;
      if (seq == null) continue;
      updates.add((
        seq: seq.toInt(),
        row: Map<String, Object?>.from(row),
      ));
    }
    if (updates.isEmpty) return;
    await database.transaction((Transaction txn) async {
      for (final ({int seq, Map<String, Object?> row}) update in updates) {
        await _display.record(update.seq).put(txn, update.row);
      }
    });
  }

  /// 结果的一句话摘要（对应 UI 侧 `toolResultPreview` 的简化版：
  /// 压平空白、截 200 字符——只在"参数里取不到关键值"的罕见分支用到）。
  static String _resultPreview(String result) {
    final String collapsed = result.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (collapsed.length <= 200) return collapsed;
    return '${collapsed.substring(0, 200)}…';
  }
}

/// 显示行 → API 形态（与 `session_store._messageToJson` 同键集、同默认值）。
///
/// 详细字段（tool_arguments / tool_result / usage / questions…）
/// 回**空默认值**：列表页只给显示数据，重负载由详情端点按 id 即查（F3 接上）。
/// 额外多给两个键：`preview`（工具行一行关键值）与 `seq`（排序游标）。
///
/// `attachments` 是**唯一**一个从显示行里读的重字段——它已被投影成四键摘要
/// （[ConversationDb.attachmentSummaries]，不含文件内容），中栏的附件卡就靠它活着。
/// 老库没有这个键 ⇒ null（不是空列表）：界面按"没有附件"渲染，不报错。
Map<String, dynamic> displayRowToJson(
  Map<String, dynamic> row,
  String agentId,
) {
  final String subagentId = '${row['subagent_id'] ?? ''}';
  final int ts = (row['timestamp'] as num?)?.toInt() ?? 0;
  final String toolName = '${row['tool_name'] ?? ''}';
  final String toolCallId = '${row['tool_call_id'] ?? ''}';
  // sembast 读回来的是 `Object?`（Map 的静态值类型），这里统一过一遍摘要口径：
  // 形状不对（老库 / 手工写坏）同样回 null，绝不能因为一条脏行让整页 500。
  final List<Map<String, dynamic>>? attachments =
      ConversationDb.attachmentSummaries(row['attachments']);
  return <String, dynamic>{
    'id': '${row['msg_id'] ?? ''}',
    'agent_id': agentId,
    'session_id': '${row['session_id'] ?? 'session_default'}',
    'role': '${row['role'] ?? 'agent'}',
    'content': '${row['content'] ?? ''}',
    'timestamp': DateTime.fromMillisecondsSinceEpoch(ts).toIso8601String(),
    'kind': '${row['kind'] ?? 'text'}',
    'tool_name': toolName.isEmpty ? null : toolName,
    'tool_arguments': null,
    'tool_result': '',
    'tool_call_id': toolCallId.isEmpty ? null : toolCallId,
    'usage': null,
    'attachments': attachments,
    'options': const <String>[],
    'answered': row['answered'] == true,
    if (row['llm_hidden'] == true) 'llm_hidden': true,
    if (subagentId.isNotEmpty) ...<String, dynamic>{
      'subagent_id': subagentId,
      'subagent_name': '${row['subagent_name'] ?? ''}',
      'subagent_parent_id': '',
      'subagent_level': (row['subagent_level'] as num?)?.toInt() ?? 0,
    },
    'preview': '${row['preview'] ?? ''}',
    // 行尾增量（`+44 -0`）：显示行自带，切会话 / 重启后不用再点开详情才算得出来
    'diff': '${row['diff'] ?? ''}',
    'seq': (row['seq'] as num?)?.toInt(),
    'is_streaming': false,
  };
}

/// 详细 payload → API 形态（与 `session_store._messageToJson` 同口径的规范化）。
Map<String, dynamic> detailPayloadToJson(Map<String, dynamic> payload) {
  final String toolArgumentsRaw = payload['tool_arguments_raw'] as String? ?? '';
  final String toolResultForModel =
      payload['tool_result_for_model'] as String? ?? '';
  final List<Map<String, dynamic>>? questions = (payload['questions']
          as List<dynamic>?)
      ?.whereType<Map<dynamic, dynamic>>()
      .map(
        (Map<dynamic, dynamic> item) =>
            item.map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
      )
      .toList();
  final String subagentId = payload['subagent_id'] as String? ?? '';
  return <String, dynamic>{
    'id': payload['id'] as String? ?? '',
    'agent_id': payload['agent_id'] as String? ?? '',
    'session_id': payload['session_id'] as String? ?? 'session_default',
    'role': payload['role'] as String? ?? 'agent',
    'content': payload['content'] as String? ?? '',
    'timestamp': _encodeTime(
      _decodeTime(payload['timestamp']) ??
          DateTime.now().millisecondsSinceEpoch,
    ),
    'kind': payload['kind'] as String? ?? 'text',
    'tool_name': payload['tool_name'] as String?,
    'tool_arguments': _mapOrNull(payload['tool_arguments']),
    'tool_result': payload['tool_result'] as String? ?? '',
    'tool_call_id': payload['tool_call_id'] as String?,
    if (toolArgumentsRaw.isNotEmpty) 'tool_arguments_raw': toolArgumentsRaw,
    if (toolResultForModel.isNotEmpty)
      'tool_result_for_model': toolResultForModel,
    'usage': _mapOrNull(payload['usage']),
    'attachments': _listOfMapsOrNull(payload['attachments']),
    'options':
        (payload['options'] as List<dynamic>?)
            ?.map((dynamic e) => e.toString())
            .toList() ??
        const <String>[],
    if (questions != null && questions.isNotEmpty) 'questions': questions,
    'answered': payload['answered'] as bool? ?? false,
    if (payload['llm_hidden'] == true) 'llm_hidden': true,
    if (subagentId.isNotEmpty) ...<String, dynamic>{
      'subagent_id': subagentId,
      'subagent_name': payload['subagent_name'] as String? ?? '',
      'subagent_parent_id': payload['subagent_parent_id'] as String? ?? '',
      'subagent_level': (payload['subagent_level'] as num?)?.toInt() ?? 0,
    },
    // 消息机信封元数据（AC-1 加法键）：只在非空时出现，老消息形状不变。
    if ((payload['source_message_id'] as String? ?? '').isNotEmpty)
      'source_message_id': payload['source_message_id'],
    if ((payload['message_type'] as String? ?? '').isNotEmpty)
      'message_type': payload['message_type'],
    if ((payload['message_subtype'] as String? ?? '').isNotEmpty)
      'message_subtype': payload['message_subtype'],
    if ((payload['inject_mode'] as String? ?? '').isNotEmpty)
      'inject_mode': payload['inject_mode'],
    if ((payload['source_team_id'] as String? ?? '').isNotEmpty)
      'source_team_id': payload['source_team_id'],
    if ((payload['source_agent_id'] as String? ?? '').isNotEmpty)
      'source_agent_id': payload['source_agent_id'],
    if ((payload['source_session_id'] as String? ?? '').isNotEmpty)
      'source_session_id': payload['source_session_id'],
    'is_streaming': false,
  };
}

Map<String, dynamic>? _mapOrNull(Object? value) {
  if (value == null) return null;
  if (value is! Map) throw const FormatException('消息字段类型不符：应为对象');
  return value.map(
    (Object? key, Object? item) => MapEntry(key.toString(), item),
  );
}

List<Map<String, dynamic>>? _listOfMapsOrNull(Object? value) {
  if (value == null) return null;
  if (value is! List) throw const FormatException('消息字段类型不符：应为数组');
  return <Map<String, dynamic>>[
    for (final Object? item in value)
      Map<String, dynamic>.from(item! as Map<dynamic, dynamic>),
  ];
}

String _encodeTime(int ms) =>
    DateTime.fromMillisecondsSinceEpoch(ms).toIso8601String();

int? _decodeTime(Object? value) {
  if (value == null) return null;
  if (value is num) return value.toInt();
  if (value is String && value.isNotEmpty) {
    final String text = value.trim();
    if (RegExp(r'^-?\d+$').hasMatch(text)) return int.tryParse(text);
    return DateTime.tryParse(text)?.millisecondsSinceEpoch;
  }
  return null;
}

/// **库句柄注册表**：按 (dataRoot, agentId) 打开并缓存 [ConversationDb]，
/// 打开时顺带完成 jsonl → db 的一次性迁移（幂等）。
///
/// 所有触库方（FileTreeStore 读写、delegate 只读路由）都走 [open]，
/// 于是"迁移先于任何库使用"这条顺序**不需要**任何启动钩子来保证。
abstract final class ConversationDbRegistry {
  static final Map<String, Future<ConversationDb>> _open =
      <String, Future<ConversationDb>>{};

  /// 打开（或复用）某 agent 的会话库；首次打开时迁移该 agent 的 jsonl。
  static Future<ConversationDb> open(
    TreePaths paths,
    String agentId, {
    void Function(String message)? log,
  }) {
    final String dbPath = pathFor(paths, agentId);
    final Future<ConversationDb>? existing = _open[dbPath];
    if (existing != null) return existing;
    final Future<ConversationDb> future = _openAndMigrate(dbPath, paths, agentId, log);
    _open[dbPath] = future;
    return future;
  }

  static Future<ConversationDb> _openAndMigrate(
    String dbPath,
    TreePaths paths,
    String agentId,
    void Function(String)? log,
  ) async {
    try {
      final ConversationDb db = await ConversationDatabase.open(dbPath);
      await migrateAgentJsonl(paths, agentId, db, log: log);
      return db;
    } catch (_) {
      // 开库/迁移失败：摘除缓存，让下一次调用重试（否则坏 future 永久缓存）。
      _open.remove(dbPath);
      rethrow;
    }
  }

  static String pathFor(TreePaths paths, String agentId) =>
      p.join(paths.agentDataDir(agentId), 'conversation.semdb');

  /// 关闭并摘除句柄（deleteAgent / store.close 用）。
  static Future<void> close(String dbPath) async {
    final Future<ConversationDb>? pending = _open.remove(dbPath);
    if (pending == null) return;
    try {
      await (await pending).close();
    } catch (_) {
      // 已经关了 / 开失败过：摘除即达成目的。
    }
  }

  // ── jsonl 迁移 ──────────────────────────────────────────────────────

  /// 逐会话把 `messages.jsonl` 导入 db，成功后改名 `messages.jsonl.migrated`。
  ///
  /// 幂等：db 里该会话已有显示行 ⇒ 只补改名（上次导入后改名前被硬杀）；
  /// jsonl 不存在 / 已改名 ⇒ 跳过。seq 是 **agent 全局**键：会话按"首条时间戳"
  /// 升序依次接在库当前最大 key 之后；会话内按**文件行序 = append 序**分配。
  static Future<void> migrateAgentJsonl(
    TreePaths paths,
    String agentId,
    ConversationDb db, {
    void Function(String message)? log,
  }) async {
    final Directory agentDir = Directory(paths.agentDataDir(agentId));
    if (!agentDir.existsSync()) return;
    // 先收集"待导入会话"（目录序不稳定，按首条时间戳排，保证 'all' 视图观感一致）
    final List<({String sessionId, int firstTs, List<CoreMessage> messages})>
        pending =
        <({String sessionId, int firstTs, List<CoreMessage> messages})>[];
    for (final FileSystemEntity entity in agentDir.listSync()) {
      if (entity is! Directory) continue;
      final File jsonl = File(p.join(entity.path, 'messages.jsonl'));
      if (!jsonl.existsSync()) continue;
      final String sessionId = p.basename(entity.path);
      if (await db.displayCount(sessionId) > 0) {
        // 已导入过（改名没赶上）：补改名即可。
        await _renameImported(jsonl, log);
        continue;
      }
      final String? text = AtomicFile.readStringOrNullSync(jsonl.path);
      if (text == null || text.isEmpty) {
        await _renameImported(jsonl, log);
        continue;
      }
      final JsonlReadResult result = AtomicFile.decodeJsonl(text);
      if (result.skipped > 0) {
        log?.call(
          '迁移 messages.jsonl 跳过 ${result.skipped} 行坏数据：${jsonl.path}',
        );
      }
      final List<CoreMessage> messages =
          result.records.map(CoreMessage.fromJson).toList();
      pending.add((
        sessionId: sessionId,
        firstTs: messages.isEmpty ? 0 : messages.first.timestamp,
        messages: messages,
      ));
    }
    if (pending.isEmpty) return;
    pending.sort((a, b) => a.firstTs.compareTo(b.firstTs));
    for (final ({String sessionId, int firstTs, List<CoreMessage> messages})
        session
        in pending) {
      await db.appendMigrated(session.messages);
      final File jsonl = File(
        p.join(paths.sessionDir(agentId, session.sessionId), 'messages.jsonl'),
      );
      await _renameImported(jsonl, log);
      log?.call(
        'messages.jsonl 已迁移进会话库：agent=$agentId '
        'session=${session.sessionId}（${session.messages.length} 条）',
      );
    }
  }

  static Future<void> _renameImported(
    File jsonl,
    void Function(String)? log,
  ) async {
    try {
      await jsonl.rename('${jsonl.path}.migrated');
    } catch (error) {
      log?.call('迁移改名失败（不影响数据，下次启动重试）：$error');
    }
  }
}

/// Sembast 打开封装（生产固定 `databaseFactoryIo`；库文件自动建父目录）。
abstract final class ConversationDatabase {
  static Future<ConversationDb> open(String path) async {
    await File(path).parent.create(recursive: true);
    final Database db = await databaseFactoryIo.openDatabase(path);
    return ConversationDb(db, path);
  }
}
