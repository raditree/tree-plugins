import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

import '../app_radius.dart';
import '../app_theme.dart';
import '../metrics/empty_state_metrics.dart';
import '../metrics/row_metrics.dart';
import '../models/message.dart';
import '../run_window_service.dart';
import '../scroll_damping_service.dart';
import '../scroll_driver.dart';
import '../services/message_feed.dart';
import '../services/file_kind.dart';
import '../services/file_meta_cache.dart';
import '../text/markdown/embed_card.dart';
import '../text/markdown/render.dart';
import '../text/markdown/styles.dart';
import 'collapsed_run_row.dart';
import 'hook_notice_card.dart';
import 'input_style.dart';
import 'message_scrollbar.dart';
import 'thinking_card.dart';
import 'timeline_row.dart';
import 'tool_call_card.dart';
import 'welcome_mark.dart';

part 'message_cards.dart';

/// 折叠组展开态的**跨世快照**持有者（热重启）。
///
/// 展开组是列表 State 的内部状态（`_expandedAnchorIds`），而挂起时要由面板统一
/// 采集。用"谁的状态谁提供"的最小接口：State 在 initState 注册取函数、dispose 清掉，
/// 面板的快照分片调用 [take]，恢复时把 id 放进 [restored] 等下一次 initState 灌回。
abstract final class ExpandedRunsViewState {
  /// 取当前展开组 id（MessageList 活着时非 null）。
  static List<String> Function()? take;

  /// 上一世留下的展开组 id（只读一次；initState 消费后清空）。
  static List<String> restored = const <String>[];

  /// 把上一世的展开组放进来（由面板的 `middle` 分片恢复时调用）。
  static void adopt(Object? raw) {
    restored = <String>[
      for (final Object? item in (raw as List<Object?>? ?? const <Object?>[]))
        if (item is String && item.isNotEmpty) item,
    ];
  }
}

/// 消息列表组件（StatelessWidget）
///
/// 渲染中栏消息列表。用户消息右对齐（中性气泡 + 1px 中性边框）；agent 消息是
/// 现代卡片：1px 中性描边 + 大圆角，顶部身份条（品牌标 / agent 名 / 时间），
/// 正文不再用左侧竖条。流式消息在内容末尾显示闪烁光标。
///
/// **滚动模型（路线 2，用户 2026-11-22 拍板）**：
///
/// - 列表是 `ListView.builder(reverse: true)`：**下标 0 = 最新一条**，向旧递增；
/// - 已加载内容是一段**连续**窗口（[MessageFeed]），更旧的页只追加在末尾
///   ⇒ 已布局子项的 `scrollOffset` 不变，向上补页**零补偿**；
/// - 跟随 = 视口停在 `pixels == 0`（最新端），不需要任何钉底请求；
/// - 阅读时尾巴被冻结（模型层缓冲）：新消息 / 视口下方的增量不会把正在读的
///   那一段顶走；「回到底部」把缓冲一次合并回来。
///
/// 旧模型（全局槽位表 + `maxScrollExtent` 估算 + `padAboveStamp` /
/// `contentShiftStamp` 补偿层）已删除，决策与切片见
/// `docs/scroll-model-rewrite-recon.md`。
class MessageList extends StatelessWidget {
  /// 反向窗口模型（面板持有；列表只读）。
  final MessageFeed feed;

  /// 哪些消息**进主消息流**（null = 全部可见）。
  ///
  /// 主消息流**不需要**它了（2026-11-29）：临时员工的行由服务端 `view=main`
  /// 挡在窗外，面板不再传谓词。这个能力留给"视图要隐藏一部分已加载行"的场景，
  /// 语义有两条硬要求：
  /// - 不可见的行渲染成**零高度**（不占位）；
  /// - 它对折叠组是**透明**的：一组折叠的边界只由可见的工具/思考行决定，
  ///   隐藏行既不切断组、也不参与计数（早先实现把隐藏行当边界，一屏十几根
  ///   `运行命令×1` 折叠条就是这么来的，见
  ///   `docs/subagent-out-of-main-feed-plan.md` §1）。
  final bool Function(ChatMessage message)? visible;

  /// 结构版本号：窗口发生结构性变化（放置 / 追加 / 合并 / 重载）时递增。
  final int revision;

  /// 内联提问卡片的选择回调（参数为消息 id 与**逐题答案**）。
  final void Function(String messageId, List<String> answers)? onAskAnswer;

  /// 定位目标消息 id：非空且 [scrollToRevision] 变化时滚动定位到该消息
  final String? scrollToMessageId;

  /// 定位触发号：外部递增触发滚动定位（与 [scrollToMessageId] 配合）
  final int scrollToRevision;

  /// 定位目标落在某个折叠组**内部**时要展开的组（unit 模式）。
  ///
  /// 面板用 `at=` 把含目标的那一页拉回来后，会把"目标所在 run"在这里告诉列表：
  /// 列表发现目标 id 不在投影里就先展开该组（组员已由面板拉好），再继续定位。
  /// 为空 = 目标本身就在投影里（普通消息），或不需要展开。
  final String? revealRunId;

  /// 更旧的一端进入视口（末尾哨兵被构建）时请求面板补页。
  final VoidCallback? onNeedOlder;

  /// 更旧的一页正在路上（哨兵显示"加载中"，不重复请求）。
  final bool loadingOlder;

  /// 滑块拖到**窗口外**的全局下标：请面板用 `from=` 重锚一页再定位。
  final void Function(int globalIndex)? onSeekOutsideWindow;

  /// 本帧视口里**真正显示**的首/末全局下标与真正画在屏幕上的条数（帧后回调）。
  final void Function(int first, int last, int rendered)? onWindowChanged;

  /// 展开中的折叠组的**全局槽位区间**（每项 `[组首, 组尾+1)`）。
  final ValueChanged<List<MessageRange>>? onExpandedRunsChanged;

  /// 展开一个 **unit 模式**的折叠组时按需拉组员（raw 模式不使用）。
  final Future<void> Function(RunSummary run)? onLoadRun;

  /// 「回到底部」：窗口不在尾部时请面板重载末尾一段（null = 只能原地跳）。
  final VoidCallback? onReloadTail;

  /// 消息流末尾追加的**插件内联卡片**（Q12）：按到达顺序排在最后一条消息之后
  /// （反向列表里 = 视觉最底部）。
  final List<Widget> trailingCards;

  /// 这一份会话的历史**正在路上**（切 agent / 首载 / 切会话）：渲染骨架而不是
  /// 空态（空态只在"确实加载完且真的没有消息"时出现）。
  final bool loading;

  /// agent 是否正在工作（主视角看 `own_running`，临时员工视角看它自己）。
  final bool working;

  /// 模型消息卡片顶部身份条上的名字（当前 agent 的显示名；空 = 品牌名 TREE）。
  final String assistantName;

  const MessageList({
    super.key,
    required this.feed,
    this.visible,
    this.revision = 0,
    this.onAskAnswer,
    this.scrollToMessageId,
    this.scrollToRevision = 0,
    this.revealRunId,
    this.onNeedOlder,
    this.loadingOlder = false,
    this.onSeekOutsideWindow,
    this.onWindowChanged,
    this.onExpandedRunsChanged,
    this.onLoadRun,
    this.onReloadTail,
    this.trailingCards = const <Widget>[],
    this.loading = false,
    this.working = false,
    this.assistantName = '',
  });

  @override
  Widget build(BuildContext context) {
    return _MessageListView(
      feed: feed,
      visible: visible,
      revision: revision,
      onAskAnswer: onAskAnswer,
      scrollToMessageId: scrollToMessageId,
      scrollToRevision: scrollToRevision,
      revealRunId: revealRunId,
      onNeedOlder: onNeedOlder,
      loadingOlder: loadingOlder,
      onSeekOutsideWindow: onSeekOutsideWindow,
      onWindowChanged: onWindowChanged,
      onExpandedRunsChanged: onExpandedRunsChanged,
      onLoadRun: onLoadRun,
      onReloadTail: onReloadTail,
      trailingCards: trailingCards,
      loading: loading,
      working: working,
      assistantName: assistantName,
    );
  }
}

/// 内部带滚动控制的状态视图
class _MessageListView extends StatefulWidget {
  final MessageFeed feed;
  final bool Function(ChatMessage message)? visible;
  final int revision;
  final void Function(String messageId, List<String> answers)? onAskAnswer;
  final String? scrollToMessageId;
  final int scrollToRevision;
  final String? revealRunId;
  final VoidCallback? onNeedOlder;
  final bool loadingOlder;
  final void Function(int globalIndex)? onSeekOutsideWindow;
  final void Function(int first, int last, int rendered)? onWindowChanged;
  final ValueChanged<List<MessageRange>>? onExpandedRunsChanged;
  final Future<void> Function(RunSummary run)? onLoadRun;
  final VoidCallback? onReloadTail;
  final List<Widget> trailingCards;
  final bool loading;
  final bool working;
  final String assistantName;

  const _MessageListView({
    required this.feed,
    this.visible,
    this.revision = 0,
    this.onAskAnswer,
    this.scrollToMessageId,
    this.scrollToRevision = 0,
    this.revealRunId,
    this.onNeedOlder,
    this.loadingOlder = false,
    this.onSeekOutsideWindow,
    this.onWindowChanged,
    this.onExpandedRunsChanged,
    this.onLoadRun,
    this.onReloadTail,
    this.trailingCards = const <Widget>[],
    this.loading = false,
    this.working = false,
    this.assistantName = '',
  });

  @override
  State<_MessageListView> createState() => _MessageListViewState();
}

/// 全局同时展开的折叠组上限（用户 2026-11-22：一个不够，改为至多两个）。
///
/// 只数**用户点开的那几个**；「工作期底部那组默认展开」不占名额（它随工作状态
/// 自己来去，用户收掉它以后也不再自动弹回，见 [_MessageListViewState._isRunExpanded]）。
const int kMaxExpandedRuns = 2;

/// unit 模式里组员区顶部那行状态（「正在加载组员…」/「组长加载失败」）的高度。
///
/// 它同时是**窗口的最小高度**：组员还没到货时窗口就停这么高，到货后长到内容高，
/// 不会先撑出一块 400px 的空白再缩回去。
const double _visualStatusHeight = 32;

/// 展开组员一行的**估计**总高（卡片 + 行间留白）。
///
/// 只用于组员还没到货时的窗口高度预算（[MessageList] 的
/// `_memberWindowHeight`）：到货后一律按标尺逐行算，这个值不参与渲染。
double _memberRowHeight() =>
    RowMetrics.timelineRowHeight() + RowStyle.gapMember;

/// 向上预取的像素门槛：视口**更旧侧**还剩不到这么多屏就请求下一页（S6 / D3-A）。
///
/// 判据是"原因量"（视口里还能往上滚多少），不是 `maxScrollExtent`（那是外推值，
/// 见计划 §5 红线 4）。哨兵触发保留作兜底：哨兵只在 cacheExtent 内才构建，
/// 等它出现时用户已经撞上 Clamping 的墙了（因素 1-15 / 2-06）。
const double kOlderPrefetchScreens = 1.5;

/// 列表内边距（下拉时留白；首/末各 12 也计入"内容够不够一屏"的实测里）。
const EdgeInsets _listPadding = EdgeInsets.only(
  left: 16,
  right: 24,
  top: 12,
  bottom: 12,
);

/// 反向列表的滚动控制器。
///
/// 只做两件事：
/// 1. 滚轮阻尼（设置页「滚动阻尼」，只缩放 `pointerScroll`）；
/// 2. 折叠组展开/收起时的**单点锚点校正**（TC-COLLAPSE-01）：点击时记下
///    "被点行更旧侧那一行"的 `childScrollOffset`，布局期按实测增量把 `pixels`
///    挪同样多 ⇒ 被点行顶边固定、上方内容零位移。
///
/// 除此之外**没有任何补偿**：向上补页 / 跟随 / 流式增长在反向列表里天然不位移
/// （见 `docs/scroll-model-rewrite-recon.md` §2.3）。
class _MessageScrollController extends ScrollController {
  _MessageScrollController();

  /// 布局期取"锚点子项的新位置"（null = 量不到，放弃这一次校正）。
  double? Function()? resolveAnchorDelta;

  /// 布防那一刻的滚动位置（补偿的绝对目标以它为基准）。
  double? anchorBasePixels;

  /// 这一帧算好的绝对目标：帧后再核一次（框架自己也做一次 correction 时对齐）。
  double? assertPixels;

  /// 滚轮 / 触控板增量交给目标制推进器（null = 退回原生 `pointerScroll`）。
  void Function(double delta)? onWheel;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    return _MessageScrollPosition(
      physics: physics,
      context: context,
      oldPosition: oldPosition,
      controller: this,
    );
  }
}

class _MessageScrollPosition extends ScrollPositionWithSingleContext {
  _MessageScrollPosition({
    required super.physics,
    required super.context,
    super.oldPosition,
    required this.controller,
  });

  final _MessageScrollController controller;

  /// 滚轮/触控板每一格的位移按设置里的阻尼系数缩放（用户 2026-11-22）。
  ///
  /// 只动 `pointerScroll`（滚轮信号），**不动拖拽/滑条/程序跳转**。
  @override
  void pointerScroll(double delta) {
    final double factor = ScrollDampingService.instance.factor;
    final double scaled = factor == 1.0 ? delta : delta * factor;
    final void Function(double delta)? wheel = controller.onWheel;
    if (wheel != null) {
      // 交给目标制推进器：多事件自然合并，掉帧变成"追得更快"而不是跳一级（S4）。
      // **符号要取反**：`ScrollPosition.pointerScroll(delta)` 的 delta 是"内容滚动方向"
      // （正值 = 向下滚 = pixels 减小），而推进器收的是"目标 pixels 增量"。
      wheel(scaled);
      return;
    }
    super.pointerScroll(scaled);
  }

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final bool ok =
        super.applyContentDimensions(minScrollExtent, maxScrollExtent);
    final double? Function()? resolve = controller.resolveAnchorDelta;
    if (resolve != null) {
      final double? delta = resolve();
      final double? base = controller.anchorBasePixels;
      controller.resolveAnchorDelta = null;
      controller.anchorBasePixels = null;
      if (delta != null && base != null && delta.abs() > 0.01) {
        final double target =
            (base + delta).clamp(minScrollExtent, maxScrollExtent);
        if ((target - pixels).abs() > 0.01) {
          correctPixels(target);
          controller.assertPixels = target;
          // 同帧重跑布局：绘制发生在收敛之后（与旧实现同一手法，只用于这一处）
          return false;
        }
      }
    }
    return ok;
  }
}

/// 列表子项 delegate：把"整窗高度"的估算交给**行高标尺**（S6）。
///
/// 默认 `SliverChildBuilderDelegate` 用"已构建行的均值"外推未构建部分；真实会话实测
/// 外推值 ≈ 928k 而实际内容 ≈ 41k（差 20 倍，被少数巨型 thinking 行带偏），
/// 于是"滚到底卡在 1/5 / 往下滚不动 / 拇指到顶丢数据"。
class _EstimatedExtentDelegate extends SliverChildBuilderDelegate {
  _EstimatedExtentDelegate({
    required Widget? Function(BuildContext, int) builder,
    required int? childCount,
    required this.estimate,
  }) : super(builder, childCount: childCount);

  /// 现算的整窗高度（含内边距/补白/哨兵）。
  final double Function() estimate;

  @override
  double? estimateMaxScrollOffset(
    int firstIndex,
    int lastIndex,
    double leadingScrollOffset,
    double trailingScrollOffset,
  ) => estimate();

  @override
  bool shouldRebuild(covariant _EstimatedExtentDelegate oldDelegate) => true;
}
class _MessageListViewState extends State<_MessageListView>
    with SingleTickerProviderStateMixin {
  late final _MessageScrollController _controller;

  /// 目标制滚动推进器（S4）：滚轮合并、跳底/定位有过程、收敛即停表。
  late final ScrollDriver _driver;

  /// 消息 id → GlobalKey（定位目标可寻址）
  final Map<String, GlobalKey> _itemKeys = <String, GlobalKey>{};

  /// 当前高亮定位的消息 id
  String? _highlightedId;

  /// 高亮清除定时器
  Timer? _highlightTimer;

  /// 定位重试次数（防止目标未构建时无限重试）
  int _scrollRetries = 0;

  /// 本帧构建到的**局部**下标区间（-1 = 本帧还没构建任何行）。
  int _builtFirst = -1;
  int _builtLast = -1;

  /// 视口在整份历史里的坐标（全局下标，帧后刷新）。
  final ValueNotifier<MessageWindowCoordinate> _coordinate =
      ValueNotifier<MessageWindowCoordinate>(MessageWindowCoordinate.unknown);

  /// 这一帧已经安排过帧后刷新（同帧去重）。
  bool _flushScheduled = false;

  /// 正在做的落点校正（null = 没有）。用户一动就丢掉，绝不和用户抢。
  MessageSeekCorrection? _seekCorrection;

  /// 列表自己的 key：从渲染树读构建区间 / 子项偏移要用它。
  final GlobalKey _listKey = GlobalKey(debugLabel: 'message-list');

  /// `_itemKeys` 的上限（超了按"还在窗口里"清一次）。
  static const int _itemKeysLimit = 2000;

  /// 当前展开的折叠组（锚点 = 展开时组首那条消息的 id）。
  final List<String> _expandedAnchorIds = <String>[];

  /// 上一次报给面板的展开组区间（**全局下标**；去重用）。
  List<MessageRange> _reportedExpandedRuns = const <MessageRange>[];

  /// 工作期间**默认展开**的底部那一组里、用户**亲手收掉**的组 key。
  ///
  /// 「工作期底部那组默认展开」是**推导态**（`_isRunExpanded`：working + 是最新一组），
  /// 不是往 `_expandedRunIds` 里写一条——否则收工时还得记着"哪条是自动加的"。
  /// 用户把这组收掉 ⇒ 记在这里压住推导，等他点开（或这一组消失）就自然失效。
  final Set<String> _tailCollapsedRunIds = <String>{};

  /// 行高度实测（消息 id → px）：拖滑块落点估算与"顶部定位"用。
  final Map<String, double> _measuredHeights = <String, double>{};

  /// 行高预测缓存：键 = 消息 id | kind | 内容指纹 | 宽度（已实测的行优先用实测）。
  final Map<String, double> _predictedRowHeights = <String, double>{};

  /// 上一帧的"回到尾部"标记（didUpdateWidget 据此跳底）。
  ///
  /// 只有 [MessageFeed.jumpStamp] 触发跳底；`resetAround`（定位重锚）不改它，
  /// 否则刚换完目标页就会被拽回最新端。
  int _lastJumpStamp = 0;

  /// 末尾哨兵已经安排过一次请求（同帧去重）。
  bool _olderRequestScheduled = false;

  MessageFeed get _feed => widget.feed;

  bool get _unitMode => _feed.unitMode;

  int get _cardCount => widget.trailingCards.length;

  /// unit 模式下展开的折叠组（键 = run 单元 id / 本地合成组的**组尾**消息 id）。
  final Set<String> _expandedRunIds = <String>{};

  /// 列表内容宽度（视觉行高度预算用，由 `LayoutBuilder` 每帧写一份）。
  double _contentWidth = 0;

  /// unit 模式的**视觉行**投影缓存（折叠组只占 1 行；展开时插入**一扇窗口**）。
  List<_VisualRow>? _visualCache;
  int _visualEpoch = 0;
  int _visualCacheEpoch = -1;

  void _invalidateVisualRows() {
    _visualEpoch++;
    _runCache.clear();
  }

  List<_VisualRow> get _visualRows {
    final List<_VisualRow>? cached = _visualCache;
    if (cached != null && _visualCacheEpoch == _visualEpoch) return cached;
    final List<_VisualRow> rows = _buildVisualRows();
    _visualCache = rows;
    _visualCacheEpoch = _visualEpoch;
    return rows;
  }

  int get _itemCount =>
      _cardCount + (_unitMode ? _visualRows.length : _feed.rows.length) + 1;

  @override
  void initState() {
    super.initState();
    _controller = _MessageScrollController();
    // 目标制滚动推进器（S4）：所有改 `pixels` 的路都经过它
    _driver = ScrollDriver(vsync: this, controller: _controller);
    _controller.onWheel = (double delta) => _driver.addTarget(delta);
    _lastJumpStamp = _feed.jumpStamp;
    // 热重启：把上一世的展开组灌回来，再登记本片的取/灌函数（谁的状态谁提供）。
    final List<String> expanded = ExpandedRunsViewState.restored;
    if (expanded.isNotEmpty) {
      _expandedAnchorIds
        ..clear()
        ..addAll(expanded.where((String id) => id.isNotEmpty));
      _expandedRunIds
        ..clear()
        ..addAll(expanded.where((String id) => id.isNotEmpty));
    }
    ExpandedRunsViewState.take = () => <String>[
          ..._expandedAnchorIds,
          for (final String id in _expandedRunIds)
            if (!_expandedAnchorIds.contains(id)) id,
        ];
    // 展开态是**行高**的输入：一变就把高度账作废（见 `_onExpandStoreChanged`）
    RowExpandStore.instance.addListener(_onExpandStoreChanged);
    // 展开组的窗口高度也是行高的输入（外观设置：「工具组展开窗口」）
    RunWindowService.instance.addListener(_onRunWindowChanged);
    _scheduleCoordinateFlush();
  }

  @override
  void didUpdateWidget(covariant _MessageListView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final bool jumped = _feed.jumpStamp != _lastJumpStamp;
    _lastJumpStamp = _feed.jumpStamp;
    if (oldWidget.working != widget.working ||
        oldWidget.revision != widget.revision) {
      _invalidateVisualRows();
      _publishExpandedRuns();
    }
    // 只有 `jumpStamp` 触发跳底：它是一次性 token（`resetTail` / 合并缓冲 /
    // `requestJumpToNewest` 各自递增一次，这里消费掉就不再残留）。
    // S5：`bottomJump` 这个"跨帧布尔"已删除——结构变化本身**不移动视口**。
    if (jumped) _scheduleJumpToBottom();
    if (oldWidget.revision != widget.revision) {
      // 窗口结构变了（补页 / 裁剪）：新子项可能在视口外，`ListView` 换 delegate
      // 不一定会重排；明确要一次，否则 `maxScrollExtent` 沿用旧值（假顶端）。
      _sliverListFromRenderTree()?.markNeedsLayout();
      _scheduleCoordinateFlush();
      _pruneItemKeys();
    }
    if (oldWidget.scrollToRevision != widget.scrollToRevision &&
        widget.scrollToMessageId != null &&
        widget.scrollToMessageId!.isNotEmpty) {
      _scrollRetries = 0;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scrollToMessage(widget.scrollToMessageId!);
      });
    }
  }

  /// 新一份窗口落地 / 缓冲合并：把视口放回最新端（`pixels = 0`）。
  ///
  /// 只做"移动视口"一件事：`following` 是位置推导量，视口落到原点后它自己就为真
  /// （以前这里还要顺手把 `_userDetached` / `feed.following` 写回，那是第二套状态机
  /// ⇒ 因素 1-01）。
  void _scheduleJumpToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_controller.hasClients) return;
      // S4：跳底也有过程（240ms 缓出），不再一帧甩到位
      _driver.setTarget(
        _controller.position.minScrollExtent,
        duration: const Duration(milliseconds: 240),
      );
    });
  }

  // ---------------------------------------------------------------------------
  // 视口坐标（帧后）
  // ---------------------------------------------------------------------------

  /// 帧后量一遍视口坐标并通知出去（滚动不重建父组件，只有这条路上能拿到新区间）。
  void _scheduleCoordinateFlush() {
    if (_flushScheduled) return;
    _flushScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _flushScheduled = false;
      _flushCoordinate();
    });
  }

  void _flushCoordinate() {
    if (!mounted) return;
    final ScrollPosition? pos =
        _controller.hasClients ? _controller.position : null;
    if (pos != null && _controller.assertPixels != null) {
      final double target = _controller.assertPixels!;
      _controller.assertPixels = null;
      if ((pos.pixels - target).abs() > 0.5) {
        _controller.jumpTo(target.clamp(pos.minScrollExtent, pos.maxScrollExtent));
      }
    }
    // **跟随的唯一来源**（S5）：每帧把"视口是不是在原点"报给模型，`following`
    // 由它和"窗口是否贴尾"两个观测量乘出来——没有第二个状态机，也没有残留意图。
    if (pos != null) {
      final bool flipped = _feed.observeViewportAtOrigin(pos.pixels <= 0.5);
      // 合并**不再只挂在翻转沿上**（2026-12-13）：缓冲可能由别的路径产生
      // （空会话装配阶段曾把整批新消息全塞进缓冲，根本没有"翻转"可等），
      // 等不到沿就永远不合并。只要此刻跟随且有积压，这一帧就把它并回来。
      final bool merged =
          _feed.following && _feed.bufferedCount > 0 && _feed.mergeBuffered() > 0;
      if (flipped || merged) {
        // 「回到底部」按钮的显隐跟着跟随状态走；合并也要重建一次
        setState(() {});
      }
    }
    final bool changed = _measureBuiltHeights();
    if (changed && mounted) {
      // 实测高度变化 ⇒ 补白预算要按新值重算一次（收敛后不再触发）
      setState(() {});
    }
    if (_feed.isEmpty) {
      _builtFirst = -1;
      _builtLast = -1;
      return;
    }
    final ({MessageRange range, int rendered})? visible =
        _visibleLocalRangeFromRenderTree();
    final MessageRange? authoritative =
        visible?.range ?? _builtLocalRangeFromRenderTree();
    final int firstLocal;
    final int lastLocal;
    if (authoritative != null) {
      firstLocal = authoritative.from;
      lastLocal = authoritative.to - 1;
    } else {
      firstLocal = _builtFirst;
      lastLocal = _builtLast;
    }
    _builtFirst = -1;
    _builtLast = -1;
    if (firstLocal < 0 || lastLocal < firstLocal) return;
    final int dir = pos != null && pos.userScrollDirection == ScrollDirection.reverse
        ? 1
        : (pos != null && pos.userScrollDirection == ScrollDirection.forward
            ? -1
            : 0);
    if (_unitMode) {
      final List<_VisualRow> rows = _visualRows;
      if (rows.isEmpty) return;
      final int newestVisual = firstLocal.clamp(0, rows.length - 1);
      final int oldestVisual = lastLocal.clamp(0, rows.length - 1);
      _feed.setVisibleFirstLocal(_feedLocalOfVisual(newestVisual));
      final int first = rows[oldestVisual].globalIndex;
      // 并了实时尾段的那一行覆盖多个全局下标：右端取它自己的 `lastGlobalIndex`
      final int last = rows[newestVisual].lastGlobalIndex;
      final int total = math.max(_feed.total, last + 1);
      final MessageWindowCoordinate next = MessageWindowCoordinate(
        first: first,
        last: last,
        total: total,
        scrollDirection: dir,
        rendered: visible?.rendered,
      );
      if (next != _coordinate.value) {
        _coordinate.value = next;
        widget.onWindowChanged?.call(first, last, visible?.rendered ?? 0);
      }
      _considerPrefetchOlderUnit(oldestVisual, pos?.viewportDimension ?? 0);
      _pumpSeekCorrection();
      return;
    }
    _feed.setVisibleFirstLocal(firstLocal);
    // **全局下标按升序上报**（first = 最旧可见，last = 最新可见）：
    // 滑块的几何、裁剪的"视口外多留"都按这个口径读。
    final int newestGlobal = _feed.globalOfLocal(firstLocal);
    final int oldestGlobal = _feed.globalOfLocal(
      lastLocal.clamp(0, _feed.rows.length - 1),
    );
    final int first = oldestGlobal;
    final int last = newestGlobal;
    final int total = math.max(_feed.total, last + 1);
    final MessageWindowCoordinate next = MessageWindowCoordinate(
      first: first,
      last: last,
      total: total,
      scrollDirection: dir,
      rendered: visible?.rendered,
    );
    if (next != _coordinate.value) {
      _coordinate.value = next;
      widget.onWindowChanged?.call(first, last, visible?.rendered ?? 0);
    }
    // 按像素判一次预取（S6 / D3-A：可滚余量 < 1.5 屏就补下一页）
    _considerPrefetchOlder(
      lastLocal,
      pos?.viewportDimension ?? 0,
    );
    _pumpSeekCorrection();
  }

  /// unit 模式：视觉下标 → 对应的 feed 局部下标（组员/控制条映射到其单元行）。
  int _feedLocalOfVisual(int visual) {
    final List<_VisualRow> rows = _visualRows;
    if (rows.isEmpty) return -1;
    final int v = visual.clamp(0, rows.length - 1);
    final int local = rows[v].local;
    if (local >= 0 && local < _feed.rows.length) return local;
    // 组员行：用控制条所在单元的下标（滚轮冻结以单元为粒度足够）
    for (int i = v; i >= 0; i--) {
      if (rows[i].local >= 0) return rows[i].local;
    }
    return 0;
  }

  /// 真正**显示在视口里**的行（局部下标）：不含缓存区、不含零高度行。
  ({MessageRange range, int rendered})? _visibleLocalRangeFromRenderTree() {
    final RenderSliverList? target = _sliverListFromRenderTree();
    if (target == null || !target.attached) return null;
    final double top = target.constraints.scrollOffset;
    final double bottom = top + target.constraints.remainingPaintExtent;
    int? first;
    int? last;
    int rendered = 0;
    RenderBox? item = target.firstChild;
    while (item != null) {
      final double? at = target.childScrollOffset(item);
      final ParentData? data = item.parentData;
      if (at != null &&
          data is SliverMultiBoxAdaptorParentData &&
          data.index != null) {
        final double extent = item.size.height;
        if (extent > 0.5 && at < bottom - 0.01 && at + extent > top + 0.01) {
          first ??= data.index!;
          last = data.index!;
          rendered++;
        }
      }
      item = target.childAfter(item);
    }
    if (first == null || last == null) return null;
    if (_modelRowCount == 0) return null;
    return (
      range: MessageRange(
        (first - _cardCount).clamp(0, _modelRowCount - 1),
        ((last - _cardCount) + 1).clamp(1, _modelRowCount),
      ),
      rendered: rendered,
    );
  }

  /// 当前子项模型的条数（raw = 显示行；unit = 视觉行）。
  int get _modelRowCount =>
      _unitMode ? _visualRows.length : _feed.rows.length;

  /// SliverList 实际持有的子项区间（兜底口径）。
  MessageRange? _builtLocalRangeFromRenderTree() {
    final RenderSliverList? target = _sliverListFromRenderTree();
    if (target == null) return null;
    int? first;
    int? last;
    RenderBox? item = target.firstChild;
    while (item != null) {
      if (target.childScrollOffset(item) != null) {
        final ParentData? data = item.parentData;
        if (data is SliverMultiBoxAdaptorParentData) {
          final int? index = data.index;
          if (index != null) {
            first ??= index;
            last = index;
          }
        }
      }
      item = target.childAfter(item);
    }
    if (first == null || last == null) return null;
    if (_modelRowCount == 0) return null;
    return MessageRange(
      (first - _cardCount).clamp(0, _modelRowCount - 1),
      ((last - _cardCount) + 1).clamp(1, _modelRowCount),
    );
  }

  /// 列表内部那个 [RenderSliverList]（null = 还没布局）。
  RenderSliverList? _sliverListFromRenderTree() {
    final BuildContext? context = _listKey.currentContext;
    if (context == null) return null;
    final RenderObject? root = context.findRenderObject();
    if (root == null) return null;
    RenderSliverList? list;
    void find(RenderObject node) {
      if (list != null) return;
      if (node is RenderSliverList) {
        list = node;
        return;
      }
      node.visitChildren(find);
    }

    if (root is RenderSliverList) {
      list = root;
    } else {
      root.visitChildren(find);
    }
    return list;
  }

  /// 某个子项的滚动偏移（内容坐标；null = 这一趟没构建 / 没布局）。
  ///
  /// **不要读 `.size`**：布局期间只有声明了 `parentUsesSize` 的父对象能读。
  double? _childOffset(int renderIndex) {
    final RenderSliverList? list = _sliverListFromRenderTree();
    if (list == null) return null;
    RenderBox? item = list.firstChild;
    while (item != null) {
      final double? at = list.childScrollOffset(item);
      final ParentData? data = item.parentData;
      if (at != null &&
          data is SliverMultiBoxAdaptorParentData &&
          data.index == renderIndex) {
        return at;
      }
      item = list.childAfter(item);
    }
    return null;
  }

  /// 「内容不够一屏」时的底部补白：**布局期一次算定**（SCROLL-FIX S3）。
  ///
  /// 反向列表的宿命是内容贴底——会话里只有一两条消息时，那一条会蹲在对话页最下面。
  /// 这里按"视口高 − 内容高"补一段空白，让第一条消息钉在顶部、往后向下长。
  ///
  /// 内容高来自**行高标尺**（[RowMetrics]，已测行优先）：标尺与渲染同源
  /// （`test/message_metrics_test.dart` 逐类行校准到 ≤1px），所以这一帧就能定，
  /// 不会出现"先清 0 再重算"的两帧回弹（因素 1-14）。
  double _bottomFillFor(BoxConstraints constraints) {
    if (_feed.isEmpty || constraints.maxHeight <= 0) return 0;
    final double content = _predictContentHeight(
      constraints.maxWidth - _listPadding.horizontal,
    );
    if (content <= 0) return 0;
    final double fill =
        constraints.maxHeight - content - _sentinelHeight() -
        _listPadding.vertical;
    return fill < 0.5 ? 0 : fill;
  }

  /// 列表末尾那条哨兵（"上滑加载更早的消息"）的高度：它也是一个 item。
  double _sentinelHeight() {
    if (_feed.hasGap) return 40;
    if (_feed.hasOlder) return 40;
    if (widget.loadingOlder) return 40;
    return 8;
  }

  /// 视口**更旧侧**（局部下标比 [lastVisibleLocal] 更大那一段）还剩多少像素可滚。
  ///
  /// 从最旧端**反向**累加，够 [cap] 就停 ⇒ 常见情形只走十几行（不是每次扫全窗）。
  /// 折叠组与 [_predictContentHeight] 同一套口径（收起 = 组尾那一格控制条，
  /// 组员零高度），两处改动要同步。
  double _predictOlderRemainder(int lastVisibleLocal, double width, double cap) {
    if (width <= 0 || cap <= 0) return 0;
    if (_unitMode) return _predictOlderRemainderVisual(lastVisibleLocal, width, cap);
    final MdStyles styles = MdStyles.of(
      context,
      fontSize: 14,
      height: 1.55,
      weight: FontWeight.w500,
    );
    double sum = 0;
    int i = _feed.rows.length - 1;
    while (i > lastVisibleLocal && sum < cap) {
      if (_groupableAt(i)) {
        // 反向扫时先碰到的是**组尾**（时间上最旧那条）——控制条就挂在它上面
        int head = i;
        while (_groupableAt(head - 1)) {
          head--;
        }
        if (_isRunExpandedRaw(head, i)) {
          for (int j = i; j > lastVisibleLocal; j--) {
            final ChatMessage? m = _feed.rows[j].message;
            if (m == null) continue;
            sum += _predictedRowHeight(j, width, styles) +
                RowMetrics.gapOf(RowMetrics.kindOf(m));
            if (sum >= cap) break;
          }
        }
        sum += RowMetrics.timelineRowHeight() +
            RowMetrics.gapOf(RowKind.collapseRun);
        i = head - 1;
        continue;
      }
      final ChatMessage? m = _feed.rows[i].message;
      if (m == null) {
        i--;
        continue;
      }
      sum += _predictedRowHeight(i, width, styles) +
          RowMetrics.gapOf(RowMetrics.kindOf(m));
      i--;
    }
    return sum;
  }

  /// unit 模式的更旧侧余量：从最旧视觉行反向累加。
  double _predictOlderRemainderVisual(
    int lastVisibleVisual,
    double width,
    double cap,
  ) {
    final MdStyles styles = MdStyles.of(
      context,
      fontSize: 14,
      height: 1.55,
      weight: FontWeight.w500,
    );
    final List<_VisualRow> rows = _visualRows;
    double sum = 0;
    int i = rows.length - 1;
    while (i > lastVisibleVisual && i >= 0 && sum < cap) {
      final _VisualRow v = rows[i];
      final ChatMessage? m = v.message;
      if (m == null) {
        sum += _heightOfNonMessageVisual(v, width);
      } else {
        sum += _predictedHeightOf(m, width, styles) +
            RowMetrics.gapOf(RowMetrics.kindOf(m));
      }
      i--;
    }
    return sum;
  }

  /// unit 模式的预取判据：与 raw 同源，只是换视觉下标。
  void _considerPrefetchOlderUnit(int oldestVisual, double viewport) {
    final VoidCallback? request = widget.onNeedOlder;
    if (request == null) return;
    if (!_feed.hasOlder || widget.loadingOlder || _feed.hasGap) return;
    if (viewport <= 0) return;
    final RenderSliverList? list = _sliverListFromRenderTree();
    if (list == null || !list.attached) return;
    final double cap = viewport * kOlderPrefetchScreens;
    final double remaining = _predictOlderRemainderVisual(
      oldestVisual,
      list.constraints.crossAxisExtent,
      cap,
    );
    if (remaining >= cap) return;
    request();
  }

  /// 帧后判一次"该不该预取更旧的一页"（像素口径，S6 / D3-A）。
  ///
  /// 只在**真的快滚不动**时请求：更旧侧剩下的可滚高度不足 [kOlderPrefetchScreens] 屏。
  /// 请求走面板的 `_loadOlder`（它自带 `_loadingOlder` 防重入 + 失败退避）。
  void _considerPrefetchOlder(int lastVisibleLocal, double viewport) {
    final VoidCallback? request = widget.onNeedOlder;
    if (request == null) return;
    if (!_feed.hasOlder || widget.loadingOlder || _feed.hasGap) return;
    if (viewport <= 0) return;
    final RenderSliverList? list = _sliverListFromRenderTree();
    if (list == null || !list.attached) return;
    final double cap = viewport * kOlderPrefetchScreens;
    final double remaining = _predictOlderRemainder(
      lastVisibleLocal,
      list.constraints.crossAxisExtent,
      cap,
    );
    if (remaining >= cap) return;
    request();
  }

  /// 窗口内所有行的高度总和（**线性一遍**，折叠组按段处理）。
  /// 每行的取值优先级：**实测**（[_measuredHeights]，渲染过的行）> **标尺预测**
  /// （缓存键含内容指纹与宽度，见 [_predictedRowHeight]）。短内容场景里所有行都已构建，
  /// 于是全部走实测 ⇒ 补白是精确的。
  double _predictContentHeight(double width) {
    if (width <= 0) return 0;
    if (_unitMode) return _predictVisualContentHeight(width);
    final MdStyles styles = MdStyles.of(
      context,
      fontSize: 14,
      height: 1.55,
      weight: FontWeight.w500,
    );
    double sum = 0;
    int local = 0;
    final int count = _feed.rows.length;
    while (local < count) {
      if (_groupableAt(local)) {
        int head = local;
        while (_groupableAt(head - 1)) {
          head--;
        }
        int tail = local;
        while (_groupableAt(tail + 1)) {
          tail++;
        }
        if (_isRunExpandedRaw(head, tail)) {
          for (int i = head; i <= tail; i++) {
            final ChatMessage? m = _feed.rows[i].message;
            sum += _predictedRowHeight(i, width, styles) +
                (m == null
                    ? RowMetrics.gapOf(RowKind.collapseRun)
                    : RowMetrics.gapOf(RowMetrics.kindOf(m)));
          }
        }
        // 控制条挂在组尾（与 `_buildItem` 一致）：收起 / 展开都占一行
        sum += RowMetrics.timelineRowHeight() +
            RowMetrics.gapOf(RowKind.collapseRun);
        local = tail + 1;
        continue;
      }
      final ChatMessage? message = _feed.rows[local].message;
      if (message == null) {
        local++;
        continue;
      }
      sum += _predictedRowHeight(local, width, styles) +
          RowMetrics.gapOf(RowMetrics.kindOf(message));
      // 用户消息底部那条"身份条"（整轮回复的起始标记）也算进内容高——
      // 但**只在没实测过时**补：身份条属于这一行的 `Column`，实测高度里已经包含它，
      // 再补一次会重复计 26px（补白因此偏小 ⇒ 内容整体下移）。
      if (message.isUser && _measuredHeights[message.id] == null) {
        final ChatMessage? next = _nextVisible(local);
        if (next != null && !next.isUser) sum += RowStyle.turnHeaderHeight;
      }
      local++;
    }
    return sum;
  }

  /// unit 模式的内容高：直接按视觉行累加（折叠组/展开组员都是一行）。
  double _predictVisualContentHeight(double width) {
    final MdStyles styles = MdStyles.of(
      context,
      fontSize: 14,
      height: 1.55,
      weight: FontWeight.w500,
    );
    final List<_VisualRow> rows = _visualRows;
    double sum = 0;
    for (int i = 0; i < rows.length; i++) {
      final _VisualRow v = rows[i];
      final ChatMessage? message = v.message;
      if (message == null) {
        sum += _heightOfNonMessageVisual(v, width);
        continue;
      }
      sum += _predictedHeightOf(message, width, styles) +
          RowMetrics.gapOf(RowMetrics.kindOf(message));
      if (message.isUser && _measuredHeights[message.id] == null) {
        final ChatMessage? next = _nextVisualMessage(i);
        if (next != null && !next.isUser) sum += RowStyle.turnHeaderHeight;
      }
    }
    return sum;
  }

  /// 视觉行里"非消息"那一行的高度（控制条 / 展开组的组员窗口）。
  double _heightOfNonMessageVisual(_VisualRow v, double width) {
    if (v.isControl) {
      return RowMetrics.timelineRowHeight() +
          RowMetrics.gapOf(RowKind.collapseRun);
    }
    if (v.isWindow) return _memberWindowHeight(v.run, width: width);
    return _visualStatusHeight;
  }

  /// 展开组组员窗口的高度：**内容高夹到设置值**（[RunWindowService.instance]）。
  ///
  /// 口径（用户 2026-12-06：「查看改成滑动窗口（固定高度，高度可在设置页外观中
  /// 配置）」）：
  /// - 组员总高 ≤ 设置值 ⇒ 窗口缩到内容高（几行的小组不留一块空白）；
  /// - 组员总高 > 设置值 ⇒ 窗口停在设置值，组员在窗口内滚。
  ///
  /// 组员还没到货时按**条数 × 单行估计**先占一块（[RunSummary.messageCount]），
  /// 到货后换成标尺逐行算 —— 与正文其它行的"实测优先、预测兜底"同一套口径，
  /// 不会先撑出 400px 再缩回去。
  double _memberWindowHeight(RunSummary? run, {double? width}) {
    final double cap = RunWindowService.instance.height;
    if (run == null) return cap;
    final double contentWidth = width ?? _contentWidth;
    if (contentWidth <= 0) return cap;
    final MdStyles styles = MdStyles.of(
      context,
      fontSize: 14,
      height: 1.55,
      weight: FontWeight.w500,
    );
    double sum = 0;
    if (run.members.isEmpty && run.liveTail.isEmpty) {
      sum = math.max(1, run.messageCount) * _memberRowHeight();
    } else {
      for (final ChatMessage m in run.allMembers) {
        if (_hiddenMessage(m)) continue;
        sum += _predictedHeightOf(m, contentWidth, styles) + RowStyle.gapMember;
      }
      // 服务端那一截还没到货、实时尾段已到：按条数补上还没到货的那部分估计
      if (run.members.isEmpty && run.messageCount > 0) {
        sum = math.max(1, run.messageCount) * _memberRowHeight() + sum;
      }
      // 窗口最上面那行状态（加载中 / 失败可重试 / 还有更早的）也算进去——它真的占一行
      if (run.membersHasMore || run.membersLoading || run.membersError.isNotEmpty) {
        sum += _visualStatusHeight;
      }
    }
    return math.min(cap, math.max(_visualStatusHeight, sum));
  }

  /// 这条消息在不在显示侧（主栏现在没有隐藏行，仍按不变量 19⑪ 的口径跳过）。
  bool _hiddenMessage(ChatMessage message) {
    final bool Function(ChatMessage message)? visible = widget.visible;
    return visible != null && !visible(message);
  }

  /// 视觉行里更旧方向（下标更大）最近的一条消息（身份条判定用）。
  ChatMessage? _nextVisualMessage(int visual) {
    final List<_VisualRow> rows = _visualRows;
    for (int i = visual + 1; i < rows.length; i++) {
      final ChatMessage? m = rows[i].message;
      if (m != null) return m;
    }
    return null;
  }

  /// 一行的预测高度（不含行间留白）：实测优先，其次标尺（带缓存）。
  ///
  /// **缓存键必须把"影响行高的一切"都算进去**（S7 / 用户 2026-11-28「滚到某处就
  /// 差一点点上不去」的根因）：`RowMetrics.rowHeight` 依赖展开态、字号缩放与宽度，
  /// 少一个键就会在**未构建行**（只能靠账本估）上返回陈旧的小值 ⇒ 整窗高度被低估
  /// ⇒ `maxScrollExtent` 偏小 ⇒ 滚到那一带就上不去（且位置固定、跨包不变）。
  double _predictedRowHeight(int local, double width, MdStyles styles) {
    final ChatMessage? message = _feed.at(local);
    if (message == null) {
      return RowMetrics.timelineRowHeight() + RowMetrics.gapOf(RowKind.collapseRun);
    }
    return _predictedHeightOf(message, width, styles);
  }

  /// 一条消息的预测高度（不含行间留白）：实测优先，其次标尺（带缓存）。
  double _predictedHeightOf(
    ChatMessage message,
    double width,
    MdStyles styles,
  ) {
    final double? measured = _measuredHeights[message.id];
    if (measured != null && measured > 0.5) {
      return measured - RowMetrics.gapOf(RowMetrics.kindOf(message));
    }
    final RowKind kind = RowMetrics.kindOf(message);
    final bool expanded = RowExpandStore.instance.isExpanded(
      message.id,
      fallback: kind == RowKind.ask && !message.answered,
    );
    final int textScale = (MediaQuery.textScalerOf(context).scale(1) * 100).round();
    final String key =
        '${message.id}|${message.kind}|${message.content.hashCode}|'
        '${message.answered}|${message.toolRunning}|${width.round()}|'
        // 工具行的形态（单行 / 编辑写入的两行块）由工具名与参数决定：
        // 参数或 preview 后到一步就要换一份行高，键里必须带上，否则会拿旧值
        '${message.toolName}|${message.toolArguments?.length ?? -1}|'
        '${message.preview.length}|'
        '${expanded ? 1 : 0}|$textScale';
    final double? hit = _predictedRowHeights[key];
    if (hit != null) return hit;
    final double height = RowMetrics.rowHeight(
      message: message,
      kind: kind,
      width: width,
      styles: styles,
      expanded: expanded,
    );
    if (_predictedRowHeights.length > 4000) _predictedRowHeights.clear();
    _predictedRowHeights[key] = height;
    return height;
  }

  /// 展开态一变，两本高度账都作废，并要求**重排一次**（S7）。
  ///
  /// 两件事缺一不可：
  /// 1. 清账：只清 `_predictedRowHeights` 不够——某行**收起时**被实测过的话，
  ///    `_measuredHeights` 里那份小值会一直压住标尺；
  /// 2. **重排**：滚动的"可滚范围"（`maxScrollExtent`）是**布局期**由
  ///    `estimateMaxScrollOffset` 算出来的，而重建 widget 并不会重排 ⇒ 展开一行后
  ///    可滚范围还是旧的小值，用户滚到那一带就"差一点点上不去"（用户 2026-11-28）。
  void _onExpandStoreChanged() {
    _predictedRowHeights.clear();
    _measuredHeights.clear();
    if (mounted) setState(() {});
    // **要标到 sliver 上**：标外层 box 只会让它自己重排，viewport/sliver 的约束没变
    // 就不会重跑 `estimateMaxScrollOffset`（可滚范围仍是旧值）。
    _sliverListFromRenderTree()?.markNeedsLayout();
    _scheduleCoordinateFlush();
  }

  /// 外观设置里的「展开组窗口高度」变了（滑杆每一格都会走到这里）。
  ///
  /// 只有窗口这一行的实测值需要作废（消息行的高度跟它无关，不白扔一遍账），
  /// 但**必须重排**：`maxScrollExtent` 是布局期算的，只重建 widget 不够。
  void _onRunWindowChanged() {
    _measuredHeights.removeWhere(
      (String key, double _) => key.startsWith('window:'),
    );
    _invalidateVisualRows();
    if (mounted) setState(() {});
    _sliverListFromRenderTree()?.markNeedsLayout();
    _scheduleCoordinateFlush();
  }


  /// 帧后量已构建行的高度（供落点估算）。
  bool _measureBuiltHeights() {
    if (_unitMode) return _measureBuiltVisualHeights();
    final RenderSliverList? list = _sliverListFromRenderTree();
    if (list == null || !list.attached) return false;
    bool changed = false;
    RenderBox? item = list.firstChild;
    while (item != null) {
      final double? at = list.childScrollOffset(item);
      final ParentData? data = item.parentData;
      if (at != null && data is SliverMultiBoxAdaptorParentData) {
        final int? index = data.index;
        if (index != null) {
          final int local = index - _cardCount;
          final ChatMessage? message = _feed.at(local);
          if (message != null && message.id.isNotEmpty) {
            final double? old = _measuredHeights[message.id];
            if (old == null || (old - item.size.height).abs() > 0.5) {
              changed = true;
            }
            _measuredHeights[message.id] = item.size.height;
          }
        }
      }
      item = list.childAfter(item);
    }
    return changed;
  }

  /// 视觉行在高度账本里的键：消息用 id；控制条 / 组员窗口用 run id 前缀
  /// （两行都在同一组里，键不能互相覆盖）。
  static String _visualKeyOf(_VisualRow v) {
    if (v.message != null) return v.message!.id;
    final String runId = v.run?.runId ?? '';
    if (v.isControl) return 'run:$runId';
    if (v.isWindow) return 'window:$runId';
    return '';
  }

  /// unit 模式：按**视觉行**记高度（控制条用 run id 作键）。
  bool _measureBuiltVisualHeights() {
    final RenderSliverList? list = _sliverListFromRenderTree();
    if (list == null || !list.attached) return false;
    final List<_VisualRow> rows = _visualRows;
    bool changed = false;
    RenderBox? item = list.firstChild;
    while (item != null) {
      final double? at = list.childScrollOffset(item);
      final ParentData? data = item.parentData;
      if (at != null && data is SliverMultiBoxAdaptorParentData) {
        final int? index = data.index;
        if (index != null) {
          final int visual = index - _cardCount;
          if (visual >= 0 && visual < rows.length) {
            final _VisualRow v = rows[visual];
            final String key = _visualKeyOf(v);
            if (key.isNotEmpty) {
              final double? old = _measuredHeights[key];
              if (old == null || (old - item.size.height).abs() > 0.5) {
                changed = true;
              }
              _measuredHeights[key] = item.size.height;
            }
          }
        }
      }
      item = list.childAfter(item);
    }
    return changed;
  }

  double _averageHeight() {
    if (_measuredHeights.isEmpty) return 80;
    double sum = 0;
    int count = 0;
    for (final double h in _measuredHeights.values) {
      if (h <= 0) continue;
      sum += h;
      count++;
    }
    return count == 0 ? 80 : sum / count;
  }

  double _heightOfLocal(int local, double average) {
    final ChatMessage? message = _feed.at(local);
    if (message == null) return average;
    final double? measured = _measuredHeights[message.id];
    return measured != null && measured > 0 ? measured : average;
  }

  /// 让某个局部下标**顶边对齐视口顶**所需的像素。
  double _pixelsForTopOf(int local, double viewport) {
    // unit 模式没有"原始行"这套账：一律走视觉行（Task 5.2）。
    if (_unitMode) return _pixelsForVisualTop(local, viewport);
    final double avg = _averageHeight();
    double sum = 0;
    for (int i = 0; i <= local && i < _feed.rows.length; i++) {
      sum += _heightOfLocal(i, avg);
    }
    return math.max(0, sum - viewport);
  }

  /// unit 模式：一个视觉行的高度（实测优先，其次标尺/均值）。
  double _heightOfVisual(int visual, double average) {
    final List<_VisualRow> rows = _visualRows;
    if (visual < 0 || visual >= rows.length) return average;
    final _VisualRow v = rows[visual];
    final String key = _visualKeyOf(v);
    final double? measured = key.isEmpty ? null : _measuredHeights[key];
    if (measured != null && measured > 0) return measured;
    if (v.message == null) return _heightOfNonMessageVisual(v, _contentWidth);
    return average;
  }

  /// 让某个**视觉下标**顶边对齐视口顶所需的像素。
  double _pixelsForVisualTop(int visual, double viewport) {
    final double avg = _averageHeight();
    final List<_VisualRow> rows = _visualRows;
    double sum = 0;
    for (int i = 0; i <= visual && i < rows.length; i++) {
      sum += _heightOfVisual(i, avg);
    }
    return math.max(0, sum - viewport);
  }

  // ---------------------------------------------------------------------------
  // 滚动模式
  // ---------------------------------------------------------------------------

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification is ScrollMetricsNotification) {
      _scheduleCoordinateFlush();
      return false;
    }
    // **推进器自己在跑**（跳底 / 定位 / 滚轮追赶）时，这段位移不是用户上滚：
    // 以前这里会把动画中的位移判成"用户脱离跟随"，于是"回到底部"的动画走到一半
    // 就被自己的判定掐断（真机症状：点回到底部停在约 1/5 处）。
    if (_driver.isRunning) {
      _scheduleCoordinateFlush();
      return false;
    }
    // 用户真拖动：推进器立刻认输，绝不和用户抢。
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _driver.stop();
    }
    if (notification is! ScrollUpdateNotification) return false;
    _scheduleCoordinateFlush();
    // 用户一动就把落点校正丢掉（绝不和用户抢）；跟随状态不在这里写——
    // S5：由 [_flushCoordinate] 按位置推导（`_programmaticJump` 已删除）。
    _cancelSeekCorrection();
    return false;
  }

  /// 我们自己发起的跳转（滑块 / 定位 / 重锚）：一次到位，不留任何标记。
  ///
  /// 以前要置 `_programmaticJump` 让滚动通知别把这次位移当成"用户上滚"——
  /// 跟随改成位置推导之后不需要了：跳到原点就是跟随，跳到中段就是阅读态。
  void _jumpTo(double pixels) {
    if (!_controller.hasClients) return;
    _driver.jumpTo(pixels);
  }

  // ---------------------------------------------------------------------------
  // 折叠
  // ---------------------------------------------------------------------------

  /// 这一行**原本**能不能进折叠组（已完成工具 / 思考段）——不看豁免、**也不看可见性**。
  ///
  /// 算 run 边界必须用它：用带豁免的版本会把"被豁免的整段"当成若干独立行，
  /// 于是出现"半截 run"，插入一行就换一次边界（因素 1-03 的根）。
  /// 可见性同理**不参与**：不可见的行对组是透明的（见 [visible]），算进来的话
  /// 每两条可见行之间都会断一次组（2026-11-29 现场：一屏十几根 `×1`）。
  bool _groupableRaw(int local) {
    final ChatMessage? m = _feed.at(local);
    if (m == null) return false;
    if (m.isStreaming) return false;
    if (m.kind == 'thinking') return true;
    if (m.kind == 'tool') return !m.toolRunning;
    return false;
  }

  /// 这一行是不是**被过滤掉**（渲染零高度；对折叠组透明）。
  bool _hidden(int local) {
    final bool Function(ChatMessage message)? visible = widget.visible;
    if (visible == null) return false;
    final ChatMessage? m = _feed.at(local);
    return m == null || !visible(m);
  }

  /// 这条行能不能进折叠组：可折叠即可。
  ///
  /// **没有"工作期底部豁免"这一层了**（用户 2026-12-06：「最底下的默认展开，移除
  /// 底部工具调用的折叠豁免」）：底部那几张工具卡不再单独摊在流里，而是照常折进组，
  /// 由「工作期底部那组**默认展开**」把最新的一组摊开（见 [_isRunExpanded]）。
  /// 豁免那层原本是为了防抖（折叠/展开当时没有锚点事务），现在折叠走锚点 +
  /// 窗口高度固定，抖动已经由结构解决，不需要第二套规则。
  bool _groupableAt(int local) => _groupableRaw(local);

  _RunInfo? _runAt(int local) {
    if (_runCache.containsKey(local)) return _runCache[local];
    final _RunInfo? info = _computeRunAt(local);
    _runCache[local] = info;
    return info;
  }

  /// run 结构缓存（S7 / 因素 1-05、1-07）：`_runAt` 每次 build 都要前后扫整段，
  /// 而一帧里同一段会被问很多次（渲染 + 补白标尺 + 展开区间）。结构变了就整片作废
  /// （[didUpdateWidget] 的 revision / working 变化、[_toggleRun]、豁免重算）。
  final Map<int, _RunInfo?> _runCache = <int, _RunInfo?>{};

  _RunInfo? _computeRunAt(int local) {
    final ({int head, int tail})? span = _runSpanAt(local);
    if (span == null) return null;
    final int head = span.head;
    final int tail = span.tail;
    int toolCount = 0;
    int thinkingCount = 0;
    final Map<String, int> toolCountsByLabel = <String, int>{};
    for (int i = head; i <= tail; i++) {
      // 隐藏行对组**透明**：不计数（展开时也看不见它们）
      if (_hidden(i)) continue;
      final ChatMessage? m = _feed.rows[i].message;
      if (m == null) continue;
      if (m.kind == 'thinking') {
        thinkingCount++;
        continue;
      }
      toolCount++;
      final String label = toolLabel(m.toolName ?? '');
      toolCountsByLabel[label] = (toolCountsByLabel[label] ?? 0) + 1;
    }
    return _RunInfo(
      head: head,
      tail: tail,
      runId: _feed.rows[head].message?.id ?? '',
      collapsed: !_isRunExpandedRaw(head, tail),
      toolCount: toolCount,
      thinkingCount: thinkingCount,
      toolCountsByLabel: toolCountsByLabel,
    );
  }

  /// raw 模式（队友窗口 / 单元端点不可用时的回退）里，`head` 这一组是不是"最底下
  /// 那组"：往**更新**方向扫，只要还有别的可折叠行就说明它上面还有组。
  ///
  /// 隐藏行透明（与 [_runSpanAt] 同一口径）。
  bool _isNewestGroupHead(int head) {
    for (int i = head - 1; i >= 0; i--) {
      if (_hidden(i)) continue;
      if (_groupableAt(i)) return false;
    }
    return true;
  }

  /// raw 模式的展开态：显式点开 ∪「工作期底部那组默认展开」（与 unit 模式
  /// [_isRunExpanded] 同一套语义，只是 raw 的组身份是组首消息 id）。
  bool _isRunExpandedRaw(int head, int tail) {
    if (_isExpandedRun(head, tail)) return true;
    if (!widget.working) return false;
    final String id = _feed.rows[head].message?.id ?? '';
    if (id.isEmpty || !_isNewestGroupHead(head)) return false;
    return !_tailCollapsedRunIds.contains(id);
  }

  /// unit 模式的视觉投影：**视觉下标 0 = 最新**，折叠组只占 1 行。
  ///
  /// 展开的 run = **两行**：组员窗口（视觉上排在控制条**下面**）+ 控制条（钉在组的
  /// 顶上、向上零位移）。组员不再逐条摊进外层反向列表——它们住在一块固定高度的
  /// 窗口里自己滚（用户 2026-12-06：「查看改成滑动窗口（固定高度，高度可在设置页
  /// 外观中配置）」「不用这个展开更多的按钮了」）。于是展开/收起只改**一行的有无**，
  /// 组里有多少条组员都不影响外层的高度账。
  List<_VisualRow> _buildVisualRows() {
    if (!_unitMode) return const <_VisualRow>[];
    final List<_VisualRow> out = <_VisualRow>[];
    final List<FeedRow> rows = _feed.rows;

    // **实时尾段并组**（2026-12-15）：服务端快照之后由实时帧到达的连续工具/思考行
    // 仍是一条条 message 单元，但它们紧邻某个服务端 run 单元时，应该并进**那一个**
    // 组（同一根控制条、同一扇组员窗口），而不是另开一根紧挨着的折叠条。
    // 现场症状：中栏并排出现「运行命令×24 · 思考×12」与「运行命令×4 · 思考×2」
    // 两根条，切一次会话（重拉 `/units`，服务端把整段重合成一个 run）才消失。
    //
    // 计划算在投影之前：`absorbed` 里的实时行**不**单独出控制条，它们的消息挂到
    // 相邻 run 的 [RunSummary.liveTail]（不碰 `members`——那套分页状态只描述服务端
    // 那一截，offset 仍按 `members.length` 算）。
    final Map<int, List<ChatMessage>> liveInto = <int, List<ChatMessage>>{};
    final Set<int> absorbed = <int>{};
    for (int i = 0; i < rows.length; i++) {
      if (rows[i].run == null) continue;
      // 更新侧（下标更小）紧邻的可折叠实时行：一路扫到第一个非可折叠行为止。
      final List<int> taken = <int>[];
      for (int j = i - 1; j >= 0; j--) {
        if (_hidden(j)) continue; // 隐藏行对组透明（与 `_runSpanAt` 同口径）
        if (!_groupableAt(j)) break;
        taken.add(j);
      }
      if (taken.isEmpty) continue;
      if (taken.any(absorbed.contains)) continue; // 已被另一个 run 认领
      // `taken` 按「下标 → 本次扫到的」收集 = 下标递减：在 newest-first 的 `rows` 里
      // 它就是**最旧在前**（组员口径同 [RunSummary.members]），不要再反转。
      final List<ChatMessage> live = <ChatMessage>[];
      for (final int j in taken) {
        final ChatMessage? m = _feed.at(j);
        if (m != null) live.add(m);
      }
      liveInto[i] = live;
      absorbed.addAll(taken);
    }

    // 「最底下那组」= 视觉序里遇到的**第一个**组（视觉下标 0 = 最新）。
    // 它默认展开（见 [_isRunExpanded]）；跑着的工具还在流里时它也是"最新一组"。
    bool seenGroup = false;
    for (int i = 0; i < rows.length; i++) {
      final FeedRow row = rows[i];
      final RunSummary? run = row.run;
      if (run != null) {
        // 实时尾段装进本组（每次投影重算：确定性，且不残留上一帧的成员）。
        final List<ChatMessage> live =
            liveInto[i] ?? const <ChatMessage>[];
        run.liveTail
          ..clear()
          ..addAll(live);
        // 并进来的实时行原先各占一个全局下标（下标更大的那串），控制条把它们
        // 一起覆盖住，滑块 / 展开区间 / 裁剪才与真实单元数对得上。
        final int spanEnd =
            live.isEmpty ? row.globalIndex : row.globalIndex + live.length;
        final bool newest = !seenGroup;
        seenGroup = true;
        final bool expanded = _isRunExpanded(run, newest: newest);
        if (expanded) {
          out.add(_VisualRow.window(
            run: run,
            globalIndex: row.globalIndex,
            globalSpanEnd: spanEnd,
            newest: newest,
          ));
        }
        out.add(_VisualRow.control(
          run: run,
          globalIndex: row.globalIndex,
          globalSpanEnd: spanEnd,
          expanded: expanded,
          local: i,
          newest: newest,
        ));
        continue;
      }
      final ChatMessage? message = row.message;
      if (message == null) continue;
      if (_hidden(i)) continue;
      // 已并入相邻 run 单元的实时行：控制条与组员都由那个 run 出，这里跳过。
      if (absorbed.contains(i)) continue;
      // **实时尾部本地折叠**：服务端已把历史合成 run 单元，但实时到达的连续
      // 工具/思考行仍是一条条 message 单元（要等下一次历史重拉才成组）。这里用
      // 与 raw 模式同一套边界口径（`_groupableRaw`）现场合成一个 run，展开/收起
      // 走 `_expandedRunIds`，组员直接用已加载的行。
      if (_groupableAt(i)) {
        final _RunInfo? info = _runAt(i);
        if (info != null && info.runId.isNotEmpty) {
          if (i != info.head) continue; // 组内更旧的行由组首统一输出
          final RunSummary local = _localRunSummary(info);
          final bool newest = !seenGroup;
          seenGroup = true;
          final bool expanded = _isRunExpanded(local, newest: newest);
          if (expanded) {
            out.add(_VisualRow.window(
              run: local,
              globalIndex: rows[info.head].globalIndex,
              newest: newest,
            ));
          }
          out.add(_VisualRow.control(
            run: local,
            globalIndex: rows[info.head].globalIndex,
            expanded: expanded,
            local: info.head,
            newest: newest,
          ));
          i = info.tail;
          continue;
        }
      }
      out.add(_VisualRow.message(
        message: message,
        globalIndex: row.globalIndex,
        local: i,
      ));
    }
    return out;
  }

  /// 这一组当前是不是展开态：**用户显式点开**的 ∪「工作期底部那组默认展开」。
  ///
  /// 后一半是推导量（不是往集合里写一条）：用户 2026-12-06「最底下的默认展开，移除
  /// 底部工具调用的折叠豁免」——豁免删掉以后，最新那几张工具卡照常折进组，靠这段
  /// 把**最新一组**摊开，看得到正在发生什么。两条纪律：
  /// - **只在工作期间**（与原豁免同一个口径）：收工后按「有就折叠」收回去；
  /// - 用户亲手收掉这组 ⇒ 记进 [_tailCollapsedRunIds] 压住推导，不再自己弹回来。
  bool _isRunExpanded(RunSummary run, {required bool newest}) {
    if (_expandedRunIds.contains(run.runId)) return true;
    if (!widget.working || !newest) return false;
    return !_tailCollapsedRunIds.contains(run.runId);
  }

  /// 由 raw 边界信息合成一个**本地 run 摘要**（实时尾部折叠组）。
  ///
  /// 组员已经在窗口里，因此标记 `membersLoaded`：展开时不会再打服务端请求
  /// （`_toggleUnitRun` 只在未加载时才调 [MessageList.onLoadRun]）。
  ///
  /// **单元 id 取组尾那条消息的 id**（不是组首）：实时组的生长方向是"更新的那一端"
  /// （新行插在组首），组尾一旦定住就不动了。用它作 id，组长大时 id 不变 ⇒ 展开态、
  /// 窗口里的滚动位置、「用户亲手收掉了底部这组」都能跟着这一组走，不会被一次工具
  /// 完成就打回原形。
  RunSummary _localRunSummary(_RunInfo info) {
    int toolCount = 0;
    int thinkingCount = 0;
    final Map<String, int> counts = <String, int>{};
    for (int i = info.head; i <= info.tail; i++) {
      if (_hidden(i)) continue;
      final ChatMessage? m = _feed.at(i);
      if (m == null) continue;
      if (m.kind == 'thinking') {
        thinkingCount++;
        continue;
      }
      toolCount++;
      final String name = m.toolName ?? '';
      counts[name] = (counts[name] ?? 0) + 1;
    }
    final String tailId = _feed.at(info.tail)?.id ?? '';
    final String runId = tailId.isNotEmpty ? tailId : info.runId;
    final RunSummary summary = RunSummary(
      runId: runId,
      fromSeq: 0,
      toSeq: 0,
      toolCount: toolCount,
      thinkingCount: thinkingCount,
      messageCount: toolCount + thinkingCount,
      toolCountsByName: counts,
      anchorId: info.runId,
    );
    // 组员：组尾 → 组首（最旧在前，与 [RunSummary.members] 的口径一致）
    for (int i = info.tail; i >= info.head; i--) {
      if (_hidden(i)) continue;
      final ChatMessage? m = _feed.at(i);
      if (m != null) summary.members.add(m);
    }
    summary.membersLoaded = true;
    return summary;
  }

  /// 从 [from] 往**更旧**（下标 +1）方向，跳过隐藏行后第一个行下标（-1 = 到头）。
  int _skipHiddenOlder(int from) {
    for (int i = from + 1; i < _feed.rows.length; i++) {
      if (!_hidden(i)) return i;
    }
    return -1;
  }

  /// 从 [from] 往**更新**（下标 -1）方向，跳过隐藏行后第一个行下标（-1 = 到头）。
  int _skipHiddenNewer(int from) {
    for (int i = from - 1; i >= 0; i--) {
      if (!_hidden(i)) return i;
    }
    return -1;
  }

  /// `local` 所在折叠组的**原始跨度**（两端都落在非隐藏的可折叠行上）。
  ///
  /// 隐藏行**透明**：前后扩段时跳过它们继续找（早先实现里"撞到隐藏行就停"
  /// 会把连续的工具/思考切成一根根 `×1` 折叠条——2026-11-29 现场症状，
  /// 见 `docs/subagent-out-of-main-feed-plan.md` §1）。控制条钉在 `tail` 上，
  /// 它必然是非隐藏行，所以不会出现"整组连条都不显示"。
  ({int head, int tail})? _runSpanAt(int local) {
    if (local < 0 || local >= _feed.rows.length) return null;
    if (_hidden(local) || !_groupableAt(local)) return null;
    int head = local;
    while (true) {
      final int p = _skipHiddenNewer(head);
      if (p < 0 || !_groupableAt(p)) break;
      head = p;
    }
    int tail = local;
    while (true) {
      final int p = _skipHiddenOlder(tail);
      if (p < 0 || !_groupableAt(p)) break;
      tail = p;
    }
    return (head: head, tail: tail);
  }

  bool _isExpandedRun(int head, int tail) {
    for (final String id in _expandedAnchorIds) {
      final int local = _feed.indexOfId(id);
      if (local >= head && local <= tail) return true;
    }
    return false;
  }

  /// 把展开组的**全局**区间报给面板（裁剪时整段钉住）。
  void _publishExpandedRuns() {
    if (_unitMode) {
      final List<_VisualRow> rows = _visualRows;
      final Set<String> alive = <String>{
        for (final _VisualRow v in rows)
          if (v.isControl && v.run != null) v.run!.runId,
      };
      _expandedRunIds.removeWhere((String id) => !alive.contains(id));
      _tailCollapsedRunIds.removeWhere((String id) => !alive.contains(id));
      // 一个展开组在视觉投影里可能跨两个视觉行（控制条 + 组员窗口）：
      // 区间取组内所有行的最小/最大全局下标，整段钉住。
      final Map<String, MessageRange> byRun = <String, MessageRange>{};
      for (final _VisualRow v in rows) {
        final RunSummary? run = v.run;
        // 默认展开（工作期底部那组）也要报——面板裁剪时要把它整段钉住
        if (run == null || !_isRunExpanded(run, newest: v.newest)) continue;
        final String id = run.runId;
        final MessageRange one =
            MessageRange(v.globalIndex, v.lastGlobalIndex + 1);
        final MessageRange? prev = byRun[id];
        byRun[id] = prev == null
            ? one
            : MessageRange(
                math.min(prev.from, one.from),
                math.max(prev.to, one.to),
              );
      }
      final List<MessageRange> ranges = byRun.values.toList(growable: false);
      if (_listEquals(ranges, _reportedExpandedRuns)) return;
      _reportedExpandedRuns = ranges;
      widget.onExpandedRunsChanged?.call(
        List<MessageRange>.unmodifiable(ranges),
      );
      return;
    }
    _expandedAnchorIds.removeWhere(
      (String id) => _feed.indexOfId(id) < 0 || !_groupableAt(_feed.indexOfId(id)),
    );
    _tailCollapsedRunIds.removeWhere((String id) => _feed.indexOfId(id) < 0);
    final List<MessageRange> ranges = <MessageRange>[];
    for (final String id in _expandedAnchorIds) {
      final int anchor = _feed.indexOfId(id);
      if (anchor < 0) continue;
      // 与 [_computeRunAt] 同一套跨度口径（隐藏行透明）
      final ({int head, int tail})? span = _runSpanAt(anchor);
      if (span == null) continue;
      final MessageRange range = MessageRange(
        _feed.globalOfLocal(span.tail),
        _feed.globalOfLocal(span.head) + 1,
      );
      if (!ranges.contains(range)) ranges.add(range);
    }
    // 工作期默认展开的最底下那组也要报：面板裁旧侧时要把它整段钉住
    if (widget.working) {
      for (int i = 0; i < _feed.rows.length; i++) {
        if (_hidden(i) || !_groupableAt(i)) continue;
        final ({int head, int tail})? span = _runSpanAt(i);
        if (span == null) break;
        final String id = _feed.rows[span.head].message?.id ?? '';
        if (id.isNotEmpty && !_tailCollapsedRunIds.contains(id)) {
          final MessageRange range = MessageRange(
            _feed.globalOfLocal(span.tail),
            _feed.globalOfLocal(span.head) + 1,
          );
          if (!ranges.contains(range)) ranges.add(range);
        }
        break;
      }
    }
    if (_listEquals(ranges, _reportedExpandedRuns)) return;
    _reportedExpandedRuns = ranges;
    widget.onExpandedRunsChanged?.call(List<MessageRange>.unmodifiable(ranges));
  }

  static bool _listEquals(List<MessageRange> a, List<MessageRange> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 点开/收起折叠组：按实测锚点补一次滚动位置，保证**上方内容零位移**
  /// （TC-COLLAPSE-01）。
  void _toggleRun(_RunInfo run) {
    _armAnchor(run.tail);
    final bool expand = run.collapsed;
    setState(() {
      final int at = _expandedAnchorIds.indexOf(run.runId);
      if (expand) {
        if (at < 0) _expandedAnchorIds.add(run.runId);
        // 用户点开的是"底部默认展开"那组之外 ⇒ 允许它按默认口径再展开
        _tailCollapsedRunIds.remove(run.runId);
        while (_expandedAnchorIds.length > kMaxExpandedRuns) {
          _expandedAnchorIds.removeAt(0);
        }
      } else {
        if (at >= 0) _expandedAnchorIds.removeAt(at);
        // 收掉的是"工作期底部默认展开"那组 ⇒ 记住，别让推导下一帧又弹回来
        if (widget.working && _isNewestGroupHead(run.head)) {
          _tailCollapsedRunIds.add(run.runId);
        }
      }
    });
    _runCache.clear();
    // 组展开/收起同理：可滚范围要按新行高重算（子项有增删，通常已经会重排；
    // 这里再明确要一次，免得"组在视口外、还没构建"时沿用旧范围）
    _sliverListFromRenderTree()?.markNeedsLayout();
    _publishExpandedRuns();
  }

  /// unit 模式：展开/收起一个 run 单元（组员按需拉；展开就是"多一扇窗口"）。
  void _toggleUnitRun(RunSummary run, {required bool newest}) {
    final bool expand = !_isRunExpanded(run, newest: newest);
    _armVisualRunAnchor(run);
    setState(() {
      if (expand) {
        _expandedRunIds.add(run.runId);
        _tailCollapsedRunIds.remove(run.runId);
        while (_expandedRunIds.length > kMaxExpandedRuns) {
          _expandedRunIds.remove(_expandedRunIds.first);
        }
      } else {
        _expandedRunIds.remove(run.runId);
        // 收的是"底部默认展开"那组 ⇒ 记下来，别让推导下一帧又把它弹开
        if (newest && widget.working) _tailCollapsedRunIds.add(run.runId);
        // 收起后组员不再画在屏上：它们的实测高度立刻作废，别把平均值和
        // 未构建行的高度估计算歪（Task 5.2）。
        _releaseRunMeasurements(run);
      }
    });
    _invalidateVisualRows();
    _sliverListFromRenderTree()?.markNeedsLayout();
    _publishExpandedRuns();
    if (expand && !run.membersLoaded && !run.membersLoading) {
      widget.onLoadRun?.call(run);
    }
  }

  /// 清掉一个已收起组的实测高度（组员行 + 那扇窗口自己）。
  void _releaseRunMeasurements(RunSummary run) {
    for (final ChatMessage m in run.allMembers) {
      _measuredHeights.remove(m.id);
    }
    _measuredHeights.remove('window:${run.runId}');
    // 本地合成组的 runId 现在是**组尾**消息 id：用 raw 边界找回整段
    final int anchor = _feed.indexOfId(run.runId);
    if (anchor < 0) return;
    final ({int head, int tail})? span = _runSpanAt(anchor);
    if (span == null) return;
    for (int i = span.head; i <= span.tail; i++) {
      final String id = _feed.at(i)?.id ?? '';
      if (id.isNotEmpty) _measuredHeights.remove(id);
    }
  }

  /// 把控制条对回视口 20% 处；最多补两帧（第 2、3 帧能测到更多新构建的行，
  /// unit 模式的锚点事务：钉住**控制条自己**（展开后它的视觉下标会变）。
  ///
  /// 与 [_armVisualAnchor] 的区别：那个假设被点行**下标不变**（消息行原地长高）；
  /// run 展开时组员插在控制条**下面**（视觉下标更小），控制条自己的下标会前移
  /// `+组员数`。所以这里在布局期按 `runId` **重新找**控制条，量它自己的
  /// `childScrollOffset` 增量（= 它下面新长出来的整段高度），补偿后控制条与
  /// 它上方的内容都不动。
  void _armVisualRunAnchor(RunSummary run) {
    if (!_controller.hasClients) return;
    final int oldVisual = _visualRows.indexWhere(
      (_VisualRow v) => v.isControl && v.run?.runId == run.runId,
    );
    if (oldVisual < 0) return;
    final double? oldOffset = _childOffset(oldVisual + _cardCount);
    if (oldOffset == null) return;
    final double base = _controller.position.pixels;
    _controller.anchorBasePixels = base;
    _controller.resolveAnchorDelta = () {
      final int nowVisual = _visualRows.indexWhere(
        (_VisualRow v) => v.isControl && v.run?.runId == run.runId,
      );
      if (nowVisual < 0) return null;
      final double? now = _childOffset(nowVisual + _cardCount);
      return now == null ? null : now - oldOffset;
    };
  }

  /// unit 模式的锚点事务：钉住控制条自身（展开后它在视觉下标上的位置会前移）。
  void _armVisualAnchor(int visual) {
    if (!_controller.hasClients) return;
    int renderIndex = visual + 1 + _cardCount;
    double? at = _childOffset(renderIndex);
    if (at == null) {
      final List<_VisualRow> rows = _visualRows;
      for (int i = visual + 1; i < rows.length && at == null; i++) {
        at = _childOffset(i + _cardCount);
        if (at != null) renderIndex = i + _cardCount;
      }
    }
    if (at == null) return;
    final double oldOffset = at;
    final double base = _controller.position.pixels;
    _controller.anchorBasePixels = base;
    _controller.resolveAnchorDelta = () {
      final double? now = _childOffset(renderIndex);
      return now == null ? null : now - oldOffset;
    };
  }

  /// 布防：记下"控制条（挂在组尾那一格）**更旧侧**第一行"的当前位置。 控制条本身在组尾卡片**前面**，它的屏上顶边 = 组尾那一格的顶边；组尾那一格的
  /// `layoutOffset` 又只随"它下面的组员"变化，所以量**它更旧侧那一行**（下标
  /// `tail + 1`）的偏移增量最稳：那一行的增量 = 整组高度增量 = 控制条以下长出来的
  /// 全部高度，补偿掉就等价于"控制条钉住、上方零位移"。
  void _armAnchor(int tail) {
    if (!_controller.hasClients) return;
    int renderIndex = tail + 1 + _cardCount;
    double? at = _childOffset(renderIndex);
    // 更旧侧那一行没布局（组正好卡在已构建区间的顶端）：退而取更旧侧任意一行——
    // 它们的偏移增量与控制条上方那一段完全同量；**不能**退进组内，组员的增量
    // 只是"它下面那几个组员"的高度，补不全。
    if (at == null) {
      for (int i = tail + 1; i < _feed.rows.length && at == null; i++) {
        at = _childOffset(i + _cardCount);
        if (at != null) renderIndex = i + _cardCount;
      }
    }
    if (at == null) return;
    final double oldOffset = at;
    final double base = _controller.position.pixels;
    _controller.anchorBasePixels = base;
    _controller.resolveAnchorDelta = () {
      final double? now = _childOffset(renderIndex);
      return now == null ? null : now - oldOffset;
    };
  }

  /// 上一次布局的几何指纹（宽度 / 字号缩放）：变了下一次布局就要布防锚点。
  ///
  /// 只用于**比较**，不参与任何位置计算（红线 3 的"跨帧布尔"指的是意图标记，
  /// 这里是几何量的记忆）。
  double? _lastLayoutWidth;
  double? _lastTextScale;

  /// 布局几何变了（换字号 / 拖分栏改宽度）⇒ 布防：把**视口首个可见行**钉住。
  ///
  /// 为什么需要：行高全都变了，`pixels` 保持原值就等于"读到别的消息"（TC-SC-06/07）。
  /// 与 [_armAnchor] 用的是**同一套锚点事务**：布局期量到锚点行的偏移增量
  /// （= 它更旧侧所有行高度的变化量），`applyContentDimensions` 里把 `pixels`
  /// 挪同样多 ⇒ 锚点行的屏上位置不动。
  void _armAnchorIfGeometryChanged(
    BuildContext context,
    BoxConstraints constraints,
  ) {
    final double width = constraints.maxWidth;
    final double textScale = MediaQuery.textScalerOf(context).scale(1);
    final double? lastWidth = _lastLayoutWidth;
    final double? lastScale = _lastTextScale;
    _lastLayoutWidth = width;
    _lastTextScale = textScale;
    if (lastWidth == null || lastScale == null) return;
    final bool changed = (lastWidth - width).abs() > 0.01 ||
        (lastScale - textScale).abs() > 0.001;
    if (!changed) return;
    // 尺寸变了 ⇒ 旧实测值（按旧宽度/旧字号量的）与新标尺都不能再用
    _measuredHeights.clear();
    _predictedRowHeights.clear();
    _armViewportEdgeAnchor();
  }

  /// 把**视口边沿那一行**钉住（几何变化用；与 [_armAnchor] 同一套事务）。
  ///
  /// 口径（只有一行能原地不动，所以必须先选"哪一行说了算"）：
  /// - **贴底**（`pixels ≈ 0`）：钉**最新那一行**——用户看着尾巴，换字号/改宽度不该把他
  ///   从尾巴上甩走，内容应当朝上方长；
  /// - **阅读态**：钉**视口垂直中心那一行**（"视线所在行"）。为什么不是最顶上那一行：
  ///   重排后行更高、同样 cacheExtent 只能盖住更少的行，最顶那一行的**更旧侧邻居**
  ///   往往没被构建 ⇒ 它的远边量不到，补偿就成了猜。中心行上下都有邻居，量得准，
  ///   而且这才是眼睛实际停在的位置。
  ///
  /// 补偿量必须是**目标行的远边**（`s + h`，即它更旧侧那一行的起点）：反向列表里
  /// 第 k 格的屏上位置是 `pixels + V - s_k - h_k`，只有 `Δpixels = Δs_{k+1}` 才让它
  /// 原地不动（锚 `s_k` 会漏掉它自己长高的那一段）。
  void _armViewportEdgeAnchor() {
    if (!_controller.hasClients) return;
    final RenderSliverList? list = _sliverListFromRenderTree();
    if (list == null || !list.attached) return;
    final double leading = list.constraints.scrollOffset;
    final double trailing = leading + list.constraints.remainingPaintExtent;
    final bool atTail = _controller.position.pixels <= 0.5;
    final double middle = leading + (trailing - leading) * 0.5;
    int? edgeIndex;
    double? edgeFarEdge;
    RenderBox? item = list.firstChild;
    while (item != null) {
      final ParentData? data = item.parentData;
      final double? at = list.childScrollOffset(item);
      if (data is SliverMultiBoxAdaptorParentData &&
          data.index != null &&
          at != null) {
        final double height = item.size.height;
        final bool visible =
            height > 0.5 && at < trailing - 0.01 && at + height > leading + 0.01;
        if (visible) {
          if (atTail) {
            // 贴底：留下**最下面**那一格（下标最小），循环一遍即定
            edgeIndex ??= data.index;
            edgeFarEdge ??= at + height;
          } else if (at <= middle && at + height > middle) {
            // 阅读态：视口垂直中心那一格（完整可见、上下都有邻居）
            edgeIndex = data.index;
            edgeFarEdge = at + height;
          }
        }
      }
      item = list.childAfter(item);
    }
    if (edgeIndex == null || edgeFarEdge == null) return;
    final int index = edgeIndex;
    final double base = _controller.position.pixels;
    _controller.anchorBasePixels = base;
    _controller.resolveAnchorDelta = () {
      // 目标 = 这一格远边的新位置（= 更旧侧那一行的起点）。
      // **不能**在布局期读子项 `.size`（框架断言），所以只认"邻居已构建"这一条路；
      // 量不到就放弃本次补偿，绝不用猜的数字去挪视口。
      final double? next = _childOffset(index + 1);
      return next == null ? null : next - edgeFarEdge!;
    };
  }

  // ---------------------------------------------------------------------------
  // 滑块 / 定位
  // ---------------------------------------------------------------------------

  void _seekToGlobal(int global) {
    if (!_controller.hasClients) return;
    _cancelSeekCorrection();
    final ScrollPosition pos = _controller.position;
    final MessageWindowCoordinate at = _coordinate.value;
    if (at.total > 0 && global >= at.lastSeekable) {
      _jumpTo(pos.minScrollExtent);
      return;
    }
    if (_unitMode) {
      final List<_VisualRow> rows = _visualRows;
      int visual = -1;
      // 优先落在单元自己的控制条上（展开组员的 globalIndex 与控制条相同）
      for (int i = 0; i < rows.length; i++) {
        if (rows[i].isControl && rows[i].globalIndex == global) {
          visual = i;
          break;
        }
      }
      if (visual < 0) {
        for (int i = 0; i < rows.length; i++) {
          if (rows[i].globalIndex == global) {
            visual = i;
            break;
          }
        }
      }
      if (visual < 0) {
        // 最近的一个（视觉序里 globalIndex 递减）
        for (int i = 0; i < rows.length; i++) {
          if (rows[i].globalIndex <= global) {
            visual = i;
            break;
          }
        }
      }
      if (visual < 0) {
        widget.onSeekOutsideWindow?.call(global);
        _jumpTo(pos.maxScrollExtent);
        return;
      }
      _jumpTo(_pixelsForVisualTop(visual, pos.viewportDimension));
      return;
    }
    final int local = _feed.localOfGlobal(global);
    if (local < 0) {
      // 窗口外：请面板用 from= 重锚一页（先跳到最旧端，让哨兵也去补页）
      widget.onSeekOutsideWindow?.call(global);
      _jumpTo(pos.maxScrollExtent);
      return;
    }
    _jumpTo(_pixelsForTopOf(local, pos.viewportDimension));
  }

  void _beginSeekCorrection(int global) {
    if (!_controller.hasClients) return;
    if (!_coordinate.value.known) return;
    _seekCorrection = MessageSeekCorrection(
      target: global,
      step: _averageHeight(),
    );
    _pumpSeekCorrection();
  }

  void _pumpSeekCorrection() {
    final MessageSeekCorrection? correction = _seekCorrection;
    if (correction == null) return;
    if (correction.finished || !mounted || !_controller.hasClients) {
      _cancelSeekCorrection();
      return;
    }
    final MessageWindowCoordinate at = _coordinate.value;
    if (!at.known) return;
    final ScrollPosition pos = _controller.position;
    final double? next = correction.observe(
      landed: at.first,
      pixels: pos.pixels,
    );
    if (next == null) {
      _cancelSeekCorrection();
      return;
    }
    _jumpTo(next.clamp(pos.minScrollExtent, pos.maxScrollExtent));
  }

  void _cancelSeekCorrection() => _seekCorrection = null;

  /// 定位到某条消息（目标必须已在窗口里；面板负责先把那一页拉回来）。
  void _scrollToMessage(String id) {
    if (_unitMode) {
      int visual = _visualIndexOfMessage(id);
      if (visual < 0) {
        // 目标在某个折叠组**内部**（面板用 `at=` 拉回的页面里只有 run 摘要）：
        // 先展开该组（组员已由面板拉好），重建投影后再来一次定位。
        final String reveal = widget.revealRunId ?? '';
        if (reveal.isNotEmpty && !_expandedRunIds.contains(reveal)) {
          setState(() {
            _expandedRunIds.add(reveal);
            while (_expandedRunIds.length > kMaxExpandedRuns) {
              _expandedRunIds.remove(_expandedRunIds.first);
            }
          });
          _invalidateVisualRows();
          _publishExpandedRuns();
          _sliverListFromRenderTree()?.markNeedsLayout();
          _scrollRetries++;
          if (_scrollRetries <= 3) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _scrollToMessage(id);
            });
          }
          return;
        }
        // 组员没进投影（还没拉到 / 加载失败）：至少定位到该组的控制条。
        if (reveal.isNotEmpty) visual = _visualIndexOfMessage(reveal);
      }
      // 目标落在某组**实时并入的尾段**里、而该组正收着：先展开那一组（并组后
      // 这些消息不再单独成条，只有展开窗口里才看得到；不展开就只剩组里的锚点）。
      if (visual < 0) {
        final String ownerRunId = _runIdHoldingLiveTarget(id);
        if (ownerRunId.isNotEmpty && !_expandedRunIds.contains(ownerRunId)) {
          setState(() {
            _expandedRunIds.add(ownerRunId);
            while (_expandedRunIds.length > kMaxExpandedRuns) {
              _expandedRunIds.remove(_expandedRunIds.first);
            }
          });
          _invalidateVisualRows();
          _publishExpandedRuns();
          _sliverListFromRenderTree()?.markNeedsLayout();
          _scrollRetries++;
          if (_scrollRetries <= 3) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _scrollToMessage(id);
            });
          }
          return;
        }
      }
      if (visual < 0) return;
      final _VisualRow v = _visualRows[visual];
      final String keyId = v.message?.id ?? v.run?.anchorId ?? '';
      final GlobalKey? key = keyId.isEmpty ? null : _itemKeys[keyId];
      final BuildContext? ctx = key?.currentContext;
      if (ctx != null) {
        if (!_isLocalFullyVisible(visual + _cardCount)) {
          Scrollable.ensureVisible(
            ctx,
            alignment: 0.2,
            duration: Duration.zero,
          );
        }
        _highlightMessage(keyId);
        return;
      }
      if (_scrollRetries >= 2 || !_controller.hasClients) return;
      _scrollRetries++;
      final ScrollPosition pos = _controller.position;
      _jumpTo(
        (_pixelsForVisualTop(visual, pos.viewportDimension) -
                pos.viewportDimension * 0.2)
            .clamp(pos.minScrollExtent, pos.maxScrollExtent),
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scrollToMessage(id);
      });
      return;
    }
    final int local = _feed.indexOfId(id);
    if (local < 0) return;
    final GlobalKey? key = _itemKeys[id];
    final BuildContext? ctx = key?.currentContext;
    if (ctx != null) {
      // **已经在视口里就只高亮，绝不移动视口**（因素 2-11）：贴底时把最新那条
      // "定位"到视口 20% 处会顺手把跟随落成阅读态，之后新消息全进缓冲、界面
      // 不再更新。定位的语义是"让人看见它"，不是"把它挪到某个高度"。
      if (!_isLocalFullyVisible(local + _cardCount)) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.2,
          duration: Duration.zero, // S4：定位一次收敛，不再走 300ms 动画
        );
      }
      _highlightMessage(id);
      return;
    }
    if (_scrollRetries >= 2 || !_controller.hasClients) return;
    _scrollRetries++;
    final ScrollPosition pos = _controller.position;
    _jumpTo(
      (_pixelsForTopOf(local, pos.viewportDimension) -
              pos.viewportDimension * 0.2)
          .clamp(pos.minScrollExtent, pos.maxScrollExtent),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _scrollToMessage(id);
    });
  }

  /// unit 模式：按消息 id / run id / anchor id 找视觉行下标（-1 = 不在窗口里）。
  ///
  /// 组员现在住在**展开窗口**里（不是独立视觉行）：命中某条组员就返回它那组的
  /// 控制条下标——定位的落点是"这一组"，组内的滚动由窗口自己管。
  int _visualIndexOfMessage(String id) {
    if (id.isEmpty) return -1;
    final List<_VisualRow> rows = _visualRows;
    for (int i = 0; i < rows.length; i++) {
      final _VisualRow v = rows[i];
      if (v.message?.id == id) return i;
      if (v.isControl && (v.run?.runId == id || v.run?.anchorId == id)) {
        return i;
      }
    }
    for (int i = 0; i < rows.length; i++) {
      final _VisualRow v = rows[i];
      final RunSummary? run = v.run;
      if (run == null || !v.isControl) continue;
      if (!_isRunExpanded(run, newest: v.newest)) continue;
      if (run.allMembers.any((ChatMessage m) => m.id == id)) return i;
    }
    return -1;
  }

  /// `id` 落进了哪个 run 的**实时并入尾段**（没有则空串）。
  ///
  /// 并组后这些消息不再单独成视觉行，只有展开那一组的窗口才看得到。
  String _runIdHoldingLiveTarget(String id) {
    if (id.isEmpty) return '';
    for (final _VisualRow v in _visualRows) {
      final RunSummary? run = v.run;
      if (run == null || !v.isControl) continue;
      if (run.liveTail.any((ChatMessage m) => m.id == id)) return run.runId;
    }
    return '';
  }

  /// 这一格（渲染下标）是否**完整**落在视口里（帧后口径，与 `_visibleLocalRangeFromRenderTree` 同源）。
  ///
  /// 定位用它决定"要不要滚"：已经在视口里就不许动视口（因素 2-11）。
  bool _isLocalFullyVisible(int renderIndex) {
    final RenderSliverList? list = _sliverListFromRenderTree();
    if (list == null || !list.attached) return false;
    final double top = list.constraints.scrollOffset;
    final double bottom = top + list.constraints.remainingPaintExtent;
    RenderBox? item = list.firstChild;
    while (item != null) {
      final ParentData? data = item.parentData;
      if (data is SliverMultiBoxAdaptorParentData && data.index == renderIndex) {
        final double? at = list.childScrollOffset(item);
        if (at == null) return false;
        final double height = item.size.height;
        return at >= top - 0.5 && at + height <= bottom + 0.5;
      }
      item = list.childAfter(item);
    }
    return false;
  }

  /// 高亮一条消息 2 秒（**只改视觉，不碰滚动位置**）。
  void _highlightMessage(String id) {
    _highlightTimer?.cancel();
    setState(() {
      _highlightedId = id;
    });
    _highlightTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) {
        setState(() {
          _highlightedId = null;
        });
      }
    });
  }

  /// 清掉已经不在窗口里的 GlobalKey（只增不减的话是一份隐性内存）。
  void _pruneItemKeys() {    if (_itemKeys.length <= _itemKeysLimit) return;
    final Set<String> alive = <String>{
      for (final FeedRow row in _feed.rows)
        if (row.message != null) row.message!.id,
    };
    _itemKeys.removeWhere((String id, GlobalKey _) => !alive.contains(id));
  }

  // ---------------------------------------------------------------------------
  // 构建
  // ---------------------------------------------------------------------------

  @override
  void dispose() {
    _driver.dispose();
    RowExpandStore.instance.removeListener(_onExpandStoreChanged);
    RunWindowService.instance.removeListener(_onRunWindowChanged);
    ExpandedRunsViewState.take = null;
    _highlightTimer?.cancel();
    _coordinate.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final int count = _itemCount;
    if (_feed.isEmpty && widget.trailingCards.isEmpty) {
      if (widget.loading) return _buildLoadingSkeleton(context);
      // 用户 2026-12-06：欢迎标识放大 1.5×；用户 2026-12-11：「考虑空态图标往下贴」
      // ——图标改为**贴着消息区底边**放，与输入区之间只留 [EmptyStateMetrics.markGap]
      // 那一条按视口比例算的缝，而不是浮在中间（旧的 3:1 Spacer 是"消息区高度的
      // 比例"：窗口一矮这条缝就跟着缩，640 高时图标已经压到输入框上）。
      // 放大走 [WelcomeMark.scale]（进尺寸本身），不用 `Transform.scale`（只改绘制、
      // 不改布局，那样量出来的间距全是假的）；消息区实在放不下时由 [FittedBox]
      // **等比**缩小（不是裁掉、也不改变宽高比），极矮窗口也不会溢到输入框上。
      final double gap =
          EmptyStateMetrics.markGap(MediaQuery.sizeOf(context).height);
      return Align(
        alignment: Alignment.bottomCenter,
        child: Padding(
          padding: EdgeInsets.only(bottom: gap),
          child: const FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.bottomCenter,
            child: WelcomeMark(scale: EmptyStateMetrics.markScale),
          ),
        ),
      );
    }
    // 首帧也要安排一次：否则空表 / 全零高度时坐标一直是 unknown（拇指不画）。
    _scheduleCoordinateFlush();
    return Stack(
      children: <Widget>[
        NotificationListener<ScrollNotification>(
          onNotification: _onScrollNotification,
          // 关掉桌面自动挂上的原生 Scrollbar：它的几何来自已构建内容的估算范围，
          // 与自绘滑块的几何同屏会互相打架。
          child: ScrollConfiguration(
            behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
            child: ListenableBuilder(
              // 可折叠行（系统提示 / 提问块）的展开态会改行高 ⇒ 补白要跟着重算
              listenable: RowExpandStore.instance,
              builder: (BuildContext context, Widget? child) =>
                  LayoutBuilder(
                builder: (BuildContext context, BoxConstraints constraints) {
                  // **几何变了就布防锚点**（TC-SC-06/07）：换字号 / 拖分栏改宽度会让
                  // 每一行的行高都变，视口若只按 `pixels` 保持，读到的就是别的消息。
                  // 布防在**布局前**（这里）完成，校正由 `applyContentDimensions`
                  // 在同一帧里用实测增量收口——与折叠展开是同一套锚点事务。
                  _armAnchorIfGeometryChanged(context, constraints);
                  // 内容宽度：展开组窗口的高度预算要按它算标尺（`_memberWindowHeight`）。
                  // 这里写、`_buildVisualItem` 读，同一帧内先后一致。
                  _contentWidth =
                      constraints.maxWidth - _listPadding.horizontal;
                  // **补白在布局期一次算定**（SCROLL-FIX S3）：内容高来自行高标尺
                  // （已测行优先，见 `_predictContentHeight`），不需要"帧后量 + setState"；
                  // 补白落在列表自己的内边距里，视口高度逐帧恒定。
                  final double fill = _bottomFillFor(constraints);
                  // S6：把"整窗高度"的估算交给**标尺**（而不是 SliverList 用已构建行
                  // 的均值外推）。真实会话实测：均值外推给出的 `maxScrollExtent`
                  // ≈ 928k，实际内容 ≈ 41k（差 20 倍）——"滚到底卡在 1/5 / 往下滚不动 /
                  // 拇指到顶丢数据"都是从这里派生的。
                  return ListView.custom(
                    key: _listKey,
                    controller: _controller,
                    reverse: true,
                    padding: _listPadding.copyWith(
                      bottom: _listPadding.bottom + fill,
                    ),
                    childrenDelegate: _EstimatedExtentDelegate(
                      builder: _buildItem,
                      childCount: count,
                      // 每次被问都现算（标尺带缓存，成本很低）
                      estimate: () =>
                          _predictContentHeight(
                            constraints.maxWidth - _listPadding.horizontal,
                          ) +
                          _listPadding.vertical +
                          fill +
                          _sentinelHeight(),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
        // 右侧滑块：按**全局下标**算几何（全局下标存在每一行上，不读 maxScrollExtent）。
        Positioned(
          right: 0,
          top: 0,
          bottom: 0,
          width: 14,
          child: MessageScrollbar(
            coordinate: _coordinate,
            onSeek: _seekToGlobal,
            onSeekSettled: _beginSeekCorrection,
          ),
        ),
        // 「回到底部」：脱离跟随或尾巴被冻结时显示（跟随 = 位置推导，见 `MessageFeed.following`）。
        Positioned(
          right: 24,
          bottom: 16,
          child: AnimatedOpacity(
            opacity: !_feed.following || _feed.bufferedCount > 0 ? 1 : 0,
            duration: const Duration(milliseconds: 150),
            child: IgnorePointer(
              ignoring: _feed.following && _feed.bufferedCount == 0,
              child: _buildScrollToBottomButton(context),
            ),
          ),
        ),
      ],
    );
  }

  /// 一个子项：内联卡片 → 消息行 → 更旧哨兵（反向列表里最后一个）。
  Widget _buildItem(BuildContext context, int index) {
    if (index < _cardCount) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: widget.trailingCards[_cardCount - 1 - index],
      );
    }
    final int local = index - _cardCount;
    if (_unitMode) {
      final List<_VisualRow> rows = _visualRows;
      if (local >= rows.length) return _buildOlderSentinel();
      if (_builtFirst < 0 || index < _builtFirst) _builtFirst = index;
      if (index > _builtLast) _builtLast = index;
      _scheduleCoordinateFlush();
      return _buildVisualItem(context, rows[local]);
    }
    if (local >= _feed.rows.length) return _buildOlderSentinel();
    if (_builtFirst < 0 || index < _builtFirst) _builtFirst = index;
    if (index > _builtLast) _builtLast = index;
    _scheduleCoordinateFlush();
    final ChatMessage? message = _feed.rows[local].message;
    if (message == null) return const SizedBox.shrink();
    final bool Function(ChatMessage message)? visible = widget.visible;
    if (visible != null && !visible(message)) {
      return const SizedBox.shrink();
    }
    final _RunInfo? run =
        (message.kind == 'tool' || message.kind == 'thinking')
            ? _runAt(local)
            : null;
    // 折叠行挂在组的**组尾**（`tail` = 时间上最旧的那条）：
    // 反向列表里下标越大屏幕越靠上，所以组尾这一格就是整组屏上位置的顶端——
    // 折叠行钉在这里，展开时新增的组员排在它**下面**（下标更小 = 更靠下），
    // 即「钉住、向下展开」（用户 2026-11-25：「应钉住向下展开，上方零位移」；
    // 规格 §3.2.2「折叠行以下方内容增长为唯一效果」）。
    if (run != null && run.collapsed && local != run.tail) {
      return const SizedBox.shrink();
    }
    final Widget card = _buildMessageCard(context, local, message);
    if (run == null) return card;
    // 展开态里组员挂一条时间线竖线（`│ read docs/x.md >`）：M1 只做视觉缩进，
    // 展开/收起的锚点补偿与旧口径完全一致（`_armAnchor` 量的是组尾更旧侧那一行）。
    if (!run.collapsed && local != run.tail) return TimelineIndent(child: card);
    // 控制条在前、组尾的卡片在后 ⇒ 屏上顺序「控制条 → 组尾卡片 → … → 组首卡片」，
    // 展开的高度增量全在控制条**下方**（上方零位移由 `_armAnchor` 保）。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          // 留白取自 RowStyle（标尺 `RowMetrics.gapOf(collapseRun)` 读的是同一个常量）
          padding: const EdgeInsets.only(bottom: RowStyle.gapCollapseRun),
          child: CollapsedRunRow(
            key: ValueKey<String>('collapsed-run-${run.runId}'),
            toolCount: run.toolCount,
            thinkingCount: run.thinkingCount,
            toolCountsByLabel: run.toolCountsByLabel,
            expanded: !run.collapsed,
            onTap: () => _toggleRun(run),
          ),
        ),
        if (!run.collapsed) TimelineIndent(child: card),
      ],
    );
  }

  /// unit 模式的一个视觉行：控制条 / 组员窗口 / 普通消息。
  Widget _buildVisualItem(BuildContext context, _VisualRow v) {
    if (v.isControl) {
      final RunSummary run = v.run!;
      final Map<String, int> byLabel = <String, int>{};
      for (final MapEntry<String, int> e in run.allToolCountsByName.entries) {
        final String label = toolLabel(e.key);
        byLabel[label] = (byLabel[label] ?? 0) + e.value;
      }
      return Padding(
        padding: const EdgeInsets.only(bottom: RowStyle.gapCollapseRun),
        child: CollapsedRunRow(
          key: ValueKey<String>('collapsed-run-${run.runId}'),
          toolCount: run.allToolCount,
          thinkingCount: run.allThinkingCount,
          toolCountsByLabel: byLabel,
          expanded: _isRunExpanded(run, newest: v.newest),
          onTap: () => _toggleUnitRun(run, newest: v.newest),
        ),
      );
    }
    if (v.isWindow) return _buildRunWindow(context, v);
    final ChatMessage? message = v.message;
    if (message == null) return const SizedBox.shrink();
    return _buildMessageCardForRow(
      context,
      v,
      message,
      older: _olderVisualMessage(v),
      newer: _newerVisualMessage(v),
    );
  }

  /// 展开组的**组员窗口**：一块固定高度的内滚区（用户 2026-12-06：「查看改成滑动
  /// 窗口（固定高度，高度可在设置页外观中配置）」「不用这个展开更多的按钮了」）。
  ///
  /// 三条口径：
  /// - **不套壳**（用户 2026-12-06「不用套一层边界/壳」）：没有卡片、没有描边、
  ///   没有底色，只有一层 `ClipRect` 把滚出去的行切掉——组员看起来就是时间线本身
  ///   往下接着长，只是多了一段自己的滚动；
  /// - **高度 = 内容高夹到设置值**（[_memberWindowHeight]）：几行的小组缩到内容高
  ///   （不留一块空白），长组停在设置高度自己滚；
  /// - **默认停在最新那一端**（内层 `reverse: true`，与中栏阅读方向同源），往上滚
  ///   看更早的组员；组员按页异步到货（200 条/页），滚到最旧端才要下一页。
  Widget _buildRunWindow(BuildContext context, _VisualRow v) {
    final RunSummary run = v.run!;
    // 组员还没到货（服务端单元 / 刚被默认展开的那组）：帧后要一页。
    // 面板自己按 `membersLoading` 防重入，这里只保证"窗口一出现就会去拉"。
    if (!run.membersLoaded && !run.membersLoading && run.membersError.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (!run.membersLoaded && !run.membersLoading && run.membersError.isEmpty) {
          widget.onLoadRun?.call(run);
        }
      });
    }
    final List<ChatMessage> members = <ChatMessage>[
      for (final ChatMessage m in run.allMembers)
        if (!_hiddenMessage(m)) m,
    ];
    return _RunMemberWindow(
      key: ValueKey<String>('run-window-${run.runId}'),
      height: _memberWindowHeight(run),
      members: members,
      total: math.max(run.totalMessageCount, members.length),
      hasMore: run.membersHasMore,
      loading: run.membersLoading,
      error: run.membersError,
      onLoadMore: () => widget.onLoadRun?.call(run),
      onRetry: () {
        run.membersError = '';
        run.membersLoaded = false;
        widget.onLoadRun?.call(run);
      },
      itemBuilder: (BuildContext context, int index) =>
          _buildMemberRow(context, run, members, index),
    );
  }

  /// 窗口里的一条组员行：左侧分级线 + 与正文同一套卡片（工具行 / 思考行）。
  ///
  /// `older` / `newer` 由**窗口内的邻居**给（连接轨只连相邻的时间线行，窗口上下
  /// 两端自然断线）；组员自己是可折叠行（系统提示 / 提问块）时，变高会改窗口内容高，
  /// 所以折叠前把**控制条**钉住（与展开组同一套锚点事务）。
  Widget _buildMemberRow(
    BuildContext context,
    RunSummary run,
    List<ChatMessage> members,
    int index,
  ) {
    final ChatMessage message = members[index];
    final ChatMessage? older =
        index + 1 < members.length ? members[index + 1] : null;
    final ChatMessage? newer = index - 1 >= 0 ? members[index - 1] : null;
    final Widget card = _buildMessageCardCore(
      context,
      message,
      previous: older,
      next: newer,
      onToggle: () => _armVisualRunAnchor(run),
    );
    final double extra =
        RowStyle.gapMember - RowMetrics.gapOf(RowMetrics.kindOf(message));
    if (extra <= 0) return TimelineIndent(child: card);
    return TimelineIndent(
      child: Padding(
        padding: EdgeInsets.only(bottom: extra),
        child: card,
      ),
    );
  }

  /// 更旧的一端：只有还有更早的历史时才出现（构建到它就说明用户滑到了顶）。
  Widget _buildOlderSentinel() {
    // 缺口占位（S6）：上一页**没接上**时钉在最旧端——保留窗口、不重载、不跳底，
    // 点一下立刻重试（面板侧另有退避重试，见 `_loadOlder`）。
    if (_feed.hasGap) return _buildGapPlaceholder(context);
    if (!_feed.hasOlder && !widget.loadingOlder) {
      return const SizedBox(height: 8);
    }
    if (!_olderRequestScheduled && _feed.hasOlder && !widget.loadingOlder) {
      _olderRequestScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _olderRequestScheduled = false;
        if (!mounted) return;
        if (_feed.hasOlder && !widget.loadingOlder) widget.onNeedOlder?.call();
      });
    }
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Center(
        child: Text(
          widget.loadingOlder ? '正在加载更早的消息…' : '上滑加载更早的消息',
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        ),
      ),
    );
  }

  /// 缺口占位：更旧的一页没接上（S6 / 因素 2-01）。
  ///
  /// 它与"上滑加载更早的消息"占同一格（列表最旧端），但语义是**失败可重试**：
  /// 以前这里会整窗重载末尾页——用户正读着的地方被一把甩回底部。
  Widget _buildGapPlaceholder(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool retrying = widget.loadingOlder;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Center(
        child: InkWell(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: retrying ? null : () => widget.onNeedOlder?.call(),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  retrying ? Icons.sync : Icons.error_outline,
                  size: 14,
                  color: cs.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Text(
                  retrying ? '正在重试更早的消息…' : '更早的消息没接上 · 点这里重试',
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 往上（**时间上更新**：局部下标更小）找最近一条进主消息流的消息。
  ChatMessage? _nextVisible(int local) {    final bool Function(ChatMessage message)? visible = widget.visible;
    for (int i = local - 1; i >= 0; i--) {
      final ChatMessage? next = _feed.rows[i].message;
      if (next == null) continue;
      if (visible != null && !visible(next)) continue;
      return next;
    }
    return null;
  }

  /// 视觉行更旧方向（下标更大）最近的消息。
  ChatMessage? _olderVisualMessage(_VisualRow row) {
    final List<_VisualRow> rows = _visualRows;
    final int at = rows.indexOf(row);
    for (int i = at + 1; at >= 0 && i < rows.length; i++) {
      final ChatMessage? m = rows[i].message;
      if (m != null) return m;
    }
    return null;
  }

  /// 视觉行更新方向（下标更小）最近的消息。
  ChatMessage? _newerVisualMessage(_VisualRow row) {
    final List<_VisualRow> rows = _visualRows;
    final int at = rows.indexOf(row);
    for (int i = at - 1; i >= 0; i--) {
      final ChatMessage? m = rows[i].message;
      if (m != null) return m;
    }
    return null;
  }

  /// 这一行是不是"时间线行"（工具 / 思考）：竖向连接线只在这类相邻行之间画。
  static bool _isTimelineRow(ChatMessage? message) =>
      message != null &&
      (message.kind == 'tool' || message.kind == 'thinking');

  /// 一轮回复顶部的身份条：品牌标 + agent 名 + 这一轮起始消息的时间。
  Widget _buildTurnHeader(ChatMessage message) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: _AgentTurnHeader(
        name: widget.assistantName,
        timestamp: message.timestamp,
      ),
    );
  }

  Widget _buildMessageCard(
    BuildContext context,
    int local,
    ChatMessage message,
  ) {
    // 时间上的前一条 = 局部下标更大的那一条（反向列表）
    final ChatMessage? previous =
        local + 1 < _feed.rows.length ? _feed.rows[local + 1].message : null;
    return _buildMessageCardCore(
      context,
      message,
      previous: previous,
      next: _nextVisible(local),
      onToggle: () => _armAnchor(local),
    );
  }

  /// unit 模式的视觉行卡片（previous/newer 来自视觉投影）。
  Widget _buildMessageCardForRow(
    BuildContext context,
    _VisualRow row,
    ChatMessage message, {
    ChatMessage? older,
    ChatMessage? newer,
  }) {
    final int visual = _visualRows.indexOf(row);
    return _buildMessageCardCore(
      context,
      message,
      previous: older,
      next: newer,
      onToggle: () {
        if (visual >= 0) _armVisualAnchor(visual);
      },
    );
  }

  Widget _buildMessageCardCore(
    BuildContext context,
    ChatMessage message, {
    required ChatMessage? previous,
    required ChatMessage? next,
    required VoidCallback onToggle,
  }) {
    final bool showSubagentTag =
        message.isSubagentMessage &&
        (previous == null || previous.subagentId != message.subagentId);
    Widget child;
    if (message.kind == 'tool' || message.kind == 'thinking') {
      // 工具行 / 思考行：下方留白由**竖向连接线**穿过（[TimelineSpine]），
      // 相邻两行之间那条线让间隔读起来是一条连续的脊柱，而不是硬切开的空白；
      // 链条的两端（上下邻居不是时间线行）不画，免得留下悬空的线头。
      final bool tool = message.kind == 'tool';
      child = TimelineSpine(
        gap: tool ? RowStyle.gapTool : RowStyle.gapThinking,
        up: _isTimelineRow(previous),
        down: _isTimelineRow(next),
        child: tool
            ? ToolCallCard(message: message)
            : ThinkingCard(message: message),
      );
    } else if (message.kind == 'ask_user_question') {
      child = Padding(
        padding: const EdgeInsets.only(bottom: RowStyle.gapAsk),
        child: _AskQuestionBlock(
          message: message,
          onAnswer: widget.onAskAnswer,
          // 展开/收起前布防锚点：反向列表里 item 变高会往上顶，补 pixels 才是向下展开
          onWillToggle: onToggle,
        ),
      );
    } else if (message.kind == 'notice') {
      child = Padding(
        padding: const EdgeInsets.only(bottom: RowStyle.gapNotice),
        child: HookNoticeCard(
          message: message,
          onWillToggle: onToggle,
        ),
      );
    } else {
      child = Padding(
        padding: EdgeInsets.only(
          bottom: message.isUser ? RowStyle.gapUser : RowStyle.gapText,
        ),
        child: _MessageBubble(message: message),
      );
      // 用户消息格的底部顶一条身份条 = 整轮 assistant 回复的起始位置。
      // 时间上的下一条（局部下标更小）确实是 agent 时才顶。
      if (message.isUser) {
        if (next != null && !next.isUser) {
          child = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[child, _buildTurnHeader(next)],
          );
        }
      }
    }
    if (showSubagentTag) {
      child = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _SubagentTagBar(
            name: message.subagentName,
            level: message.subagentLevel,
          ),
          child,
        ],
      );
    }
    final GlobalKey key = _itemKeys.putIfAbsent(message.id, GlobalKey.new);
    final bool highlighted = _highlightedId == message.id;
    if (!highlighted) {
      return KeyedSubtree(
        key: key,
        // 测试与标尺校准用：按消息 id 取"这一行的真实高度"（含行间留白）
        child: KeyedSubtree(
          key: ValueKey<String>('message-row-${message.id}'),
          child: child,
        ),
      );
    }
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: key,
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: cs.primary, width: 2),
      ),
      child: child,
    );
  }

  /// 加载中骨架：几条静态灰条（**不带任何动画**——加载指示器的循环动画会让
  /// `pumpAndSettle` 永不收敛，而"闪一下"本来就是这次要修的症状）。
  Widget _buildLoadingSkeleton(BuildContext context) {
    final Color bar = Theme.of(context).colorScheme.surfaceContainerHighest;
    return SingleChildScrollView(
      physics: const NeverScrollableScrollPhysics(),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 24, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            for (final double widthFactor in <double>[0.45, 0.72, 0.55, 0.64, 0.5])
              Align(
                alignment: Alignment.centerLeft,
                child: FractionallySizedBox(
                  widthFactor: widthFactor,
                  child: Container(
                    height: 40,
                    margin: const EdgeInsets.only(bottom: 12),
                    decoration: BoxDecoration(
                      color: bar,
                      borderRadius: BorderRadius.circular(AppRadius.md),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 「回到底部」悬浮按钮（缓冲里还有新消息时带上条数）。
  Widget _buildScrollToBottomButton(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final int buffered = _feed.bufferedCount;
    return Tooltip(
      message: '回到底部',
      child: Material(
        color: cs.surface,
        elevation: 3,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: _scrollToBottomFromButton,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  Icons.arrow_downward,
                  size: 18,
                  color: cs.onSurfaceVariant,
                ),
                if (buffered > 0) ...<Widget>[
                  const SizedBox(width: 6),
                  Text(
                    '$buffered 条新消息',
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 「回到底部」：缓冲里没有新消息且窗口不在尾部时，请面板**重载末尾一段**
  /// （落点确定）；否则把缓冲合并回来并跳回最新端。
  void _scrollToBottomFromButton() {
    if (_feed.bufferedCount > 0 || _feed.atTail) {
      // 合并把新行插回最新端（反向列表 = 视口下方），视口要靠跳底送回原点；
      // `following` 由下一次 [_flushCoordinate] 按位置算出来，这里不写。
      _feed.mergeBuffered();
      setState(() {});
      _scheduleJumpToBottom();
      return;
    }
    final VoidCallback? reload = widget.onReloadTail;
    if (reload != null) {
      reload();
      return;
    }
    if (_controller.hasClients) {
      _jumpTo(_controller.position.minScrollExtent);
    }
  }
}

/// 一个折叠组（run）的渲染期信息（纯渲染层现算）。
class _RunInfo {
  const _RunInfo({
    required this.head,
    required this.tail,
    required this.runId,
    required this.collapsed,
    required this.toolCount,
    required this.thinkingCount,
    required this.toolCountsByLabel,
  });

  /// 组首/组尾**局部**下标（含）；head 更小 = 时间更新。
  final int head;
  final int tail;

  /// 组标识 = 组首那条消息 id（展开态记它；全局至多 [kMaxExpandedRuns] 个）
  final String runId;

  /// 是否处于折叠态（「有就折叠」：默认折叠，只有展开列表里命中该组的那几个展开）
  final bool collapsed;

  final int toolCount;
  final int thinkingCount;
  final Map<String, int> toolCountsByLabel;
}

/// unit 模式的一个视觉行（一个 ListView 子项）：普通消息 / 折叠组控制条 /
/// 展开组的组员**窗口**。
///
/// 展开一组 = 多一行窗口（组员不再逐条进外层列表，用户 2026-12-06 定的口径）。
class _VisualRow {
  _VisualRow.message({
    required this.message,
    required this.globalIndex,
    required this.local,
  })  : run = null,
        globalSpanEnd = null,
        isControl = false,
        isWindow = false,
        expanded = false,
        newest = false;

  _VisualRow.control({
    required this.run,
    required this.globalIndex,
    required this.expanded,
    required this.local,
    required this.newest,
    this.globalSpanEnd,
  })  : message = null,
        isControl = true,
        isWindow = false;

  _VisualRow.window({
    required this.run,
    required this.globalIndex,
    required this.newest,
    this.globalSpanEnd,
  })  : message = null,
        local = -1,
        isControl = false,
        isWindow = true,
        expanded = true;

  final ChatMessage? message;
  final RunSummary? run;

  /// 滑块坐标（unit 模式下 = 单元下标；窗口与控制条同属一个单元）。
  final int globalIndex;

  /// 这一视觉行覆盖的**全局下标区间**的右端（含）：普通行为 null（= [globalIndex]）。
  ///
  /// 只有「并入了实时尾段的折叠组」才有比 [globalIndex] 更大的右端：
  /// 实时行原本是独立单元、各自占一个全局下标，并组后它们不再单独出行，
  /// 但滑块坐标 / 展开区间仍要覆盖住它们（否则滑块少算一截、裁剪会把组切掉）。
  final int? globalSpanEnd;

  /// 本行覆盖的最后一个全局下标（含）。
  int get lastGlobalIndex =>
      globalSpanEnd != null && globalSpanEnd! > globalIndex
          ? globalSpanEnd!
          : globalIndex;

  /// 对应的 feed 行下标（窗口行为 -1）。
  final int local;

  final bool isControl;

  /// 展开组的组员窗口（视觉上排在控制条**下面**）。
  final bool isWindow;

  final bool expanded;

  /// 这一组是不是"最底下那组"（视觉序第一组）：工作期它默认展开。
  final bool newest;
}

/// 展开组组员区的那块**内滚窗口**（用户 2026-12-06：「查看改成滑动窗口（固定高度，
/// 高度可在设置页外观中配置）」「不用这个展开更多的按钮了」）。
///
/// - **纯内容**：没有卡片 / 描边 / 底色，只有 [ClipRect] 把滚出去的行切掉
///   （用户 2026-12-06：「不用套一层边界/壳」）；
/// - 高度由外面算好（内容高夹到设置值，见 `_memberWindowHeight`），这里只按它排版；
/// - 内层 `reverse: true` ⇒ 打开时停在**最新那一端**（与中栏的阅读方向同源），
///   往上滚看更早的组员；
/// - 组员按 200 条一页异步到货：滚到最旧端那行「上滑加载更早的组员」就把下一页
///   要回来（构建到它才要，不构建不要），加载失败那行可点重试；
/// - **滚动事件到这一层为止**：外层那套坐标 / 预取 / 跟随只认它自己那条列表，
///   窗口里的滚动不该被当成"用户上滚了正文"。
class _RunMemberWindow extends StatefulWidget {
  const _RunMemberWindow({
    super.key,
    required this.height,
    required this.members,
    required this.total,
    required this.hasMore,
    required this.loading,
    required this.error,
    required this.onLoadMore,
    required this.onRetry,
    required this.itemBuilder,
  });

  /// 窗口高度（逻辑像素；由 `_memberWindowHeight` 算好）
  final double height;

  /// 已到货的组员（**最旧在前**，与 [RunSummary.members] 同序）
  final List<ChatMessage> members;

  /// 组里组员总数（含还没到货的）
  final int total;
  final bool hasMore;
  final bool loading;
  final String error;
  final VoidCallback onLoadMore;
  final VoidCallback onRetry;

  /// 画第 `index` 条组员（下标同 [members]，最旧在前）
  final Widget Function(BuildContext context, int index) itemBuilder;

  @override
  State<_RunMemberWindow> createState() => _RunMemberWindowState();
}

/// 窗口自己的滚动控制器：配一个自定义 [ScrollPosition]，把"弹性空滚一截"封成
/// public 方法（[forcePixels] / [goBallistic] 都是 @protected，只能在 ScrollPosition
/// 子类内部调）。
class _RunWindowController extends ScrollController {
  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    return _RunWindowPosition(
      physics: physics,
      context: context,
      oldPosition: oldPosition,
    );
  }

  /// 从当前位置推 `delta` 像素（可越过边界）并启动弹簧回弹
  void bounceBy(double delta) => (position as _RunWindowPosition).bounceBy(delta);
}

class _RunWindowPosition extends ScrollPositionWithSingleContext {
  _RunWindowPosition({
    required super.physics,
    required super.context,
    super.oldPosition,
  });

  /// 在子类内部调 protected 成员：先越界，再用弹簧弹回（Bouncing 物理下
  /// applyBoundaryConditions 返回 0，forcePixels 真正越过边界；goBallistic(0)
  /// 见到 outOfRange ⇒ 创建 BouncingScrollSimulation 弹回）。
  void bounceBy(double delta) {
    forcePixels(pixels + delta);
    goBallistic(0.0);
  }
}

class _RunMemberWindowState extends State<_RunMemberWindow> {
  final _RunWindowController _controller = _RunWindowController();

  /// 已经为"要下一页"安排过一次（同帧去重）
  bool _requestScheduled = false;

  /// 撞边界后的**弹性空滚**阶段：0 = 没在边界（窗口照常滚）；1 = 已推了一截越界、
  /// 正在弹回（外层不许动）；2 = 弹回完成（用户再滚 ⇒ 放行外层）。
  ///
  /// 用户 2026-12-06：「滚动到底时往下滚空的滚一部分（弹性地滚），滚完用户就知道
  /// 到底了，弹性复原后再滚就外层滚」。
  int _edgePhase = 0;

  /// 橡皮筋最多空滚这么多逻辑像素（与 [BouncingScrollPhysics] 的弹簧一起给"到底"感）
  static const double _kBounceExtent = 72;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// 滚轮仲裁（见 [_edgePhase] 的三段口径）。
  ///
  /// Flutter 的滚轮是 [PointerSignalEvent]：沿命中路径分发给路径上**每一个**
  /// Scrollable，谁能滚谁先向 [PointerSignalResolver] 报名（first wins，最深命中
  /// 的先注册）。本 Listener 包在窗口 Scrollable 的**父层**，注册顺序排在"窗口自己
  /// 的 Scrollable"之后、"外层中栏列表"之前，正好卡在中间：
  /// - 窗口还能滚（phase 0）⇒ 窗口 Scrollable 已报名，我们的 `register` 被忽略
  ///   （窗口照常滚，外层也拿不到事件）；
  /// - 撞边界第一发（phase 0→1）⇒ 我们抢注 handler，用 `forcePixels` 把窗口推一截
  ///   越界 + `goBallistic(0)` 做弹簧回弹（用户看见"空滚一截又弹回"＝到底了），外层不动；
  /// - 弹回完成（收到窗口自己的 `ScrollEndNotification` 且 !outOfRange ⇒ phase 2）后再
  ///   滚 ⇒ 我们不注册，事件落到外层列表，外层这才跟着滚。
  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent ||
        !_controller.hasClients ||
        event.scrollDelta.dy == 0) {
      return;
    }
    final ScrollPositionWithSingleContext position =
        _controller.position as ScrollPositionWithSingleContext;
    // 窗口是 reverse 列表：框架对滚轮 delta 取反（与 Scrollable._pointerSignalEventDelta
    // 同口径），这里也要取反才对得上它的边界判定。
    final double delta = -event.scrollDelta.dy;
    final double target = (position.pixels + delta)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    final bool atBoundary = (target - position.pixels).abs() < 0.5;
    if (!atBoundary) {
      // 窗口自己能滚：回到 phase 0（反向滚回窗口内也算）
      _edgePhase = 0;
      return;
    }
    if (_edgePhase != 0) {
      // phase 1（弹回中）吞掉；phase 2（已弹回）放行给外层
      if (_edgePhase == 1) {
        GestureBinding.instance.pointerSignalResolver.register(event, (_) {
          event.respond(allowPlatformDefault: false);
        });
      }
      return;
    }
    // first hit：推一截越界做弹性空滚（受 _kBounceExtent 限制）
    _edgePhase = 1;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      final double base = position.pixels;
      final double overscrolled = (base + delta)
          .clamp(base - _kBounceExtent, base + _kBounceExtent)
          .toDouble();
      _controller.bounceBy(overscrolled - base);
      event.respond(allowPlatformDefault: false);
    });
  }

  /// 窗口自己的滚动结束（含弹簧回弹收尾）⇒ 从 phase 1 进到 phase 2（下次放行外层）。
  bool _onWindowScrollNotification(ScrollNotification notification) {
    if (notification is ScrollEndNotification &&
        _edgePhase == 1 &&
        _controller.hasClients &&
        !_controller.position.outOfRange) {
      _edgePhase = 2;
    }
    // 窗口里的滚动通知到这一层为止，不算"用户上滚了正文"
    return true;
  }

  /// 最旧端那行被构建出来 ⇒ 帧后要下一页（build 里不改数据）。
  void _scheduleMore() {
    if (_requestScheduled) return;
    _requestScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _requestScheduled = false;
      if (!mounted) return;
      if (widget.hasMore && !widget.loading && widget.error.isEmpty) {
        widget.onLoadMore();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final int memberCount = widget.members.length;
    // 最旧端那行状态：还有更早的 / 正在拉 / 拉失败
    final bool showStatus =
        widget.hasMore || widget.loading || widget.error.isNotEmpty;
    final int count = memberCount + (showStatus ? 1 : 0);
    if (count == 0) return SizedBox(height: widget.height);
    return SizedBox(
      height: widget.height,
      child: ClipRect(
        // 滚轮仲裁：比窗口 Scrollable 浅一层、比外层中栏列表深一层（见方法注释）
        child: Listener(
          onPointerSignal: _onPointerSignal,
          child: NotificationListener<ScrollNotification>(
            onNotification: _onWindowScrollNotification,
            child: ScrollConfiguration(
              behavior:
                  ScrollConfiguration.of(context).copyWith(scrollbars: false),
              child: ListView.builder(
                key: const ValueKey<String>('run-window-list'),
                controller: _controller,
                primary: false,
                reverse: true,
                padding: EdgeInsets.zero,
                // Bouncing：applyBoundaryConditions 返回 0 ⇒ 允许 forcePixels 推到边界外，
                // goBallistic(0) 再用弹簧把它弹回来（到底的"空滚一截"）
                physics: const BouncingScrollPhysics(),
                itemCount: count,
                itemBuilder: (BuildContext context, int i) {
                  if (i >= memberCount) {
                    // reverse 列表里它是**最后一项** = 屏幕最上面 = 最旧端
                    if (widget.hasMore &&
                        !widget.loading &&
                        widget.error.isEmpty) {
                      _scheduleMore();
                    }
                    return _buildStatusRow(context);
                  }
                  return widget.itemBuilder(context, memberCount - 1 - i);
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 最旧端那行状态：加载中 / 失败可重试 / 上滑加载更早的组员。
  Widget _buildStatusRow(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool failed = widget.error.isNotEmpty && !widget.loading;
    final String text;
    if (widget.loading) {
      text = '正在加载更早的组员…';
    } else if (failed) {
      text = '组员加载失败，点击重试';
    } else {
      text = '上滑加载更早的组员（还有 ${math.max(0, widget.total - widget.members.length)} 条）';
    }
    final Widget row = SizedBox(
      height: _visualStatusHeight,
      child: Row(
        children: <Widget>[
          Icon(
            widget.loading
                ? Icons.sync
                : (failed ? Icons.error_outline : Icons.expand_less),
            size: 14,
            color: cs.onSurfaceVariant,
          ),
          const SizedBox(width: 6),
          Text(
            text,
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
    if (!failed) return TimelineIndent(child: row);
    return TimelineIndent(
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: widget.onRetry,
        child: row,
      ),
    );
  }
}
