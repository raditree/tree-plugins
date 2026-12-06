/// 工具行要用的**派生事实**（纯函数 + 一份进程内缓存）：一个文件 / 行号 / 增量。
///
/// 为什么单独一层：这三样都被两处读——中栏的工具行（[ToolCallCard]）与右栏的详情页
/// （[ToolDetail]），而它们的口径必须一致（行里显示 `harness.js  +44 -0`，详情里
/// 「打开 harness.js」跳到同一行）。放在控件里迟早漂移；这里全是纯函数，可逐条钉住
/// （见 test/tool_row_facts_test.dart）。
///
/// 参数键名以**核心 / tree.agent 的工具 schema** 为准（`plugins/tree.agent/lib/src/tool/
/// station_tool_runner.dart`）：
/// - `read`：`path` / `start_line` / `line_count`
/// - `write`：`path` / `content`
/// - `edit`：`file_path` / `old_text` / `new_text`
/// 这里曾经只认 `file_path`，于是每次 `read` 都取不到路径（行里只剩标签）。
library;

/// 编辑类工具的行尾增量（`+39 -0`）。
///
/// 数据来源只有一个：**assistant 这次工具调用的参数**里的新旧两段文本。核心 `edit`
/// 的结果只有「已替换 N 处」，没有行数，不能当行数来源（也不必去解析结果文本）。
///
/// 行数口径见 [countTextLines]（与核心 `_write` 用的 `LineSplitter` 一致）。
///
/// 取不到必要参数（历史消息里的旧格式、非编辑类工具、参数被模型截断）时返回 null：
/// 行尾宁可什么都不显示，也不显示误导的 `+0 -0`。只拿到一侧时只报告能确定的
/// 那一侧——只有 `old_text` ⇒ `-3`、只有 `new_text` ⇒ `+2`。
String? toolDiffStat(String name, Map<String, dynamic>? args) {
  final Map<String, dynamic> a = args ?? <String, dynamic>{};

  switch (name) {
    case 'edit': {
      final String oldText = _argText(a, 'old_text');
      final String newText = _argText(a, 'new_text');
      // 空 old_text 不可能是真的「查找」（核心要求唯一匹配），按"没给"处理；
      // new_text 故意允许空串——那是删除整段，是有效的一次编辑。
      final bool hasOld = oldText.isNotEmpty;
      final bool hasNew = a.containsKey('new_text');
      if (!hasOld && !hasNew) return null;
      final int removed = hasOld ? countTextLines(oldText) : 0;
      final int added = hasNew ? countTextLines(newText) : 0;
      if (added == 0 && removed == 0) return null;
      if (!hasNew) return '-$removed';
      if (!hasOld) return '+$added';
      return '+$added -$removed';
    }
    case 'write': {
      if (!a.containsKey('content')) return null;
      final int added = countTextLines(_argText(a, 'content'));
      return added == 0 ? null : '+$added';
    }
    default:
      return null;
  }
}

/// 文本的行数口径——与核心 `_write` 的 `LineSplitter` 完全一致。
///
/// - 空串 = 0 行；
/// - **末尾换行符不算多一行**：`"a"` 与 `"a\n"` 都是 1 行；
/// - 空行照算：`"a\n\nb"` = 3 行；
/// - LF / CRLF / CR 同权：`"a\r\nb\r\n"` = 2 行。
///
/// 为什么不用 `split('\n').length`：那会把末尾的 `\n` 算成多一个空行，于是"写入
/// 3 行文本（末尾带换行）"会显示 `+4`，与核心结果里的「已写入 …（N 字节，3 行）」
/// 对不上。
int countTextLines(String text) {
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

/// 参数里的字符串值；键不存在时给空串（"没给"要另外判 `containsKey`）。
String _argText(Map<String, dynamic> args, String key) {
  final dynamic value = args[key];
  return value == null ? '' : value.toString();
}

/// 是不是**文件类**工具（read / write / edit）：只有这三类有"同一个文件"这回事。
bool isFileTool(String name) =>
    name == 'read' || name == 'write' || name == 'edit';

/// 这次调用动的是哪个文件（工作空间相对路径 / 绝对路径原样；空串 = 认不出来）。
///
/// [preview] 是历史**显示行**预生成的一行摘要（列表端点不带 `tool_arguments`，
/// 见 `ChatMessage.preview`）——文件类工具的摘要**就是路径**，所以参数缺失时拿它兜底，
/// 否则切一次会话之后行里连文件名都不剩。
String toolFilePath(
  String name,
  Map<String, dynamic>? args, {
  String preview = '',
}) {
  if (!isFileTool(name)) return '';
  final Map<String, dynamic> a = args ?? <String, dynamic>{};
  final String fromArgs = _argText(a, 'file_path').isNotEmpty
      ? _argText(a, 'file_path')
      : _argText(a, 'path');
  if (fromArgs.trim().isNotEmpty) return fromArgs.trim();
  return isFileTool(name) ? preview.trim() : '';
}

/// 打开这个文件之后要定位到第几行（1 基；0 = 不定位）。
///
/// - `read`：给了 `start_line` 就跳到那里，没给就是 1（从文件开头读，跳过头等于没跳）；
/// - `write`：整篇都是新的，回到第 1 行；
/// - `edit`：**这里给不出**——改动落在第几行要看文件当前内容（见 `buildEditDiff` 的
///   `startLine`，详情页用它），调用方自己算；所以这里回 0。
int toolFileLine(String name, Map<String, dynamic>? args) {
  final Map<String, dynamic> a = args ?? <String, dynamic>{};
  switch (name) {
    case 'read':
      final dynamic start = a['start_line'];
      final int line = start is num ? start.toInt() : 0;
      return line > 0 ? line : 1;
    case 'write':
      return 1;
    default:
      return 0;
  }
}

/// 行尾增量 `+N -M` 的**进程内缓存**（按消息 id）。
///
/// 为什么需要它（用户 2026-12-06：「`+x -x` 不要隔太远，加缓存（不要切一次会话就丢）」）：
/// 增量只能从 `tool_arguments` 算，而切会话后列表端点回的**显示行不带参数**
/// （见 `ChatMessage.preview` 与规格 §3.1.2），于是同一条工具行切回来就没了增量。
/// 消息 id 在库里是稳定的，所以在**消息被构造出来那一刻**把算好的增量记在账上
/// （`ChatMessage` 的构造函数调 [remember]），显示行再渲染时按 id 取回。
///
/// 只活在本进程内（不是持久化）：重启后历史行的参数本来就没了，那时回的是"没有增量"，
/// 与改动前一致——**不编造**。
abstract final class ToolDiffStatCache {
  /// 上限：一次会话几百上千条工具行，一份进程内存得住；超出按最早写入淘汰。
  static const int _maxEntries = 4000;

  static final Map<String, String> _byMessage = <String, String>{};

  /// 这条消息账上记着的增量（没有 ⇒ null）。
  static String? of(String messageId) =>
      messageId.isEmpty ? null : _byMessage[messageId];

  /// 记一次（[stat] 为空 = 这次算不出来，**不覆盖**已有那份）。
  static void remember(String messageId, String? stat) {
    if (messageId.isEmpty || stat == null || stat.isEmpty) return;
    // 重新插入到末尾：常用的条目不会被淘汰
    _byMessage.remove(messageId);
    _byMessage[messageId] = stat;
    while (_byMessage.length > _maxEntries) {
      _byMessage.remove(_byMessage.keys.first);
    }
  }

  /// 清空（测试用：不同用例复用同一个消息 id 时互不串味）。
  static void clear() => _byMessage.clear();

  /// 当前记了多少条（测试与排查用）。
  static int get size => _byMessage.length;
}
