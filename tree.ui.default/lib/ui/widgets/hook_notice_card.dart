import 'package:flutter/material.dart';

import '../app_radius.dart';
import '../metrics/row_metrics.dart';
import '../models/message.dart';
import 'context_menu.dart';
import 'timeline_row.dart';

/// 「系统提示」（`kind == 'notice'`）的渲染：**一行头 + 可展开的子块**（RENDER M2）。
///
/// 目标形态（`docs/message-render-plan.md` §2）：
/// ```
/// 系统提示 · 后台任务已完成（退出码 0） V
/// │ 命令
/// │ <等宽正文>
/// │ 日志尾部
/// │ <日志尾巴>
/// ```
///
/// - **头部是一行纯文本**（[TimelineRow]）：图标 + `系统提示` + 状态 + 行尾 `V`/`>`；
///   点整行展开 / 收起；
/// - 子内容挂在 [TimelineIndent] 里（左侧一条竖线），日志与命令用**浅底等宽**块
///   （R-D2：代码类正文保留浅底 + 等宽，不画边框、不给复制键）；
/// - 认不出 hook 形态（核心换了文案 / 别的系统提示）时退化成"`系统提示` + 原文"，
///   信息不丢。
///
/// 正文形态（由核心的 `hookNotice()` 决定）：
/// ```
/// [terminal hook] 后台命令已结束：<命令>
/// task_id: <id>｜退出码 0
/// 日志文件：.output/xxx.log（用 read 查看完整输出）
/// --- 日志尾部 ---
/// <日志尾巴，含 hook 写的「结束：退出码 0，耗时 36s」>
/// ```
class HookNoticeCard extends StatefulWidget {
  const HookNoticeCard({super.key, required this.message, this.onWillToggle});

  final ChatMessage message;

  /// 展开/收起**之前**的回调：消息列表用它布防锚点补偿，
  /// 让"就地展开"的内容向**下**长（上方零位移），而不是在反向列表里往上顶。
  final VoidCallback? onWillToggle;

  @override
  State<HookNoticeCard> createState() => _HookNoticeCardState();
}

class _HookNoticeCardState extends State<HookNoticeCard> {
  /// 展开态放在共享 store（[RowExpandStore]）：标尺也要读它才能算准行高。
  /// 默认收起（只占一行）：系统提示是"背景信息"，展开才有细节。
  bool get _expanded => RowExpandStore.instance.isExpanded(widget.message.id);

  /// 等宽正文（命令 / 日志）的样式：与自研 Markdown 的代码块同一口径。
  static const TextStyle _mono = TextStyle(
    fontSize: RowStyle.monoFontSize,
    height: RowStyle.monoHeight,
    fontFamily: 'Consolas',
    fontFamilyFallback: <String>[
      'Cascadia Mono',
      'Microsoft YaHei',
      'monospace',
    ],
  );

  @override
  Widget build(BuildContext context) {
    // 展开态在共享 store 里：独立使用时也要跟着重画（列表那边另有自己的一层监听）
    return ListenableBuilder(
      listenable: RowExpandStore.instance,
      builder: (BuildContext context, Widget? child) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final HookNotice notice = parseHookNotice(widget.message.content);

    // 认不出 hook 形态：一行「系统提示」，展开看原文
    if (!notice.finished) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _head(
            icon: Icons.terminal,
            accent: cs.outline,
            detail: null,
            markerKey: 'notice-marker-${widget.message.id}',
          ),
          if (_expanded)
            TimelineIndent(child: _monoBlock(widget.message.content, cs)),
        ],
      );
    }

    final bool ok = notice.exitCode == null || notice.exitCode == 0;
    final Color accent = notice.cancelled
        ? cs.outline
        : (ok ? cs.primary : cs.error);
    final IconData icon = notice.cancelled
        ? Icons.cancel_outlined
        : (ok ? Icons.task_alt : Icons.error_outline);
    final String title = notice.cancelled
        ? '后台任务已取消'
        : (ok ? '后台任务已完成' : '后台任务失败');
    final String detail =
        notice.exitCode == null ? title : '$title（退出码 ${notice.exitCode}）';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _head(
          icon: icon,
          accent: accent,
          detail: detail,
          markerKey: 'notice-marker-${widget.message.id}',
        ),
        if (_expanded)
          TimelineIndent(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (notice.command.isNotEmpty) ...<Widget>[
                  _label('命令', cs),
                  const SizedBox(height: RowStyle.labelGap),
                  _monoBlock(notice.command, cs),
                ],
                if (notice.tail.trim().isNotEmpty) ...<Widget>[
                  const SizedBox(height: RowStyle.blockGap),
                  _label('日志尾部', cs),
                  const SizedBox(height: RowStyle.labelGap),
                  ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxHeight: RowStyle.tailMaxHeight,
                    ),
                    child: SingleChildScrollView(
                      child: _monoBlock(notice.tail, cs),
                    ),
                  ),
                ],
                if (notice.taskId.isNotEmpty || notice.logPath.isNotEmpty) ...[
                  const SizedBox(height: RowStyle.blockGap),
                  Wrap(
                    spacing: 12,
                    runSpacing: 2,
                    children: <Widget>[
                      if (notice.taskId.isNotEmpty)
                        _meta('task_id: ${notice.taskId}', cs),
                      if (notice.logPath.isNotEmpty)
                        _meta('日志：${notice.logPath}', cs),
                    ],
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  /// 头部一行：图标 + `系统提示` + 状态 + 行尾 `V`/`>`（整行可点）。
  Widget _head({
    required IconData icon,
    required Color accent,
    required String? detail,
    required String markerKey,
  }) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return TimelineRow(
      onTap: () {
        // 先布防锚点（消息列表把"这一行更旧侧那一行"的位置记下来），
        // 再改展开态：布局期按实测增量补 pixels ⇒ 内容向**下**长、上方零位移。
        widget.onWillToggle?.call();
        RowExpandStore.instance.set(widget.message.id, !_expanded);
      },
      child: Row(
        children: <Widget>[
          Icon(icon, size: 14, color: accent),
          const SizedBox(width: 6),
          Text(
            '系统提示',
            style: TextStyle(
              fontSize: RowStyle.rowFontSize,
              height: RowStyle.rowHeight,
              fontWeight: FontWeight.w600,
              color: cs.onSurfaceVariant,
            ),
          ),
          if (detail != null) ...<Widget>[
            Text(
              ' · ',
              style: TextStyle(fontSize: RowStyle.rowFontSize, color: cs.outline),
            ),
            Flexible(
              child: Text(
                detail,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: RowStyle.rowFontSize,
                  height: RowStyle.rowHeight,
                  color: cs.onSurface,
                ),
              ),
            ),
          ],
          const Spacer(),
          Text(
            _expanded ? 'V' : '>',
            key: ValueKey<String>(markerKey),
            style: TextStyle(
              fontSize: RowStyle.markerFontSize,
              height: RowStyle.markerHeight,
              fontWeight: FontWeight.w600,
              color: _expanded ? cs.primary : cs.outline,
            ),
          ),
        ],
      ),
    );
  }

  Widget _label(String text, ColorScheme cs) => Text(
    text,
    style: TextStyle(
      fontSize: RowStyle.metaFontSize,
      height: RowStyle.metaHeight,
      fontWeight: FontWeight.w600,
      color: cs.onSurfaceVariant,
    ),
  );

  Widget _meta(String text, ColorScheme cs) => Text(
    text,
    style: TextStyle(
      fontSize: RowStyle.metaFontSize,
      height: RowStyle.metaHeight,
      color: cs.outline,
    ),
  );

  /// 浅底等宽块（命令 / 日志）：R-D2 —— 保留浅底 + 等宽，不画边框、不给复制键；
  /// 选中交还给外层（`SelectionArea` + `Text`，不新增 `SelectableText`）。
  Widget _monoBlock(String text, ColorScheme cs) => Container(
    width: double.infinity,
    padding: const EdgeInsets.symmetric(
      horizontal: RowStyle.monoPadH,
      vertical: RowStyle.monoPadV,
    ),
    decoration: BoxDecoration(
      color: cs.surfaceContainerHighest.withValues(alpha: 0.4),
      borderRadius: BorderRadius.circular(AppRadius.sm),
    ),
    child: SelectionArea(
      contextMenuBuilder: buildTreeSelectionToolbar,
      child: Text(text, style: _mono.copyWith(color: cs.onSurface)),
    ),
  );
}

/// hook 提示的解析结果（纯数据，便于单测）。
class HookNotice {
  const HookNotice({
    required this.raw,
    required this.finished,
    this.command = '',
    this.taskId = '',
    this.exitCode,
    this.cancelled = false,
    this.logPath = '',
    this.tail = '',
  });

  /// 原始正文。
  final String raw;

  /// 是否识别成「后台命令已结束」形态。
  final bool finished;

  /// 完整命令行（含参数）。
  final String command;

  /// 后台任务 id（可点击 `hook_action=status/cancel` 用）。
  final String taskId;

  /// 退出码（解析不出为 null）。
  final int? exitCode;

  /// 是否被取消（hook 文案里的「（已取消）」）。
  final bool cancelled;

  /// 日志文件（工作空间相对路径）。
  final String logPath;

  /// 日志尾部正文（没有则为空串）。
  final String tail;

  /// 折叠态摘要：日志尾部最后一行非空内容；没有日志时退回命令行。
  String get summary {
    for (final String line in tail.split('\n').reversed) {
      final String trimmed = line.trim();
      if (trimmed.isNotEmpty) return trimmed;
    }
    return command;
  }
}

/// `[terminal hook] 后台命令已结束：<命令>`
final RegExp _hookHead = RegExp(r'^\[terminal hook\]\s*后台命令已结束[：:]\s*(.*)$');
final RegExp _tailMarker = RegExp(r'^-+\s*日志尾部\s*-+$');
final RegExp _exitCode = RegExp(r'退出码\s*(-?\d+)');
final RegExp _logLine = RegExp(r'^日志(?:文件)?[：:]\s*(.+)$');

/// 解析 hook 提示正文（宽容：任何一行不认就继续往下看，绝不抛）。
HookNotice parseHookNotice(String content) {
  final StringBuffer tail = StringBuffer();
  String command = '';
  String taskId = '';
  String logPath = '';
  int? exitCode;
  bool cancelled = false;
  bool finished = false;
  bool inTail = false;

  for (final String rawLine in content.split('\n')) {
    final String line = rawLine.replaceAll('\r', '');
    if (inTail) {
      tail.writeln(line);
      continue;
    }
    if (_tailMarker.hasMatch(line.trim())) {
      inTail = true;
      continue;
    }
    final RegExpMatch? head = _hookHead.firstMatch(line);
    if (head != null) {
      finished = true;
      command = (head.group(1) ?? '').trim();
      continue;
    }
    if (line.startsWith('task_id:')) {
      final String rest = line.substring('task_id:'.length);
      // 形如 `<id>｜退出码 0（已取消）`：id 取分隔符前，退出码/取消状态从整行里抓
      taskId = rest.split(RegExp('[｜|]')).first.trim();
      exitCode = int.tryParse(_exitCode.firstMatch(rest)?.group(1) ?? '');
      cancelled = rest.contains('已取消');
      continue;
    }
    final RegExpMatch? log = _logLine.firstMatch(line);
    if (log != null) {
      // 去掉「（用 read 查看完整输出）」这类说明，只留路径
      String value = log.group(1)!.trim();
      final int paren = value.indexOf('（');
      if (paren > 0) value = value.substring(0, paren).trim();
      logPath = value;
      continue;
    }
  }

  return HookNotice(
    raw: content,
    finished: finished,
    command: command,
    taskId: taskId,
    exitCode: exitCode,
    cancelled: cancelled,
    logPath: logPath,
    tail: tail.toString().trimRight(),
  );
}
