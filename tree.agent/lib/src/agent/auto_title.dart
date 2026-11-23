/// 会话自动命名的纯函数实现（路线 3：规则即时 + LLM 精修）。
///
/// 这里只做字符串处理，不碰 store / 网络 / 广播——接线在 [AgentRuntime]，
/// 因此每个清洗与截断分支都能直接单测（见 `test/auto_title_test.dart`）。
library;

/// 规则标题的中文（CJK）上限。
const int autoTitleMaxChars = 24;

/// 规则标题的拉丁字符上限（按词边界截断）。
const int autoTitleMaxLatinChars = 48;

/// LLM 精修标题的 CJK 上限。
const int autoTitleRefineMaxChars = 16;

/// LLM 精修标题的拉丁字符上限。
const int autoTitleRefineMaxLatinChars = 40;

/// 精修段的 system 提示词（T2 接线时原样使用）。
const String autoTitleSystemPrompt =
    '你是会话标题生成器。根据用户首条消息与助手首轮回复，输出一个能让人一眼认出主题的标题：'
    '只输出一行纯文本，不超过 16 个字，不加引号、句号、序号或“标题：”前缀；'
    '保持用户语言；不编造消息里没有的信息。';

/// 精修段的输入上限：只喂首条用户消息与首轮回复，长会话也保持一次小请求。
const int autoTitleMaxUserChars = 2000;
const int autoTitleMaxReplyChars = 1500;

/// 拼精修提示词（纯函数，便于单测边界截断）。
String buildAutoTitleRefinePrompt({
  required String userMessage,
  required String agentReply,
  int maxUserChars = autoTitleMaxUserChars,
  int maxReplyChars = autoTitleMaxReplyChars,
}) {
  String cut(String text, int limit) {
    final String trimmed = text.trim();
    if (trimmed.length <= limit) return trimmed;
    return trimmed.substring(0, limit);
  }

  return '【用户首条消息】\n${cut(userMessage, maxUserChars)}\n\n'
      '【助手首轮回复】\n${cut(agentReply, maxReplyChars)}\n\n'
      '请输出标题。';
}

/// 从首条用户消息生成规则标题；无法生成时返回空串（调用方保持「新会话」）。
///
/// 规则刻意保守：宁可不出标题，也不把代码块 / 链接 / 纯符号当成标题。
String autoTitleFromMessage(
  String raw, {
  int maxChars = autoTitleMaxChars,
  int maxLatinChars = autoTitleMaxLatinChars,
}) {
  String text = raw;

  // 代码块整段丢弃：首条消息常常是"贴一段代码 + 一句话"，代码不该进标题。
  text = text.replaceAll(RegExp(r'```[\s\S]*?(```|$)'), ' ');
  // 行内代码保留内容（它通常就是主题本身，如 `tree.agent`）。
  text = text.replaceAll('`', '');
  // HTML 标签。
  text = text.replaceAll(RegExp(r'<[^>]+>'), ' ');
  // 图片整体丢弃；链接只保留可见文字。
  text = text.replaceAll(RegExp(r'!\[[^\]]*\]\([^)]*\)'), ' ');
  text = text.replaceAllMapped(
    RegExp(r'\[([^\]]*)\]\([^)]*\)'),
    (Match m) => m.group(1) ?? '',
  );
  // 裸 URL。
  text = text.replaceAll(RegExp(r'https?://\S+'), ' ');
  // @提及（避免误伤邮箱：只认行首或空白后的 @）。
  text = text.replaceAll(RegExp(r'(^|\s)@[\w.\-]+'), ' ');
  // 行首 Markdown 标记：标题符、列表符、引用符、有序列表。
  text = text.replaceAll(RegExp(r'^\s{0,3}#{1,6}\s*', multiLine: true), '');
  text = text.replaceAll(RegExp(r'^\s*[-*+]\s+', multiLine: true), '');
  text = text.replaceAll(RegExp(r'^\s*\d+[.)]\s+', multiLine: true), '');
  text = text.replaceAll(RegExp(r'^\s*>\s*', multiLine: true), '');
  // 空白折叠成单空格。
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();

  text = _stripWeakPrefix(text);
  text = _stripTrailingPunctuation(text);
  if (!_hasMeaningfulText(text)) return '';

  text = _truncateTitle(text, maxChars: maxChars, maxLatinChars: maxLatinChars);
  return _hasMeaningfulText(text) ? text : '';
}

/// 把 LLM 输出清洗成单行标题；空 / 无有效字符时返回空串。
String cleanRefinedTitle(
  String raw, {
  int maxChars = autoTitleRefineMaxChars,
  int maxLatinChars = autoTitleRefineMaxLatinChars,
}) {
  String text = raw.trim();
  if (text.isEmpty) return '';

  // 只取第一行非空内容：模型偶尔会带上解释或换行。
  for (final String line in text.split(RegExp(r'\r?\n'))) {
    if (line.trim().isNotEmpty) {
      text = line.trim();
      break;
    }
  }
  // 「标题：xxx」「**标题**：xxx」这类前缀。
  text = text.replaceFirst(RegExp(r'^(?:\*\*)?标题(?:\*\*)?\s*[:：]\s*'), '');
  text = text.replaceFirst(RegExp(r'^[#>*\-\s]+'), '');
  text = _stripWrappingQuotes(text);
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  text = _stripTrailingPunctuation(text);
  if (!_hasMeaningfulText(text)) return '';

  text = _truncateTitle(text, maxChars: maxChars, maxLatinChars: maxLatinChars);
  return _hasMeaningfulText(text) ? text : '';
}

/// 弱前缀按"长的先匹配"排列，避免「请你」先被「请」吃掉。
const List<String> _weakPrefixes = <String>[
  '麻烦你',
  '你能不能',
  '能不能',
  '请你',
  '帮忙',
  '帮我',
  '麻烦',
  '能否',
  '请',
];

String _stripWeakPrefix(String text) {
  for (final String prefix in _weakPrefixes) {
    if (!text.startsWith(prefix)) continue;
    final String rest = text.substring(prefix.length).trimLeft();
    // 剥离后太短就不剥：否则「请」会把整句都剥没。
    if (rest.runes.length >= 4) return rest;
  }
  return text;
}

String _stripTrailingPunctuation(String text) {
  String result = text.trimRight();
  while (result.isNotEmpty) {
    final String next = result
        .replaceFirst(RegExp(r'[。！？；：，、.!?;:,~～…\s]+$'), '')
        .trimRight();
    if (next == result) break;
    result = next;
  }
  return result;
}

String _stripWrappingQuotes(String text) {
  const List<List<String>> pairs = <List<String>>[
    <String>['「', '」'],
    <String>['『', '』'],
    <String>['“', '”'],
    <String>['‘', '’'],
    <String>['《', '》'],
    <String>['"', '"'],
    <String>["'", "'"],
  ];
  String result = text;
  for (final List<String> pair in pairs) {
    if (result.length <= pair[0].length + pair[1].length) continue;
    if (result.startsWith(pair[0]) && result.endsWith(pair[1])) {
      result = result
          .substring(pair[0].length, result.length - pair[1].length)
          .trim();
    }
  }
  return result;
}

String _truncateTitle(
  String text, {
  required int maxChars,
  required int maxLatinChars,
}) {
  final bool hasCjk = RegExp(
    r'[\u3400-\u9fff\u3040-\u30ff\uac00-\ud7af]',
  ).hasMatch(text);
  if (hasCjk) {
    final List<int> runes = text.runes.toList();
    if (runes.length <= maxChars) return text;
    // 截断点可能正好落在标点上：先清尾部再补省略号（否则会变成"标题，…"）。
    final String cut = _stripTrailingPunctuation(
      String.fromCharCodes(runes.take(maxChars)),
    );
    return '$cut…';
  }
  if (text.length <= maxLatinChars) return text;
  String cut = text.substring(0, maxLatinChars);
  final int space = cut.lastIndexOf(' ');
  // 只在后半段才按词边界回退，避免英文标题被切成一个短词。
  if (space > maxLatinChars ~/ 2) cut = cut.substring(0, space);
  return '${_stripTrailingPunctuation(cut.trimRight())}…';
}

bool _hasMeaningfulText(String text) =>
    RegExp(r'[A-Za-z0-9\u3400-\u9fff]').hasMatch(text);
