import 'dart:async';

import 'package:flutter/material.dart';

import '../app_radius.dart';
import '../models/session.dart';
import '../services/session_list_bridge.dart';
import '../services/session_pin_store.dart';
import 'agent_list_format.dart';

/// 左栏「会话列表」面板（用户 2026-11-22：「现在 agent 列表的位置放会话，
/// 支持创建等操作各类」）。
///
/// 它**不持有任何会话状态**：数据与操作全部经 [SessionListBridge] 与中栏
/// [MessagePanel] 往返（见该类的文档）。这样切 agent / WS 推来 `session_created`
/// `session_renamed` 时不会出现"左栏与中栏各一份、谁先谁后"的分叉。
///
/// 交互：
/// - 顶部标题栏：「会话」+ 新建会话（`session-create`）+ 折叠左侧栏；
/// - 当前 agent 一行（`session-current-agent`，点「切换」去开 Agent 列表）——
///   会话是**按 agent** 的，不写清现在是谁的会话，用户只能靠猜；
/// - 列表项：**标题 + 最后活跃时间**（用户口径：简洁就好），点一下切会话，
///   右键 / 长按给「置顶 / 重命名 / 删除」（默认会话不给删除，[ChatSession.isDefault]）；
/// - 排序：**置顶在前，其余按最近活跃倒序**（用户 2026-11-26）——中栏发布的
///   顺序本身就是活跃倒序，这里只把置顶的提到最前；
/// - 正在生成（`session_running`）的会话在行尾给一个转圈标记（与标题栏
///   「工作中」同一口径，数据经 [SessionListBridge.workingSessionIds] 发布）；
/// - 列表下方空白区：点一下折叠左栏（与 Agent 列表同一套手势语言）。
class SessionListPanel extends StatefulWidget {
  /// 构造。
  const SessionListPanel({super.key, this.onCollapse, this.onOpenAgentList});

  /// 折叠左栏（点标题栏箭头或列表下方空白处触发）。
  final VoidCallback? onCollapse;

  /// 打开 Agent 列表（没选 agent 时的空态按钮、当前 agent 行的「切换」）。
  final VoidCallback? onOpenAgentList;

  @override
  State<SessionListPanel> createState() => _SessionListPanelState();
}

class _SessionListPanelState extends State<SessionListPanel> {
  /// 最近一次右键 / 长按位置（用于菜单定位）
  Offset? _lastTapPos;

  SessionListBridge get _bridge => SessionListBridge.instance;

  /// 桥 + 置顶存储的合并监听：置顶翻转后要重排列表，光听桥不够
  /// （两个都是全局单例，一次建好复用）。
  late final Listenable _animation = Listenable.merge(<Listenable>[
    _bridge,
    SessionPinStore.instance,
  ]);

  /// 锁定态下的统一回应：只说原因，不切会话（与标题栏 [SessionPicker] 同一句话）。
  ///
  /// 锁定 = 正在看某个临时员工的过程：那一段属于**当前会话**，切走这一屏就没有意义了。
  /// 左栏会话列表与标题栏下拉是同一个动作的两个入口，口径不能一个拦一个不拦。
  void _showLockedHint() {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(
        content: Text('正在看临时员工的过程：先切回主会话再换会话'),
        duration: Duration(seconds: 3),
      ),
    );
  }

  /// 切换会话（锁定态只提示）
  void _selectSession(ChatSession session) {
    if (_bridge.locked) {
      _showLockedHint();
      return;
    }
    _bridge.selectSession(session);
  }

  /// 新建会话（锁定态只提示）
  void _createSession() {
    if (_bridge.locked) {
      _showLockedHint();
      return;
    }
    _bridge.createSession();
  }

  /// 右键 / 长按某个会话：弹「重命名 / 删除」
  Future<void> _showItemMenu(ChatSession session) async {
    // 默认会话可以重命名（自动命名会改它的标题，用户必须能改回来），但不可删除。
    final bool isDefault = session.isDefault;
    final bool pinned =
        SessionPinStore.instance.isPinned(_bridge.agentId, session.sessionId);
    final RenderBox overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox;
    final Offset tapPos = _lastTapPos ??
        Offset(overlay.size.width - 200, overlay.size.height / 2);
    _lastTapPos = null;
    final RelativeRect position = RelativeRect.fromLTRB(
      tapPos.dx,
      tapPos.dy,
      overlay.size.width - tapPos.dx,
      overlay.size.height - tapPos.dy,
    );
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String? action = await showMenu<String>(
      context: context,
      position: position,
      items: <PopupMenuEntry<String>>[
        PopupMenuItem<String>(
          value: 'pin',
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                pinned ? Icons.push_pin : Icons.push_pin_outlined,
                size: 18,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Text(pinned ? '取消置顶' : '置顶会话'),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: 'rename',
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.edit_outlined,
                  size: 18, color: cs.onSurfaceVariant),
              const SizedBox(width: 8),
              const Text('重命名会话'),
            ],
          ),
        ),
        if (!isDefault)
          PopupMenuItem<String>(
            value: 'delete',
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(Icons.delete_outline, size: 18, color: cs.error),
                const SizedBox(width: 8),
                Text('删除会话', style: TextStyle(color: cs.error)),
              ],
            ),
          ),
      ],
    );
    if (action == 'pin') {
      unawaited(SessionPinStore.instance.toggle(_bridge.agentId, session.sessionId));
    } else if (action == 'rename') {
      _bridge.renameSession(session);
    } else if (action == 'delete') {
      _bridge.deleteSession(session);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _animation,
      builder: (BuildContext context, Widget? _) {
        return Container(
          color: Theme.of(context).scaffoldBackgroundColor,
          child: Column(
            children: <Widget>[
              _buildHeader(),
              _buildAgentLine(),
              Expanded(child: _buildList()),
            ],
          ),
        );
      },
    );
  }

  /// 标题栏：「会话」+ 新建 + 折叠
  Widget _buildHeader() {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool canCreate = _bridge.hasPublisher && _bridge.hasAgent;
    return Container(
      height: 48,
      padding: const EdgeInsets.only(left: 16, right: 4),
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(
          bottom: BorderSide(color: Theme.of(context).dividerColor, width: 1),
        ),
      ),
      child: Row(
        children: <Widget>[
          const Expanded(
            child: Text(
              '会话',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
          ),
          IconButton(
            key: const ValueKey<String>('session-create'),
            tooltip: canCreate ? '新建会话' : '先选一个 Agent 再新建会话',
            onPressed: canCreate ? _createSession : null,
            icon: const Icon(Icons.add_circle_outline),
            color: cs.primary,
          ),
          IconButton(
            key: const ValueKey<String>('session-collapse'),
            tooltip: '折叠左侧栏',
            icon: const Icon(Icons.chevron_left),
            onPressed: widget.onCollapse,
          ),
        ],
      ),
    );
  }

  /// 当前 Agent 一行：会话是按 agent 分的，得写清现在看的是谁的会话
  Widget _buildAgentLine() {
    if (!_bridge.hasAgent) return const SizedBox.shrink();
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String name = _bridge.agentName.isEmpty ? '(未命名)' : _bridge.agentName;
    return Container(
      key: const ValueKey<String>('session-current-agent'),
      height: 30,
      padding: const EdgeInsets.only(left: 14, right: 6),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: Theme.of(context).dividerColor, width: 0.5),
        ),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.groups_outlined, size: 14, color: cs.onSurfaceVariant),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurfaceVariant,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          if (widget.onOpenAgentList != null)
            TextButton(
              key: const ValueKey<String>('session-switch-agent'),
              onPressed: widget.onOpenAgentList,
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 24),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('切换', style: TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  /// 显示顺序：**置顶在前，其余在后**（组内保持中栏发布的"最近活跃倒序"）。
  ///
  /// 中栏那份顺序本身就是按 `updatedAt` 倒序的（后端 `sessions()` 的口径，
  /// 本地新建 / 补录也都插到最前），这里不再重排，只把置顶的提上来——
  /// 用户 2026-11-26：「会话应该按最近一次活跃时间自上而下排」「支持会话置顶」。
  List<ChatSession> _orderedSessions() {
    final List<ChatSession> sessions = _bridge.sessions;
    final String agentId = _bridge.agentId;
    final List<ChatSession> pinned = <ChatSession>[];
    final List<ChatSession> rest = <ChatSession>[];
    for (final ChatSession s in sessions) {
      (SessionPinStore.instance.isPinned(agentId, s.sessionId) ? pinned : rest)
          .add(s);
    }
    if (pinned.isEmpty) return sessions;
    return <ChatSession>[...pinned, ...rest];
  }

  Widget _buildList() {
    final bool hasAgent = _bridge.hasAgent;
    final List<ChatSession> sessions = _orderedSessions();
    return CustomScrollView(
      slivers: <Widget>[
        if (hasAgent)
          SliverList(
            delegate: SliverChildBuilderDelegate(
              (BuildContext context, int index) {
                // 奇数索引为分隔线，偶数索引为会话项
                final int itemIndex = index ~/ 2;
                if (index.isOdd) {
                  return Divider(
                    height: 1,
                    thickness: 1,
                    color: Theme.of(context).dividerColor,
                    indent: 4,
                    endIndent: 12,
                  );
                }
                final ChatSession session = sessions[itemIndex];
                return GestureDetector(
                  onSecondaryTapDown: (TapDownDetails details) {
                    _lastTapPos = details.globalPosition;
                  },
                  onSecondaryTap: () => _showItemMenu(session),
                  onLongPressStart: (LongPressStartDetails details) {
                    _lastTapPos = details.globalPosition;
                  },
                  onLongPress: () => _showItemMenu(session),
                  child: _buildSessionRow(session),
                );
              },
              childCount: sessions.isEmpty ? 0 : sessions.length * 2 - 1,
            ),
          ),
        SliverFillRemaining(
          hasScrollBody: false,
          child: hasAgent ? _buildPlaceholder() : _buildNoAgentHint(),
        ),
      ],
    );
  }

  /// 单个会话项：标题 + 最后活跃时间（简洁口径）；置顶给图钉、工作中给转圈
  Widget _buildSessionRow(ChatSession session) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool selected = session.sessionId == _bridge.currentSessionId;
    final bool working = _bridge.workingSessionIds.contains(session.sessionId);
    final bool pinned =
        SessionPinStore.instance.isPinned(_bridge.agentId, session.sessionId);
    final String time = relativeTime(
      session.updatedAt > 0
          ? DateTime.fromMillisecondsSinceEpoch(session.updatedAt)
          : null,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: InkWell(
        key: ValueKey<String>('session-row-${session.sessionId}'),
        onTap: () => _selectSession(session),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: Container(
          padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
          decoration: BoxDecoration(
            color: selected
                ? cs.primaryContainer.withValues(alpha: 0.40)
                : null,
            borderRadius: BorderRadius.circular(AppRadius.sm),
          ),
          child: Row(
            children: <Widget>[
              Icon(
                session.isDefault
                    ? Icons.lock_outline
                    : Icons.chat_bubble_outline,
                size: 15,
                color: selected ? cs.primary : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              if (pinned) ...<Widget>[
                Tooltip(
                  message: '已置顶',
                  child: Icon(Icons.push_pin, size: 12, color: cs.outline),
                ),
                const SizedBox(width: 4),
              ],
              Expanded(
                child: Text(
                  session.title.isEmpty ? '新会话' : session.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    color: selected ? cs.primary : cs.onSurface,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  ),
                ),
              ),
              if (working) ...<Widget>[
                const SizedBox(width: 6),
                Tooltip(
                  message: '工作中',
                  child: SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: cs.primary,
                    ),
                  ),
                ),
              ],
              if (time.isNotEmpty) ...<Widget>[
                const SizedBox(width: 6),
                Text(
                  time,
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 列表下方空白区：点一下折叠左栏（与 Agent 列表同一套手势语言）
  Widget _buildPlaceholder() {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String error = _bridge.error;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: widget.onCollapse,
      child: Container(
        width: double.infinity,
        alignment: Alignment.center,
        padding: const EdgeInsets.only(top: 24, bottom: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (error.isNotEmpty) ...<Widget>[
              Text(
                '会话列表加载失败：$error',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: cs.error),
              ),
              const SizedBox(height: 10),
            ] else if (_bridge.sessions.isEmpty) ...<Widget>[
              Text(
                '暂无会话',
                style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 10),
            ],
            Icon(Icons.chevron_left, size: 20, color: cs.outline),
            const SizedBox(height: 4),
            Text(
              '点击空白处折叠左栏',
              style: TextStyle(fontSize: 11, color: cs.outline),
            ),
          ],
        ),
      ),
    );
  }

  /// 还没选 agent：说清要做什么，并给一个直达键
  ///
  /// 与"有 agent"的空态共用同一块可点区域：**点任意空白处都能折叠左栏**——
  /// 这条手势语言在两个空态之间不该有差别（否则用户会以为左栏坏了）。
  Widget _buildNoAgentHint() {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: widget.onCollapse,
      child: Container(
        width: double.infinity,
        alignment: Alignment.center,
        padding: const EdgeInsets.only(top: 24, bottom: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.forum_outlined, size: 28, color: cs.outline),
            const SizedBox(height: 10),
            Text(
              '请先选择一个 Agent',
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 6),
            if (widget.onOpenAgentList != null)
              TextButton.icon(
                key: const ValueKey<String>('session-pick-agent'),
                onPressed: widget.onOpenAgentList,
                icon: const Icon(Icons.groups_outlined, size: 16),
                label:
                    const Text('打开 Agent 列表', style: TextStyle(fontSize: 12)),
              ),
            const SizedBox(height: 10),
            Icon(Icons.chevron_left, size: 20, color: cs.outline),
            const SizedBox(height: 4),
            Text(
              '点击空白处折叠左栏',
              style: TextStyle(fontSize: 11, color: cs.outline),
            ),
          ],
        ),
      ),
    );
  }
}
