import 'dart:async';

import 'package:flutter/material.dart';

import '../app_radius.dart';
import '../models/session.dart';
import '../services/session_list_bridge.dart';
import '../services/session_pin_store.dart';
import 'agent_list_format.dart';
import 'app_toast.dart';
import 'window_chrome.dart';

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
/// - 条目之间**不画分割线**，鼠标移上去改用**背景高亮**接应（用户 2026-12-06：
///   「改成无分割线，移上去做接应」→「还是背景高亮」）——当前会话淡主色底、
///   悬停更淡一档，行与行靠浮起来的底色分开；
/// - 行左侧是 **pin 键**（顶替原来的"会话标识"图标）：未置顶只在悬停时露出空心图钉、
///   已置顶常驻实心图钉，点一下即置顶 / 取消置顶（右键菜单里的同一动作仍在）；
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
  void _showLockedHint() => AppToast.auto(
        context,
        '正在看临时员工的过程：先切回主会话再换会话',
        duration: const Duration(seconds: 3),
      );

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
  ///
  /// [tapPos] 是右键 / 长按的全局位置（行内记的）；没有就退到窗口右侧中间。
  Future<void> _showItemMenu(ChatSession session, Offset? tapPos) async {
    // 默认会话可以重命名（自动命名会改它的标题，用户必须能改回来），但不可删除。
    final bool isDefault = session.isDefault;
    final bool pinned =
        SessionPinStore.instance.isPinned(_bridge.agentId, session.sessionId);
    final RenderBox overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox;
    final Offset tap =
        tapPos ?? Offset(overlay.size.width - 200, overlay.size.height / 2);
    final RelativeRect position = RelativeRect.fromLTRB(
      tap.dx,
      tap.dy,
      overlay.size.width - tap.dx,
      overlay.size.height - tap.dy,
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
              Expanded(child: _buildList()),
            ],
          ),
        );
      },
    );
  }

  /// 标题栏：**当前 Agent 名** + 新建 + 折叠
  ///
  /// 用户 2026-12-05：不要单独那一行「会话」标题，也不再多铺一行 Agent 名——
  /// 顶部这一行同时充当窗口拖动区与"这是谁的会话"的身份行（点名字去 Agent 列表）。
  /// 与内容共用同一块底色、不画底线（"上下不切开"），按钮像浮在上面。
  Widget _buildHeader() {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool canCreate = _bridge.hasPublisher && _bridge.hasAgent;
    final bool hasAgent = _bridge.hasAgent;
    final String name = hasAgent
        ? (_bridge.agentName.isEmpty ? '(未命名)' : _bridge.agentName)
        : '未选择 Agent';
    final Widget title = Row(
      children: <Widget>[
        Icon(
          hasAgent ? Icons.groups_outlined : Icons.person_off_outlined,
          size: 14,
          color: cs.onSurfaceVariant,
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: hasAgent ? 15 : 13,
              fontWeight: hasAgent ? FontWeight.w600 : FontWeight.w500,
              color: hasAgent ? null : cs.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
    final VoidCallback? onOpenAgentList = widget.onOpenAgentList;
    return Container(
      height: 44,
      padding: const EdgeInsets.only(left: 12, right: 4),
      child: Row(
        children: <Widget>[
          Expanded(
            // 名字本身就是"切换 Agent"的入口（原来是它下面单独一行里的一个
            // 「切换」按钮——那一行已经并进来了）。单击走拖动区同一个手势
            // 识别器（见 [WindowDragArea.onTap]），双击才是最大化/还原。
            child: WindowDragArea(
              key: const ValueKey<String>('session-switch-agent'),
              onTap: onOpenAgentList,
              child: Align(
                alignment: Alignment.centerLeft,
                child: title,
              ),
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
                final ChatSession session = sessions[index];
                return _SessionRow(
                  session: session,
                  selected: session.sessionId == _bridge.currentSessionId,
                  working:
                      _bridge.workingSessionIds.contains(session.sessionId),
                  pinned: SessionPinStore.instance
                      .isPinned(_bridge.agentId, session.sessionId),
                  time: relativeTime(
                    session.updatedAt > 0
                        ? DateTime.fromMillisecondsSinceEpoch(session.updatedAt)
                        : null,
                  ),
                  onSelect: () => _selectSession(session),
                  onMenu: (Offset tapPos) => _showItemMenu(session, tapPos),
                  onTogglePin: () => unawaited(
                    SessionPinStore.instance
                        .toggle(_bridge.agentId, session.sessionId),
                  ),
                );
              },
              childCount: sessions.length,
            ),
          ),
        SliverFillRemaining(
          hasScrollBody: false,
          child: hasAgent ? _buildPlaceholder() : _buildNoAgentHint(),
        ),
      ],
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

/// 单个会话项：标题 + 最后活跃时间（简洁口径）；行尾工作中给转圈。
///
/// 用户 2026-12-06：「改成无分割线，移上去做接应」→ 悬停/当前会话用**背景高亮**
/// （行与行之间不画横线，靠那块淡底色的浮现来分隔），并且左侧那个"会话标识"
/// 图标换成 **pin 键**：未置顶的行只在悬停时把它插进来（空心图钉，标题随之右移），
/// 已置顶的行常驻实心图钉，点一下就能置顶 / 取消置顶（原来要靠右键菜单）。
class _SessionRow extends StatefulWidget {
  const _SessionRow({
    required this.session,
    required this.selected,
    required this.working,
    required this.pinned,
    required this.time,
    required this.onSelect,
    required this.onMenu,
    required this.onTogglePin,
  });

  /// 这一行要展示的会话。
  final ChatSession session;

  /// 是否是当前会话（只体现为底色最亮一档，文字不动——用户 2026-12-06 的口径）。
  final bool selected;

  /// 是否正在生成（行尾转圈）。
  final bool working;

  /// 是否已置顶（左侧图钉实心常驻）。
  final bool pinned;

  /// 行尾相对时间（空串 = 不显示）。
  final String time;

  /// 点一下切会话。
  final VoidCallback onSelect;

  /// 右键 / 长按：把全局位置交给面板弹菜单。
  final ValueChanged<Offset> onMenu;

  /// 点左侧图钉：置顶 / 取消置顶。
  final VoidCallback onTogglePin;

  @override
  State<_SessionRow> createState() => _SessionRowState();
}

class _SessionRowState extends State<_SessionRow> {
  bool _hovered = false;

  /// 最近一次右键 / 长按的全局位置（菜单定位用；是 state 而不是 build 里的局部量，
  /// 因为按下到弹菜单之间可能插进一次 hover 重建）。
  Offset? _lastTapPos;

  void _setHovered(bool value) {
    if (_hovered == value) return;
    setState(() => _hovered = value);
  }

  /// 弹菜单并把位置清掉（下一次右键重新记）
  void _openMenu() {
    final Offset? pos = _lastTapPos;
    _lastTapPos = null;
    widget.onMenu(pos ?? Offset.zero);
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final ChatSession session = widget.session;
    final bool selected = widget.selected;
    final bool pinned = widget.pinned;
    // 背景高亮两档（用户 2026-12-06：不用文本高亮，回到底色）：当前会话最亮，
    // 悬停次之——列表里没有分割线，行与行就靠这块浮起来的淡底色分开。
    final Color? rowFill = selected
        ? cs.primaryContainer.withValues(alpha: 0.40)
        : (_hovered ? cs.primaryContainer.withValues(alpha: 0.18) : null);
    // 左侧 pin 键：已置顶常驻（实心），未置顶悬停才露出来（空心）——
    // 它出现时标题整体右移 26px，行高不变（行内容固定 26 高，不抖）。
    final bool showPin = pinned || _hovered;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: GestureDetector(
        onSecondaryTapDown: (TapDownDetails details) {
          _lastTapPos = details.globalPosition;
        },
        onSecondaryTap: _openMenu,
        onLongPressStart: (LongPressStartDetails details) {
          _lastTapPos = details.globalPosition;
        },
        onLongPress: _openMenu,
        child: InkWell(
          key: ValueKey<String>('session-row-${session.sessionId}'),
          onTap: widget.onSelect,
          onHover: _setHovered,
          // 底色由行内 Container 统一定（选中/悬停两档），InkWell 自己不再铺
          // hover 层，否则两层 alpha 叠加会脏。
          hoverColor: Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 5, 10, 5),
            // 行高固定（内容最小 26 + 上下 5）：pin 键出没时只有标题右移，行不抖
            constraints: const BoxConstraints(minHeight: 36),
            decoration: BoxDecoration(
              color: rowFill,
              borderRadius: BorderRadius.circular(AppRadius.sm),
            ),
            child: Row(
              children: <Widget>[
                // 悬停才把 pin 键插进来（标题随之右移）；已置顶的常驻在图钉上，
                // 所以那几行的标题一直是右移后的位置（用户 2026-12-06 的口径）。
                if (showPin) ...<Widget>[
                  SizedBox(
                    width: 22,
                    height: 26,
                    child: IconButton(
                      key: ValueKey<String>('session-pin-${session.sessionId}'),
                      tooltip: pinned ? '取消置顶' : '置顶会话',
                      onPressed: widget.onTogglePin,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 22,
                        height: 26,
                      ),
                      iconSize: 14,
                      color: pinned ? cs.primary : cs.onSurfaceVariant,
                      icon: Icon(
                        pinned ? Icons.push_pin : Icons.push_pin_outlined,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                ],
                Expanded(
                  child: Text(
                    session.title.isEmpty ? '新会话' : session.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    // 文字一律同一档：当前会话只靠底色认（用户 2026-12-06：
                    // 「不做文本高亮了吧（有背景即可）」），没有变色、没有加粗。
                    style: TextStyle(
                      fontSize: 13,
                      color: cs.onSurface,
                      fontWeight: FontWeight.normal,
                    ),
                  ),
                ),
                if (widget.working) ...<Widget>[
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
                if (widget.time.isNotEmpty) ...<Widget>[
                  const SizedBox(width: 6),
                  Text(
                    widget.time,
                    style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
