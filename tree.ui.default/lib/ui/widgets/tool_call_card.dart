import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../../io/api_service.dart';
import '../app_radius.dart';
import '../metrics/row_metrics.dart';
import '../models/message.dart';
import '../services/code_highlight.dart';
import '../services/code_highlight_lines.dart';
import '../services/conversation_view.dart';
import '../services/detail_selection.dart';
import '../services/editor_settings.dart';
import '../services/file_open_request.dart';
import '../services/subagent_transcript.dart';
import '../services/tool_change_view.dart';
import '../services/tool_row_facts.dart';
import '../services/workspace_paths.dart';
import 'app_toast.dart';
import 'file_tree_icon.dart';
import 'subagent_process_list.dart';
import 'timeline_row.dart';

/// 一次工具调用的**一行**：图标 + 中文标签 + 关键参数（等宽），行尾给增量 / 转圈 / 箭头。
///
/// 为什么从卡片改成一行：一轮任务里工具调用动辄几十条，"边框 + 两行 + 展开箭头"
/// 会把消息流切成一大堆盒子，用户看不出这一轮到底读了哪些文件、跑了什么命令。
/// 一行之后整轮动作像一份清单，扫一眼就知道发生了什么。
///
/// 完整内容（参数表 + 完整结果）不在中栏展开，而是点这一行 → 右栏「详情」页，
/// 中栏因此永远保持紧凑。
///
/// **纯文本口径**（用户 2026-12-05：「工具由卡片改成纯文本（但要保留各工具前的标识）」）：
/// 这一行没有底、没有壳；悬停 / 选中只换**文字颜色**（[RowInk]），行首那颗彩色图标
/// 一直都在——它是"这一步在干什么（读 / 写 / 跑命令 / 搜）"的唯一标识。
///
/// 版式（用户 2026-12-06 定稿）：**一行**——`命令已执行  <自述>` / `已编辑  <文件>  +6 -1`。
/// 行与行之间的留白由[竖向连接线](TimelineSpine)串起来（那是**连接**，不是层级缩进），
/// 所以行距可以松，却不会读成"硬切开的空白"。
class ToolCallCard extends StatelessWidget {
  final ChatMessage message;

  const ToolCallCard({super.key, required this.message});

  @override
  Widget build(BuildContext context) {
    final ChatMessage m = message;
    final String name = m.toolName ?? '';
    final ToolStyle style = toolStyleOf(name);
    final bool running = m.toolRunning;
    // 文件类工具动的是**哪个文件**（参数缺失的历史显示行按 preview 兜底，见 toolFilePath）
    final String filePath = toolFilePath(name, m.toolArguments, preview: m.preview);
    // 行正文：文件类只给**文件名**（用户 2026-12-06：「文件只留文件名，不带完整路径」）——
    // 一行里塞满 `proj/app/lib/src/...` 会把后面真正要看的东西挤出屏幕；
    // 完整路径留在悬停提示与详情页里。
    final String value =
        filePath.isEmpty ? toolLineValue(m) : workspacePathName(filePath);
    // 增量：有参数就现算（顺手记账）；显示行没参数时用**写入侧落库的那一份**
    // （`m.diff`，切会话 / 重启都还在），最后才退回本进程的缓存。
    final String? diff = toolDiffStat(name, m.toolArguments) ??
        (m.diff.isNotEmpty ? m.diff : ToolDiffStatCache.of(m.id));
    // 点这一行就是"打开那个文件"的（read / write）：文件名带下划线，像用户给的图那样
    // 一眼看出它是**可以去文件的入口**。edit 不加：它点开是详情页（看 diff），
    // 给个链接样式会误导。
    final bool opensFile = name == 'read' || name == 'write';

    return ListenableBuilder(
      // 选中态（DetailSelection）+ 文件名颜色（EditorSettings：「设置 → 编辑器」可改）
      listenable: Listenable.merge(<Listenable>[
        DetailSelection.instance,
        EditorSettings.instance,
      ]),
      builder: (BuildContext context, Widget? child) {
        final ColorScheme cs = Theme.of(context).colorScheme;
        final bool isSelected = DetailSelection.instance.selectedId == m.id;
        // 高亮墨色**不再跟主题色走**（用户 2026-12-06：「点击工具查看详情后文本变绿不是
        // 很好看」）：行内文字的高亮色取「设置 → 编辑器 → 文本高亮」（出厂白），
        // 文件名与「打开 <文件名>」按钮取另一项「文件名高亮」（出厂 #6FB8F1）。
        final Color fileNameColor = EditorSettings.instance.fileNameColor;
        // 纯文本时间线的一行：没有卡片壳（无 Material / 无圆角 / 无横向内边距），
        // 也没有整行薄涂——悬停与选中只让字变色（行首图标照旧全彩）。
        return TimelineRow(
          selected: isSelected,
          onTap: () => _handleRowTap(m),
          builder: (BuildContext context, RowEmphasis emphasis) {
            final RowInk ink = RowInk.of(context, emphasis);
            TextStyle valueStyle(Color color) => TextStyle(
              fontSize: RowStyle.rowFontSize,
              height: RowStyle.rowHeight,
              fontFamily: 'Consolas',
              fontFamilyFallback: const <String>[
                'Cascadia Mono',
                'monospace',
              ],
              color: color,
            );
            final Widget valueText = Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: valueStyle(ink.value()),
            );
            return Row(
              children: <Widget>[
                Icon(
                  style.icon,
                  size: RowStyle.rowIconSize,
                  color: emphasis == RowEmphasis.normal
                      ? style.color.withValues(alpha: 0.75)
                      : style.color,
                ),
                const SizedBox(width: 8),
                Text(
                  // 文件动作 / 命令说完成时（已读取 / 已编辑 / 命令已执行），
                  // 其余工具保留分类名
                  toolActionLabel(name, done: !running),
                  style: TextStyle(
                    fontSize: RowStyle.rowFontSize,
                    height: RowStyle.rowHeight,
                    fontWeight: FontWeight.w600,
                    color: ink.label,
                  ),
                ),
                const SizedBox(width: 8),
                if (value.isEmpty)
                  const Spacer()
                else if (filePath.isEmpty)
                  // 非文件类：正文自己吃掉剩余宽度（命令 / 查询词需要地方铺开）
                  Expanded(child: valueText)
                else
                  // 文件类：**文件名与增量挤在一起**（用户 2026-12-06：「+x -x 不要隔太远」）。
                  // 外层 Expanded 只负责占住剩余宽度，内层是 min 尺寸的 Row，
                  // 所以增量紧跟在文件名后面，而不是被推到行尾。
                  Expanded(
                    child: Row(
                      children: <Widget>[
                        // 文件标识：与右栏文件树同一套类型图标（灰、跟主题走，靠形状区分类型）
                        Icon(
                          fileTreeVisualFor(filePath).icon,
                          size: RowStyle.rowIconSize - 2,
                          color: fileTreeIconColor(cs),
                        ),
                        const SizedBox(width: 5),
                        Flexible(
                          // 文件名用**文件名高亮色**（设置里那一项）：常态压暗一档，
                          // 悬停 / 选中回到满色——文字色的呼应还在，但不跟主题色走。
                          // 这里**不挂 Tooltip**：一条会话里工具行动辄几十条，每行一个
                          // overlay 级提示会把语义树撑爆（visual_row_test 现场：
                          // "traversalParentIdentifier must be unique"）；完整路径在详情页。
                          //
                          // `edit` 行**只有文件名**是"去文件"的入口（点行内其它地方照旧进
                          // 详情页），所以这里单独包一层点击并换成手型光标（用户 2026-12-06：
                          // 「edit 改成点文件名打开文件并定位到对应行（对应行要框选），否则打开
                          // 详情页」）。
                          child: MouseRegion(
                            cursor: name == 'edit'
                                ? SystemMouseCursors.click
                                : MouseCursor.defer,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: name == 'edit'
                                  ? () => _openFileForEdit(m)
                                  : null,
                              child: Text(
                                value,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: valueStyle(
                                  emphasis == RowEmphasis.normal
                                      ? fileNameColor.withValues(alpha: 0.92)
                                      : fileNameColor,
                                ).copyWith(
                                  // 下划线 = "点得到"（三个文件类工具的文件名都能开到文件）
                                  decoration: opensFile
                                      ? TextDecoration.underline
                                      : null,
                                  decorationColor: fileNameColor.withValues(
                                    alpha: 0.55,
                                  ),
                                  decorationThickness: 1,
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (diff != null) ...<Widget>[
                          const SizedBox(width: 8),
                          _diffStat(
                            diff,
                            muted: emphasis == RowEmphasis.normal,
                            messageId: m.id,
                          ),
                        ],
                      ],
                    ),
                  ),
                if (diff != null && filePath.isEmpty) ...<Widget>[
                  const SizedBox(width: 8),
                  _diffStat(
                    diff,
                    muted: emphasis == RowEmphasis.normal,
                    messageId: m.id,
                  ),
                ],
                const SizedBox(width: 6),
                if (running)
                  SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: style.color,
                    ),
                  )
                else
                  // 行尾标记：`>` = 点开右栏（详情页 / 文件页，见 [_handleRowTap]；
                  // 与折叠组控制条同一口径，纯文本口径下不再用图标箭头）
                  Text(
                    '>',
                    key: ValueKey<String>('tool-row-marker-${m.id}'),
                    style: TextStyle(
                      fontSize: RowStyle.markerFontSize,
                      height: RowStyle.markerHeight,
                      fontWeight: FontWeight.w600,
                      color: ink.marker,
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }
}

/// 点这一行要做什么。
///
/// 用户 2026-12-06 的定稿分两步：
/// 1. `read` / `write` **整行点击**就进右栏「文件」页打开它（`read` 定位到 `start_line`）；
/// 2. `edit` **点文件名**才打开文件并定位到这次改动的那一行（**框选整行**），点行内其它
///    地方照旧进详情页（diff 在那里看）。
///
/// 打开失败（认不出路径 / 右栏没有工作区作用域）就退回详情页——点了没反应比走错路更糟。
void _handleRowTap(ChatMessage m) {
  final String name = m.toolName ?? '';
  if (name == 'read' || name == 'write') {
    final String path = toolFilePath(name, m.toolArguments, preview: m.preview);
    if (path.isNotEmpty &&
        FileOpenRequest.instance.open(
          path,
          line: toolFileLine(name, m.toolArguments),
          // read 是"看这一处"，到位后框住那一行；write 是整篇新写，框第 1 行没意义
          selectLine: name == 'read',
        )) {
      return;
    }
  }
  DetailSelection.instance.toggle(m);
}

/// `edit` 行点文件名：打开文件并**定位到这次改动的那一行**（并框选它）。
///
/// 行号这里算不出来——它要拿磁盘当前内容去定位 `new_text`（详情页的
/// `buildEditDiff` 才做这件事）。所以把**锚点文本**交给右栏：查看器加载完内容后
/// 自己 indexOf 一次（[FileViewerState.revealLine] 的 `needle`）。
///
/// 返回 false（认不出路径 / 右栏没有作用域）时退回详情页，不装作"打开了"。
void _openFileForEdit(ChatMessage m) {
  final String path = toolFilePath('edit', m.toolArguments, preview: m.preview);
  if (path.isEmpty) {
    DetailSelection.instance.toggle(m);
    return;
  }
  final Map<String, dynamic> args = m.toolArguments ?? <String, dynamic>{};
  final String newText = (args['new_text'] ?? '').toString();
  final String oldText = (args['old_text'] ?? '').toString();
  final String needle = newText.isNotEmpty ? newText : oldText;
  if (FileOpenRequest.instance.open(
    path,
    needle: needle,
    selectLine: true,
  )) {
    return;
  }
  DetailSelection.instance.toggle(m);
}

/// 行尾增量 `+6 -1`：加行绿、删行红（与详情页 diff 的 `_buildDiffRow` 同一套颜色）。
///
/// [muted] = 常态（未悬停 / 未选中）时压暗一档，免得每一行都在喊；强调态回到满色。
/// [messageId] 进 key：同一屏上会有很多条增量，测试与定位都靠它取这一条。
Widget _diffStat(String stat, {required bool muted, required String messageId}) {
  const Color added = Color(0xFF3FB950);
  const Color removed = Color(0xFFE05252);
  final List<TextSpan> parts = <TextSpan>[];
  for (final String part in stat.split(' ')) {
    if (part.isEmpty) continue;
    final Color? color = part.startsWith('+')
        ? added
        : (part.startsWith('-') ? removed : null);
    parts.add(
      TextSpan(
        text: parts.isEmpty ? part : ' $part',
        style: TextStyle(
          color: color?.withValues(alpha: muted ? 0.8 : 1),
        ),
      ),
    );
  }
  return Text.rich(
    TextSpan(children: parts),
    key: ValueKey<String>('tool-diff-$messageId'),
    style: const TextStyle(
      fontSize: RowStyle.monoFontSize,
      height: RowStyle.monoHeight,
      fontFamily: 'Consolas',
      fontFamilyFallback: <String>['Cascadia Mono', 'monospace'],
    ),
  );
}

/// 工具的中文短名：一行行首的标签（也是详情页标题）
String toolLabel(String name) {
  switch (name) {
    case 'read':
      return '读取';
    case 'grep':
      return '搜索';
    case 'write':
      return '写入';
    case 'edit':
      return '编辑';
    case 'terminal':
      return '运行命令';
    case 'set':
      return '设置';
    case 'set_todo_list':
      return '待办';
    case 'team':
      return '团队';
    case 'subagent':
      // 用户定稿口径：召一个**临时员工**（会话内、继承配置、可复用、可再派发）
      return '临时员工';
    case 'mcp':
      return 'MCP';
    case 'embed_search':
      return '语义搜索';
    case 'ask_user_question':
      return '提问';
    case 'help':
      return '帮助';
    case 'refresh':
      return '刷新';
    default:
      return name.isEmpty ? '工具' : name;
  }
}

/// 行首**动作**文案（完成时口径，用户 2026-12-05 / 2026-12-06）：
/// 动作类工具说"已经做完的事"——文件动作 `已读取` / `已编辑` / `已写入`，
/// 命令 `命令已执行`，搜索 `已搜索`（跑着时 `读取中` / `命令执行中`…）；
/// 其余工具保留分类名（`MCP` / `团队` / `临时员工` 是名词短语，加"已"读不通）。
String toolActionLabel(String name, {required bool done}) {
  switch (name) {
    case 'read':
      return done ? '已读取' : '读取中';
    case 'edit':
      return done ? '已编辑' : '编辑中';
    case 'write':
      return done ? '已写入' : '写入中';
    case 'grep':
      return done ? '已搜索' : '搜索中';
    case 'embed_search':
      return done ? '已搜索' : '搜索中';
    case 'terminal':
      return done ? '命令已执行' : '命令执行中';
    default:
      return toolLabel(name);
  }
}

/// 一行的正文：这条工具调用最关键的那个参数（路径 / 命令 / 查询词…）。
///
/// 取不到关键参数时退回结果的一句话——宁可显示"改了什么"，也别留一行空白。
///
/// **显示行**（列表端点，规格 §3.1.2）不带 `tool_arguments`：这一行直接用
/// 写入侧预生成的 `preview`（与这里同口径前移），不再现场取参数。
String toolLineValue(ChatMessage m) {
  final Map<String, dynamic>? rawArgs = m.toolArguments;
  if ((rawArgs == null || rawArgs.isEmpty) && m.preview.isNotEmpty) {
    return m.preview;
  }
  final String name = m.toolName ?? '';
  final Map<String, dynamic> args = m.toolArguments ?? <String, dynamic>{};
  String arg(String key) => (args[key] ?? '').toString();

  switch (name) {
    case 'read':
    case 'write':
    case 'edit':
      // read / write 的 schema 键是 `path`，edit 是 `file_path`（见核心 /
      // tree.agent 的工具声明）；两边都认，否则读取/写入卡片只剩标签两个字。
      final String filePath = arg('file_path');
      return filePath.isNotEmpty ? filePath : arg('path');
    case 'grep': {
      final String pattern = arg('pattern');
      final String path = arg('path');
      if (pattern.isEmpty) return path;
      return path.isEmpty ? pattern : '$pattern  ·  $path';
    }
    case 'terminal': {
      // 行里优先给 purpose（模型自述这段命令在做什么），命令原文留在详情页；
      // 历史调用没有 purpose 时退回命令原文。
      final String purpose = arg('purpose');
      if (purpose.isNotEmpty) return purpose;
      return arg('cmd').isEmpty ? arg('command') : arg('cmd');
    }
    case 'set':
      final String key = arg('key').isEmpty ? arg('param') : arg('key');
      return key;
    case 'set_todo_list':
      return arg('content').isEmpty ? arg('action') : arg('content');
    case 'team':
      return arg('description').isEmpty ? arg('action') : arg('description');
    case 'mcp': {
      final String tool = arg('tool_name').isEmpty ? arg('tool') : arg('tool_name');
      final Map<String, dynamic> nested =
          (args['arguments'] as Map<String, dynamic>?)?.cast<String, dynamic>() ??
              <String, dynamic>{};
      final String inner = (nested['cmd'] ??
              nested['command'] ??
              nested['path'] ??
              nested['query'] ??
              '')
          .toString();
      return inner.isEmpty ? tool : '$tool  ·  $inner';
    }
    case 'subagent': {
      // 一行要能看出"谁在干、是不是复用、是不是后台"；task 太长时由行本身省略号收尾。
      final String task = arg('task');
      final String reuse = arg('subagent_id');
      final String head = <String>[
        if (reuse.isNotEmpty) '复用 $reuse',
        if (args['background'] == true) '后台',
      ].join(' · ');
      if (task.isEmpty) return head;
      return head.isEmpty ? task : '$head · $task';
    }
    case 'ask_user_question': {
      // 多问题：行里给"共 N 题 + 第一问题面"，一眼看得出这次问了一串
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
    }
    case 'embed_search':
      return arg('query');
    default:
      // 通用工具：第一个参数当正文，没有就给结果摘要
      if (args.isNotEmpty) {
        final dynamic first = args.values.first;
        final String text = first?.toString() ?? '';
        if (text.isNotEmpty) return text;
      }
      return toolResultPreview(m.toolResult);
  }
}

/// 结果的单行摘要（把换行压成空格）
String toolResultPreview(String result) {
  final String trimmed = extractReadableResult(result).trim();
  if (trimmed.isEmpty) return '';
  return trimmed.replaceAll(RegExp(r'\s+'), ' ');
}

/// ANSI / VT 控制序列（CSI、OSC、两字符转义）。
///
/// pwsh / git / dart 等的彩色输出会往 stdout 里写这些字节（如 `ESC[32;1m`）；执行层
/// **故意保留原始字节**（见 tree_local_exec 的约定），所以它们会一路带到详情页——按普通
/// 文本渲染时 ESC(0x1B) 变成乱码方块、`[32;1m` 原样漏出来。展示前用这个正则统一剥掉，
/// 只影响显示，不动喂给模型的文本与磁盘上的原始结果。
final RegExp _ansiEscape = RegExp(
  r'\x1b\[[0-9;?]*[ -/]*[@-~]' // CSI：ESC [ 参数 中间字节 终结字节
  r'|\x1b\][^\x07]*(?:\x07|\x1b\\)' // OSC：ESC ] 文本 … BEL / ST
  r'|\x1b[@-Z\\-_]', // 两字符转义：ESC + 单个强字符
);

/// 从工具结果字符串里提取人类可读内容（并剥掉 ANSI 控制序列，避免详情页乱码）。
///
/// 核心的 str(result) 可能是 JSON、Python dict 字符串或纯文本；提取
/// content / output / result / message / text 之一，解析失败就原样返回。
String extractReadableResult(String raw) {
  return _readableField(raw).replaceAll(_ansiEscape, '');
}

String _readableField(String raw) {
  final Map<String, dynamic>? parsed = tryDecodeMap(raw);
  if (parsed == null) return raw;
  for (final String key in <String>[
    'content',
    'output',
    'result',
    'message',
    'text',
  ]) {
    final dynamic value = parsed[key];
    if (value != null && value.toString().isNotEmpty) return value.toString();
  }
  final dynamic err = parsed['error'];
  // **空串不是错误**：站点族（`plugin.*`）的回包形状固定带 `error` / `code` 键，
  // 成功时它们是**空串**，如 `{"ok":true,…,"error":"","code":""}`；而这类回包又
  // 没有 content/output/result/message/text 任何一个可读键，于是旧判据（只看非
  // null）把**每一次成功**都渲染成 "错误: "（2026-11-29 现场：plugin_hot_restart
  // 的详情永远只有一句"错误: "）。空串时落回原文，至少能看到真实回包。
  final String errText = err == null ? '' : err.toString().trim();
  if (errText.isNotEmpty) return '错误: $errText';
  return raw;
}

/// 把工具结果解析成 map（兼容 JSON 与 Python dict 字符串）
Map<String, dynamic>? tryDecodeMap(String raw) {
  try {
    final Object? decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
  } catch (_) {
    try {
      final String fixed = raw
          .replaceAll(RegExp(r"(?<!\\)'"), '"')
          .replaceAll(RegExp(r'\bTrue\b'), 'true')
          .replaceAll(RegExp(r'\bFalse\b'), 'false')
          .replaceAll(RegExp(r'\bNone\b'), 'null');
      final Object? decoded = jsonDecode(fixed);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {
      return null;
    }
  }
  return null;
}

/// 工具样式（图标 + 配色）。
///
/// 配色是"分类提示"而不是装饰：读取偏蓝、写入/编辑偏绿、命令偏灰、提问偏粉——
/// 一行行扫过去时靠颜色就能分出这一轮是在读、在改还是在跑命令。
class ToolStyle {
  final IconData icon;
  final Color color;

  const ToolStyle(this.icon, this.color);
}

const Color _blue = Color(0xFF2563EB);
const Color _green = Color(0xFF16A34A);
const Color _orange = Color(0xFFEA580C);
const Color _purple = Color(0xFF7C3AED);
const Color _teal = Color(0xFF0D9488);
const Color _pink = Color(0xFFDB2777);
const Color _grey = Color(0xFF64748B);

/// 详情页代码块（内容 / diff / 执行结果）的字体回退栈。
///
/// 主字体 Consolas 只覆盖拉丁/数字（等宽 ⇒ 表格、缩进照旧对齐），汉字不在其字形内，
/// 会依次回退到 Cascadia Mono → 微软雅黑（与全局正文同一套中文字体，见 main.dart），
/// 这样中英混排时中文不再落到某个随机系统字体、观感跟界面其它文字统一。
const List<String> _codeFontFallback = <String>[
  'Cascadia Mono',
  'Microsoft YaHei',
  'PingFang SC',
  'Noto Sans CJK SC',
  'monospace',
];

/// 详情页里"内容 / diff"那几段的等宽样式（与源码视图同一套字体回退）。
const TextStyle _codeStyle = TextStyle(
  fontFamily: 'Consolas',
  fontFamilyFallback: _codeFontFallback,
  fontSize: 11.5,
  height: 1.35,
);

/// 按工具名返回定制样式（认不出来给通用扳手）
ToolStyle toolStyleOf(String name) {
  switch (name) {
    case 'help':
      return const ToolStyle(Icons.help_outline, _blue);
    case 'set':
      return const ToolStyle(Icons.tune, _orange);
    case 'refresh':
      return const ToolStyle(Icons.refresh, _green);
    case 'mcp':
      return const ToolStyle(Icons.extension, _purple);
    case 'team':
      return const ToolStyle(Icons.groups, _teal);
    case 'set_todo_list':
      return const ToolStyle(Icons.checklist, _teal);
    case 'ask_user_question':
      return const ToolStyle(Icons.question_answer, _pink);
    case 'read':
      return const ToolStyle(Icons.description_outlined, _blue);
    case 'grep':
      return const ToolStyle(Icons.manage_search, _teal);
    case 'write':
      return const ToolStyle(Icons.note_add_outlined, _green);
    case 'edit':
      return const ToolStyle(Icons.edit_outlined, _green);
    case 'terminal':
      return const ToolStyle(Icons.terminal, _grey);
    case 'embed_search':
      return const ToolStyle(Icons.search, _teal);
    default:
      return const ToolStyle(Icons.build_outlined, _grey);
  }
}

/// 工具详情的正文：参数表 + **变更**（write 的内容 / edit 的 diff）+ **完整**执行结果
/// （右栏「详情」页用）。
///
/// 不在这里做高度截断：详情页整体可滚动，截断是"中栏一行 + 想细看"的路由要解决的
/// 问题，一个专门的详情页不该再把内容藏起来。
///
/// 「变更」这一段（用户 2026-10-04：「写入的具体内容呢？编辑做成 diff 的输出格式（最好带少量
/// 几行上下文方便用户阅读）」）：
/// - `write`：内容直接摊开（[buildWriteContent]，太长时截断并如实标注）；
/// - `edit`：**带上下文的变更块**（[buildEditDiff]）——`-` 旧行 / `+` 新行 / 无前缀是上下文，
///   上下文是去**当前磁盘内容**里按这次调用的 `new_text` 定位后取的（所以是"这次改动在文件里
///   长什么样"，不是把两段原文并排贴出来）；定位不到就如实说明并退回参数视图。
class ToolDetail extends StatefulWidget {
  const ToolDetail({
    super.key,
    required this.message,
    this.workspaceId = '',
    this.teamId = '',
  });

  final ChatMessage message;

  /// 工作空间 id / 团队 id：`edit` 要读一次当前文件才能给出带上下文的 diff。
  /// 空 = 不去读（直接走参数视图；测试与无上下文场景用）。
  final String workspaceId;
  final String teamId;

  @override
  State<ToolDetail> createState() => _ToolDetailState();
}

class _ToolDetailState extends State<ToolDetail> {
  /// 当前磁盘内容（只有 `edit` 会去读；null = 没读 / 还没读完）。
  String? _fileText;

  /// 正在读文件。
  bool _loading = false;

  /// 读不到文件的可读原因（读失败才非空）。
  String? _loadError;

  String get _name => widget.message.toolName ?? '';

  @override
  void initState() {
    super.initState();
    unawaited(_loadFileForDiff());
  }

  @override
  void didUpdateWidget(covariant ToolDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 详情页跟着中栏的选中项走：换了一条（或同一条从"执行中"变成"完成"）就重算
    if (oldWidget.message.id != widget.message.id) {
      _fileText = null;
      _loadError = null;
      unawaited(_loadFileForDiff());
    }
  }

  /// `edit`：读一次当前文件内容，好把这次替换放回上下文里显示。
  Future<void> _loadFileForDiff() async {
    if (_name != 'edit') return;
    final String path = _filePath;
    if (widget.workspaceId.isEmpty || path.isEmpty) return;
    setState(() => _loading = true);
    try {
      final String text = await ApiService.getFileContent(
        widget.workspaceId,
        path,
        teamId: widget.teamId,
      );
      if (!mounted) return;
      setState(() {
        _fileText = text;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadError = '读不到这个文件（可能已改名 / 删除，或工作空间不可用）：$error';
        _loading = false;
      });
    }
  }

  /// 这次 `edit` 的变更块（拿不到就是 null：读不到、定位不到、或不是 edit）。
  ToolDiffHunk? _hunk() {
    if (_name != 'edit' || _fileText == null) return null;
    final Map<String, dynamic> args = widget.message.toolArguments ?? const <String, dynamic>{};
    return buildEditDiff(
      fileText: _fileText!,
      oldText: (args['old_text'] ?? '').toString(),
      newText: (args['new_text'] ?? '').toString(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final ChatMessage m = widget.message;
    final String name = _name;
    final ToolDiffHunk? fileHunk = _hunk();
    // 翻历史：文件之后又被改过 ⇒ 读出来的当前内容里定位不到，退回"只用调用参数"的退化变更块
    ToolDiffHunk? argsHunk;
    if (name == 'edit' && fileHunk == null && !_loading) {
      final Map<String, dynamic> args =
          m.toolArguments ?? const <String, dynamic>{};
      argsHunk = buildEditDiffFromArgs(
        oldText: (args['old_text'] ?? '').toString(),
        newText: (args['new_text'] ?? '').toString(),
      );
    }
    final bool hasChange = fileHunk != null || argsHunk != null;
    final List<Widget> params = _buildParams(
      context,
      name,
      m.toolArguments,
      hasDiff: hasChange,
    );
    final Widget? change = _buildChange(context, name, fileHunk, argsHunk);
    final Widget? openFile = _buildOpenFileButton(context, fileHunk);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        // 「打开 <文件名>」放在最上面：点它就在右栏「文件」页打开这个文件并定位到行
        // （用户 2026-12-06：「详情页增加「打开 <file_name>」按钮，在「文件」页打开对应
        // 文件并导航到对应行」）——不放最底下，是因为 diff 长的时候要一路滚回去才点得到
        if (openFile != null) ...<Widget>[
          openFile,
          const SizedBox(height: 12),
        ],
        if (params.isNotEmpty) ...<Widget>[
          _sectionLabel(context, '调用参数'),
          const SizedBox(height: 6),
          ...params,
          const SizedBox(height: 16),
        ],
        if (change != null) ...<Widget>[
          _sectionLabel(context, '变更'),
          const SizedBox(height: 6),
          change,
          const SizedBox(height: 16),
        ],
        // 临时员工：它的过程**不进主消息流**，就在这里看（用户 2026-10-04：
        // 「subagent 的工具调用就在 subagent 的调用工具详情里看」）
        if (name == 'subagent') ...<Widget>[
          _sectionLabel(context, '这次调用召来的临时员工'),
          const SizedBox(height: 6),
          ListenableBuilder(
            listenable: SubagentTranscript.instance,
            builder: (BuildContext context, Widget? child) =>
                _buildSubagentTranscript(context, m),
          ),
          const SizedBox(height: 16),
        ],
        _sectionLabel(context, '执行结果'),
        const SizedBox(height: 6),
        if (m.toolRunning)
          Row(
            children: <Widget>[
              const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Text(
                '工具执行中，请稍候…',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          )
        else
          _buildResult(context, name, m.toolResult),
      ],
    );
  }

  /// 这次调用动的是哪个文件（工作空间相对路径；空串 = 认不出来 / 不是文件类工具）。
  ///
  /// 参数缺失的历史显示行按 `preview` 兜底（列表端点不带 `tool_arguments`，见
  /// `ChatMessage.preview`）——否则切一次会话之后，详情页连"打开哪个文件"都不知道。
  String get _filePath =>
      toolFilePath(_name, widget.message.toolArguments,
          preview: widget.message.preview);

  /// 详情页顶上的「打开 <文件名>」：在右栏「文件」页打开同一个文件，并**定位到这次改动的行**。
  ///
  /// 行号来源：
  /// - `edit`：[fileHunk] 的 `startLine`——它是拿**磁盘当前内容**定位 `new_text` 得到的，
  ///   也就是这次改动现在落在第几行；定位不到（文件之后又被改过 / 读不到）就只开文件不跳；
  /// - `read` / `write`：见 [toolFileLine]（`read` 用 `start_line`，`write` 回第 1 行）。
  ///
  /// 返回 null = 不是文件类工具 / 认不出路径（那一行本来也没有"打开"可言）。
  Widget? _buildOpenFileButton(BuildContext context, ToolDiffHunk? fileHunk) {
    final String path = _filePath;
    if (!isFileTool(_name) || path.isEmpty) return null;
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String fileName = workspacePathName(path);
    final FileTreeVisual visual = fileTreeVisualFor(path);
    final int line = _name == 'edit'
        ? (fileHunk?.startLine ?? 0)
        : toolFileLine(_name, widget.message.toolArguments);
    return Align(
      alignment: Alignment.centerLeft,
      child: ListenableBuilder(
        listenable: EditorSettings.instance,
        builder: (BuildContext context, Widget? child) {
          // 文件名用**设置里那一项颜色**（出厂 #6FB8F1），不再借主题色（默认荧光绿）：
          // 文件名的颜色与"全局高亮"是两件事，用户 2026-12-06 要求拆开
          final Color fileNameColor = EditorSettings.instance.fileNameColor;
          return Tooltip(
            message: line > 0 ? '$path:$line' : path,
            waitDuration: const Duration(milliseconds: 400),
            child: OutlinedButton.icon(
              key: const ValueKey<String>('tool-detail-open-file'),
              onPressed: () {
                if (FileOpenRequest.instance.open(path, line: line)) return;
                // 开不了（认不出路径 / 右栏没有工作区作用域）：如实说，不装作点了就好
                if (context.mounted) {
                  AppToast.warning(
                    context,
                    '无法在「文件」页打开：$path（可能不在当前工作空间里）',
                  );
                }
              },
              icon: Icon(visual.icon, size: 14, color: fileNameColor),
              label: Text(
                '打开 $fileName',
                style: TextStyle(fontSize: 12, color: fileNameColor),
              ),
              style: OutlinedButton.styleFrom(
                foregroundColor: fileNameColor,
                side: BorderSide(color: cs.outlineVariant),
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                minimumSize: const Size(0, 28),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 按工具类型构建参数展示（人类可读，非原始 JSON）
  List<Widget> _buildParams(
    BuildContext context,
    String name,
    Map<String, dynamic>? rawArgs, {
    bool hasDiff = false,
  }) {
    final Map<String, dynamic> args = rawArgs ?? <String, dynamic>{};
    String arg(String key) => (args[key] ?? '').toString();
    switch (name) {
      case 'read':
        // `read` 的 schema 键是 `path`（不是 `file_path`，见 station_tool_runner 的声明）：
        // 只认 `file_path` 时这里永远是"-"，而这一行正是详情页里说"改的是哪个文件"的地方
        return <Widget>[_paramRow(context, '文件', _filePath)];
      case 'write':
        // 内容本身在「变更」一段里摊开了，这里只留文件与体量摘要
        return <Widget>[
          _paramRow(context, '文件', _filePath),
          _paramRow(context, '内容长度', '${arg('content').length} 字符'),
        ];
      case 'edit':
        // 键名与核心 edit schema 对齐（station_tool_runner 的 `edit`）。
        // 有变更块时**不再并列「查找 / 替换」两段原文**（那是"两段碎片"，读不出它在文件哪儿）；
        // 定位不到（文件后来又被改过 / 读不到）才退回这两行，并如实说明。
        if (hasDiff) {
          return <Widget>[_paramRow(context, '文件', _filePath)];
        }
        return <Widget>[
          _paramRow(context, '文件', _filePath),
          _paramRow(context, '查找', _truncate(arg('old_text'), 400)),
          _paramRow(context, '替换', _truncate(arg('new_text'), 400)),
        ];
      case 'terminal':
        final String cmd = arg('cmd').isEmpty ? arg('command') : arg('cmd');
        return <Widget>[_paramRow(context, '命令', cmd)];
      case 'set':
        final String key = arg('key').isEmpty ? arg('param') : arg('key');
        return <Widget>[
          _paramRow(context, '参数', key),
          _paramRow(context, '值', arg('value')),
        ];
      case 'set_todo_list':
        final List<Widget> rows = <Widget>[
          _paramRow(context, '操作', arg('action')),
        ];
        final List<dynamic>? todos = args['todos'] as List<dynamic>?;
        if (todos != null && todos.isNotEmpty) {
          rows.add(_paramRow(context, '任务项数', todos.length.toString()));
        }
        if (arg('action') == 'update') {
          rows.add(_paramRow(context, '目标 id', arg('todo_id')));
        }
        return rows;
      case 'team':
        final List<Widget> rows = <Widget>[
          _paramRow(context, '操作', arg('action')),
        ];
        if (arg('member_id').isNotEmpty) {
          rows.add(_paramRow(context, '成员', arg('member_id')));
        }
        if (arg('description').isNotEmpty) {
          rows.add(_paramRow(context, '描述', _truncate(arg('description'), 400)));
        }
        return rows;
      case 'subagent':
        // 详情里**不截断** `task`（用户 2026-10-03：「subagent 的工具调用详情的 task 过长会打省略号
        // （在现在的右侧查看详情的设计下，没必要省略了）」）：右侧详情视图本来就是"看全文"的地方，
        // `_paramRow` 用 `SelectableText` 会自己换行，长任务（含换行/分点的那种）能读全。
        // 折叠态的**摘要行**仍是另一回事：它靠整行省略号收尾（见 :219 一带的注释），不改。
        final List<Widget> rows = <Widget>[
          _paramRow(context, '任务', arg('task')),
        ];
        if (arg('subagent_id').isNotEmpty) {
          rows.add(_paramRow(context, '复用', arg('subagent_id')));
        }
        return rows;
      case 'mcp':
        final String toolName =
            arg('tool_name').isEmpty ? arg('tool') : arg('tool_name');
        final Map<String, dynamic> nested =
            (args['arguments'] as Map<String, dynamic>?)?.cast<String, dynamic>() ??
                <String, dynamic>{};
        final List<Widget> rows = <Widget>[_paramRow(context, 'MCP 工具', toolName)];
        for (final MapEntry<String, dynamic> e in nested.entries) {
          rows.add(_paramRow(context, e.key, _truncate(e.value.toString(), 400)));
        }
        return rows;
      case 'ask_user_question': {
        // 多问题：逐题列出题面与该题的选项
        final List<dynamic>? questions = args['questions'] as List<dynamic>?;
        if (questions != null && questions.isNotEmpty) {
          final List<Widget> rows = <Widget>[];
          for (int i = 0; i < questions.length; i++) {
            final dynamic item = questions[i];
            final Map<String, dynamic> map = item is Map
                ? item.map(
                    (dynamic k, dynamic v) => MapEntry(k.toString(), v),
                  )
                : <String, dynamic>{};
            final String text =
                (map['question'] ?? item?.toString() ?? '').toString();
            rows.add(
              _paramRow(
                context,
                questions.length > 1 ? '问题 ${i + 1}' : '问题',
                text,
              ),
            );
            final List<dynamic>? options = map['options'] as List<dynamic>?;
            if (options != null && options.isNotEmpty) {
              rows.add(
                _paramRow(
                  context,
                  questions.length > 1 ? '选项 ${i + 1}' : '选项',
                  options.join(' / '),
                ),
              );
            }
          }
          return rows;
        }
        final List<Widget> rows = <Widget>[
          _paramRow(context, '问题', arg('question')),
        ];
        final List<dynamic>? options = args['options'] as List<dynamic>?;
        if (options != null && options.isNotEmpty) {
          rows.add(_paramRow(context, '选项', options.join(' / ')));
        }
        return rows;
      }
      case 'embed_search':
        return <Widget>[_paramRow(context, '查询', arg('query'))];
      default:
        if (args.isEmpty) return <Widget>[];
        return args.entries
            .map((MapEntry<String, dynamic> e) =>
                _paramRow(context, e.key, _truncate(e.value.toString(), 400)))
            .toList();
    }
  }

  /// 按工具类型构建结果展示
  Widget _buildResult(BuildContext context, String name, String result) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    if (result.isEmpty) {
      return Text(
        '（无输出）',
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      );
    }

    // 待办清单：把 todos 渲染成 id + 内容 + 状态
    if (name == 'set_todo_list') {
      final List<dynamic>? todos =
          tryDecodeMap(result)?['todos'] as List<dynamic>?;
      if (todos != null && todos.isNotEmpty) {
        final List<Widget> rows = <Widget>[];
        for (final dynamic t in todos) {
          if (t is! Map<String, dynamic>) continue;
          final String status = (t['status'] ?? '').toString();
          final String progress = (t['progress'] ?? '').toString();
          rows.add(Padding(
            padding: const EdgeInsets.only(bottom: 3),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: 120,
                  child: Text(
                    (t['id'] ?? '').toString(),
                    style: TextStyle(
                      fontSize: 11,
                      fontFamily: 'Consolas',
                      color: cs.primary,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Expanded(
                  child: Text(
                    (t['content'] ?? '').toString(),
                    style: const TextStyle(fontSize: 12, height: 1.4),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '$status $progress',
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ));
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: rows,
        );
      }
    }

    // 结果被重定向到工作空间：只留一句指向文件的提示
    if (result.startsWith('工具调用结果已保存到')) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(Icons.save_alt, size: 14, color: cs.primary),
          const SizedBox(width: 6),
          Expanded(
            child: SelectableText(
              result,
              style: TextStyle(fontSize: 12, color: cs.primary),
            ),
          ),
        ],
      );
    }

    final String display = extractReadableResult(result);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: Theme.of(context).dividerColor),
      ),
      child: SelectableText(
        display,
        style: const TextStyle(
          fontSize: 11.5,
          fontFamily: 'Consolas',
          fontFamilyFallback: _codeFontFallback,
          height: 1.5,
        ),
      ),
    );
  }

  // ── 临时员工（subagent）：这次调用召来的员工干了什么 ─────────────────

  /// 这条 `subagent` 调用对应的**临时员工过程**（它自己的文本 / 思考 / 工具调用）。
  ///
  /// 这些消息带着 `subagent_id` 混在会话流里，但**中栏不显示它们**（不跟主 agent 混）；
  /// 这里按 id 取出来（[SubagentTranscript]），按发生顺序摊开——点其中一个工具行会切到
  /// 那条工具自己的详情（drill-down），回主视角点中栏那一行即可。
  Widget _buildSubagentTranscript(BuildContext context, ChatMessage call) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Map<String, dynamic> args =
        call.toolArguments ?? const <String, dynamic>{};
    final String? id = _resolveSubagentId(call, args);
    if (id == null) {
      return Text(
        '没找到它的过程记录：这次调用可能还没跑完（后台运行时报告会随后回来），'
        '或者这条历史来自旧版本（那时过程消息不带标记）。',
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant, height: 1.4),
      );
    }
    final List<ChatMessage> transcript = SubagentTranscript.instance.of(id);
    if (transcript.isEmpty) {
      return Text(
        '还没有收到它的过程消息（正在跑或已结束但只有报告）。',
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      );
    }
    final ChatMessage first = transcript.first;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(Icons.person_outline, size: 13, color: cs.onSurfaceVariant),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                '临时员工「${first.subagentName.isEmpty ? '未命名' : first.subagentName}」 · '
                '第 ${first.subagentLevel} 层 · ${transcript.length} 条过程（它是这次调用召来的）',
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        if (subagentUsageLine(transcript) != null) ...<Widget>[
          const SizedBox(height: 2),
          Text(
            subagentUsageLine(transcript)!,
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
          ),
        ],
        const SizedBox(height: 8),
        // 与"临时员工工作进度页"共用同一份过程渲染（不重复实现）
        SubagentProcessList(
          messages: transcript,
          emptyHint: '还没有收到它的过程消息（正在跑或已结束但只有报告）。',
        ),
      ],
    );
  }

  /// 这条调用对应哪个临时员工：优先从**工具结果**里那个 `id=sub_…` 认（核心在结果头里回传），
  /// 认不出来再按 `name` 在已有过程里唯一匹配；都不行返回 null（界面如实说明）。
  String? _resolveSubagentId(ChatMessage call, Map<String, dynamic> args) {
    final RegExp match = RegExp(r'id=(sub_[A-Za-z0-9_]+)');
    final RegExpMatch? found = match.firstMatch(call.toolResult);
    if (found != null) return found.group(1);
    final String name = (args['name'] ?? '').toString().trim();
    if (name.isEmpty) return null;
    final List<String> hits = SubagentTranscript.instance.ids
        .where(
          (String id) =>
              SubagentTranscript.instance.of(id).first.subagentName == name,
        )
        .toList(growable: false);
    return hits.length == 1 ? hits.single : null;
  }

  // ── 「变更」一段：write 的内容 / edit 的带上下文 diff ─────────────────

  /// 按工具类型决定要不要给「变更」一段（返回 null = 这个工具没有变更可看）。
  Widget? _buildChange(
    BuildContext context,
    String name,
    ToolDiffHunk? fileHunk,
    ToolDiffHunk? argsHunk,
  ) {
    final String path = _filePath;
    if (name == 'write') {
      final String content =
          (widget.message.toolArguments?['content'] ?? '').toString();
      if (content.isEmpty) return null;
      return _buildWriteBlock(context, buildWriteContent(content), path);
    }
    if (name != 'edit') return null;
    if (_loading) {
      return Row(
        children: <Widget>[
          const SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 8),
          Text(
            '正在读文件，准备带上下文的变更块…',
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      );
    }
    if (fileHunk != null) return _buildDiffBlock(context, fileHunk, path);
    // 翻历史（文件之后又被改过 ⇒ 定位不到）时**也不能什么都不给**：退回"只用调用参数"的
    // 退化变更块（- 旧 / + 新，没有上下文），并如实标注——用户 2026-10-04：
    // 「翻历史的 edit 怎么全都找不到原始变更」。
    final String reason = _loadError ??
        '这份改动已不在当前文件里（之后又被改过）：上下文不可得，下面只按调用参数给出这次替换。';
    if (argsHunk == null) {
      return Text(
        reason,
        style: TextStyle(
          fontSize: 12,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          reason,
          style: TextStyle(
            fontSize: 12,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 6),
        _buildDiffBlock(context, argsHunk, path),
      ],
    );
  }

  /// write：把写进去的内容摊开（**按源码着色**；太长时截断并如实标注）。
  Widget _buildWriteBlock(
    BuildContext context,
    WriteContentView view,
    String path,
  ) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String note = view.truncated
        ? '（太长，下面只显示前面一段；全文去右栏「文件」页打开）'
        : '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '${view.totalLines} 行 · ${view.totalChars} 字符$note',
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 4),
        _codeContainer(
          context,
          SelectableText.rich(
            // 与源码视图同一套着色（同一门语言表、同一份配色）
            buildCodeTextSpan(
              text: view.text,
              language: languageForPath(path),
              theme: CodeTheme.of(context),
              baseStyle: _codeStyle,
            ),
          ),
        ),
      ],
    );
  }

  /// edit：带上下文的变更块（`-` 旧 / `+` 新 / 无前缀是上下文），**按源码着色**。
  ///
  /// 着色来自**整段**源码的词法结果（[codeColorRuns]）再按行切片：块注释与多行字符串是
  /// 跨行的，逐行着色会在第二行起就掉色（用户 2026-10-04：「为什么没按源码渲染」）。
  Widget _buildDiffBlock(
    BuildContext context,
    ToolDiffHunk hunk,
    String path,
  ) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final CodeLanguage language = languageForPath(path);
    final CodeTheme theme = CodeTheme.of(context);
    final List<CodeColorRun> fileRuns = codeColorRuns(
      text: hunk.fileText,
      language: language,
      theme: theme,
    );
    final List<CodeColorRun> beforeRuns = codeColorRuns(
      text: hunk.beforeText,
      language: language,
      theme: theme,
    );
    final String note = hunk.truncated ? ' · 只显示前 ${hunk.lines.length} 行' : '';
    final String head = hunk.hasContext
        ? '${hunk.header}$note'
        : '这次替换（无上下文：文件之后又被改过，当时的上下文没有存下来）';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          head,
          style: TextStyle(
            fontSize: 11,
            color: cs.onSurfaceVariant,
            fontFamily: 'monospace',
          ),
        ),
        const SizedBox(height: 4),
        _codeContainer(
          context,
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (final ToolDiffLine line in hunk.lines)
                _buildDiffRow(context, line, hunk, fileRuns, beforeRuns),
            ],
          ),
        ),
        const SizedBox(height: 4),
        Text(
          hunk.hasContext
              ? '- ${hunk.removedCount} 行 · + ${hunk.addedCount} 行（上下文取自磁盘当前内容）'
              : '- ${hunk.removedCount} 行 · + ${hunk.addedCount} 行（来自这次调用的参数）',
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }

  /// diff 的一行：行首 marker + **按源码着色**的正文；旧行红底、新行绿底、上下文跟随主题。
  Widget _buildDiffRow(
    BuildContext context,
    ToolDiffLine line,
    ToolDiffHunk hunk,
    List<CodeColorRun> fileRuns,
    List<CodeColorRun> beforeRuns,
  ) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final (Color fg, Color? bg) = switch (line.kind) {
      ToolDiffKind.removed => (
        const Color(0xFFE05252),
        const Color(0x14E05252),
      ),
      ToolDiffKind.added => (
        const Color(0xFF3FB950),
        const Color(0x143FB950),
      ),
      ToolDiffKind.context => (cs.onSurfaceVariant, null),
    };
    return Container(
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 10,
            child: Text(
              line.marker,
              style: _codeStyle.copyWith(color: fg),
            ),
          ),
          Expanded(
            child: line.sourceStart < 0 || line.sourceEnd < 0
                ? SelectableText(
                    line.text.isEmpty ? ' ' : line.text,
                    style: _codeStyle.copyWith(color: fg),
                  )
                : SelectableText.rich(
                    // 着色来自整段词法结果、按这一行的区间切片（块注释 / 多行字符串不断色）
                    codeSpanForRange(
                      text: line.kind == ToolDiffKind.removed
                          ? hunk.beforeText
                          : hunk.fileText,
                      runs: line.kind == ToolDiffKind.removed
                          ? beforeRuns
                          : fileRuns,
                      start: line.sourceStart,
                      end: line.sourceEnd,
                      // 基础色 = 该行的语义色（红 / 绿 / 灰），记号色覆盖在它上面
                      baseStyle: _codeStyle.copyWith(color: fg),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  /// 等宽内容块（write 的内容 / edit 的 diff 共用一层皮）
  Widget _codeContainer(BuildContext context, Widget child) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        border: Border.all(color: cs.outlineVariant),
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      child: child,
    );
  }

  /// 参数行：标签 + 值
  Widget _paramRow(BuildContext context, String label, String value) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 64,
            child: Text(
              label,
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: SelectableText(
              value.isEmpty ? '-' : value,
              style: const TextStyle(fontSize: 12, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }

  String _truncate(String s, int max) =>
      s.length <= max ? s : '${s.substring(0, max)}…';

  Widget _sectionLabel(BuildContext context, String text) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }
}
