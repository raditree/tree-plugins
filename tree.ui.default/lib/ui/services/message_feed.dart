/// 中栏消息流的**反向窗口模型**（路线 2，用户 2026-11-22 拍板）。
///
/// 与旧的「全局槽位表」的区别（旧模型见 `docs/scroll-model-rewrite-recon.md` §1）：
///
/// - 列表是 `reverse: true`，**局部下标 0 = 最新一条**；`rows[i]` 向旧递增；
/// - 已渲染内容恒为一段**连续**的全局下标区间（不打洞、不画占位槽）；
/// - 更旧的页只追加在 `rows` 末尾 ⇒ 已布局子项的 `scrollOffset` 不变，**零补偿**；
/// - 全局下标**存在每一行上**（[FeedRow.globalIndex]），滑块的"位置/长度"、定位、
///   裁剪都读它，不再由"槽位下标 × 占位高度"估算；
/// - 阅读模式（列表 `pixels > 0`）下尾巴被**冻结**：新消息、视口下方的增量先进
///   缓冲，回到尾部时一次性合并——否则它们会把正在读的那一段顶走。
///
/// 这个类只是**模型**：不做 IO、不碰 Widget；单测直接钉在它上面
/// （见 `test/message_feed_test.dart`）。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../models/message.dart';

/// 一段连续的下标区间：`[from, to)`（左闭右开，与 `sublist` 同口径）。
@immutable
class MessageRange {
  const MessageRange(this.from, this.to);

  final int from;
  final int to;

  bool get isEmpty => to <= from;
  int get length => to <= from ? 0 : to - from;
  bool contains(int index) => index >= from && index < to;

  @override
  bool operator ==(Object other) =>
      other is MessageRange && other.from == from && other.to == to;

  @override
  int get hashCode => Object.hash(from, to);

  @override
  String toString() => '[$from, $to)';
}

/// 视口（当前窗口）在**整份历史**里的坐标（全局下标）。
///
/// 它是右侧滑块几何的唯一输入：列表每帧把"真正显示在视口里的首/末全局下标"
/// 算成它，拇指监听它（滚动时只重绘拇指，不重建列表）。
@immutable
class MessageWindowCoordinate {
  const MessageWindowCoordinate({
    required this.first,
    required this.last,
    required this.total,
    this.scrollDirection = 0,
    this.rendered,
  });

  /// 视口内第一条的全局下标（-1 = 还没量出来）。
  final int first;

  /// 视口内最后一条的全局下标。
  final int last;

  /// 整份会话的条数（= [MessageFeed.total]）。
  final int total;

  /// 本帧滚动方向（-1 上 / +1 下 / 0 没动）。
  ///
  /// 不参与 [==]（它只是随包带来的提示，不该单独触发一次坐标广播）。
  final int scrollDirection;

  /// 真正**画在屏幕上**的条数（null = 没量 / 按 [first]..[last] 的跨度算）。
  ///
  /// 折叠组整段只画一行，却占几十个下标：滑块长度必须按这个数算。
  final int? rendered;

  /// 还没量出来（首帧之前）。
  static const MessageWindowCoordinate unknown = MessageWindowCoordinate(
    first: -1,
    last: -1,
    total: 0,
  );

  bool get known => first >= 0 && last >= first;

  int get visible {
    if (!known) return 0;
    final int? drawn = rendered;
    if (drawn != null && drawn > 0) return drawn;
    return last - first + 1;
  }

  /// 滑块能指到的**最靠后全局下标**：`total - 看得见的条数`。
  int get lastSeekable {
    if (total <= 0) return 0;
    final int v = visible <= 0 ? 1 : visible;
    return (total - v).clamp(0, total - 1);
  }

  bool containsIndex(int index) => known && index >= first && index <= last;

  @override
  bool operator ==(Object other) =>
      other is MessageWindowCoordinate &&
      other.first == first &&
      other.last == last &&
      other.total == total &&
      other.rendered == rendered;

  @override
  int get hashCode => Object.hash(first, last, total, rendered);

  @override
  String toString() => 'MessageWindowCoordinate([$first,$last] of $total)';
}

/// 拖拽/点击落点的**反馈校正器**（纯逻辑，单测直接钉）。
///
/// `pixels ↔ 全局下标` 只是估算（已加载行高度各异、未构建行按平均高）：
/// 每次观测到 `(实际下标, 实际像素)` 就用它反推这一带的真实步长（割线法），
/// 下一次跳得更准；最多 [maxAttempts] 次、落在 [tolerance] 条之内就收手。
///
/// **不和用户抢**：调用方在用户一有新的滚动/拖拽/按键时就把它丢掉。
class MessageSeekCorrection {
  MessageSeekCorrection({
    required this.target,
    required double step,
    this.maxAttempts = 3,
    this.tolerance = 3,
  }) : _step = step > 0 ? step : 1;

  final int target;
  final int maxAttempts;
  final int tolerance;

  double _step;
  int _attempts = 0;
  bool _finished = false;
  int? _lastLanded;
  double? _lastPixels;

  bool get finished => _finished;
  int get attempts => _attempts;
  double get step => _step;

  /// 观测一次落点：返回**下一次该跳到的像素**；null = 到位 / 放弃 / 没有新信息。
  double? observe({required int landed, required double pixels}) {
    if (_finished) return null;
    if ((landed - target).abs() <= tolerance) {
      _finished = true;
      return null;
    }
    final int? prevLanded = _lastLanded;
    final double? prevPixels = _lastPixels;
    // 落点与上次一模一样 = 跳不动了（贴到边界 / 目标在那一段外）：收手，别空转。
    if (prevLanded == landed &&
        prevPixels != null &&
        (prevPixels - pixels).abs() < 0.5) {
      _finished = true;
      return null;
    }
    if (prevLanded != null && prevPixels != null && landed != prevLanded) {
      final double observed = (pixels - prevPixels) / (landed - prevLanded);
      if (observed.isFinite && observed.abs() > 1) _step = observed.abs();
    }
    _lastLanded = landed;
    _lastPixels = pixels;
    if (_attempts >= maxAttempts) {
      _finished = true;
      return null;
    }
    _attempts++;
    return pixels + (target - landed) * _step;
  }
}

/// 一页补多少条：**页大小 = 视口外多留 = 末尾常驻**，三个口径同一个数。
///
/// 用户 2026-10-04：「现在中间页懒加载 +-200 条消息，有点卡，改 +-50 条」。
/// 取 **51** 是刻意的怪数：50 在这个仓库里到处都是（行数、超时、上限），
/// 51 才能让"窗口半径"在任何一次 `grep` 里一眼认出来。
const int kMessageWindowRadius = 51;

/// **首屏一次拉多少条显示行**（更早段由向上分页补拉）。
///
/// 为什么不是"整份会话一次拉满"：窗口化列表要跳到末尾时必须从下标 0 顺序布局
/// 到落点，几千条真消息 = 每条都要建 Markdown/工具卡 → 主线程被占住几十秒，
/// Windows 直接判 AppHang 关掉进程（现场：7,578 条会话打开即挂死）。
const int kInitialDisplayRows = 200;

/// 已渲染窗口的行数上限（超出后裁掉离视口远的旧侧；新侧只在必要时"落后裁剪"）。
///
/// 与 F3 显示缓存上限同源：显示行本身不含工具详细数据，2000 条是轻量的；
/// 反向列表不会"从 0 顺序布局全表"，所以内存不是主风险。
const int kMessageFeedMaxRows = 2000;

/// 单元模式下窗口里最多保留多少个**单元**（一单元 = 一条消息或一个折叠组）。
///
/// 单元的粒度比显示行大（一个 run 单元可能含几十条工具行），所以上限比
/// [kMessageFeedMaxRows] 小一个量级；与 [kMessageWindowRadius] 一起约束窗口。
const int kMessageFeedMaxUnits = 400;

/// 一个折叠组（run）的摘要：unit 端点的 `kind == run` 那一项。
///
/// 折叠态只需要计数与 seq 区间；组员显示行按 [runId] 由
/// `GET /api/conversations/{agentId}/runs/{runId}` 按需拉（Task 4）。
/// 组员缓存**挂在摘要上**（不建全局缓存）：窗口淘汰该单元时缓存一起走。
class RunSummary {
  RunSummary({
    required this.runId,
    required this.fromSeq,
    required this.toSeq,
    required this.toolCount,
    required this.thinkingCount,
    required this.messageCount,
    required this.toolCountsByName,
    required this.anchorId,
  });

  /// 单元 id（`run:<fromSeq>-<toSeq>`），与后端 `unit_id` 同源。
  final String runId;

  final int fromSeq;
  final int toSeq;

  /// 组内工具条数（不含思考）。
  final int toolCount;

  /// 组内思考段条数。
  final int thinkingCount;

  /// 组内显示行总数（工具 + 思考）。
  final int messageCount;

  /// 按工具原始名计数；渲染侧转成中文短名再合并。
  final Map<String, int> toolCountsByName;

  /// 控制条锚点（组首那条消息 id），展开/定位用。
  final String anchorId;

  /// 已拉回的组员显示行（**最旧在前**，与服务端 seq 升序一致）。
  final List<ChatMessage> members = <ChatMessage>[];

  /// **实时并入的尾段**（最旧在前）：紧邻本组、由实时帧到达的组员。
  ///
  /// 它们不属于本 run 单元的服务端 seq 区间（服务端快照拍在它们到达之前），
  /// 所以**不进** [members]：后者那套分页状态（`membersLoaded` / `offset` /
  /// `membersHasMore`）只描述服务端那一截。视觉投影把「紧挨着服务端 run 单元的
  /// 实时连续工具/思考行」并进这一组（一根控制条），而不是另开一根相邻的
  /// 折叠条——现场症状见 `message_list.dart` 的 `_buildVisualRows`。
  final List<ChatMessage> liveTail = <ChatMessage>[];

  /// 全组组员（最旧在前）：服务端组员（可能只到了前几页）+ 实时尾段。
  Iterable<ChatMessage> get allMembers sync* {
    yield* members;
    yield* liveTail;
  }

  /// 全组组员总数：服务端摘要的条数 + 实时尾段。
  int get totalMessageCount =>
      math.max(messageCount, members.length) + liveTail.length;

  /// 全组工具条数（服务端摘要 + 实时尾段）。
  int get allToolCount {
    int n = toolCount;
    for (final ChatMessage m in liveTail) {
      if (m.kind != 'thinking') n++;
    }
    return n;
  }

  /// 全组思考段条数（服务端摘要 + 实时尾段）。
  int get allThinkingCount {
    int n = thinkingCount;
    for (final ChatMessage m in liveTail) {
      if (m.kind == 'thinking') n++;
    }
    return n;
  }

  /// 全组按工具名计数（服务端摘要 + 实时尾段）。
  Map<String, int> get allToolCountsByName {
    if (liveTail.isEmpty) return toolCountsByName;
    final Map<String, int> counts = <String, int>{...toolCountsByName};
    for (final ChatMessage m in liveTail) {
      if (m.kind == 'thinking') continue;
      final String name = m.toolName ?? '';
      counts[name] = (counts[name] ?? 0) + 1;
    }
    return counts;
  }

  /// 组员分页状态（Task 4：按需加载）。
  bool membersLoaded = false;
  bool membersHasMore = false;
  bool membersLoading = false;
  String membersError = '';
  int membersTotal = 0;

  factory RunSummary.fromJson(Map<String, dynamic> json) {
    final Map<String, int> counts = <String, int>{};
    final Object? raw = json['tool_counts_by_name'];
    if (raw is Map<dynamic, dynamic>) {
      for (final MapEntry<dynamic, dynamic> e in raw.entries) {
        counts['${e.key}'] = (e.value as num?)?.toInt() ?? 0;
      }
    }
    return RunSummary(
      runId: json['unit_id'] as String? ?? json['run_id'] as String? ?? '',
      fromSeq: (json['from_seq'] as num?)?.toInt() ?? 0,
      toSeq: (json['to_seq'] as num?)?.toInt() ?? 0,
      toolCount: (json['tool_count'] as num?)?.toInt() ?? 0,
      thinkingCount: (json['thinking_count'] as num?)?.toInt() ?? 0,
      messageCount: (json['message_count'] as num?)?.toInt() ?? 0,
      toolCountsByName: counts,
      anchorId: json['anchor_id'] as String? ?? '',
    );
  }
}

/// 反向窗口里的一行：消息 + 它在**整份历史**里的全局下标。
///
/// - raw 模式：一行 = 一条显示行（[message] 非空），[globalIndex] = 原始行下标；
/// - unit 模式：[run] 非空的行是一个折叠组单元（[message] 为空），
///   [globalIndex] = **单元**下标；普通消息单元仍然带 [message]。
class FeedRow {
  FeedRow({
    required this.message,
    required this.globalIndex,
    this.run,
    this.unitId = '',
    this.span = 1,
  });

  /// 消息对象（原地可变的流式正文 / 工具状态都写在它上面）。
  ChatMessage? message;

  /// 全局下标（raw 模式 = 显示行下标；unit 模式 = 单元下标）。
  final int globalIndex;

  /// 折叠组摘要（unit 模式下的 run 单元；其余为 null）。
  final RunSummary? run;

  /// unit 模式下这一行的单元 id（`msg:<id>` / `run:a-b`）。
  final String unitId;

  /// 这一行覆盖的原始显示行数（run = 组员数；消息 = 1）。
  final int span;

  /// 按 id 索引用的 id（run 单元取锚点 id）。
  String get indexedId => message?.id ?? run?.anchorId ?? '';
}

/// 见文件头：最新在前的连续窗口 + 尾巴缓冲。
class MessageFeed {
  final List<FeedRow> _rows = <FeedRow>[];
  final List<FeedRow> _buffered = <FeedRow>[];
  final Map<String, FeedRow> _byId = <String, FeedRow>{};
  final Map<String, String> _pendingChunks = <String, String>{};

  int _serverTotal = 0;

  /// 当前窗口是否由**单元**组成（主消息流走 `/units`；队友窗口/回退走 raw）。
  bool _unitMode = false;

  /// 是否单元模式（列表据此选择 `_visualRows` 投影）。
  bool get unitMode => _unitMode;

  /// 单元模式下窗口里最旧的单元 id（`before=` 游标；raw 模式为空）。
  String get oldestUnitId =>
      _unitMode && _rows.isNotEmpty ? _rows.last.unitId : '';

  /// 单元模式下窗口里最新的单元 id（排障 / 断点用）。
  String get newestUnitId =>
      _unitMode && _rows.isNotEmpty ? _rows.first.unitId : '';

  /// 视口里第一条的**局部**下标（-1 = 还没量出来）。冻结判据用它。
  int _visibleFirstLocal = -1;

  /// 视口是否停在**滚动原点**（`pixels <= 0.5`）。
  ///
  /// 反向列表里原点 = 窗口自己的最新端。这个值由列表**按位置报告**
  /// （[observeViewportAtOrigin]），模型自己不猜像素。
  bool _viewportAtOrigin = true;

  /// 是否跟随（贴底）。**只读推导量，不是状态**（S5）。
  ///
  /// `视口在原点 && 窗口贴住会话最新端（忽略尾巴缓冲）`——两个观测量一乘，
  /// 没有任何"上一帧留下的意图"：定位到中段（窗口不在尾部）时 pixels=0 也不算跟随，
  /// 贴底时哪怕刚做完一次程序化跳转也算跟随（因素 1-01/2-11/4-02）。
  bool get following => _viewportAtOrigin && atTailIgnoringBuffer;

  /// 列表把"视口是不是停在原点"报过来（只写观测，不写意图）。
  ///
  /// 返回 true = [following] **变了**（调用方据此重建按钮显隐；变真时先合并尾巴缓冲）。
  bool observeViewportAtOrigin(bool value) {
    final bool before = following;
    _viewportAtOrigin = value;
    return before != following;
  }

  /// 更旧的方向已经到底（服务端 `has_more=false` / 全局下标 0 已加载）。
  bool exhausted = false;

  /// 缺口所在的全局下标（`-1` = 没有缺口）。
  ///
  /// 补页接不上时**保留窗口**、只在这里记一笔：列表在最旧端画一行"缺页占位"，
  /// 面板按退避重试。以前失败是一次性 `at=` 自愈、再失败就**整窗重载末尾页**
  /// （用户正读到的地方被一把甩回底部，因素 2-01）——那条路已删除。
  int _gapAt = -1;

  /// 最旧端有一页没接上（缺口占位要画出来）。
  bool get hasGap => _gapAt >= 0;

  /// 缺口的位置（全局下标；没有缺口时是 [oldestIndex]）。
  int get gapAt => _gapAt >= 0 ? _gapAt : oldestIndex;

  /// 记一笔缺口（[at] 缺省 = 窗口最旧端）。
  void markGap([int? at]) => _gapAt = at ?? oldestIndex;

  /// 缺口补上了。
  void clearGap() => _gapAt = -1;

  /// 整窗重置的次数（列表据此把视口跳回底部）。
  int resetStamp = 0;

  /// 请求"回到底部"的次数（一次性 token：列表看到它变了就跳一次，不残留）。
  int jumpStamp = 0;

  /// 请列表把视口放回最新端（换视角 / 重载失败兜底这类"没有新窗口"的跳底）。
  ///
  /// 与 `resetAround`（定位重锚）刻意分开：那个**不许**跳底，否则刚换完目标页
  /// 就会被拽回最新端。
  void requestJumpToNewest() => jumpStamp++;

  /// 已渲染行（**最新在前**）。
  List<FeedRow> get rows => _rows;

  /// 窗口里有没有任何内容（含缓冲）。
  bool get isEmpty => _rows.isEmpty && _buffered.isEmpty;
  bool get isNotEmpty => !isEmpty;

  /// 整份会话的条数（滑块分母）：服务端 total 与本地在途/缓冲取大。
  int get total => math.max(_serverTotal, _baseGlobal + _buffered.length);

  /// 窗口里最旧一条的全局下标。
  int get oldestIndex => _rows.isEmpty ? 0 : _rows.last.globalIndex;

  /// 窗口里最新一条的全局下标（-1 = 空）。
  int get newestIndex => _rows.isEmpty ? -1 : _rows.first.globalIndex;

  /// 能不能再向上补页。
  bool get hasOlder => _rows.isNotEmpty && !exhausted && oldestIndex > 0;

  /// 窗口是否**贴住会话最新端**（没有更新的消息留在窗口外）。
  bool get atTail =>
      _buffered.isEmpty && _rows.isNotEmpty && newestIndex >= total - 1;

  /// 窗口是否贴住最新端，**忽略尾巴缓冲**（缓冲里只是还没合并回来的在途新消息）。
  ///
  /// 用户滚回底部（`pixels == 0`）时按它判定"该恢复跟随"：若仍用 [atTail]，
  /// 只要缓冲非空就永远判不贴底 ⇒ 缓冲永不合并、跟随不恢复（2026-11-25 真机报告）。
  ///
  /// **空窗口算贴尾**（2026-12-13）：窗口一行都没渲染时，外面没有比它更旧的内容
  /// 值得保护，所以它在"会话最新端"上。
  ///
  /// 为什么曾经写 `_rows.isNotEmpty && …`（`78aa5c6`，车道 P 热修 H4）：那是为了修
  /// "定位重锚被误判成贴尾"。但那个条件把**空会话装配阶段**一起否掉了，于是：
  /// 空会话 ⇒ `_rows` 空 ⇒ 这里恒假 ⇒ `following` 恒假 ⇒ [appendTail] 把每条新消息
  /// 都塞进 `_buffered`；而缓冲合并只发生在 `following` 翻转的那条路上（见
  /// `message_list.dart` 的 `_flushCoordinate`）⇒ **自锁**：不合并 `_rows` 就永远空，
  /// 于是只可能靠用户手点「回到底部 · N 条新消息」打破。这就是"第一次输入之后
  /// 消息不上屏"。
  ///
  /// 重锚那条约束仍然成立：重锚时 `_rows` 非空（它是换一段窗口，不是清空），
  /// 所以这里的行为与热修 H4 逐字一致。
  bool get atTailIgnoringBuffer =>
      _rows.isEmpty || newestIndex >= total - 1 - bufferedCount;

  /// 尾巴缓冲里积压的新消息条数（阅读模式下角标用）。
  int get bufferedCount => _buffered.length;

  /// 已渲染 + 缓冲的全部消息（**最旧在前**，旧 `loadedList` 口径）。
  List<ChatMessage> get loadedList => <ChatMessage>[
        for (int i = _rows.length - 1; i >= 0; i--)
          if (_rows[i].message != null) _rows[i].message!,
        for (int i = _buffered.length - 1; i >= 0; i--)
          if (_buffered[i].message != null) _buffered[i].message!,
      ];

  /// 插到最新端（局部下标 0）并登记 id。
  void _insertNewest(FeedRow row) {
    _rows.insert(0, row);
    final String? id = row.message?.id;
    if (id != null && id.isNotEmpty) _byId[id] = row;
  }

  /// 窗口最新端之后的下一个全局下标（缓冲按它顺延）。
  int get _baseGlobal => _rows.isEmpty ? 0 : _rows.first.globalIndex + 1;

  /// 新行该拿的全局下标：**紧贴窗口最新端**，不看服务端 total（S6，因素 1-02）。
  ///
  /// 以前是 `max(serverTotal, base)`：服务端 total 领先窗口时（漏帧 / 只在末尾页
  /// 出现的系统消息）就给新行一个**跳格**的下标，窗口中间留出空洞 ⇒
  /// `localOfGlobal` / 滑块 / 定位 / 裁剪的映射整段偏（TC-SC-14）。
  int get _nextGlobal => _baseGlobal + _buffered.length;

  FeedRow? rowAt(int localIndex) =>
      localIndex >= 0 && localIndex < _rows.length ? _rows[localIndex] : null;

  ChatMessage? at(int localIndex) => rowAt(localIndex)?.message;

  int globalOfLocal(int localIndex) =>
      _rows[localIndex].globalIndex;

  /// 全局下标 → 局部下标（-1 = 不在窗口里）。
  int localOfGlobal(int globalIndex) {
    if (_rows.isEmpty) return -1;
    final int local = _rows.first.globalIndex - globalIndex;
    return local >= 0 && local < _rows.length ? local : -1;
  }

  int indexOfId(String id) {
    if (id.isEmpty) return -1;
    final FeedRow? row = _byId[id];
    if (row == null) return -1;
    return _rows.indexOf(row);
  }

  ChatMessage? byId(String id) => _byId[id]?.message;

  bool containsId(String id) => id.isNotEmpty && _byId.containsKey(id);

  /// 整窗清空（换 agent / 换会话 / 清空重拉）。
  void clear() {
    _rows.clear();
    _buffered.clear();
    _byId.clear();
    _pendingChunks.clear();
    _serverTotal = 0;
    _visibleFirstLocal = -1;
    // 新窗口的视口还没量过：先认为它在原点，列表下一帧就会报真值。
    _viewportAtOrigin = true;
    exhausted = false;
    _unitMode = false;
    resetStamp++;
  }

  /// 末尾页落地：窗口换成这一页（首屏 / 回到底部 / 重载末尾共用）。
  ///
  /// [hasMore] = 服务端 `has_more`：**有它就以它为准**判"更旧的方向到头了"，
  /// 没有才退回"空页 / 下标 0"的推断（S6：`exhausted` 不再靠猜）。
  void resetTail({
    required int offset,
    required int total,
    required List<ChatMessage> messages,
    bool? hasMore,
  }) {
    clear();
    _serverTotal = total;
    for (int i = 0; i < messages.length; i++) {
      _insertNewest(FeedRow(
        message: messages[i],
        globalIndex: offset + i,
      ));
    }
    exhausted = hasMore != null
        ? !hasMore
        : (messages.isEmpty || offset <= 0);
    jumpStamp++;
  }

  /// 定位重锚：窗口换成含目标的那一页（不贴底，交给列表按 id 定位）。
  void resetAround({
    required int offset,
    required int total,
    required List<ChatMessage> messages,
    bool? hasMore,
  }) {
    clear();
    _serverTotal = total;
    for (int i = 0; i < messages.length; i++) {
      _insertNewest(FeedRow(
        message: messages[i],
        globalIndex: offset + i,
      ));
    }
    exhausted = hasMore != null
        ? !hasMore
        : (messages.isEmpty || offset <= 0);
  }

  /// **单元模式**的末尾页：窗口换成这一页单元（首屏 / 回到底部 / 重载末尾共用）。
  ///
  /// [units] 按**最旧在前**排列（与服务端页序一致），每行的 [FeedRow.globalIndex]
  /// 必须是 `offset + 页内下标`（单元下标）。`total` / `offset` / `has_more` 都以
  /// 单元计；跨页的 run 由服务端整段摘要，客户端不再重算边界。
  void resetTailUnits({
    required int offset,
    required int total,
    required List<FeedRow> units,
    bool? hasMore,
  }) {
    clear();
    _unitMode = true;
    _serverTotal = total;
    for (final FeedRow row in units) {
      _insertNewest(row);
    }
    exhausted = hasMore != null
        ? !hasMore
        : (units.isEmpty || offset <= 0);
    jumpStamp++;
  }

  /// 定位重锚（单元模式）：窗口换成含目标的那一页（不贴底）。
  void resetAroundUnits({
    required int offset,
    required int total,
    required List<FeedRow> units,
    bool? hasMore,
  }) {
    clear();
    _unitMode = true;
    _serverTotal = total;
    for (final FeedRow row in units) {
      _insertNewest(row);
    }
    exhausted = hasMore != null
        ? !hasMore
        : (units.isEmpty || offset <= 0);
  }
  ///
  /// 跟随：直接插到最前；阅读：进缓冲（否则会把用户正在读的那一段顶走）。
  void appendTail(ChatMessage message) {
    final FeedRow row = FeedRow(
      message: message,
      globalIndex: _nextGlobal,
      unitId: 'msg:${message.id}',
    );
    if (!following) {
      _buffered.insert(0, row);
      if (message.id.isNotEmpty) _byId[message.id] = row;
      return;
    }
    _insertNewest(row);
  }

  /// 向上补页：成功与否由连续性校验决定。
  ///
  /// 失败 = **一行都不改**（调用方保留窗口、在最旧端记一笔缺口并退避重试；
  /// 不再整窗重载）。
  ///
  /// [offset] 是这一页第一条的全局下标，[messages] 按**最旧在前**；
  /// [hasMore] 是服务端 `has_more`（有它就以它为准，S6）。
  bool appendOlder({
    required int offset,
    required int total,
    required List<ChatMessage> messages,
    bool? hasMore,
  }) {
    _serverTotal = math.max(_serverTotal, total);
    if (messages.isEmpty) {
      exhausted = true;
      return true;
    }
    if (_rows.isEmpty) return false;
    if (offset + messages.length != oldestIndex) return false;
    for (int i = messages.length - 1; i >= 0; i--) {
      final FeedRow row = FeedRow(
        message: messages[i],
        globalIndex: offset + i,
        unitId: 'msg:${messages[i].id}',
      );
      _rows.add(row);
      if (row.message!.id.isNotEmpty) _byId[row.message!.id] = row;
    }
    clearGap();
    if (oldestIndex <= 0) {
      exhausted = true;
    } else if (hasMore != null) {
      exhausted = !hasMore;
    }
    return true;
  }

  /// **单元模式**的向上补页：连续性与 raw 同口径（单元下标接得上才收）。
  ///
  /// [units] 按**最旧在前**，`globalIndex` = `offset + 页内下标`。
  bool appendOlderUnits({
    required int offset,
    required int total,
    required List<FeedRow> units,
    bool? hasMore,
  }) {
    _serverTotal = math.max(_serverTotal, total);
    if (units.isEmpty) {
      exhausted = true;
      return true;
    }
    if (_rows.isEmpty) return false;
    if (offset + units.length != oldestIndex) return false;
    for (int i = units.length - 1; i >= 0; i--) {
      _rows.add(units[i]);
      final String? id = units[i].message?.id;
      if (id != null && id.isNotEmpty) _byId[id] = units[i];
    }
    clearGap();
    if (oldestIndex <= 0) {
      exhausted = true;
    } else if (hasMore != null) {
      exhausted = !hasMore;
    }
    return true;
  }

  /// 用落库版本替换窗口里同 id 的对象（工具卡恢复结束态 / 流式段收尾）。
  ///
  /// 不在窗口里的 id 忽略（更早的段早已被裁剪，用户下次滑到会重新拉）。
  void replacePersisted({
    required int total,
    required List<ChatMessage> messages,
  }) {
    // unit 模式的 `total` 是单元数，raw 的 `total` 是显示行数：两套分母不能相加。
    if (!_unitMode) _serverTotal = math.max(_serverTotal, total);
    for (final ChatMessage message in messages) {
      final FeedRow? row = _byId[message.id];
      if (row == null) continue;
      row.message = message;
    }
  }

  /// 流式增量：返回 true = 这段正文归本窗口（写进对象或进缓冲）。
  ///
  /// **阅读模式冻结**：局部下标比首个可见行更小（= 在视口下方）的那些行不立刻
  /// 长高——它们一变高就会把上方的内容整体推走（反向布局里 `s_i` 变大）。
  /// 增量记到 [_pendingChunks]，等那一段进入视口或回到尾部时再合并。
  bool appendChunk(String id, String chunk) {
    final FeedRow? row = _byId[id];
    if (row == null || row.message == null) return false;
    final int local = _rows.indexOf(row);
    if (local < 0) {
      // 尾巴缓冲里的新消息：直接写对象（没有渲染，不会位移）
      row.message!.appendContent(chunk);
      return true;
    }
    if (!following && _visibleFirstLocal >= 0 && local < _visibleFirstLocal) {
      _pendingChunks[id] = (_pendingChunks[id] ?? '') + chunk;
      return true;
    }
    row.message!.appendContent(chunk);
    return true;
  }

  /// 列表每帧把"视口里第一条的局部下标"报过来（冻结判据）。
  void setVisibleFirstLocal(int localIndex) {
    if (localIndex == _visibleFirstLocal) return;
    _visibleFirstLocal = localIndex;
    if (localIndex >= 0) _applyPendingFrom(localIndex);
  }

  /// 把 [firstLocal] 及**更旧**（下标更大）那一段的积压增量合并进正文。
  ///
  /// 那一段要么在视口里、要么在视口上方：长高只影响更旧的方向，不会推走用户
  /// 正在读的内容。
  void _applyPendingFrom(int firstLocal) {
    if (_pendingChunks.isEmpty) return;
    for (int i = firstLocal; i < _rows.length; i++) {
      final String id = _rows[i].message?.id ?? '';
      if (id.isEmpty) continue;
      final String? pending = _pendingChunks.remove(id);
      if (pending != null && pending.isNotEmpty) {
        _rows[i].message!.appendContent(pending);
      }
    }
  }

  /// 回到尾部：合并缓冲（返回合并了几条；>0 时列表要跳回底部）。
  ///
  /// 这里**不写 `following`**：它是推导量，合并本身不移动视口——列表把视口送回
  /// 原点后再由 [observeViewportAtOrigin] 自然算出"跟随"。
  int mergeBuffered() {
    _pendingChunks.clear();
    final int merged = _buffered.length;
    if (merged > 0) {
      _rows.insertAll(0, _buffered);
      _buffered.clear();
    }
    if (merged > 0) jumpStamp++;
    return merged;
  }

  /// 旧侧裁剪：只删窗口**最旧**的一段（在视口上方 ⇒ 零补偿）。
  ///
  /// [keepRows] = 至少保留多少行（含视口与末尾）。
  int trimOlder(int keepRows) {
    final int keep = math.max(1, keepRows);
    int removed = 0;
    while (_rows.length > keep) {
      final FeedRow row = _rows.removeLast();
      final String? id = idOf(row);
      if (id != null) _byId.remove(id);
      removed++;
    }
    // **裁掉的旧端还能按 `before=` 游标再取回来**：撤销"更旧方向到底"
    // （否则首屏一次载入整段历史、随后被裁剪后，`hasOlder` 仍是 false
    // ⇒ 列表的最旧端变成**假顶端**，视口卡在半路且不补页——真机会话实测
    // 106 个单元被裁到 52 个，滚到 unit 54 就再也上不去）。
    if (removed > 0 && exhausted && oldestIndex > 0) {
      final bool pageable = _unitMode
          ? _rows.last.unitId.isNotEmpty
          : (_rows.last.message?.id.isNotEmpty ?? false);
      if (pageable) exhausted = false;
    }
    return removed;
  }

  /// 行是否有 id（空 id 的消息与 run 单元不进索引）。
  static String? idOf(FeedRow row) {
    final String id = row.message?.id ?? '';
    return id.isEmpty ? null : id;
  }

  @override
  String toString() =>
      'MessageFeed(rows: ${_rows.length}, buffered: ${_buffered.length}, '
      'window: [$oldestIndex,$newestIndex], total: $total)';
}
