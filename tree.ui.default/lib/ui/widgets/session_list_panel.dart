import 'dart:async';

import 'package:flutter/material.dart';

import '../app_radius.dart';
import '../models/session.dart';
import '../services/session_list_bridge.dart';
import '../services/session_pin_store.dart';
import '../services/session_tree.dart';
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
/// - 顶部标题栏：当前 Agent 名 + 折叠左侧栏（**没有**新建键——见下面那条）；
/// - 列表第一行是「创建会话」（`session-create`）：用户 2026-12-06「让「创建会话」占一行」。
///   它与对话页标题栏那颗「+」**不是同一个东西**：这里是列表里的一行（滚动区内的
///   常驻入口），那颗是对话页的操作键；两处各自服务"我在看列表 / 我在看对话"，
///   用户明确要求两个都留；
/// - **树状两级**（用户 2026-12-06：「做树状列表，不再扁平铺开」）：
///   一级按**类型**（`置顶` / `未置顶`），二级按**时间**（`今天` / `一周内` /
///   `一月内` / `更早`，置顶组不再分桶）；分组口径全在 [buildSessionTree]（纯函数、
///   可单测），这里只负责画与折叠；
/// - 当前 agent 一行（`session-switch-agent`，点它去开 Agent 列表）——
///   会话是**按 agent** 的，不写清现在是谁的会话，用户只能靠猜；
/// - 列表项：**标题 + 最后活跃时间**（用户口径：简洁就好），点一下切会话，
///   右键 / 长按给「置顶 / 重命名 / 删除」（默认会话不给删除，[ChatSession.isDefault]）；
/// - 条目之间**不画分割线**，鼠标移上去改用**背景高亮**接应（用户 2026-12-06：
///   「改成无分割线，移上去做接应」→「还是背景高亮」）——当前会话淡主色底、
///   悬停更淡一档，行与行靠浮起来的底色分开；
/// - 行左侧是 **pin 键**（顶替原来的"会话标识"图标）：未置顶只在悬停时露出空心图钉、
///   已置顶常驻实心图钉，点一下即置顶 / 取消置顶（右键菜单里的同一动作仍在）；
/// - 组标题可点折叠（`session-group-*` / `session-bucket-*`），默认全展开；
///   组内顺序就是中栏发布的"最近活跃倒序"（[buildSessionTree] 只分组、不重排）；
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

  /// 被折起来的组键（[SessionGroup.key] / [SessionBucket.key]）；默认全展开。
  ///
  /// 只存在这一屏的内存里：折叠是"我现在想收起谁"的临时状态，跨重启保留没有意义
  /// （与置顶那种持久偏好不同）。
  final Set<String> _collapsedGroups = <String>{};

  /// 锁定态下的统一回应：只说原因，不切会话（与对话页标题栏那颗「+」同一句话）。
  ///
  /// 锁定 = 正在看某个临时员工的过程：那一段属于**当前会话**，切走这一屏就没有意义了。
  /// 左栏会话列表（切会话 / 新建）与中栏的新建键是同一类动作的两个入口，口径不能一个
  /// 拦一个不拦。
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

  /// 标题栏：**当前 Agent 名** + 折叠
  ///
  /// 用户 2026-12-05：不要单独那一行「会话」标题，也不再多铺一行 Agent 名——
  /// 顶部这一行同时充当窗口拖动区与"这是谁的会话"的身份行（点名字去 Agent 列表）。
  /// 与内容共用同一块底色、不画底线（"上下不切开"），按钮像浮在上面。
  ///
  /// 2026-12-06：这里那颗「+」搬进了列表第一行（「创建会话」占一行）——一个动作
  /// 只留一个入口，标题栏回到"身份 + 折叠"两件事。
  Widget _buildHeader() {
    final ColorScheme cs = Theme.of(context).colorScheme;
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
            key: const ValueKey<String>('session-collapse'),
            tooltip: '折叠左侧栏',
            icon: const Icon(Icons.chevron_left),
            onPressed: widget.onCollapse,
          ),
        ],
      ),
    );
  }

  /// 当前 agent 的会话树（一级类型 / 二级时间，见 [buildSessionTree]）。
  ///
  /// 中栏那份顺序本身就是按 `updatedAt` 倒序的（后端 `sessions()` 的口径，
  /// 本地新建 / 补录也都插到最前），分组函数只分组不重排——用户 2026-11-26：
  /// 「会话应该按最近一次活跃时间自上而下排」「支持会话置顶」。
  List<SessionGroup> _tree() => buildSessionTree(
    _bridge.sessions,
    isPinned: (ChatSession s) =>
        SessionPinStore.instance.isPinned(_bridge.agentId, s.sessionId),
  );

  Widget _buildList() {
    final bool hasAgent = _bridge.hasAgent;
    final List<SessionGroup> groups = hasAgent ? _tree() : const <SessionGroup>[];
    // 树拍平成一行一项（组标题 = 一级 / 二级节点，会话 = 叶子）：SliverList 才能
    // 按需构建；折叠只影响拍平结果，不做任何动画（用户没要求，也不该在列表里抖）。
    final List<Widget> rows = <Widget>[_buildCreateRow()];
    for (final SessionGroup group in groups) {
      rows.add(_buildGroupHeader(group));
      if (_collapsedGroups.contains(group.key)) continue;
      if (group.kind == SessionGroupKind.pinned) {
        for (final ChatSession session in group.sessions) {
          rows.add(_buildSessionRow(session, indent: _pinnedIndent));
        }
        continue;
      }
      for (final SessionBucket bucket in group.buckets) {
        rows.add(_buildBucketHeader(bucket));
        if (_collapsedGroups.contains(bucket.key)) continue;
        for (final ChatSession session in bucket.sessions) {
          rows.add(_buildSessionRow(session, indent: _bucketIndent));
        }
      }
    }
    return CustomScrollView(
      slivers: <Widget>[
        SliverList(
          delegate: SliverChildBuilderDelegate(
            (BuildContext context, int index) => rows[index],
            childCount: rows.length,
          ),
        ),
        SliverFillRemaining(
          hasScrollBody: false,
          child: hasAgent ? _buildPlaceholder() : _buildNoAgentHint(),
        ),
      ],
    );
  }

  /// 「创建会话」这一行的左右缩进（与一级组标题对齐）。
  static const double _groupIndent = 8;

  /// 置顶组里的会话行缩进（叶子挂在一级节点下）。
  static const double _pinnedIndent = 10;

  /// 未置顶组里的会话行缩进（叶子挂在二级时间节点下，再往里一层）。
  static const double _bucketIndent = 24;

  /// 列表第一行：**「创建会话」占一行**（用户 2026-12-06）。
  ///
  /// 与对话页标题栏那颗「+」是**两个入口**（用户明确要求都留）：这里是"我在看
  /// 会话列表、想再开一个"的顺手位置，那颗是对话页的操作键；动作本身仍转交中栏
  /// （[SessionListBridge.createSession]），不另立一套。
  ///
  /// 没选 agent / 中栏还没挂载时置灰（新建会话必须知道建给谁）；锁定态（正在看
  /// 临时员工的过程）点它只提示原因——新建等于切走这一屏，与切换同一口径。
  Widget _buildCreateRow() {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool canCreate = _bridge.hasPublisher && _bridge.hasAgent;
    final bool locked = _bridge.locked;
    final bool enabled = canCreate && !locked;
    return Padding(
      padding: const EdgeInsets.fromLTRB(_groupIndent, 4, _groupIndent, 2),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          key: const ValueKey<String>('session-create'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: !canCreate
              ? null
              : (locked ? _showLockedHint : _createSession),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.add_circle_outline,
                  size: 16,
                  color: enabled ? cs.primary : cs.outline,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    locked ? '先切回主会话再新建' : '创建会话',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: enabled ? cs.primary : cs.outline,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 一级节点（`置顶` / `未置顶`）：标题 + 计数 + 折叠三角。
  ///
  /// 它**不是**会话行：不参与"当前会话"高亮，也不吃右键菜单；点一下只折叠这一组。
  Widget _buildGroupHeader(SessionGroup group) {
    final bool collapsed = _collapsedGroups.contains(group.key);
    return _GroupHeaderRow(
      key: ValueKey<String>('session-group-${group.kind.name}'),
      label: group.label,
      count: group.count,
      collapsed: collapsed,
      indent: _groupIndent,
      bold: true,
      onToggle: () => _toggleGroup(group.key),
    );
  }

  /// 二级节点（`今天` / `一周内` / `一月内` / `更早`）。
  Widget _buildBucketHeader(SessionBucket bucket) {
    final bool collapsed = _collapsedGroups.contains(bucket.key);
    return _GroupHeaderRow(
      key: ValueKey<String>('session-bucket-${bucket.bucket.name}'),
      label: bucket.label,
      count: bucket.sessions.length,
      collapsed: collapsed,
      indent: _groupIndent + 14,
      bold: false,
      onToggle: () => _toggleGroup(bucket.key),
    );
  }

  /// 折叠 / 展开某一组（键见 [SessionGroup.key] / [SessionBucket.key]）。
  void _toggleGroup(String key) {
    setState(() {
      if (!_collapsedGroups.remove(key)) _collapsedGroups.add(key);
    });
  }

  /// 一个会话叶子行。
  Widget _buildSessionRow(ChatSession session, {required double indent}) {
    return _SessionRow(
      session: session,
      indent: indent,
      selected: session.sessionId == _bridge.currentSessionId,
      working: _bridge.workingSessionIds.contains(session.sessionId),
      pinned:
          SessionPinStore.instance.isPinned(_bridge.agentId, session.sessionId),
      time: relativeTime(
        session.updatedAt > 0
            ? DateTime.fromMillisecondsSinceEpoch(session.updatedAt)
            : null,
      ),
      onSelect: () => _selectSession(session),
      onMenu: (Offset tapPos) => _showItemMenu(session, tapPos),
      onTogglePin: () => unawaited(
        SessionPinStore.instance.toggle(_bridge.agentId, session.sessionId),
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

/// 树里的一个**组标题**（一级「置顶 / 未置顶」或二级「今天 / 一周内 / …」）。
///
/// 用户 2026-12-06：「按类型、时间做两级」——这一行就是树的枝干：左边折叠三角，
/// 中间名字，右边计数；点一下只折叠这一组（不切会话、不折叠左栏）。
/// 不画分割线（与条目同一口径：靠底色与缩进分层），悬停给一档极淡的底色。
class _GroupHeaderRow extends StatefulWidget {
  const _GroupHeaderRow({
    super.key,
    required this.label,
    required this.count,
    required this.collapsed,
    required this.indent,
    required this.bold,
    required this.onToggle,
  });

  /// 组名（`置顶` / `未置顶` / `今天` / `一周内` / `一月内` / `更早`）。
  final String label;

  /// 组里的会话数。
  final int count;

  /// 是否折起来了（三角朝右）。
  final bool collapsed;

  /// 左侧缩进（二级比一级再进一层，树才有层次）。
  final double indent;

  /// 一级组用粗一档的字重（二级是它的子节点，同一档小字）。
  final bool bold;

  /// 点整行折叠 / 展开。
  final VoidCallback onToggle;

  @override
  State<_GroupHeaderRow> createState() => _GroupHeaderRowState();
}

class _GroupHeaderRowState extends State<_GroupHeaderRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(widget.indent, 4, widget.indent, 0),
      child: InkWell(
        onTap: widget.onToggle,
        onHover: (bool value) {
          if (_hovered == value) return;
          setState(() => _hovered = value);
        },
        hoverColor: Colors.transparent,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: Container(
          padding: const EdgeInsets.fromLTRB(2, 4, 4, 4),
          decoration: BoxDecoration(
            color: _hovered
                ? cs.primaryContainer.withValues(alpha: 0.12)
                : null,
            borderRadius: BorderRadius.circular(AppRadius.sm),
          ),
          child: Row(
            children: <Widget>[
              Icon(
                widget.collapsed ? Icons.chevron_right : Icons.expand_more,
                size: 15,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(width: 2),
              Expanded(
                child: Text(
                  widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: widget.bold
                        ? FontWeight.w600
                        : FontWeight.w500,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
              Text(
                '${widget.count}',
                style: TextStyle(fontSize: 10, color: cs.outline),
              ),
            ],
          ),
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
    required this.indent,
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

  /// 左侧缩进：叶子挂在哪个枝干下就缩进到那一层（置顶 < 未置顶的二级时间桶）。
  final double indent;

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
      padding: EdgeInsets.fromLTRB(widget.indent, 2, 8, 2),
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
