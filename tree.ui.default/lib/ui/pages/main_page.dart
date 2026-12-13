import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../models/agent.dart';
import '../../io/api_service.dart';
import '../../io/local_executor_service.dart';
import '../../io/platform_support.dart';
import '../../io/service_availability.dart';
import '../../io/ssh_executor_service.dart';
import '../../io/station_client.dart';
import '../../io/ui_state.dart';
import '../../io/workspace_refresh_service.dart';
import '../app_radius.dart';
import '../app_theme.dart';
import '../personalization_service.dart';
import '../services/active_file_store.dart';
import '../services/detail_selection.dart';
import '../services/file_open_request.dart';
import '../services/onboarding_requests.dart';
import '../services/onboarding_state.dart';
import '../services/onboarding_steps.dart';
import '../services/terminal_toggle_request.dart';
import '../widgets/activity_bar_item.dart';
import '../widgets/agent_config_panel.dart';
import '../widgets/agent_list.dart';
import '../widgets/app_toast.dart';
import '../widgets/create_agent_dialog.dart';
import '../widgets/detail_panel.dart';
import '../widgets/dev_inspector_window.dart';
import '../widgets/download_panel.dart';
import '../widgets/file_panel.dart';
import '../widgets/mcp_config_panel.dart';
import '../widgets/message_panel.dart';
import '../widgets/onboarding_guide.dart';
import '../widgets/plugin_panel.dart';
import '../widgets/production_line_panel.dart';
import '../widgets/production_line_model_info_panel.dart';
import '../widgets/production_line_workbench.dart';
import '../widgets/production_task_detail_panel.dart';
import '../widgets/question_panel.dart';
import '../widgets/right_panel_host.dart';
import '../widgets/session_list_panel.dart';
import '../widgets/teammates_window_page.dart';
import '../widgets/llm_calls_panel.dart';
import '../widgets/tool_runs_panel.dart';
import '../widgets/todo_panel.dart';
import '../widgets/window_chrome.dart';
import 'settings_page.dart';

/// 文件窗 workspaceId 的纯口径（D4）：产线上下文 → `line:<id>`；
/// 否则跟当前 Agent 的工作空间（都没有则为空，由调用方渲染空态）。
String fileScopeWorkspaceIdOf({
  required Map<String, dynamic>? line,
  required String agentWorkspaceId,
}) {
  if (line != null) {
    final String id = '${line['id'] ?? ''}'.trim();
    return id.isEmpty ? '' : 'line:$id';
  }
  return agentWorkspaceId;
}

/// 主页面 - 三栏布局
///
/// 左栏：Agent 列表（初始 260px，最小 200px，**上限随窗口宽度变化**）
/// 中栏：消息交互（弹性宽度，占据剩余空间，最小 360px）
/// 右栏：文件管理（初始 340px，最小 240px，**上限随窗口宽度变化**）
///
/// 支持通过拖拽分隔条调整左栏和右栏宽度；**中栏也能折叠**（收成窄条，让出的
/// 宽度归展开着的侧栏，右栏优先）——右栏读文件时因此能用满整窗；
/// 窗口尺寸过小时显示提示页面。
class MainPage extends StatefulWidget {
  const MainPage({super.key});

  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> with WidgetsBindingObserver {
  // 左栏当前宽度，初始 260px
  double _leftWidth = 260;
  // 右栏当前宽度，初始 340px
  double _rightWidth = 340;

  // 折叠状态
  bool _leftCollapsed = false;
  bool _rightCollapsed = false;

  /// 已经处理过的详情选中项身份版本（见 [_onDetailSelected]）。
  int _seenDetailRevision = DetailSelection.instance.selectionRevision;

  /// 已经响应的「打开工作区文件」请求序号（见 [_onFileOpenRequested]）。
  int _seenFileOpenRevision = FileOpenRequest.instance.revision;
  /// 中栏（消息交互）是否折叠成窄条
  ///
  /// 用户 2026-10-04：「中间页支持折叠（右侧面板文件浏览时还是不够用）」——
  /// 折叠中栏让出的宽度交给**展开着的侧栏**（右栏优先，见 [_rightAbsorbs]），
  /// 这时右栏一路顶到窗口最右边，读文件能用满整窗；再点窄条上的箭头就回来。
  bool _centerCollapsed = false;

  // 折叠时宽度
  static const double _collapsedWidth = 40;

  /// 左侧活动栏宽度（VS Code 风格图标条，常驻不参与折叠动画）
  ///
  /// 必须**独立于** [_leftCollapsed] 的宽度动画：若把活动栏放进
  /// `AnimatedContainer` 内部，折叠左栏时它会被压到 [_collapsedWidth]，
  /// 图标显示不全。
  static const double _activityBarWidth = 48;

  /// 两个拖拽分隔条的宽度（展开时每个 6px，收起时为 0）
  static const double _dividerWidth = 6;

  /// 左侧活动栏当前选中的功能面板：0=会话列表，1=插件面板
  int _leftPanel = 0;

  /// Agent 选择列是否展开（活动栏「Agent 列表」那颗键：按需弹出、选完收起）。
  ///
  /// 用户 2026-11-22：「大多数情况下，用户根本不用这个列表（用户更倾向于创建
  /// 会话）……改成点击 agent 列表后在左侧弹，现在 agent 列表的位置放会话」。
  /// 所以它不再是一个常驻面板：默认收着，会话列表占着原来那一格。
  bool _agentListOpen = false;

  /// Agent 选择列的期望宽度（窗口够宽时按它，不够时自己收窄，
  /// 见 [_agentColumnWidthFor]）。
  static const double _agentColumnPreferredWidth = 240;

  /// Agent 选择列的下限：再窄 Agent 名称与两行预览就没法读了。
  static const double _agentColumnMinWidth = 160;


  // 侧栏折叠/展开的动画时长与曲线（宽度平滑过渡 + 内容淡入淡出）
  static const Duration _sidebarAnimDuration = Duration(milliseconds: 60);
  static const Curve _sidebarAnimCurve = Curves.linear;

  /// 移动端底部导航当前页（0=Agent 列表，1=消息，2=文件）
  int _mobileTab = 0;

  /// 内置左栏面板数量（Agent 列表 / 插件管理 / 下载 / 生产线）。
  static const int _builtinLeftPanelCount = 4;

  /// 当前选中的产线（左栏列表选中 ⇒ 中栏切到产线工作台，§16.1）。
  Map<String, dynamic>? _selectedProductionLine;

  /// 产线列表刷新令牌：工作台改 / 删产线后递增，左栏据此重拉清单。
  int _productionRefreshToken = 0;

  /// 左侧是否停在「生产线」页（决定中栏显示工作台还是对话）。
  bool get _productionActive => _leftPanel == 3;

  /// 右栏「文件」「模型信息」的产线作用域：只有**停在生产线页**且选了一条产线
  /// 才生效；切回 Agent 列表后立刻回落到当前 Agent（STAB-PL-5 / D4）。
  Map<String, dynamic>? get _lineScope =>
      _productionActive ? _selectedProductionLine : null;

  /// 文件窗的 workspaceId：产线 = `line:<id>`（files 插件按 line.yaml 解析根），
  /// 其余 = 当前 Agent 的工作空间。
  String get _fileScopeWorkspaceId => fileScopeWorkspaceIdOf(
    line: _lineScope,
    agentWorkspaceId: _selectedAgent?.workspaceId ?? '',
  );


  // 当前选中的 Agent（未选择时为 null）
  Agent? _selectedAgent;

  /// 热重启：上一世选中的 agent id（列表回来后落位一次；空 = 冷启动）。
  String _restoredSelectionAgentId = '';

  // 当前会话 ID（中栏切换会话时更新；Todo 面板按会话隔离查询 todos）
  String _currentSessionId = 'session_default';

  // 消息面板刷新触发器（递增触发 MessagePanel 重新加载历史）
  int _refreshTrigger = 0;

  // 提问定位目标消息 id（右侧「问题回复」导航触发）
  String? _navigateMessageId;

  // 提问定位触发号（递增触发 MessagePanel 定位滚动）
  int _navigateTrigger = 0;

  // 当前选中 Agent 的列表（默认空，通过"创建 Agent"新增）
  List<Agent> _agents = <Agent>[];

  // 左右栏宽度限制：两侧都**只有下限是固定值**，上限不写死——统一取
  // "当前可用宽度 - 中栏最小宽度"（见 [_sideBudgetFor]），这样阅读文件
  // （长行 / 宽表格 / 宽 PDF）或编辑长提示词时，任一侧都能拖到接近整窗宽。
  static const double _leftMinWidth = 200;
  static const double _rightMinWidth = 240;

  /// 侧栏宽度下限的**通用**值：上限判定用它，保证"上限 ≥ 下限"不会翻转。
  static const double _minSideWidth =
      _leftMinWidth < _rightMinWidth ? _leftMinWidth : _rightMinWidth;

  /// 中栏（消息交互）最小宽度：左右栏变宽时给中栏留出的底线，防止中栏被压没。
  static const double _centerMinWidth = 360;

  /// 中栏当前要预留的宽度：折叠时它只剩一根 [_collapsedWidth] 窄条，
  /// 展开时才要 [_centerMinWidth]。侧栏预算与拖拽上限都以它为基准，
  /// 所以折叠中栏之后侧栏能一路拖到接近整窗宽。
  double get _centerReserveWidth =>
      _centerCollapsed ? _collapsedWidth : _centerMinWidth;

  /// 中栏折叠时**右栏承接**它让出的宽度。
  ///
  /// 右栏优先是有理由的：折叠中栏的动机就是"右栏读文件要地方"。
  bool get _rightAbsorbs => _centerCollapsed && !_rightCollapsed;

  /// 右栏也收着时，由左栏承接。
  bool get _leftAbsorbs => _centerCollapsed && _rightCollapsed && !_leftCollapsed;

  /// 固定占用的横向宽度：活动栏 + Agent 选择列（展开时）+ 当前**可见**的分隔条。
  ///
  /// 收起的分隔条不占宽度（原有行为）；正在**承接**中栏空间的侧栏，它的分隔条
  /// 也不占宽度——那一侧的宽度此刻由窗口决定，不再是用户可拖的量（拖它不会有
  /// 任何位移，留着只会让人以为控件坏了）。
  ///
  /// [availableWidth] 只喂给 Agent 选择列：它是**挤位式**的（用户 2026-11-22
  /// 定稿，「插在活动栏与会话列表之间，会话列表被往右挤」），窗口不够宽时它自己
  /// 先收窄，绝不把中栏压破。
  double _chromeWidthFor(double availableWidth) =>
      _activityBarWidth +
      _agentColumnWidthFor(availableWidth) +
      ((_leftCollapsed || _leftAbsorbs) ? 0 : _dividerWidth) +
      ((_rightCollapsed || _rightAbsorbs) ? 0 : _dividerWidth);

  /// Agent 选择列（挤位式）此刻该占多宽：0 = 收着。
  ///
  /// 宽度**只由"窗口还养不养得起它"决定**：活动栏 + Agent 列 + 会话栏下限 +
  /// 中栏保底 + 右栏（按此刻的折叠态取下限或窄条）+ 两颗分隔条，剩下的全给它，
  /// 最多 [_agentColumnPreferredWidth]；不够就一路收到 [_agentColumnMinWidth]
  /// 为止（再窄列表就没法用了）。
  ///
  /// 这条兜底算过最窄的一档：窗口 1024（最小窗口）、右栏展开时
  /// `48 + 160 + 200 + 240 + 360 + 12 = 1020 ≤ 1024`——**仍不溢出**。
  /// 它是挤位列，宁可自己窄一点，也不能把中栏或侧栏挤破（那是黄条真故障）。
  double _agentColumnWidthFor(double availableWidth) {
    if (!_agentListOpen) return 0;
    final double rightSlot =
        _rightCollapsed ? _collapsedWidth : _rightMinWidth;
    final double room = availableWidth -
        _activityBarWidth -
        _leftMinWidth -
        rightSlot -
        _centerMinWidth -
        _dividerWidth * 2;
    // 窗口已经养不起这一列了（连下限都不够）：**主动收成 0**，把宽度让给
    // 会话列表与消息区。用户 2026-12-05：窗口缩小时页面要自适应，不能因为
    // 一个可能根本没用上的 Agent 列把 Row 撑破。
    // 早先这里兜底返回 [_agentColumnMinWidth]，等于宁可挤出黄条也不让自己消失。
    if (room <= _agentColumnMinWidth) return 0;
    return room < _agentColumnPreferredWidth
        ? room
        : _agentColumnPreferredWidth;
  }


  /// 当前 build 时整页可用宽度（由 [_buildThreeColumnLayout] 的 LayoutBuilder 写入）。
  /// 拖拽侧栏分隔条时用它算上限；为 null 表示尚未完成首帧布局。
  double? _layoutAvailableWidth;

  /// 本帧是否已安排"帧后收敛侧栏宽度"的回调（防止重复安排）
  bool _sideNormalizeScheduled = false;

  /// 是否正在拖拽侧栏分隔条（拖拽期间帧后收敛让位给拖拽本身）
  bool _sideDragging = false;

  /// 正在拖的是不是**左栏**那一侧的分隔条（决定拖拽结束是否算"用户调过右栏宽度"）
  bool _sideDragLeft = false;

  /// 用户是否**亲手调过右栏宽度**（用户 2026-11-08：右栏窗口按内容自适应宽度）。
  ///
  /// 置真之后本会话内不再按窗口的 [RightPanelEntry.preferredWidth] 放宽：即使只放宽
  /// 不缩窄，也会把用户刚调好的宽度抢回去。所以用户拖过右栏分隔条就彻底让位
  /// （口径 D7：会话级全局，不按窗口分别记忆）。
  bool _rightWidthUserOverride = false;

  /// 上一次布局的可用宽度：用来识别窗口"变窄 / 变宽"**跨越**阈值那一下
  /// （只在跨越时自动折叠 / 展开右栏，免得与用户手动操作打架）。
  double? _prevLayoutWidth;

  /// 右栏是否因**窗口过窄自动**折叠（窗口恢复够宽时据此自动展开；
  /// 用户自己点开的折叠不会被窗口宽度悄悄拽回来）。
  bool _rightAutoCollapsed = false;

  /// 左栏是否因**窗口过窄自动**折叠（同上：只回滚"因窗口变宽折回去的那次"）。
  bool _leftAutoCollapsed = false;

  /// 窗口可用宽度低于它时自动折叠右栏（用户 2026-10-19：省手动点击折叠按钮）。
  ///
  /// 取 1120：默认窗口 1280 宽时三栏都放得舒服；缩到 1120 以下中栏开始局促，
  /// 这时替用户把右栏收成窄条，把宽度让给对话区。
  static const double _autoCollapseRightBelow = 1120;

  /// 窗口可用宽度低于它时自动折叠左栏（用户 2026-12-05：窗口缩小时要自适应）。
  ///
  /// 取 700 是按最窄的一档算出来的：活动栏 48 + 左栏下限 200 + 中栏保底 360
  /// + 右栏窄条 40 + 两条分隔线 12 = 660。缩到 660 以下三栏就放不下了，
  /// 700 留一点余量：这时把会话列表收成窄条，宽度全让给消息区；再宽回来
  /// 就展开（只有"因它自动收的"才展开）。
  static const double _autoCollapseLeftBelow = 700;

  // 窗口**不再设最小尺寸**（用户 2026-12-05：「不设下限，能多小就多小」）。
  //
  // 早先宽/高低于 1024×600 就整页换成一句「窗口尺寸过小，请调整窗口大小」，
  // 用户缩窗口时看到的是三栏界面整个消失（连活动栏上的红黄绿都没了，窗口
  // 没法关也没法最小化）——那不是自适应，是撂挑子。
  //
  // 现在改成渐进收窄：窗口变窄时依次自动收起 Agent 选择列、折叠右栏、折叠
  // 左栏（见 [_autoCollapseSidesByWidth]），中栏吃剩下的宽度；渲染层再用
  // [_fitSideWidths] 兜底夹紧，任何宽度下都不让 Row 溢出。

  /// 处理清空 agent 对话历史
  ///
  /// 调用后端 DELETE 接口清空指定 agent 的历史，并触发中栏重新加载（清空显示）。
  /// 当前选中的 agent 才需要触发中栏刷新；其他 agent 只清后端数据即可。
  Future<void> _handleClearHistory(Agent agent) async {
    try {
      await ApiService.clearConversationHistory(agent.id);
      // 若清空的是当前选中的 agent，则触发中栏刷新
      if (agent.id == _selectedAgent?.id) {
        setState(() {
          _refreshTrigger++;
        });
      }
    } catch (e) {
      if (mounted) {
        AppToast.auto(context, '清空失败: $e');
      }
    }
  }

  /// 处理右侧「问题回复」页的定位导航。
  ///
  /// - 主 agent 提问：切换中栏到该提问所属 agent/会话，并滚动定位到该提问卡片。
  /// - 成员提问：打开该成员的工作进度详情窗口并滚动定位（不动中栏/左栏上下文）。
  Future<void> _handleNavigateToQuestion({
    required bool isMember,
    required String agentId,
    required String teamId,
    required String sessionId,
    required String messageId,
  }) async {
    if (isMember) {
      // 成员提问：打开成员进度详情窗口并滚动定位
      Agent? leader;
      for (final Agent a in _agents) {
        if (a.id == teamId) {
          leader = a;
          break;
        }
      }
      if (leader == null) {
        if (mounted) {
          AppToast.auto(context, '该提问所属 Agent 不存在或已删除');
        }
        return;
      }
      String memberName = '';
      try {
        final List<Map<String, dynamic>> members =
            await ApiService.getTeammates(leader.id);
        for (final Map<String, dynamic> m in members) {
          if ((m['id'] as String?) == agentId) {
            memberName = (m['name'] as String?) ?? '';
            break;
          }
        }
      } catch (_) {
        // 拉取成员名失败时回退用成员 id 显示
      }
      if (!mounted) return;
      final Agent leaderAgent = leader;
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => TeammateDetailPage(
            leader: leaderAgent,
            memberId: agentId,
            memberName: memberName.isNotEmpty ? memberName : agentId,
            sessionId: sessionId,
            scrollToMessageId: messageId,
          ),
        ),
      );
      return;
    }
    // 主 agent 提问：切换中栏上下文并滚动定位
    Agent? target;
    for (final Agent a in _agents) {
      if (a.id == agentId) {
        target = a;
        break;
      }
    }
    if (target == null) {
      if (mounted) {
        AppToast.auto(context, '该提问所属 Agent 不存在或已删除');
      }
      return;
    }
    final Agent targetAgent = target;
    setState(() {
      _selectedAgent = targetAgent;
      _currentSessionId = sessionId;
      _navigateMessageId = messageId;
      _navigateTrigger++;
    });
  }

  /// 处理右侧「正在执行的 tool」页的**定位导航**：点某一行 ⇒ 切中栏到该运行所属的
  /// **agent / 会话**（与「问题回复」页同一范式；只切上下文，**不**滚动定位到某条消息）。
  ///
  /// agent 已不存在（被删 / 是名册未知的临时员工 id）⇒ 给可读提示并**不动**当前上下文。
  Future<void> _handleNavigateToToolRun({
    required String agentId,
    required String sessionId,
  }) async {
    Agent? target;
    for (final Agent a in _agents) {
      if (a.id == agentId) {
        target = a;
        break;
      }
    }
    if (target == null) {
      if (mounted) {
        AppToast.auto(context, '该运行所属 Agent 不存在或已删除');
      }
      return;
    }
    final Agent targetAgent = target;
    setState(() {
      _selectedAgent = targetAgent;
      _currentSessionId = sessionId;
      // 只切上下文：清掉上一次的消息定位目标，并递增触发号让中栏按新会话重载
      _navigateMessageId = null;
      _navigateTrigger++;
    });
  }

  /// 弹出创建 Agent 配置对话框，并在确认后加入列表
  ///
  /// 创建成功的 Agent 会自动持久化到后端，并自动选中，方便立即开始对话。
  Future<void> _handleCreateAgent() async {
    final Map<String, dynamic>? result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (BuildContext context) => const CreateAgentDialog(),
    );
    if (result == null || !mounted) return;

    try {
      final Agent agent = await ApiService.createAgent(
        name: result['name'] as String,
        modelId: result['model_id'] as String,
        systemPrompt: result['system_prompt'] as String? ?? '',
        teamMemberCount: result['team_member_count'] as int?,
        maxLevel: result['max_level'] as int?,
        maxMembersPerLevel: result['max_members_per_level'] as int?,
      );
      if (!mounted) return;
      setState(() {
        _agents.add(agent);
        _selectedAgent = agent;
        _currentSessionId = 'session_default';
        // 新建完就选中了它：Agent 选择列的任务结束，收起（选择器不必留着）
        _agentListOpen = false;
      });
    } catch (e) {
      if (mounted) {
        AppToast.auto(context, '创建失败: $e');
      }
    }
  }

  /// 删除指定 agent（连同其对话历史），并同步后端
  ///
  /// 核心有**两道闸门**（见 `CoreServer._deleteAgent`），这里把它们变成可操作交互：
  /// - **有下级成员** ⇒ 核心回 409 + 下级清单，这里摊开清单请用户确认，再带
  ///   `cascade: true` 重试（"删掉组长会让组员变孤儿"不再是一次点击就发生的事）；
  /// - **正在运行** ⇒ 提示"先停止并等它空闲"（`stop` 抢不动正在执行的工具，
  ///   核心不替用户等待）。
  ///
  /// 删除成功后的收尾：按 teamId 注销该 agent 的执行器（注销后端注册、关闭 SSH
  /// 连接、清理 per-team 内存状态），无论其是否为当前选中 agent——避免删除/重建后
  /// 旧注册残留导致新 agent 走错执行通道。
  Future<void> _handleDeleteAgent(Agent agent) async {
    try {
      await ApiService.deleteAgent(agent.id);
      if (!mounted) return;
      _afterAgentDeleted(agent);
    } on AgentDeleteBlocked catch (blocked) {
      if (!mounted) return;
      if (!blocked.needsCascade) {
        _toast('删除失败: $blocked');
        return;
      }
      final List<String> names = <String>[
        for (final Map<String, dynamic> member in blocked.cascadeRequired)
          '${member['name']}（L${member['level']}）',
      ];
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext ctx) => AlertDialog(
          title: const Text('连同下级成员一并删除？'),
          content: Text(
            '「${agent.name}」还有 ${names.length} 个下级成员：\n'
            '${names.join('、')}\n\n'
            '删除会连同它们一起移除（对话历史一并删除），此操作不可恢复。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text(
                '一并删除',
                style: TextStyle(color: Colors.red),
              ),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      try {
        await ApiService.deleteAgent(agent.id, cascade: true);
        if (!mounted) return;
        _afterAgentDeleted(agent);
      } catch (e) {
        if (mounted) _toast('删除失败: $e');
      }
    } catch (e) {
      if (mounted) _toast('删除失败: $e');
    }
  }

  /// 删除成功后的本地收尾（列表、执行器注册、选中态与插件作用域）。
  void _afterAgentDeleted(Agent agent) {
    setState(() {
      _agents.removeWhere((a) => a.id == agent.id);
      // 注销该 team 的本地执行器（后端清注册，前端移除状态）
      LocalExecutorService.instance.deactivateTeam(agent.id);
      // 注销该 team 的 SSH 执行器（后端清注册并删除该 agent 的 SSH 配置，
      // 前端关闭连接并移除状态）
      unawaited(SshExecutorService.instance.deactivateTeam(agent.id));
      if (_selectedAgent?.id == agent.id) {
        _selectedAgent = null;
      }
    });
  }

  /// 统一的轻量提示（右下角 Toast，见 [AppToast]）。
  void _toast(String message) => AppToast.auto(context, message);

  // ── 新手引导（首次使用；每一步都能跳过） ─────────────────────────────

  /// 引导浮层是否可见。
  bool _guideVisible = false;

  /// 当前第几步（0 基，见 [kOnboardingSteps]）。
  int _guideIndex = 0;

  /// 右栏窗口的外部打开请求（引导第 1/3/6 步用）：窗口 id + 请求序号。
  ///
  /// 右栏 2026-10-18 起是窗口宿主（[RightPanelHost]）：「文件 / 模型信息 / 设置」
  /// 各是一个**按需打开的窗口**，引导「带我过去」用这两个字段把对应窗叫出来。
  String? _rightWindowId;
  int _rightWindowRevision = 0;

  /// 右栏「生产线任务」窗口当前指向（工作台点任务时写入）。
  String _productionTaskLineId = '';
  String _productionTaskTaskId = '';

  /// 打开「设置」窗时是否要滚到「自定义模型」一节（引导第 1 步）。
  bool _settingsFocusModels = false;

  /// 右栏各区的**外部刷新触发**（由主页面统一监听 `WorkspaceRefreshService` 后递增，
  /// 再透给窗口身体——避免「文件」窗与「正在执行的 tool」窗各自监听、互相抢
  /// `takeAreas()`，那是个"取走即清空"的通知）。
  int _fileRefreshTrigger = 0;
  int _todoRefreshTrigger = 0;
  int _toolRunsRefreshTrigger = 0;

  /// LLM 用量账本刷新触发（右栏「LLM 调用」窗）：每次有新调用落账就重读尾部。
  int _usageRefreshTrigger = 0;

  /// agent 列表退避重试的待触发计时器（dispose 时取消，避免页面销毁后仍挂着定时器）。
  Timer? _agentsRetryTimer;

  /// 活动栏里「插件管理」的位置（引导第 5 步）。
  static const int _pluginPanelIndex = 1;

  /// 运行中的 tree.agent 版本低于 UI 期望时的顶部横幅文案（空串 = 没问题）。
  String _agentVersionWarning = '';

  /// 中栏 / 右栏的焦点观测节点（设置 → 个性化里的两条「自动拉大」的触发面）。
  ///
  /// 为什么用 FocusNode 而不是 `Focus(onFocusChange:)` 包一层：本页要塞进去观测的
  /// 是**别处构建好的**三栏内容（`MessagePanel` / `RightPanelHost`），包一层就等于
  /// 改变它们的父子结构；而 `FocusNode.hasFocus` 的语义本来就包含"后代持焦点"
  /// （`focus_manager.dart` 的 `hasFocus => hasPrimaryFocus || 祖先链包含本节点`），
  /// 直接挂在 `Focus(focusNode: …)` 上是**只加观测、不改结构**。
  final FocusNode _centerFocus = FocusNode(debugLabel: 'main_page_center');
  final FocusNode _rightFocus = FocusNode(debugLabel: 'main_page_right');

  /// 「用户此刻在哪一栏」的两个判据（自动拉大的触发面）。
  ///
  /// 为什么不能只问 `FocusNode.hasFocus`：中栏的消息面板**启动就 autofocus**，
  /// 于是"焦点在中栏"从第一帧起就恒为真——用户后来再点中栏，焦点没有变化、
  /// 事件不会再来一次，自动拉大就永远不会生效。所以这里同时认**栏内指针按下**
  /// （真实用户动作），并记住最后一次动作落在哪一栏。
  bool _centerFocusInside = false;
  bool _rightFocusInside = false;

  /// 启动那一刻的焦点落位**不算用户行为**（用户 2026-12-13：「刚开始不算闲时」）。
  ///
  /// 首个焦点决策直接吞掉：中栏的 autofocus 不是"用户把注意力放到了中栏"，
  /// 拿它去触发自动拉大 ⇒ 首次启动就把左栏收走，那不是用户要的首屏。
  bool _startupFocusSettled = false;

  /// 上一帧的「中栏宽度 / 右栏宽度」与当时的窗口宽度（「闲时折左栏」的基线）。
  ///
  /// 判据是**中栏或右栏任一变宽**（用户 2026-12-13：「只要右侧（中栏或右栏）变宽就
  /// 折叠左栏，含用户手动拖分隔条」），所以观测两栏各自的宽度；放在**每帧布局**，
  /// 自动拉大 / 手动拖 / 折叠展开三个来源因此一视同仁，不用在各处各记一笔。
  (double, double)? _lastPaneWidths;
  double? _lastPaneAvailable;

  /// "折左栏"是否已排到帧后（每帧最多排一次，见 [_scheduleCollapseLeftWhenIdle]）。
  bool _collapseLeftScheduled = false;

  /// 拖拽开始那一刻的「中栏 / 右栏宽度」（松手时与当前值比较，判断用户是否拖宽了右侧）。
  (double, double)? _dragStartPanes;

  /// 右栏此刻聚焦的窗口 id（`files` / `settings` / `detail` …）。
  ///
  /// 为什么要单独记：`RightPanelHost` 自己管 chip 切换，主页面看不见用户点了哪个
  /// chip；「文件查看自动拉大右栏」的判据里必须有"右侧停在文件窗"这一条，否则在
  /// 设置窗里点中焦点也会把右栏推开。宿主在用户主动打开 / 聚焦某窗时回调
  /// [_onRightWindowActivated]，这里顺手记一笔。
  String _rightActiveWindowId = 'files';

  /// 用户亲手拖过分隔条之后，本会话内**不再自动拉大**。
  ///
  /// 与 [_rightWidthUserOverride] 同一条理由（用户 2026-12-13 拍板 D2「只放宽不缩窄」）：
  /// 用户拖完再被自动改回原样，等于这条设置跟用户抢控制权。
  bool _personalizationWidenSuppressed = false;

  /// 焦点观测要防抖：焦点在栏内换行（消息列表 → 输入框）不该重复决策。
  ///
  /// 用帧后回调而不是定时器：焦点变化本来就是帧粒度的事件，攒到帧后算一次即可。
  bool _focusDecisionScheduled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 中栏点了工具行 / 思考行 → 详情在右栏；右栏收着的话先展开，
    // 否则用户点了半天什么也没发生
    DetailSelection.instance.addListener(_onDetailSelected);
    FileOpenRequest.instance.addListener(_onFileOpenRequested);
    // 工作空间数据变更（工具写文件 / git / todo / 工具启停）→ 右栏对应窗口增量刷新
    WorkspaceRefreshService.instance.addListener(_onWorkspaceChanged);
    // 设置 → 个性化：焦点落在中栏 / 右栏内部时按用户设的比值拉大那一侧
    _centerFocus.addListener(_onPaneFocusChanged);
    _rightFocus.addListener(_onPaneFocusChanged);
    // 「文件查看自动拉大右栏」的触发条件之一是"右侧选择到文件"——文件窗在哪里打开
    // 哪份文件，只有它自己知道，所以听它发布的那份只读状态。
    ActiveFileStore.instance.addListener(_onActiveFileChanged);
    // 启动默认折叠右栏（出厂开）：**只作用于冷启动**，热重启续跑时由快照说了算。
    _applyStartupPersonalization();
    // 热重启：先认下"这一窗该选谁"（有快照时），再拉列表；列表回来时按它落位，
    // 避免"先默认 agent 再跳"（计划 §4.5 恢复顺序第 2 条）。
    final Map<String, dynamic>? selection = UiStateRegistry.instance.take(
      UiStatePartKeys.selection,
    );
    if (selection != null) {
      _restoredSelectionAgentId = '${selection['agent_id'] ?? ''}'.trim();
      final String restoredSession = '${selection['session_id'] ?? ''}'.trim();
      if (restoredSession.isNotEmpty) _currentSessionId = restoredSession;
    }
    UiStateRegistry.instance.register(_SelectionStatePart(page: this));
    _loadAgents();
    unawaited(_maybeShowGuide());
    unawaited(_checkAgentPluginVersion());
  }

  @override
  void dispose() {
    _agentsRetryTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    DetailSelection.instance.removeListener(_onDetailSelected);
    FileOpenRequest.instance.removeListener(_onFileOpenRequested);
    WorkspaceRefreshService.instance.removeListener(_onWorkspaceChanged);
    _centerFocus.removeListener(_onPaneFocusChanged);
    _rightFocus.removeListener(_onPaneFocusChanged);
    _centerFocus.dispose();
    _rightFocus.dispose();
    ActiveFileStore.instance.removeListener(_onActiveFileChanged);
    // 清理本地执行器：注销核心进程注册并释放 WebSocket 引用
    LocalExecutorService.instance.cleanup();
    // 清理 SSH 执行器：仅释放引用（不注销，SSH 配置后端持久化）
    SshExecutorService.instance.cleanup();
    super.dispose();
  }

  // ── 设置 → 个性化（用户 2026-12-13：「设置页增加「个性化」tab，首批五个开关」） ──

  /// 冷启动时应用「启动默认折叠右栏」。
  ///
  /// 三条硬口径：
  /// 1. **热重启续跑不覆盖**：有视图状态快照时（`UiStateRegistry.hasPending`）
  ///    用户此刻的折叠态是上一世带来的，不能被这条默认值推翻；
  /// 2. **窗口本来就窄**（已经按宽度自动折叠过）时不动手，避免与
  ///    [_autoCollapseSidesByWidth] 的状态记账打架；
  /// 3. 折起来要记在 [_rightAutoCollapsed] 上：这样窗口变宽时它**自己会回来**
  ///    （与"因窗口窄自动折叠"同一回滚口径），用户手动点开也仍以用户为准。
  void _applyStartupPersonalization() {
    if (!PersonalizationSettings.instance.collapseRightOnStart) return;
    if (UiStateRegistry.instance.hasPending) return;
    _rightCollapsed = true;
    _rightAutoCollapsed = true;
  }

  /// 焦点在某一栏里进出：攒到帧后统一决策一次（同帧多次变化只算一次）。
  void _onPaneFocusChanged() {
    if (!mounted) return;
    _centerFocusInside = _centerFocus.hasFocus;
    _rightFocusInside = _rightFocus.hasFocus;
    if (!_startupFocusSettled) {
      // 首个焦点落位是启动期的 autofocus，不是用户把注意力放到某一栏（见字段注释）
      _startupFocusSettled = true;
      return;
    }
    _scheduleFocusDecision();
  }

  /// 栏内指针按下（真实用户动作）：记下"用户在这一栏里"，再决策一次。
  ///
  /// 这条与焦点**互补**而不是重复：中栏从启动起就一直有焦点，用户之后点它不会
  /// 产生焦点变化事件；反过来点右栏文件树会带来焦点变化，但那时也应该立即决策。
  void _onPanePointerDown(bool right) {
    if (right) {
      _rightFocusInside = true;
      _centerFocusInside = _centerFocus.hasFocus && !_rightFocus.hasFocus;
    } else {
      _centerFocusInside = true;
      _rightFocusInside = false;
    }
    if (!mounted) return;
    _scheduleFocusDecision();
  }

  void _scheduleFocusDecision() {
    if (_focusDecisionScheduled) return;
    _focusDecisionScheduled = true;
    // `addPostFrameCallback` **本身不安排帧**：焦点/指针事件之后常常没有新帧，
    // 排进去的回调就一直不执行（首版就栽在这里——点中栏毫无反应）。所以按当前
    // 阶段分流：不在 build / layout 里时直接算（setState 合法），否则排帧后并
    // 主动确保有下一帧。
    final SchedulerPhase phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.idle) {
      _focusDecisionScheduled = false;
      _applyFocusDrivenWidening();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focusDecisionScheduled = false;
      if (!mounted) return;
      _applyFocusDrivenWidening();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 「右侧选择到文件」变化：同样按帧后决策（文件窗可能在 build 里发布）。
  void _onActiveFileChanged() {
    if (!_rightFocusInside) return;
    _scheduleFocusDecision();
  }

  /// 按焦点决定要不要把中栏 / 右栏拉大（用户 2026-12-13 拍板的五条口径）。
  ///
  /// 优先级：**右栏（文件窗）在前**——焦点在文件窗里时它就是用户正在看的东西，
  /// 中栏只是背景；两者都满足时按右栏处理，不去抢中栏的宽度。
  ///
  /// 「只放宽不缩窄」：拉大后保持，直到用户亲手拖分隔条
  /// （[_endSideDrag] 见 [_personalizationWidenSuppressed]）。
  void _applyFocusDrivenWidening() {
    if (_sideDragging) return;
    if (_personalizationWidenSuppressed) return;
    final double? available = _layoutAvailableWidth;
    if (available == null || available <= 0) return;
    final PersonalizationSettings prefs = PersonalizationSettings.instance;

    // ① 文件查看自动拉大右栏：右栏展开着 + 停在「文件」窗 + 真有文件开着 +
    //    用户此刻在右栏内部（用户口径：「右侧选择到文件且焦点位于内部」）
    if (prefs.fileWiden &&
        !_rightCollapsed &&
        _rightActiveWindowId == 'files' &&
        ActiveFileStore.instance.hasActiveFile &&
        (_rightFocusInside || _rightFocus.hasFocus)) {
      _widenRightForFile(prefs.fileWidenRatio, available);
      return;
    }
    // ② 中栏自动拉大：用户此刻在中栏内任意位置（消息流 / 输入框 / 工具条都算）
    if (prefs.centerWiden &&
        !_centerCollapsed &&
        (_centerFocusInside || _centerFocus.hasFocus)) {
      _widenCenter(prefs.centerWidenRatio, available);
    }
  }

  /// 把右栏拉到 [ratio] × 窗口宽度（不越预算、不动用户已拖过的宽度）。
  void _widenRightForFile(double ratio, double availableWidth) {
    final double target = availableWidth * ratio;
    if (_rightWidth >= target) return; // 只放宽，不缩窄
    final (double left, double right) = _dragCouple(
      availableWidth,
      target,
      _leftCollapsed ? 0 : _leftWidth,
      false,
    );
    if (right <= _rightWidth) return; // 预算已经不给更多
    setState(() {
      _rightWidth = right;
      if (!_leftCollapsed && !_leftAbsorbs) _leftWidth = left;
    });
  }

  /// 把**中栏本身**拉到 [ratio] × 窗口宽度：差额从**左栏**借（用户口径：「右侧是
  /// 指左栏右侧（即包含中栏）」，拉大右侧时被牺牲的就该是左栏）。
  ///
  /// 左栏借到下限（[_leftMinWidth]）就停手——不去压右栏（那是用户可能正在看的东西），
  /// 也不去压中栏保底（[_centerMinWidth]）。达不到目标就如实停在预算允许的最大值。
  void _widenCenter(double ratio, double availableWidth) {
    final double target = availableWidth * ratio;
    final double chrome = _chromeWidthFor(availableWidth);
    final double leftSlot = _leftCollapsed ? _collapsedWidth : _leftWidth;
    final double rightSlot = _rightCollapsed ? _collapsedWidth : _rightWidth;
    final double currentCenter = availableWidth - chrome - leftSlot - rightSlot;
    if (currentCenter >= target) return; // 只放宽，不缩窄
    final double need = target - currentCenter;
    // 左栏最多能让出多少（到下限为止）
    final double giveFromLeft = _leftCollapsed
        ? 0
        : _giveWithin(_leftWidth, _leftMinWidth, need);
    if (giveFromLeft <= 0) {
      // 左栏已收着或已在下限：没得借了（再借要压破中栏保底 / 右栏），如实停手。
      return;
    }
    setState(() {
      _leftWidth -= giveFromLeft;
    });
  }

  /// 「闲时自动折叠左栏」的观测点：**中栏或右栏任一变宽**就把左栏收成窄条。
  ///
  /// 用户 2026-12-13 定的判据（三条硬口径）：
  /// 1. 触发面是"右侧变宽"，**三个来源一视同仁**——自动拉大、用户手动拖分隔条、
  ///    折叠后重新展开；所以放在**每帧布局**这一处观测，而不是在各个改宽度的地方
  ///    各记一笔（那样必然漏一条）；
  /// 2. **启动那一刻不算闲时**：首帧没有基线（[_lastPaneWidths] 为 null），
  ///    不触发；首屏仍是三栏；
  /// 3. **中栏与右栏任一已折叠时不折**：那时左栏是唯一展开的侧栏，收掉它整页只剩
  ///    一根窄条，那不是"闲时"该有的形态（见 [_maybeCollapseLeftWhenIdle]）。
  ///
  /// **判据是"中栏宽 或 右栏宽 之一变大"，不是"两者之和"**：拖右栏分隔条向左时
  /// 右栏变宽而中栏同时变窄，合计几乎不变——按合计判就永远等不到触发（实测踩到）。
  ///
  /// 只在**窗口宽度没变**时比较（窗口变宽时中栏自然变宽，那不是用户行为）。
  void _observeRightSide(
    double availableWidth,
    double renderLeft,
    double renderRight,
  ) {
    final double center = _centerRenderWidth(
      availableWidth,
      renderLeft,
      renderRight,
    );
    final double rightSlot = _rightCollapsed ? 0 : renderRight;
    final (double, double)? last = _lastPaneWidths;
    final double? lastAvailable = _lastPaneAvailable;
    _lastPaneWidths = (center, rightSlot);
    _lastPaneAvailable = availableWidth;
    if (last == null) return; // 首帧：建立基线
    // 窗口尺寸变了：中栏自然变宽，那不算用户行为
    if (lastAvailable == null || (lastAvailable - availableWidth).abs() > 1) {
      return;
    }
    // 阈值 4px：拖拽的每一帧都会小幅变化，太灵敏会让左栏在拖动过程中就被收掉
    final bool centerGrew = center > last.$1 + 4;
    final bool rightGrew = rightSlot > last.$2 + 4;
    if (!centerGrew && !rightGrew) return;
    _scheduleCollapseLeftWhenIdle();
  }

  /// 把"折左栏"排到帧后（布局期间不能 setState），每帧最多排一次。
  void _scheduleCollapseLeftWhenIdle() {
    if (_collapseLeftScheduled) return;
    _collapseLeftScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _collapseLeftScheduled = false;
      if (!mounted) return;
      _maybeCollapseLeftWhenIdle();
    });
  }

  /// 把左栏折成窄条（「闲时自动折叠左栏」的落地动作）。
  ///
  /// 折起来记在 [_leftAutoCollapsed] 上：窗口变宽越过阈值时它**自己会回来**
  /// （与"因窗口窄自动折叠"同一套回滚口径），用户手动点开的仍以用户为准。
  void _maybeCollapseLeftWhenIdle() {
    if (!mounted || _sideDragging) return;
    if (!PersonalizationSettings.instance.collapseLeftWhenIdle) return;
    if (_leftCollapsed) return;
    if (_centerCollapsed || _rightCollapsed) return;
    setState(() {
      _leftCollapsed = true;
      _leftAutoCollapsed = true;
    });
  }

  /// 工作空间数据变更：按区域递增右栏对应窗口的刷新触发。
  ///
  /// **单一监听者**：`takeAreas()` 是"取走即清空"，两个监听者会互相抢，
  /// 所以这里由主页面统一消费，再透给「文件」窗与「正在执行的 tool」窗。
  void _onWorkspaceChanged() {
    if (!mounted) return;
    final Set<WorkspaceArea>? areas = WorkspaceRefreshService.instance
        .takeAreas();
    if (areas == null || areas.isEmpty) return;
    setState(() {
      if (areas.contains(WorkspaceArea.files)) _fileRefreshTrigger++;
      if (areas.contains(WorkspaceArea.todo)) _todoRefreshTrigger++;
      if (areas.contains(WorkspaceArea.toolRuns)) _toolRunsRefreshTrigger++;
      if (areas.contains(WorkspaceArea.usage)) _usageRefreshTrigger++;
    });
  }

  /// 中栏选中了详情：右栏收着就展开（选中项被清空时什么都不做）。
  ///
  /// **只在选中项身份变化时展开**：消息流 [DetailSelection.refresh] / 即查回包
  /// 只是同一条内容变了，不该把用户自己收起的右栏又拽出来
  /// （用户 2026-11-14 反馈的"跳回详情页"同源）。
  void _onDetailSelected() {
    final DetailSelection selection = DetailSelection.instance;
    final int revision = selection.selectionRevision;
    if (revision == _seenDetailRevision) return;
    _seenDetailRevision = revision;
    if (selection.message == null && selection.injected == null) {
      return;
    }
    if (!_rightCollapsed) return;
    setState(() {
      _rightCollapsed = false;
    });
  }

  /// 中栏 Markdown 里点了工作区路径：把右栏展开并聚焦「文件」窗。
  ///
  /// 真正的文件打开由 [FilePanel] 自己认领（它才知道 tab 条与编辑缓冲）；
  /// 这里只负责"右栏收着 / 文件窗没开"时把它叫出来。
  void _onFileOpenRequested() {
    if (!mounted) return;
    final int revision = FileOpenRequest.instance.revision;
    if (revision == _seenFileOpenRevision) return;
    _seenFileOpenRevision = revision;
    _requestRightWindow('files');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      // 应用退出时清理本地执行器（注销后端注册并释放 WebSocket 引用）
      LocalExecutorService.instance.cleanup();
      // 清理 SSH 执行器（仅释放引用，不注销后端持久化配置）
      SshExecutorService.instance.cleanup();
    }
  }

  /// 从后端加载已持久化的 agent 列表
  ///
  /// **启动期竞态**：UI 插件连上核心往往比领域插件就绪早得多（`GET /api/agents` 的
  /// 归属是 tree.agent，而它的委派路由要等全部插件冷启动完、收集站跑完才进归属表；
  /// 实测 15 个插件时这要 10s 以上）。第一次请求撞上"路由还没有"就会停在空列表——
  /// 用户看到的是「重启后 agent 全没了」，数据其实好好躺在 `agents/` 里。所以失败时
  /// 按退避重试，成功即停；请求成功但确实是空列表是正常结果（新装环境没有 agent），
  /// 不重试。
  ///
  /// 重试预算按**实测启动时长**给（15 个插件约 17s，路由收集再晚几秒）：30 次、
  /// 200ms 起步、封顶 1.5s ≈ 40s。以前只给 5 次（≈3s），在慢机上必然放弃。
  ///
  /// 重试用 [Timer] 而不是 `Future.delayed`：页面销毁时前者能在 [dispose] 里取消，
  /// 后者会在组件树拆掉之后仍挂着，测试里直接报 "A Timer is still pending"。
  void _loadAgents({int retries = 30}) {
    unawaited(_attemptLoadAgents(0, retries));
  }

  Future<void> _attemptLoadAgents(int attempt, int retries) async {
    try {
      final List<Agent> agents = await ApiService.getAgents();
      if (!mounted) return;
      // 热重启：首屏就落在上一世那个 agent/会话上（列表刚到，正好这一次 setState）。
      final String wanted = _restoredSelectionAgentId;
      _restoredSelectionAgentId = '';
      Agent? restored;
      if (wanted.isNotEmpty) {
        for (final Agent candidate in agents) {
          if (candidate.id == wanted) {
            restored = candidate;
            break;
          }
        }
      }
      setState(() {
        _agents = agents;
        if (restored != null) {
          _selectedAgent = restored;
        }
      });
      return;
    } catch (e) {
      if (!mounted) return;
      if (attempt >= retries) {
        AppToast.auto(context, '加载 Agent 列表失败: $e');
        return;
      }
      // 200ms → 400ms → … → 1500ms 封顶；插件冷启动耗时与插件数成正比。
      final int delayMs = 200 * (attempt + 1);
      _agentsRetryTimer?.cancel();
      _agentsRetryTimer = Timer(
        Duration(milliseconds: delayMs > 1500 ? 1500 : delayMs),
        () {
          _agentsRetryTimer = null;
          if (mounted) _attemptLoadAgents(attempt + 1, retries);
        },
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    // 同步右栏文件窗的作用域（工作区 ID + 绝对根）：中栏 Markdown 里的路径点击
    // 由 [FileOpenRequest] 解析成工作区相对路径，作用域必须与「文件」窗一致
    // （产线作用域是 `line:<id>`，其余是当前 Agent 的工作空间）。
    final Map<String, dynamic>? fileScopeLine = _lineScope;
    FileOpenRequest.instance.updateScope(
      workspaceId: _fileScopeWorkspaceId,
      workspaceRoot: fileScopeLine != null
          ? '${fileScopeLine['workspace_dir'] ?? ''}'
          : (_selectedAgent?.workspaceDir ?? ''),
    );
    // Ctrl+J 的**全局驿站**（2026-10-03 用户要求：焦点不在输入框时也要能唤起终端）。
    //
    // 为什么必须挂在三栏的**共同祖先**上：按键沿当前焦点向父级冒泡，而以前 Ctrl+J 只
    // 挂在消息面板里（焦点本地）——焦点被文件面板 / 右栏 / 消息列表里的可选文本拿走之后，
    // 按键再也冒不到那个节点，快捷键就失效了。canRequestFocus: false ⇒ 它只当事件驿站，
    // 绝不抢焦点；真正切换终端的逻辑仍归消息面板（只有它知道终端开给哪个 agent）。
    //
    // 刻意不用 MaterialApp.shortcuts / 全局 HardwareKeyboard handler：那会把**对话框与
    // 独立窗口**也算进来（在设置对话框里按 Ctrl+J 去开背后的终端没有意义）；挂在主页这
    // 一层天然把路由排除在外——它们不在这棵焦点树里。
    return CallbackShortcuts(
      key: const ValueKey<String>('main-global-shortcuts'),
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyJ, control: true):
            TerminalToggleRequest.instance.request,
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        includeSemantics: false,
        child: Scaffold(
      // 面板之外的外壳用更深一档（深空灰），衬出三栏圆角容器的卡片感。
      backgroundColor: Theme.of(context).brightness == Brightness.dark
          ? AppTheme.shellBg
          : AppTheme.lightShellBg,
      body: Column(
        children: <Widget>[
          // 贯穿窗口的极薄顶栏（红黄绿 + 绿 logo + 三栏独立下拉菜单），
          // 每个菜单项都接到 TREE 已有的真实入口（见 WindowChromeBar）。
          WindowChromeBar(
            title: _selectedAgent?.name ?? 'Tree',
            onSessionList: () => _selectBuiltinPanel(0),
            onAgentList: _openAgentList,
            onPlugins: () => _selectBuiltinPanel(1),
            onTerminal: () => TerminalToggleRequest.instance.request(),
            onSettings: _openSettings,
          ),
          // U4：站点 closed / 连接断开时，界面必须显式说"服务下线"，不能静默卡住。
          ValueListenableBuilder<String?>(
            valueListenable: StationClient.instance.offlineReason,
            builder: (BuildContext context, String? reason, Widget? child) {
              if (reason == null) return const SizedBox.shrink();
              return _buildServiceOfflineBanner(context, reason);
            },
          ),
          // G-7：领域端点的归属插件不可用（503）时也要"服务级"可见，
          // 而不是只在某次请求的 catch 里闪一行错误。
          ValueListenableBuilder<String?>(
            valueListenable: ServiceAvailability.reason,
            builder: (BuildContext context, String? reason, Widget? child) {
              if (reason == null) return const SizedBox.shrink();
              return _buildServiceUnavailableBanner(context, reason);
            },
          ),
          if (_agentVersionWarning.isNotEmpty)
            _buildAgentVersionBanner(context),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                // 移动端（Android/iOS）：任意屏幕尺寸使用单栏底部导航布局。
                // 桌面三栏 + 最小 1024×600 限制在手机上会导致整页不可用
                // （手机竖屏宽度通常仅 360~430dp）。
                if (isMobile) return _buildMobileLayout();
                // 桌面窗口**没有最小尺寸门槛**：多窄都照常渲染三栏，窄到放不下
                // 时由 [_autoCollapseSidesByWidth] 逐级折叠侧栏（用户 2026-12-05）。
                // 早先这里在 <1024×600 时整页换成提示页，等于窗口一缩界面就没了。
                // 新手引导浮层：非模态地盖在中栏上方（下面的界面照样能点——
                // 每一步的「带我过去」都要打开真实界面）。
                return Stack(
                  children: <Widget>[
                    Positioned.fill(
                      child: _buildThreeColumnLayout(constraints.maxWidth),
                    ),
                    if (_guideVisible)
                      Positioned(
                        top: 16,
                        left: 0,
                        right: 0,
                        child: Center(child: _buildGuide()),
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
        ),
      ),
    );
  }

  /// 读插件清单里的 `tree.agent` 版本，低于 UI 期望就亮顶部横幅。
  ///
  /// 为什么不能只靠依赖闸门：`requires.plugins` 里 tree.agent 标了 optional
  /// （核心跳过闸门），旧版 agent 照样能起——于是"字段缺失 / 会话大回包 502"
  /// 全变成静默失败。这里显式提示"该升级了"，读不到清单则不提示。
  Future<void> _checkAgentPluginVersion() async {
    try {
      final Map<String, dynamic> data = await ApiService.getPluginConfigs();
      final List<dynamic> configs =
          data['configs'] as List<dynamic>? ?? <dynamic>[];
      for (final dynamic raw in configs) {
        if (raw is! Map) continue;
        if ('${raw['id'] ?? ''}' != 'tree.agent') continue;
        final String version = '${raw['version'] ?? ''}'.trim();
        if (version.isEmpty) return;
        if (_versionAtLeast(version, 0, 32, 0)) return;
        if (!mounted) return;
        setState(() {
          _agentVersionWarning =
              '当前 tree.agent 插件版本过低（$version < 0.32.0）：会话历史可能加载失败、'
              '模型类型等字段可能显示为未知。请在「插件管理」升级后重启核心。';
        });
        return;
      }
    } catch (_) {
      // 读不到清单 ≠ 版本过低：不提示。
    }
  }

  /// 版本比较（只比前三段数字，预发布 / 构建号忽略）。
  static bool _versionAtLeast(
    String version,
    int major,
    int minor,
    int patch,
  ) {
    final List<int> parts = version
        .split(RegExp(r'[.+-]'))
        .take(3)
        .map((String part) => int.tryParse(part) ?? 0)
        .toList();
    while (parts.length < 3) {
      parts.add(0);
    }
    final int got = parts[0] * 1000000 + parts[1] * 1000 + parts[2];
    return got >= major * 1000000 + minor * 1000 + patch;
  }

  /// 旧版 tree.agent 提示条（可关闭；升级后重进页面不再出现）。
  Widget _buildAgentVersionBanner(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.only(left: 12, right: 4, top: 4, bottom: 4),
        child: Row(
          children: <Widget>[
            Icon(
              Icons.system_update_alt,
              size: 16,
              color: scheme.onErrorContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _agentVersionWarning,
                style: TextStyle(
                  color: scheme.onErrorContainer,
                  fontSize: 12.5,
                ),
              ),
            ),
            TextButton(
              onPressed: () => setState(() => _agentVersionWarning = ''),
              child: const Text('知道了'),
            ),
          ],
        ),
      ),
    );
  }

  /// 服务下线 / 重连中的顶部提示条（U4：不能静默卡住）。
  Widget _buildServiceOfflineBanner(BuildContext context, String reason) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: <Widget>[
            Icon(Icons.cloud_off, size: 16, color: scheme.onErrorContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                reason,
                style: TextStyle(color: scheme.onErrorContainer, fontSize: 12.5),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 领域服务不可用的顶部提示条（G-7：归属插件停用 / 崩溃 ⇒ 核心回 503）。
  ///
  /// 与"连接断开"区分开：那条是传输层（UI 连不上核心），这条是**服务层**
  /// （核心在、某个领域插件不在）。可手动关闭，下一次 503 会再出现。
  Widget _buildServiceUnavailableBanner(BuildContext context, String reason) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: <Widget>[
            Icon(
              Icons.cloud_off_outlined,
              size: 16,
              color: scheme.onTertiaryContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '服务不可用：$reason',
                style: TextStyle(
                  color: scheme.onTertiaryContainer,
                  fontSize: 12.5,
                ),
              ),
            ),
            TextButton(
              onPressed: ServiceAvailability.dismiss,
              child: const Text('知道了'),
            ),
          ],
        ),
      ),
    );
  }

  /// 构建移动端单栏布局（底部导航切换：Agent 列表 / 消息 / 文件）
  ///
  /// 移动端屏幕窄，桌面三栏无法容纳，改为顶部 AppBar + 单页内容 +
  /// 底部导航；选中 Agent 后自动切到消息页。文件页未选中 Agent 时显示占位。
  Widget _buildMobileLayout() {
    final String workspaceId = _selectedAgent?.workspaceId ?? '';
    final String title;
    switch (_mobileTab) {
      case 0:
        title = 'Agent 列表';
        break;
      case 1:
        title = _selectedAgent?.name ?? 'Agent 团队效率工具';
        break;
      default:
        title = '文件管理';
        break;
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(title, style: const TextStyle(fontSize: 17)),
        actions: [
          IconButton(
            tooltip: '设置',
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (BuildContext context) =>
                      SettingsPage(teamId: _selectedAgent?.id ?? ''),
                ),
              );
            },
            icon: const Icon(Icons.settings_outlined),
          ),
          if (_mobileTab == 0)
            IconButton(
              tooltip: '创建 Agent',
              onPressed: _handleCreateAgent,
              icon: const Icon(Icons.add_circle_outline),
            ),
        ],
      ),
      body: IndexedStack(
        index: _mobileTab,
        children: [
          AgentList(
            agents: _railAgents,
            onAgentSelected: (Agent agent) {
              setState(() {
                _selectedAgent = agent;
                _currentSessionId = 'session_default';
                _mobileTab = 1;
              });
            },
            onClearHistory: _handleClearHistory,
            onDelete: _handleDeleteAgent,
          ),
          MessagePanel(
            selectedAgent: _selectedAgent,
            refreshTrigger: _refreshTrigger,
            onSessionChanged: (String id) {
              setState(() {
                _currentSessionId = id;
              });
            },
            navigateMessageId: _navigateMessageId,
            navigateSessionId: _currentSessionId,
            navigateTrigger: _navigateTrigger,
            // 成员配置变更后重拉 agent 列表：刷新待处理成员红点/角标
            onAgentsChanged: _loadAgents,
          ),
          workspaceId.isEmpty
              ? _buildMobileFilePlaceholder()
              : FilePanel(
                  key: ValueKey(workspaceId),
                  workspaceId: workspaceId,
                  teamId: _selectedAgent?.id,
                  teamName: _selectedAgent?.name ?? '',
                  fileRefreshTrigger: _fileRefreshTrigger,
                ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _mobileTab,
        onDestinationSelected: (int index) {
          setState(() => _mobileTab = index);
        },
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.groups_outlined),
            selectedIcon: Icon(Icons.groups),
            label: 'Agent',
          ),
          NavigationDestination(
            icon: Icon(Icons.chat_bubble_outline),
            selectedIcon: Icon(Icons.chat_bubble),
            label: '消息',
          ),
          NavigationDestination(
            icon: Icon(Icons.folder_outlined),
            selectedIcon: Icon(Icons.folder),
            label: '文件',
          ),
        ],
      ),
    );
  }

  /// 移动端未选中 Agent 时文件页占位
  Widget _buildMobileFilePlaceholder() {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.folder_open_outlined,
            size: 56,
            color: cs.onSurfaceVariant,
          ),
          const SizedBox(height: 12),
          Text(
            '请先在 Agent 页选择或创建一个 Agent',
            style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  /// 构建三栏布局
  Widget _buildThreeColumnLayout(double availableWidth) {
    // 记录本帧可用宽度：左右栏宽度上限由它推出（见 [_sideBudgetFor]）。
    // 这里**只记录、不改状态**——布局期间 setState 会被框架判为非法；
    // 窗口尺寸变化导致的宽度收敛交给 [_scheduleSideNormalize]（帧后执行）。
    _layoutAvailableWidth = availableWidth;
    _scheduleSideNormalize();
    // 本帧就按预算夹一次**渲染宽度**（不动状态）：状态收敛要等帧后回调，而
    // 窗口缩小的那一帧布局已经发生——不夹就会把中栏挤到 0，渲染层直接报
    // RenderFlex overflow。**拖拽期间不夹**：此时宽度由 [_dragCouple] 现场
    // 决定（它已按预算把对侧让出去），再夹一次会把对侧的让位又吐回来，
    // 表现成"拖不过某个位置"。
    final (double renderLeft, double renderRight) = _sideDragging
        ? (_leftWidth, _rightWidth)
        : _fitSideWidths(
            _renderSideBudget(availableWidth),
            _leftWidth,
            _rightWidth,
          );
    // 中栏折叠时它只占一根窄条，但展开内容仍要按"折叠前的宽度"布局
    // （见 [_centerRenderWidth]：在 40px 宽的视口里重排会把消息流挤成一列）。
    final double renderCenter = _centerRenderWidth(
      availableWidth,
      renderLeft,
      renderRight,
    );
    // 谁承接中栏让出的宽度（右栏优先；两侧都收着则没人接）
    final bool leftAbsorbs = _leftAbsorbs;
    final bool rightAbsorbs = _rightAbsorbs;
    // 「闲时自动折叠左栏」的观测点：本帧"右侧"（中栏 + 右栏）占多宽。这里**只观测、
    // 不改状态**（布局期间 setState 非法），判定与折叠在帧后回调里做。
    _observeRightSide(availableWidth, renderLeft, renderRight);
    return Row(
      children: [
        // 左侧活动栏：切换左栏功能面板（会话 / Agent 列表 / 插件 / 下载 / 产线），常驻显示
        _buildActivityBar(),
        // Agent 选择列（挤位式）：插在活动栏与会话列表之间，会话列表被往右挤。
        // 外层 SizedBox **常驻**（宽度 0/展开宽度之间切换）：按状态换控件类型会让
        // 后面那几格的 element 整排重建，左栏会话列表的滚动位置就丢了。
        SizedBox(
          key: const ValueKey<String>('main-agent-column'),
          width: _agentColumnWidthFor(availableWidth),
          child: _agentColumnWidthFor(availableWidth) > 0
              ? _buildAgentPanel()
              : const SizedBox.shrink(),
        ),
        // 左栏面板区（会话列表或插件；收起时只留窄条）
        //
        // 外面这层 Flexible 是**常驻**的（只是 flex 在 0/1 之间变）：不能按状态
        // 换控件类型——SizedBox ↔ Flexible 一变，这棵子树会被整个重建，左栏的
        // 滚动位置与当前面板就丢了。flex 0 = 不做弹性（自己定宽度），
        // flex 1 = 承接中栏让出的宽度（见 [_leftAbsorbs]）。
        Flexible(
          flex: leftAbsorbs ? 1 : 0,
          child: _buildSidebar(
            key: const ValueKey<String>('main-left-sidebar'),
            collapsed: _leftCollapsed,
            expandedWidth: renderLeft,
            fill: leftAbsorbs,
            collapsedBar: _buildCollapsedLeftBar(),
            expandedBar: _buildLeftPanel(),
          ),
        ),
        // 拖拽分隔条 1（控制左栏宽度；折叠时平滑收为 0）
        _buildAnimatedDivider(
          hidden: _leftCollapsed || leftAbsorbs,
          divider: DraggableDivider(
            onDragStart: () => _beginSideDrag(true),
            onDragEnd: _endSideDrag,
            onDrag: (delta) {
              setState(() {
                // 向右拖拽（delta 为正）时左栏变宽；不设固定像素上限，
                // 空间不够时右栏主动让位
                final (double l, double r) = _dragCouple(
                  availableWidth,
                  _leftWidth + delta,
                  _rightCollapsed ? 0 : _rightWidth,
                  true,
                );
                _leftWidth = l;
                // 右栏正在承接中栏让出的宽度：它的宽度由窗口决定，
                // 拖左分隔条只改左栏（否则会悄悄改掉一个看不见的量）
                if (!_rightCollapsed && !_rightAbsorbs) _rightWidth = r;
              });
            },
          ),
        ),
        // 中栏：消息交互（弹性宽度；折叠时收成窄条，宽度让给侧栏）
        Flexible(
          flex: _centerCollapsed ? 0 : 1,
          child: _buildCenterPane(expandedWidth: renderCenter),
        ),
        // 拖拽分隔条 2（控制右栏宽度；折叠时平滑收为 0）
        _buildAnimatedDivider(
          hidden: _rightCollapsed || rightAbsorbs,
          divider: DraggableDivider(
            onDragStart: () => _beginSideDrag(false),
            onDragEnd: _endSideDrag,
            onDrag: (delta) {
              setState(() {
                // 右栏分隔条向左拖拽（delta 为负）时右栏变宽；
                // 空间不够时左栏主动让位
                final (double l, double r) = _dragCouple(
                  availableWidth,
                  _rightWidth - delta,
                  _leftCollapsed ? 0 : _leftWidth,
                  false,
                );
                _rightWidth = r;
                // 左栏正在承接中栏让出的宽度：它的宽度由窗口决定，拖右分隔条只改右栏
                if (!_leftCollapsed && !_leftAbsorbs) _leftWidth = l;
              });
            },
          ),
        ),
        // 右栏：文件管理（收起时只留窄条；中栏折叠时由它承接让出的宽度）
        Flexible(
          flex: rightAbsorbs ? 1 : 0,
          child: _buildSidebar(
            key: const ValueKey<String>('main-right-sidebar'),
            collapsed: _rightCollapsed,
            expandedWidth: renderRight,
            fill: rightAbsorbs,
            collapsedBar: _buildCollapsedRightBar(),
            expandedBar: _buildRightPanel(),
          ),
        ),
        // 中栏折叠、两侧也都收着：没人承接的宽度由空占位吃掉。
        // 少了它，整行会在右端留一块空白（三根折叠窄条全贴在左边）。
        if (_centerCollapsed && !leftAbsorbs && !rightAbsorbs) const Spacer(),
      ],
    );
  }

  /// 构建中栏（消息交互）。
  ///
  /// 中栏是**弹性列**，没有固定宽度：展开时吃满剩余空间，折叠时收成
  /// [_collapsedWidth] 窄条并把宽度让给侧栏。展开内容始终以 [expandedWidth]
  /// （= 折叠前的宽度）挂载、被 ClipRect 裁掉——与左右栏同一套机制，
  /// 所以折叠再展开**会话、消息滚动位置、输入框草稿都不丢**。
  Widget _buildCenterPane({required double expandedWidth}) {
    return Listener(
      // 用户点中栏（真实动作）：记下"注意力在中栏"，再决策一次自动拉大。
      // 与焦点互补的理由见 [_onPanePointerDown]。
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _onPanePointerDown(false),
      child: Focus(
        // 「中栏自动拉大」的观测点（`hasFocus` 含后代持焦点，所以中栏里任何位置都算）。
        // `canRequestFocus: false` + `skipTraversal`：只当观测者，绝不抢焦点、不进
        // Tab 遍历（中栏真正的可控节点在内部，它们各自管自己的焦点）。
        focusNode: _centerFocus,
        canRequestFocus: false,
        skipTraversal: true,
        includeSemantics: false,
        child: _buildSidebar(
      key: const ValueKey<String>('main-center-sidebar'),
      collapsed: _centerCollapsed,
      expandedWidth: expandedWidth,
      // 展开时它是唯一的弹性列，宽度由父级给（不是固定像素）
      fill: !_centerCollapsed,
      collapsedBar: _buildCollapsedCenterBar(),
      // 对话与产线工作台都常驻挂载：切页不丢会话滚动位置 / 输入草稿，
      // 也不打断工作台里的任务明细缓存。
      expandedBar: IndexedStack(
        index: _productionActive ? 1 : 0,
        children: <Widget>[
          MessagePanel(
            selectedAgent: _selectedAgent,
            refreshTrigger: _refreshTrigger,
            onSessionChanged: (String id) {
              setState(() {
                _currentSessionId = id;
              });
            },
            navigateMessageId: _navigateMessageId,
            navigateSessionId: _currentSessionId,
            navigateTrigger: _navigateTrigger,
            // 成员配置变更后重拉 agent 列表：刷新待处理成员红点/角标
            onAgentsChanged: _loadAgents,
            // 折叠中栏：把宽度让给侧栏（标题栏最右边那颗 chevron）
            onCollapse: () {
              setState(() {
                _centerCollapsed = true;
              });
            },
          ),
          ProductionLineWorkbench(
            key: ValueKey<String>(
              'production-workbench-${_selectedProductionLine?['id'] ?? ''}',
            ),
            line: _selectedProductionLine,
            teamId: _selectedAgent?.teamScopeId ?? '',
            agentId: _selectedAgent?.id ?? '',
            visible: _productionActive && !_centerCollapsed,
            onCollapse: () {
              setState(() {
                _centerCollapsed = true;
              });
            },
            onDeleted: () {
              setState(() {
                _selectedProductionLine = null;
                _productionRefreshToken++;
              });
            },
            onLineUpdated: (Map<String, dynamic> line) {
              setState(() {
                _selectedProductionLine = line;
                _productionRefreshToken++;
              });
            },
            onOpenTask: (String taskId) {
              final String lineId = '${_selectedProductionLine?['id'] ?? ''}';
              if (lineId.isEmpty) return;
              setState(() {
                _productionTaskLineId = lineId;
                _productionTaskTaskId = taskId;
              });
              _requestRightWindow('productionTask');
            },
          ),
        ],
      ),
      ),
      ),
    );
  }

  /// 中栏"折叠前应有的宽度"：可用宽度扣掉固定占用与两侧当前宽度。
  ///
  /// 中栏没有固定宽度，折叠时得反算一个值给展开内容定宽（见 [_buildCenterPane]）：
  /// 在 40px 宽的视口里重排，消息流会被挤成一列，滚动位置也会被夹回去。
  /// 这个值不必精确——差几像素只是被裁掉的内容多/少一列。
  double _centerRenderWidth(
    double availableWidth,
    double leftWidth,
    double rightWidth,
  ) {
    final double leftSlot = _leftCollapsed ? _collapsedWidth : leftWidth;
    final double rightSlot = _rightCollapsed ? _collapsedWidth : rightWidth;
    final double width =
        availableWidth - _chromeWidthFor(availableWidth) - leftSlot - rightSlot;
    // 下限就是 [_centerMinWidth]：中栏的内容（标题栏 + 输入框区）本身需要这么宽，
    // 按更窄的宽度布局会当场 RenderFlex overflow——而它反正被 40px 的窄条裁掉，
    // 用 360 布局与用 351 布局在屏幕上一模一样，只是后者会报错。
    return width > _centerMinWidth ? width : _centerMinWidth;
  }

  /// 构建折叠状态的中栏（窄条 + 展开按钮）。
  ///
  /// 与左右栏的折叠窄条同一套语言：顶部一颗展开键，其余整条可点开。
  Widget _buildCollapsedCenterBar() {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: _collapsedWidth,
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        borderRadius: BorderRadius.circular(AppRadius.xxs),
      ),
      child: Column(
        children: [
          SizedBox(
            height: 44,
            child: Center(
              child: IconButton(
                tooltip: '展开中栏',
                icon: const Icon(Icons.chevron_right),
                onPressed: () {
                  setState(() {
                    _centerCollapsed = false;
                  });
                },
              ),
            ),
          ),
          Expanded(
            // 整条窄条可点击展开（不只顶部按钮）
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () {
                setState(() {
                  _centerCollapsed = false;
                });
              },
              child: RotatedBox(
                quarterTurns: 1,
                child: Center(
                  child: Text(
                    _productionActive ? '产线' : '消息',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 侧栏（左/右）可用宽度预算：可用宽度扣掉固定占用与中栏保底宽度后的剩余。
  ///
  /// 固定占用＝活动栏 + 两个分隔条（收起时其分隔条宽度为 0）。**必须**扣掉它们，
  /// 否则按预算拖到极限时中栏实际只剩 `360 - 48 - 12 = 300`，内部 Row 直接溢出。
  ///
  /// 返回 null 表示当前无法判定（尚未完成首帧布局 / 窗口过窄）。
  ///
  /// 注意：**没有固定像素上限**——两侧共用这一份预算，所以文件阅读（长行 /
  /// 宽表格 / 宽 PDF）或长提示词编辑都能把任一侧拖到接近整窗宽，上限只由
  /// "中栏仍要留下 [_centerMinWidth]" 这一条底线决定。
  double? _sideBudgetFor(double availableWidth) {
    final double budget =
        availableWidth - _chromeWidthFor(availableWidth) - _centerReserveWidth;
    return budget >= _minSideWidth ? budget : null;
  }

  /// 本帧渲染可给两侧的总宽度。
  ///
  /// 与 [_sideBudgetFor] 的区别只在"预算不够下限"这一档：那边返回 null
  /// （表示"别动用户设的宽度"），这里返回一个可能被压到很小的实数——
  /// 窗口窄到连侧栏下限都放不下时，本帧必须把两侧一起压窄，否则 Row 溢出。
  /// 只影响渲染：状态收敛仍走 [_normalizeSideWidths]（它在 null 时什么都不做，
  /// 用户设的宽度得以保留，窗口重新变宽就恢复）。
  double _renderSideBudget(double availableWidth) {
    final double? budget = _sideBudgetFor(availableWidth);
    if (budget != null) return budget;
    final double raw =
        availableWidth - _chromeWidthFor(availableWidth) - _centerReserveWidth;
    return raw > 0 ? raw : 0;
  }

  /// 中栏实际可用宽度（供拖拽时反解单侧上限）。
  double _centerAvailableFor(double availableWidth) =>
      availableWidth - _chromeWidthFor(availableWidth);

  /// 在预算内确定左/右栏宽度：**等比缩减**，两侧都不破下限。
  ///
  /// 只按"单侧上限"夹是不够的：两栏都拖得很大时各自都没超上限，合起来却会把
  /// 中栏压到 0（布局直接溢出）。所以这里约束的是**两栏之和**；窗口变窄需要
  /// 收回空间时按剩余可缩空间等比分配，保留用户刻意做出来的不对称
  /// （例如"右栏很宽、左栏已在下限"）。
  ///
  /// 返回 (left, right)。
  (double, double) _fitSideWidths(double budget, double left, double right) {
    double l = left < _leftMinWidth ? _leftMinWidth : left;
    double r = right < _rightMinWidth ? _rightMinWidth : right;
    final double overflow = (l + r) - budget;
    if (overflow <= 0) return (l, r);

    // 两侧各自还能让出多少；按这个比例分摊 overflow，避免把某一侧先推到底
    final double slackL = l - _leftMinWidth;
    final double slackR = r - _rightMinWidth;
    final double slack = slackL + slackR;
    if (slack <= 0) {
      // 两侧都贴在下限：窗口已经窄到连两个下限都放不下。
      // 早先这里的说法是"只能压中栏，页面会切小窗提示"——提示页已经删了
      // （用户 2026-12-05：窗口不设下限、要自适应），所以这里必须自己收场：
      // 按原比例把两侧一起压进预算，宁可用窄布局重排，也不让 Row 溢出。
      if (budget <= 0) return (0, 0);
      final double total = l + r;
      if (total <= budget) return (l, r);
      final double scale = budget / total;
      return (l * scale, r * scale);
    }
    l -= overflow * slackL / slack;
    r -= overflow * slackR / slack;
    return (l, r);
  }

  /// 把单个侧栏宽度抬到下限之上（合计约束由 [_fitSideWidths] 统一处理）。
  double _clampSideWidth(double width, double minWidth) =>
      width < minWidth ? minWidth : width;

  /// 在 [value] 不低于 [min] 的前提下，最多能给出 [need] 中的多少。
  static double _giveWithin(double value, double min, double need) {
    final double slack = value - min;
    return slack < need ? slack : need;
  }

  /// 拖拽分隔条时联动另一侧：被拖拽的一侧按请求变宽，位置不够时
  /// **主动从对侧借空间**（对侧可一直缩到自己的下限）。
  ///
  /// [draggedLeft] 指明拖的是左栏那一侧；[other] 是对侧**当前**宽度。
  /// 两栏**合计**只能占 `中栏可用宽度 - 中栏最小宽度(360)`，被拖拽侧先拿，
  /// 对侧拿剩下的：
  /// 1. 中栏本来有富余 → 先吃中栏，对侧不动；
  /// 2. 中栏已到 360 → 从对侧借，借到它的下限为止；
  /// 3. 对侧也到下限 → 被拖拽侧就此封顶（中栏不再被压）。
  ///
  /// 所以"右栏拖到很大"时左栏会自己让出空间，"左栏拖到很大"时右栏同理。
  ///
  /// 返回 (left, right)。
  (double, double) _dragCouple(
    double available,
    double requested,
    double other,
    bool draggedLeft,
  ) {
    // 中栏保底之后，留给两侧的总空间（中栏折叠时它只保底一根窄条）
    final double sideBudget =
        _centerAvailableFor(available) - _centerReserveWidth;
    final double draggedMin = draggedLeft ? _leftMinWidth : _rightMinWidth;
    final double otherMin = draggedLeft ? _rightMinWidth : _leftMinWidth;
    // 被拖拽侧的上限：总空间扣掉对侧下限
    final double draggedMax = sideBudget - otherMin;
    double dragged = _clampSideWidth(requested, draggedMin);
    if (dragged > draggedMax) dragged = draggedMax;

    // 对侧吃下剩余空间，但不超过它当前宽度（只让位、不长大）
    double otherNext = sideBudget - dragged;
    if (otherNext > other) otherNext = other;
    if (otherNext < otherMin) otherNext = otherMin;

    // 两侧都顶到下限仍放不下：只能压缩中栏（窗口已小于最小窗口宽度）
    final double overflow = dragged + otherNext - sideBudget;
    if (overflow > 0) {
      final double give = _giveWithin(dragged, draggedMin, overflow);
      dragged -= give;
      final double rest = overflow - give;
      if (rest > 0) otherNext -= _giveWithin(otherNext, otherMin, rest);
    }
    // 返回顺序恒为 (left, right)
    return draggedLeft ? (dragged, otherNext) : (otherNext, dragged);
  }

  /// 帧后把侧栏宽度收敛进当前预算（每帧最多安排一次）。
  ///
  /// 为什么不能在布局回调里直接收敛：`LayoutBuilder` 的 builder 在布局阶段
  /// 执行，此时 `setState` 抛 "setState() called during build"。而
  /// `didChangeMetrics` 也拿不到新尺寸——它在下一帧布局前触发，
  /// [_layoutAvailableWidth] 还是旧值。所以在**本帧布局拿到新宽度之后**、
  /// 下一帧之前（帧后回调）收敛，被压破的那一帧不会被绘制。
  void _scheduleSideNormalize() {
    // 拖拽期间不收敛：宽度由 [_dragCouple] 现场决定（它本身已经满足预算），
    // 再让"帧后收敛"插一脚会按另一套比例把用户正在拖的一侧往回拉。
    if (_sideNormalizeScheduled || _sideDragging) return;
    _sideNormalizeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _sideNormalizeScheduled = false;
      _normalizeSideWidths();
      _autoCollapseSidesByWidth();
    });
  }

  /// 窗口变窄越过阈值时**逐级自动折叠**侧栏，变宽越过阈值时把**因它自动折叠**
  /// 的那一侧展开。顺序：右栏（[_autoCollapseRightBelow]）→ 左栏（[_autoCollapseLeftBelow]）。
  ///
  /// 只在"跨越阈值"那一下动作（比较上/本帧宽度），不做成"窄就一直收着"：
  /// 用户在窄窗口里手动把某一侧点开，不该被下一次布局又悄悄折回去。
  /// 用户自己折叠的（`_*AutoCollapsed == false`）也不会被窗口宽度拽开。
  ///
  /// 首帧例外：从更宽的窗口缩进来，与"一启动就很窄"是一回事（默认态是展开，
  /// 那不是用户的选择），所以首帧直接按当前宽度定一次。
  void _autoCollapseSidesByWidth() {
    if (_sideDragging || !mounted) return;
    final double? width = _layoutAvailableWidth;
    if (width == null) return;
    final double? prev = _prevLayoutWidth;
    _prevLayoutWidth = width;
    // 中栏折叠时右栏正在承接它让出的空间（[_rightAbsorbs]），不参与自动折叠
    if (_centerCollapsed) return;

    // 首帧（prev == null）：只有"一启动就已经很窄"才当作跨过阈值——
    // 默认态是展开的，那不是用户的选择。右栏仍然保守（只有窄到左栏阈值以下
    // 才在首帧就收），免得 1024 这类"本来就窄但还够用"的启动尺寸把右栏吃掉。
    bool crossed(double threshold, {bool onFirstFrame = false}) =>
        prev == null
            ? onFirstFrame
            : (width < threshold) != (prev < threshold);
    final bool startNarrow = prev == null && width < _autoCollapseLeftBelow;

    bool collapseRight = false;
    bool expandRight = false;
    if (crossed(_autoCollapseRightBelow, onFirstFrame: startNarrow)) {
      if (width < _autoCollapseRightBelow) {
        collapseRight = !_rightCollapsed;
      } else {
        expandRight = _rightCollapsed && _rightAutoCollapsed;
      }
    }

    bool collapseLeft = false;
    bool expandLeft = false;
    if (crossed(_autoCollapseLeftBelow, onFirstFrame: true)) {
      if (width < _autoCollapseLeftBelow) {
        collapseLeft = !_leftCollapsed;
      } else {
        expandLeft = _leftCollapsed && _leftAutoCollapsed;
      }
    }

    if (!collapseRight && !expandRight && !collapseLeft && !expandLeft) {
      return;
    }
    setState(() {
      if (collapseRight) {
        _rightCollapsed = true;
        _rightAutoCollapsed = true;
      }
      if (expandRight) {
        _rightCollapsed = false;
        _rightAutoCollapsed = false;
      }
      if (collapseLeft) {
        _leftCollapsed = true;
        _leftAutoCollapsed = true;
      }
      if (expandLeft) {
        _leftCollapsed = false;
        _leftAutoCollapsed = false;
      }
    });
  }

  /// 开始拖拽侧栏分隔条：暂停帧后收敛，让拖拽完全说了算。
  ///
  /// [draggedLeft] 区分拖的是哪一侧：拖右栏分隔条 = 用户亲手调过右栏宽度，
  /// 之后本会话内不再让窗口的 `preferredWidth` 把它放宽（见 [_endSideDrag]）。
  void _beginSideDrag(bool draggedLeft) {
    _sideDragging = true;
    _sideDragLeft = draggedLeft;
    // 记下拖拽前的「中栏 / 右栏宽度」：拖拽期间不做任何自动决策（宽度由用户说了算），
    // 松手时用这一对前后值判断"用户是不是把右侧拖宽了"——那是「闲时折左栏」
    // 的合法触发面之一（用户口径：含手动拖分隔条）。
    _dragStartPanes = _currentPaneWidths();
  }

  /// 结束拖拽：恢复收敛（拖拽期间若窗口被改变，这里补一次校正）。
  void _endSideDrag() {
    _sideDragging = false;
    final (double, double)? before = _dragStartPanes;
    _dragStartPanes = null;
    if (!_sideDragLeft) _rightWidthUserOverride = true;
    // 用户亲手调过宽度 ⇒ 本会话内不再自动拉大（见 [_personalizationWidenSuppressed]）。
    // 两侧都算：拖左分隔条同样改了右侧的实际宽度。
    if (!_personalizationWidenSuppressed) _personalizationWidenSuppressed = true;
    _normalizeSideWidths();
    // 用户把中栏或右栏拖宽了 ⇒ 按「闲时自动折叠左栏」处理（阈值与逐帧观测同一口径）。
    final (double, double)? after = _currentPaneWidths();
    if (before != null && after != null) {
      if (after.$1 > before.$1 + 4 || after.$2 > before.$2 + 4) {
        _maybeCollapseLeftWhenIdle();
      }
    }
  }

  /// 当前「中栏宽度 / 右栏宽度」（右栏收着时按 0 计）；尚未完成首帧时为 null。
  ///
  /// 与 [_observeRightSide] 里的算法**必须同源**，否则拖拽判据与逐帧观测会给出
  /// 不同答案（同一件事只许有一个判据）。
  (double, double)? _currentPaneWidths() {
    final double? available = _layoutAvailableWidth;
    if (available == null) return null;
    final double renderLeft = _leftCollapsed ? 0 : _leftWidth;
    final double renderRight = _rightCollapsed ? 0 : _rightWidth;
    final double center = _centerRenderWidth(
      available,
      renderLeft,
      renderRight,
    );
    return (center, renderRight);
  }

  /// 把左/右栏宽度收敛进当前窗口的预算内（已符合预算时什么都不做）。
  ///
  /// **等比收缩**而不是"谁宽谁先让"：窗口变窄时两栏按原比例缩，用户在拖拽中
  /// 刻意做出来的不对称（例如右栏 1240 / 左栏 200）不会被重新分配。
  void _normalizeSideWidths() {
    if (_sideDragging) return;
    final double? available = _layoutAvailableWidth;
    if (available == null || !mounted) return;
    final double? budget = _sideBudgetFor(available);
    if (budget == null) return;
    final double l = _leftCollapsed ? 0 : _leftWidth;
    final double r = _rightCollapsed ? 0 : _rightWidth;
    if (l + r <= budget) return; // 已在预算内，保持现状
    final (double nl, double nr) = _fitSideWidths(budget, l, r);
    final double newLeft = _leftCollapsed ? _leftWidth : nl;
    final double newRight = _rightCollapsed ? _rightWidth : nr;
    if (newLeft == _leftWidth && newRight == _rightWidth) return;
    setState(() {
      _leftWidth = newLeft;
      _rightWidth = newRight;
    });
  }

  /// 折叠自适应的侧栏：折叠时收成 [_collapsedWidth] 的窄条，展开时恢复给定宽度。
  ///
  /// **宽度不做补间动画**：改宽度必须当帧生效。若用 `AnimatedContainer` 补间，
  /// 窗口缩小后侧栏会按旧宽度逐帧缩回，这几帧里两栏之和超过预算，中栏被挤到 0
  /// 并直接抛 RenderFlex overflow（见 [_fitSideWidths]）。折叠/展开本身由
  /// ClipRect + 窄条覆盖完成，观感不受影响。
  ///
  /// 展开内容始终以完整宽度挂载（折叠时超出容器部分被裁剪，并被折叠窄条
  /// 覆盖、禁用点击），从而保留其 State（滚动位置、当前 Tab、文件查看器等），
  /// 避免折叠再展开后访问位置丢失。
  /// [fill] 为真时展开态**吃满父级给的宽度**（中栏自己、以及折叠中栏时承接
  /// 空间的侧栏）：宽度改由父级（[Flexible]）决定，内容按实际宽度布局——
  /// 右栏读文件时因此能用满整窗，而不是被自己的宽度状态卡住。
  Widget _buildSidebar({
    Key? key,
    required bool collapsed,
    required double expandedWidth,
    bool fill = false,
    required Widget collapsedBar,
    required Widget expandedBar,
  }) {
    return SizedBox(
      key: key,
      width: collapsed
          ? _collapsedWidth
          : (fill ? double.infinity : expandedWidth),
      // 每个面板是浮在深壳上的一块深空灰卡片（用户 2026-12-06）：统一圆角 +
      // 表面底色；几何仍由外层 SizedBox 决定、key 留在它上面，不影响折叠/宽度测试。
      child: Container(
        decoration: BoxDecoration(
          // 内部容器偏深（#1E1E1E），比边界灰外壳 #2B2B2B 明显沉一档。
          color: Theme.of(context).brightness == Brightness.dark
              ? AppTheme.neutralBg
              : Theme.of(context).colorScheme.surface,
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        clipBehavior: Clip.hardEdge,
        child: Stack(
          children: [
            // 展开面板：以 Positioned 指定完整宽度布局（不受折叠时父级 40px
            // 紧约束影响），折叠时超出部分被 ClipRect 裁剪；仍挂载以保留
            // State，同时禁用点击与动画（折叠窄条会覆盖它）。
            Positioned(
              top: 0,
              bottom: 0,
              left: 0,
              width: fill ? null : expandedWidth,
              right: fill ? 0 : null,
              child: IgnorePointer(
                ignoring: collapsed,
                child: TickerMode(enabled: !collapsed, child: expandedBar),
              ),
            ),
            // 折叠窄条：仅折叠时覆盖在展开面板之上
            if (collapsed) Positioned.fill(child: collapsedBar),
          ],
        ),
      ),
    );
  }

  /// 收起的侧栏所带的分隔条：宽度平滑收为 0（不占空间）
  ///
  /// 分隔条本身只有 6px，补间不会挤压中栏（预算按展开宽度计算，收起时更宽裕），
  /// 所以这里保留宽度过渡；侧栏宽度则必须当帧生效（见 [_buildSidebar]）。
  ///
  /// [hidden] 除了"这一侧收着"，还包括"这一侧正在承接中栏让出的空间"：那种
  /// 状态下它的宽度由窗口决定，拖这颗分隔条不会有任何位移，留着只会误导。
  Widget _buildAnimatedDivider({
    required bool hidden,
    required Widget divider,
  }) {
    return AnimatedContainer(
      duration: _sidebarAnimDuration,
      curve: _sidebarAnimCurve,
      width: hidden ? 0 : _dividerWidth,
      child: hidden ? const SizedBox.shrink() : divider,
    );
  }

  /// 构建左侧活动栏（VS Code 风格图标条：会话 / Agent 列表 / 插件 / 下载 / 产线 / 设置）
  ///
  /// 固定在整列最左侧且**不随面板折叠**：折叠只影响右侧的 [_leftWidth] 面板区。
  ///
  /// 2026-11-22 起「Agent 列表」不再是一个常驻面板（用户：多数时候根本不用它，
  /// 更倾向直接开会话）：第一颗键改成「会话」（左栏常驻面板），Agent 列表降为
  /// 第二颗键——点它就在会话列表**左边**挤出一列（[_agentListOpen]），选完 agent
  /// 自动收起。
  ///
  /// 设置入口固定在底部：它属于**全局**入口而非某个面板的功能，原先挂在
  /// Agent 面板标题栏上，切到插件面板后整个标题栏消失、设置也就找不到了。
  /// 放在活动栏底部后切任何面板都可见（与 VS Code 的齿轮位置一致）。
  Widget _buildActivityBar() {
    return Container(
      width: _activityBarWidth,
      decoration: BoxDecoration(
        color: Theme.of(context).brightness == Brightness.dark
            ? AppTheme.neutralBg
            : Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(AppRadius.md),
      ),
      child: Column(
        children: [
          // 窗口顶部的红黄绿已移到 [WindowChromeBar] 通栏最左端（用户 2026-12-06）：
          // 通栏贯穿全宽，活动栏不再让出 44px，图标从通栏下沿直接排起。
          ActivityBarItem(
            icon: Icons.forum_outlined,
            selectedIcon: Icons.forum,
            tooltip: '会话列表',
            selected: _isBuiltinPanelSelected(0),
            onTap: () => _selectBuiltinPanel(0),
          ),
          const SizedBox(height: 4),
          // Agent 列表是**挤位列**（不是左栏面板）：点一下弹出 / 再点收回
          ActivityBarItem(
            icon: Icons.groups_outlined,
            selectedIcon: Icons.groups,
            tooltip: 'Agent 列表',
            selected: _agentListOpen,
            onTap: () => _toggleAgentList(),
          ),
          const SizedBox(height: 4),
          ActivityBarItem(
            icon: Icons.extension_outlined,
            selectedIcon: Icons.extension,
            tooltip: '插件管理',
            selected: _isBuiltinPanelSelected(1),
            onTap: () => _selectBuiltinPanel(1),
          ),
          const SizedBox(height: 4),
          ActivityBarItem(
            icon: Icons.download_outlined,
            selectedIcon: Icons.download,
            tooltip: '下载列表',
            selected: _isBuiltinPanelSelected(2),
            onTap: () => _selectBuiltinPanel(2),
          ),
          const SizedBox(height: 4),
          ActivityBarItem(
            icon: Icons.account_tree_outlined,
            selectedIcon: Icons.account_tree,
            tooltip: '生产线',
            selected: _isBuiltinPanelSelected(3),
            onTap: () => _selectBuiltinPanel(3),
          ),
          // 撑开剩余空间，把设置压到底部
          const Spacer(),
          ActivityBarAction(
            icon: Icons.settings_outlined,
            tooltip: '设置',
            onTap: _openSettings,
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  /// 内置面板项是否处于选中态。
  bool _isBuiltinPanelSelected(int index) => _leftPanel == index;

  /// 切到内置左栏面板（并展开左栏，与既有行为一致）
  void _selectBuiltinPanel(int index) {
    setState(() {
      _leftPanel = index;
      _leftCollapsed = false;
    });
  }

  // ── Agent 选择列（挤位式） ─────────────────────────────────────────────

  /// 弹出 / 收回 Agent 选择列（活动栏第二颗键）。
  ///
  /// 弹出时顺手展开左栏：Agent 列挤在"活动栏"与"会话列表"之间，会话列表若正收着
  /// 就只剩一根窄条紧挨着它——看着像"点了没反应"。
  void _toggleAgentList() {
    setState(() {
      _agentListOpen = !_agentListOpen;
      if (_agentListOpen) _leftCollapsed = false;
    });
  }

  /// 打开 Agent 选择列（会话面板里的「切换」与空态按钮走这里，幂等）
  void _openAgentList() {
    if (_agentListOpen && !_leftCollapsed) return;
    setState(() {
      _agentListOpen = true;
      _leftCollapsed = false;
    });
  }

  /// 收起 Agent 选择列（选完 agent、点标题栏箭头、点列表空白处）
  void _closeAgentList() {
    if (!_agentListOpen) return;
    setState(() {
      _agentListOpen = false;
    });
  }

  /// 在 Agent 选择列里选中一个 agent。
  ///
  /// 三个动作一次做完（用户 2026-11-22 口径「选择后折叠该页」）：
  /// ① 切到该 agent（会话回到它自己的默认会话，与既有语义一致）；
  /// ② **收起 Agent 列**——它只是选择器，选完就该让位给会话列表；
  /// ③ 把左栏切回会话面板并展开，让用户紧接着看到它的会话。
  void _handleAgentSelected(Agent agent) {
    setState(() {
      _selectedAgent = agent;
      _currentSessionId = 'session_default';
      _agentListOpen = false;
      _leftPanel = 0;
      _leftCollapsed = false;
    });
  }

  // ── 新手引导 ─────────────────────────────────────────────────────────

  /// 第一次使用（没有任何"看过"记录）时弹一次引导；跳过或走完都不再自动弹。
  Future<void> _maybeShowGuide() async {
    bool show;
    try {
      show = await OnboardingState.instance.shouldShow();
    } catch (_) {
      // 读不到偏好（平台不支持 / 测试环境没装插件）就**不打扰**：引导是锦上添花，
      // 不能因为它把启动流程搞出未捕获异常。
      return;
    }
    if (!mounted || !show) return;
    setState(() {
      _guideVisible = true;
      _guideIndex = 0;
    });
  }

  /// 引导浮层（**非模态**：只盖中栏上方一小块，后面的界面照样能点——每一步都要
  /// 打开真实界面，模态对话框会把那些界面挡在外面）。
  Widget _buildGuide() {
    final int index = _guideIndex.clamp(0, kOnboardingSteps.length - 1);
    final OnboardingStep step = kOnboardingSteps[index];
    return OnboardingGuide(
      step: step,
      index: index,
      total: kOnboardingSteps.length,
      onAction: () => _runGuideAction(step),
      onBack: () => setState(() => _guideIndex = index - 1),
      onNext: () => setState(() => _guideIndex = index + 1),
      onSkipAll: () => unawaited(_closeGuide()),
      onFinish: () => unawaited(_closeGuide()),
    );
  }

  /// 收工（走完「完成」或按「跳过引导」）：记下来，之后不再自动弹。
  Future<void> _closeGuide() async {
    setState(() {
      _guideVisible = false;
    });
    try {
      await OnboardingState.instance.markDone();
    } catch (_) {
      // 写不进去（平台不支持）也不该打断用户：这次会话内它确实关掉了。
    }
  }

  /// 「带我过去」：**只做导航**（打开真实界面 / 唤起终端 / 预填输入框），
  /// 不替用户做决定、不自动提交任何东西。
  void _runGuideAction(OnboardingStep step) {
    switch (step.id) {
      case OnboardingStepId.models:
        _openSettings(focusModels: true);
      case OnboardingStepId.createAgent:
        unawaited(_handleCreateAgent());
      case OnboardingStepId.agentModel:
        _requestRightWindow('modelInfo');
      case OnboardingStepId.workspace:
        WorkspacePickRequest.instance.request();
      case OnboardingStepId.plugins:
        _selectBuiltinPanel(_pluginPanelIndex);
      case OnboardingStepId.files:
        _requestRightWindow('files');
      case OnboardingStepId.terminal:
        TerminalToggleRequest.instance.request();
      case OnboardingStepId.demo:
        // 只填进输入框，不自动发送（用户看清了再按发送）
        ComposerPrefillRequest.instance.request(kOnboardingDemoText);
    }
  }

  /// 展开右栏并打开 / 聚焦某个**窗口**（序号自增 ⇒ 同一个窗口点第二次也生效）。
  void _requestRightWindow(String id) {
    setState(() {
      _rightCollapsed = false;
      _rightAutoCollapsed = false;
      _rightWindowId = id;
      _rightWindowRevision++;
    });
  }

  /// 打开右栏「设置」窗口（活动栏底部全局入口）。
  ///
  /// [focusModels] 为真时滚到「自定义模型」一节（新手引导第 1 步）。
  /// 设置页里点「重新显示新手引导」走 [SettingsPage.onReplayRequested] ——
  /// 收进窗口后没有路由返回值可等，改为回调。
  void _openSettings({bool focusModels = false}) {
    setState(() {
      _rightCollapsed = false;
      _rightAutoCollapsed = false;
      _settingsFocusModels = focusModels;
      _rightWindowId = 'settings';
      _rightWindowRevision++;
    });
  }

  /// 设置窗口里点了「重新显示新手引导」：清记录再弹一次。
  Future<void> _replayOnboarding() async {
    await OnboardingState.instance.reset();
    if (!mounted) return;
    setState(() {
      _guideVisible = true;
      _guideIndex = 0;
    });
  }

  /// 构建左栏当前选中的功能面板
  ///
  /// 用 [IndexedStack] 而非条件渲染：两个面板都保持挂载，因此
  /// - 会话列表的当前会话、插件面板的最近快照都不丢；
  /// - `PluginMonitorService` 的引用计数稳定为 1，**切换面板不会断开/重建它
  ///   自有的 WebSocket**（条件渲染会每次 start/stop 造成连接抖动）。
  Widget _buildLeftPanel() {
    // 片 E：左栏只保留三个内置面板；插件活动栏 / 面板槽位协议已随旧 UI 协议删除。
    final int stackIndex = _leftPanel.clamp(0, _builtinLeftPanelCount - 1);
    return IndexedStack(
      index: stackIndex,
      children: <Widget>[
        // 「会话」面板（2026-11-22 起占着原来 Agent 列表那一格）：会话的**真源**
        // 在中栏，这里经 [SessionListBridge] 只读快照 + 转交操作。
        SessionListPanel(
          onCollapse: () {
            setState(() {
              _leftCollapsed = true;
            });
          },
          onOpenAgentList: _openAgentList,
        ),
        // 左栏由活动栏承担标题，避免与面板自带标题重复。
        // onCollapse：内容下方空白区域点击折叠左栏（与 Agent 列表一致）。
        PluginPanel(
          // 站点/槽位都以**团队**为单位：成员要回指团队，否则面板会被过滤成「站点（0）」
          teamId: _selectedAgent?.teamScopeId,
          showHeader: false,
          // IndexedStack 保持挂载：把"现在轮到这个面板露脸"告诉它，
          // 重新可见时它会重拉插件清单（开关显示不停留在旧快照）。
          visible: _leftPanel == _pluginPanelIndex && !_leftCollapsed,
          onCollapse: () {
            setState(() {
              _leftCollapsed = true;
            });
          },
        ),
        // 「下载」面板（M8d）：全局任务列表，每条标来源 team
        DownloadPanel(
          onCollapse: () {
            setState(() {
              _leftCollapsed = true;
            });
          },
        ),
        // 「生产线」面板：只列产线；选中后中栏切到产线工作台（§16.1）。
        ProductionLinePanel(
          teamId: _selectedAgent?.teamScopeId ?? '',
          agentId: _selectedAgent?.id ?? '',
          visible: _leftPanel == 3 && !_leftCollapsed,
          selectedLineId: '${_selectedProductionLine?['id'] ?? ''}',
          refreshToken: _productionRefreshToken,
          onSelectLine: (Map<String, dynamic>? line) {
            setState(() {
              _selectedProductionLine = line;
              // 选中产线要看到工作台：中栏若收着就展开。
              if (line != null) _centerCollapsed = false;
            });
          },
          onCollapse: () {
            setState(() {
              _leftCollapsed = true;
            });
          },
        ),
      ],
    );
  }

  /// 构建右栏**窗口宿主**。
  ///
  /// 右栏 2026-10-18 起窗口化（用户定稿）：不再是六页签一根固定栏，而是一排可开关的
  /// 窗口。宿主**长期存在**——没选 agent 也照样在，所以「详情」窗（插件卡片点进去的
  /// 详情页也注入这里）在任何时候都有地方显示。窗口种类见 [_rightPanelEntries]。
  Widget _buildRightPanel() {
    return Listener(
      // 用户点右栏（真实动作）：文件窗里"选中了文件且注意力在内部"是拉大的判据之一。
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _onPanePointerDown(true),
      child: Focus(
        // 「文件查看自动拉大右栏」的观测点：焦点落在右栏内部（含文件树 / 查看器）。
        // 只当观测者，不抢焦点、不进 Tab 遍历（见 [_buildCenterPane] 的同一条理由）。
        focusNode: _rightFocus,
        canRequestFocus: false,
        skipTraversal: true,
        includeSemantics: false,
        child: RightPanelHost(
          entries: _rightPanelEntries(),
          openRequestId: _rightWindowId,
          openRequestRevision: _rightWindowRevision,
          onWindowActivated: _onRightWindowActivated,
          onCollapse: () {
            setState(() {
              _rightCollapsed = true;
            });
          },
        ),
      ),
    );
  }

  /// 用户主动打开 / 聚焦某窗：按它的 `preferredWidth` 把右栏**放宽**（用户 2026-11-08）。
  ///
  /// 三条硬口径：
  /// 1. **只放宽、不缩窄**——已经更宽就不动，避免把用户拉好的宽度改小；
  /// 2. **不越预算**——复用 [_dragCouple] 从两侧借空间（中栏保底 360、左栏最低 200），
  ///    预算不足时取允许的最大值，绝不溢出；
  /// 3. **尊重用户**——拖过右栏分隔条（[_rightWidthUserOverride]）或中栏折叠让右栏
  ///    承接宽度（[_rightAbsorbs]）时直接跳过。
  ///
  /// 回调可能发生在 build 期（外部 openRequest 走宿主的 `didUpdateWidget`），
  /// 所以状态改动延后一帧（与 [_scheduleSideNormalize] 同一理由）。
  void _onRightWindowActivated(RightPanelEntry entry) {
    // 「文件查看自动拉大右栏」判据里的"右侧停在文件窗"就靠这一笔（宿主自己管 chip
    // 切换，主页面只有这条回调能看见用户点了哪个窗口）。
    if (_rightActiveWindowId != entry.id) {
      _rightActiveWindowId = entry.id;
    }
    final double? preferred = entry.preferredWidth;
    if (preferred == null) return;
    if (_rightWidthUserOverride || _rightAbsorbs) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_rightWidthUserOverride || _rightAbsorbs || _rightCollapsed) return;
      if (_rightWidth >= preferred) return; // 只放宽，不缩窄
      final double? available = _layoutAvailableWidth;
      if (available == null) return;
      final (double left, double right) = _dragCouple(
        available,
        preferred,
        _leftCollapsed ? 0 : _leftWidth,
        false,
      );
      if (right <= _rightWidth) return;
      setState(() {
        _rightWidth = right;
        // 左栏正在承接中栏让出的宽度：它的宽度由窗口决定，不跟着改。
        if (!_leftCollapsed && !_leftAbsorbs) _leftWidth = left;
      });
    });
  }

  /// 右栏可用窗口集合（顺序 = chip 顺序 = 「+」路由页顺序）。
  ///
  /// - 「文件」默认打开：未选 agent 时显示「请先选择 Agent」空态，右栏因此一直有东西；
  /// - 「详情」在中栏选中共 / 插件卡片注入详情时自动打开聚焦（[_RightPanelEntry.autoOpenOnSelection]）；
  /// - 「设置」把原来 `Navigator.push` 全屏的 [SettingsPage] 收进右栏窗口（embedded）；
  /// - 之后是插件声明的 `panel` 槽位（[PluginPanelSlotView]）——**插件申请面板不回归**。
  List<RightPanelEntry> _rightPanelEntries() {
    final String workspaceId = _selectedAgent?.workspaceId ?? '';
    final String agentId = _selectedAgent?.id ?? '';
    final Map<String, dynamic>? line = _lineScope;
    final String fileWorkspaceId = _fileScopeWorkspaceId;
    final String lineName = '${line?['name'] ?? ''}'.trim();
    return <RightPanelEntry>[
      RightPanelEntry(
        id: 'files',
        label: '文件',
        icon: Icons.folder_outlined,
        openByDefault: true,
        // 长行 / 宽表格 / 分屏：打开时把右栏放宽到能读（用户 2026-11-08）
        preferredWidth: 560,
        bodyBuilder: (BuildContext context) {
          if (line != null) {
            // 产线作用域（STAB-PL-5）：按 line.yaml.workspace_dir 浏览；
            // 产线没配目录时给可读空态，而不是把错误丢给 files 插件。
            if (fileWorkspaceId.isEmpty) return _buildNoAgentHint();
            if ('${line['workspace_dir'] ?? ''}'.trim().isEmpty) {
              return _buildNoLineWorkspaceHint(lineName);
            }
            return FilePanel(
              key: ValueKey<String>('file-window-$fileWorkspaceId'),
              workspaceId: fileWorkspaceId,
              teamName: lineName.isEmpty ? '产线' : '产线 · $lineName',
              fileRefreshTrigger: _fileRefreshTrigger,
            );
          }
          return workspaceId.isEmpty
              ? _buildNoAgentHint()
              : FilePanel(
                  // 换 agent = 换工作空间：整块重建（树/查看器状态都归零）
                  key: ValueKey<String>('file-window-$workspaceId'),
                  workspaceId: workspaceId,
                  teamId: _selectedAgent?.id,
                  teamName: _selectedAgent?.name ?? '',
                  fileRefreshTrigger: _fileRefreshTrigger,
                );
        },
      ),
      // Todo（用户 2026-10-19）：从「文件」窗里拆出来单独成窗；Git 历史已
      // 随 git 路由删除下线（2026-10-25），右栏不再提供该窗口。
      RightPanelEntry(
        id: 'todo',
        label: 'Todo',
        icon: Icons.checklist_outlined,
        // 列表为主，不必过宽
        preferredWidth: 400,
        bodyBuilder: (BuildContext context) => workspaceId.isEmpty
            ? _buildNoAgentHint()
            : TodoPanel(
                workspaceId: workspaceId,
                teamId: _selectedAgent?.id,
                sessionId: _currentSessionId,
                refreshTrigger: _todoRefreshTrigger,
              ),
      ),
      RightPanelEntry(
        id: 'mcp',
        label: 'MCP 配置',
        icon: Icons.hub_outlined,
        // JSON 配置编辑：窄了只能横向滚
        preferredWidth: 520,
        bodyBuilder: (BuildContext context) => const McpConfigPanel(),
      ),
      RightPanelEntry(
        id: 'modelInfo',
        label: 'agent 配置',
        icon: Icons.smart_toy_outlined,
        // 模型参数表 + 工具表 + 记忆配置（四个 tab），窄了要来回滚
        preferredWidth: 600,
        bodyBuilder: (BuildContext context) {
          // 产线上下文以产线角色为目标（D5）：四个角色的模型都在 line.yaml 里，
          // 即使同时选着 Agent 也不该把它当成 Agent 的模型配置页。
          if (line != null) {
            return ProductionLineModelInfoPanel(
              key: ValueKey<String>('line-model-info-${line['id'] ?? ''}'),
              line: line,
            );
          }
          return agentId.isEmpty
              ? _buildNoAgentHint()
              : AgentConfigPanel(
                  key: ValueKey<String>('agent-config-$agentId'),
                  agentId: agentId,
                  sessionId: _currentSessionId,
                );
        },
      ),
      RightPanelEntry(
        id: 'questions',
        label: '问题回复',
        icon: Icons.forum_outlined,
        // 列表为主，不必过宽
        preferredWidth: 400,
        bodyBuilder: (BuildContext context) => QuestionPanel(
          sessionId: _currentSessionId,
          onNavigateToQuestion: _handleNavigateToQuestion,
        ),
      ),
      RightPanelEntry(
        id: 'toolRuns',
        label: '正在执行的 tool',
        icon: Icons.terminal_outlined,
        // 命令行摘要
        preferredWidth: 460,
        bodyBuilder: (BuildContext context) => ToolRunsPanel(
          refreshTrigger: _toolRunsRefreshTrigger,
          onNavigate: _handleNavigateToToolRun,
        ),
      ),
      RightPanelEntry(
        id: 'llmCalls',
        label: 'LLM 调用',
        icon: Icons.insights_outlined,
        // 图表 + 可展开明细：窄了模型列与数值会互相挤
        preferredWidth: 520,
        bodyBuilder: (BuildContext context) => agentId.isEmpty
            ? _buildNoAgentHint()
            : LlmCallsPanel(
                key: ValueKey<String>('llm-calls-$agentId-$_currentSessionId'),
                agentId: agentId,
                sessionId: _currentSessionId,
                refreshTrigger: _usageRefreshTrigger,
              ),
      ),
      RightPanelEntry(
        id: 'detail',
        label: '详情',
        icon: Icons.article_outlined,
        autoOpenOnSelection: true,
        // 工具参数与结果正文
        preferredWidth: 460,
        bodyBuilder: (BuildContext context) =>
            DetailPanel(workspaceId: workspaceId, teamId: agentId),
      ),
      RightPanelEntry(
        id: 'productionTask',
        label: '生产线任务',
        icon: Icons.assignment_outlined,
        // 任务详情：12px 正文 + 证据路径，460 够读
        preferredWidth: 520,
        bodyBuilder: (BuildContext context) {
          final ColorScheme scheme = Theme.of(context).colorScheme;
          final String lineId = _productionTaskLineId.trim().isNotEmpty
              ? _productionTaskLineId
              : '${line?['id'] ?? ''}';
          final String taskId = _productionTaskTaskId.trim();
          if (lineId.isEmpty || taskId.isEmpty) {
            return Center(
              child: Text(
                '在工作台点一条任务，详情会在这里打开',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            );
          }
          final Map<String, dynamic>? lineData =
              '${line?['id'] ?? ''}' == lineId ? line : null;
          return ProductionTaskDetailPanel(
            key: ValueKey<String>('production-task-$lineId-$taskId'),
            lineId: lineId,
            taskId: taskId,
            teamId: _selectedAgent?.teamScopeId ?? '',
            workspace: '${lineData?['workspace_dir'] ?? ''}',
          );
        },
      ),
      RightPanelEntry(
        id: 'devInspector',
        label: '开发控制台',
        icon: Icons.account_tree_outlined,
        // 树 + 详情：宽一点才看得见 widget 全名
        preferredWidth: 620,
        bodyBuilder: (BuildContext context) => const DevInspectorWindow(),
      ),
      RightPanelEntry(
        id: 'settings',
        label: '设置',
        icon: Icons.settings_outlined,
        // 左目录 176 + 内容 ~544 = 完整 IDE 双栏（见设置页响应式断点）
        preferredWidth: 720,
        bodyBuilder: (BuildContext context) => SettingsPage(
          embedded: true,
          focusModels: _settingsFocusModels,
          onReplayRequested: _replayOnboarding,
          teamId: _selectedAgent?.id ?? '',
        ),
      ),
    ];
  }

  /// 「文件」窗口在**未选中 agent** 时的空态：提示先选 agent（其余窗口照常可用）。
  Widget _buildNoAgentHint() {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.folder_open_outlined, size: 56, color: cs.onSurfaceVariant),
          const SizedBox(height: 12),
          Text(
            '请先在左侧选择或创建一个 Agent',
            style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  /// 「文件」窗口在**选中的产线没有工作目录**时的空态（STAB-PL-5 / D4）。
  Widget _buildNoLineWorkspaceHint(String lineName) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String name = lineName.isEmpty ? '该产线' : '产线「$lineName」';
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.folder_off_outlined, size: 56, color: cs.onSurfaceVariant),
          const SizedBox(height: 12),
          Text(
            '$name还没有配置工作目录',
            style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          Text(
            '到工作台「配置」里填写 workspace_dir 后即可浏览文件',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  /// 左栏 Agent 列表的数据源：**全部 agent（顶层 + 团队成员）**。
  ///
  /// 团队成员也是独立 agent 文件（`parent_agent_id` 指向直属上级、`team_id` 指向 TOP），
  /// `GET /api/agents` 会一并返回——**它们照常列在这里**（2026-10-02 定夺：先判"成员不独立
  /// 出现在左栏"，同日二改为**允许出现**）。点开成员就是它自己的会话，与顶层 agent 同一条通路，
  /// 顺序口径见 [railAgentsOf]。
  ///
  /// **其余口径不变**：成员的工具根 / 系统提示词 / 文件面板仍解析到 leader 的工作目录与 SSH
  /// （`teamWorkspaceFor`，"复用 leader 工作区"没动），插件作用域仍按 `teamScopeId` 回指
  /// 团队；团队拓扑与成员进度仍看 teammates 窗口（只是不再是**唯一**入口）。
  List<Agent> get _railAgents => railAgentsOf(_agents);

  /// 构建 Agent 选择列（挤位式，2026-11-22 起按需弹出）
  ///
  /// 它是"选择器"而不是"常驻面板"：活动栏第二颗键弹出、选中 agent / 点标题栏箭头 /
  /// 点列表下方空白处收起。头部只留「创建 Agent」与「收起」两颗键（折叠左侧栏那
  /// 一颗不再属于它——收起这一列 ≠ 收起左栏）。
  Widget _buildAgentPanel() {
    return Container(
      key: const ValueKey<String>('main-agent-panel'),
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        border: Border(
          right: BorderSide(color: Theme.of(context).dividerColor, width: 1),
        ),
      ),
      child: Column(
        children: [
          // 标题栏（含创建 Agent 按钮）
          _buildAgentHeader(),
          // Agent 列表
          Expanded(
            child: AgentList(
              agents: _railAgents,
              // 这列每次弹出都是一次新挂载：选中态由外部给，见 [AgentList.selectedAgentId]
              selectedAgentId: _selectedAgent?.id,
              onAgentSelected: _handleAgentSelected,
              onClearHistory: _handleClearHistory,
              onDelete: _handleDeleteAgent,
              onCollapse: _closeAgentList,
            ),
          ),
        ],
      ),
    );
  }

  /// 构建 Agent 选择列的标题栏（标题 + 创建 / 收起按钮）
  ///
  /// 设置入口已移到活动栏底部（全局入口，切面板后不应消失）。
  /// 这一列会被窗口宽度挤窄（最窄到一百多像素），所以三样东西都按"能缩"写：
  /// 标题走省略号、两颗键用紧凑尺寸——否则窄窗口下当场 `RenderFlex overflow`。
  Widget _buildAgentHeader() {
    final cs = Theme.of(context).colorScheme;
    final ButtonStyle compact = IconButton.styleFrom(
      minimumSize: const Size(30, 30),
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
    );
    return Container(
      height: 44,
      padding: const EdgeInsets.only(left: 12, right: 4),
      child: Row(
        children: [
          const Expanded(
            child: WindowDragArea(
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'Agent 列表',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          ),
          // 创建 Agent
          IconButton(
            key: const ValueKey<String>('agent-create'),
            tooltip: '创建 Agent',
            style: compact,
            onPressed: _handleCreateAgent,
            icon: const Icon(Icons.add_circle_outline, size: 20),
            color: cs.primary,
          ),
          // 收起这一列（回到会话列表）
          IconButton(
            key: const ValueKey<String>('agent-column-close'),
            tooltip: '收起 Agent 列表',
            style: compact,
            icon: const Icon(Icons.chevron_left, size: 20),
            onPressed: _closeAgentList,
          ),
        ],
      ),
    );
  }

  /// 折叠窄条上的文案：内置面板的固定文案。
  String _collapsedLeftLabel() {
    switch (_leftPanel) {
      case 1:
        return '插件';
      case 2:
        return '下载';
      case 3:
        return '产线';
      default:
        return '会话';
    }
  }

  /// 构建折叠状态的左侧栏（窄条 + 展开按钮）
  Widget _buildCollapsedLeftBar() {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: _collapsedWidth,
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        borderRadius: BorderRadius.circular(AppRadius.xxs),
      ),
      child: Column(
        children: [
          SizedBox(
            height: 44,
            child: Center(
              child: IconButton(
                tooltip: '展开左侧栏',
                icon: const Icon(Icons.chevron_right),
                onPressed: () {
                  setState(() {
                    _leftCollapsed = false;
                  });
                },
              ),
            ),
          ),
          Expanded(
            // 整条窄条可点击展开（不只顶部按钮）
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () {
                setState(() {
                  _leftCollapsed = false;
                });
              },
              child: RotatedBox(
                quarterTurns: 1,
                child: Center(
                  child: Text(
                    // 折叠窄条文案随活动栏选择变化（含插件活动栏槽位）
                    _collapsedLeftLabel(),
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 构建折叠状态的右侧栏（窄条 + 展开按钮）
  Widget _buildCollapsedRightBar() {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: _collapsedWidth,
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        borderRadius: BorderRadius.circular(AppRadius.xxs),
      ),
      child: Column(
        children: [
          SizedBox(
            height: 44,
            child: Center(
              child: IconButton(
                tooltip: '展开右侧栏',
                icon: const Icon(Icons.chevron_left),
                onPressed: () {
                  setState(() {
                    _rightCollapsed = false;
                    _rightAutoCollapsed = false;
                  });
                },
              ),
            ),
          ),
          Expanded(
            // 整条窄条可点击展开（不只顶部按钮）
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () {
                setState(() {
                  _rightCollapsed = false;
                  _rightAutoCollapsed = false;
                });
              },
              child: RotatedBox(
                quarterTurns: 1,
                child: Center(
                  child: Text(
                    // 右栏现在含「文件 / MCP 配置 / 模型信息 / 问题回复」，
                    // 原「文件管理」文案已不准确
                    '工作区',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 左栏 Agent 列表的顺序：**顶层 agent 在前（保持接口顺序），成员紧跟各自的 TOP**。
///
/// 为什么这样排（而不是直接按接口顺序混排）：列表里现在同时有"团队根"和"成员"，混排
/// 看不出谁属于谁；把成员紧跟它的 TOP，既能一眼看出团队，也不打乱顶层之间的相对顺序
/// （接口按最近活跃倒序返回）。
///
/// 兜底：`team_id` 指向的 TOP 不在列表里时（TOP 被删 / 只加载到一部分），成员照样列在
/// 末尾——**绝不因为"找不到根"就让某个 agent 从列表里消失**。
List<Agent> railAgentsOf(List<Agent> agents) {
  final List<Agent> ordered = <Agent>[];
  final Set<String> placed = <String>{};
  for (final Agent top in agents) {
    if (top.teamId.isNotEmpty) continue;
    ordered.add(top);
    placed.add(top.id);
    for (final Agent member in agents) {
      if (member.teamId != top.id || !placed.add(member.id)) continue;
      ordered.add(member);
    }
  }
  for (final Agent agent in agents) {
    if (placed.add(agent.id)) ordered.add(agent);
  }
  return ordered;
}

/// 可拖拽的分隔条组件
///
/// 用于在三栏布局中分隔各栏，支持鼠标拖拽调整相邻栏的宽度。
/// 拖拽时变色提供视觉反馈，鼠标悬停时显示 resize 光标。
class DraggableDivider extends StatefulWidget {
  const DraggableDivider({
    super.key,
    required this.onDrag,
    this.onDragStart,
    this.onDragEnd,
  });

  /// 拖拽回调，参数为水平方向的增量（dx）
  final ValueChanged<double> onDrag;

  /// 开始拖拽（手指/鼠标按下并识别为水平拖拽）
  final VoidCallback? onDragStart;

  /// 结束拖拽（抬起）
  final VoidCallback? onDragEnd;

  @override
  State<DraggableDivider> createState() => _DraggableDividerState();
}

class _DraggableDividerState extends State<DraggableDivider> {
  // 是否正在拖拽
  bool _isDragging = false;
  // 鼠标是否悬停
  bool _isHovering = false;

  /// 根据状态获取分隔条颜色
  Color _getColor(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (_isDragging) {
      // 拖拽时显示主题色
      return cs.primary;
    }
    if (_isHovering) {
      // 悬停时显示浅蓝色
      return cs.primaryContainer;
    }
    // 默认灰色
    return Theme.of(context).dividerColor;
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _isHovering = true),
      onExit: (_) => setState(() => _isHovering = false),
      child: GestureDetector(
        onHorizontalDragStart: (_) {
          setState(() {
            _isDragging = true;
          });
          widget.onDragStart?.call();
        },
        onHorizontalDragUpdate: (details) {
          widget.onDrag(details.delta.dx);
        },
        onHorizontalDragEnd: (_) {
          setState(() {
            _isDragging = false;
          });
          widget.onDragEnd?.call();
        },
        onHorizontalDragCancel: () {
          setState(() {
            _isDragging = false;
          });
          widget.onDragEnd?.call();
        },
        // 6px 是拖拽热区（几何/测试依赖，不能改）；视觉只画中间一条 1px
        // 细线（hover/拖拽时加粗到 2px 并转主色作为反馈），其余透明——
        // 这样分隔线看着细，拖拽仍然好点（用户 2026-12-06）。
        child: SizedBox(
          width: 6,
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 100),
              width: (_isDragging || _isHovering) ? 2 : 1,
              decoration: BoxDecoration(
                color: _getColor(context),
                borderRadius: BorderRadius.circular(AppRadius.pill),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 主页面这一片视图状态（热重启）：选中项 + 路由。
///
/// 只放"用户在哪个 agent / 会话里"：这决定首屏拉哪一页历史。右栏页签与宽度、
/// 折叠组展开态分别由右栏与列表自己提供（见 UiStatePartKeys）。
class _SelectionStatePart extends UiStatePart {
  const _SelectionStatePart({required this.page});

  final _MainPageState page;

  @override
  String get key => UiStatePartKeys.selection;

  @override
  Map<String, dynamic> snapshot() => <String, dynamic>{
    if (page._selectedAgent != null) 'agent_id': page._selectedAgent!.id,
    if ((page._selectedAgent?.teamScopeId ?? '').isNotEmpty)
      'team_scope_id': page._selectedAgent!.teamScopeId,
    'session_id': page._currentSessionId,
  };

  @override
  void restore(Map<String, dynamic> data) {
    final String agentId = '${data['agent_id'] ?? ''}'.trim();
    if (agentId.isNotEmpty) page._restoredSelectionAgentId = agentId;
    final String sessionId = '${data['session_id'] ?? ''}'.trim();
    if (sessionId.isNotEmpty) page._currentSessionId = sessionId;
  }
}
