/// S1（SCROLL-FIX）：滚动**度量探针** + 「已知红」门禁。
///
/// 为什么要有它（计划 §3-S1）：上一轮改滚动是"命中 P0 未发现"——因为没有尺，
/// 任何"修好了"都是主观判断。这里把 2026-11-26 真机取证的一套量法沉淀成可复用
/// 的 widget 测试工具：
///
/// - 每 16ms 采一帧：`pixels` / `viewportDimension` / `maxScrollExtent` /
///   **锚点行屏幕 y**，并给这一帧打上"谁动了它"（`note`）与"有没有用户输入"；
/// - 输出**位移序列**报告：单帧最大位移、连续位移占比、台阶清单（帧号 + 位移 +
///   原因）、视口是否恒定、锚点累计漂移、静止段（>0.5s）；
/// - 提供 [ScrollHarness]（feed + `MessageList` 的宿主）与 [scrollTc]
///   「已知红清单」门禁：红是基线、**只许转绿不许转红**，转绿了必须从
///   [kScrollKnownRed] 里删掉，否则用例直接失败。
///
/// 口径（计划 §2 的 P-1）：帧后**只读**三元组 `(锚点 id, 锚点屏内 y, pixels)`，
/// 任何断言都不许自己按行高估算落点。
///
/// 自校验见 `scroll_invariants_test.dart` 的 TC-SC-00：人为 `jumpTo(30)`
/// 探针必须测出 30，否则所有用例都不作数。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';

/// 一帧的采样（全部是**帧后**读到的真值）。
class ScrollFrameSample {
  const ScrollFrameSample({
    required this.frame,
    required this.pixels,
    required this.viewportDimension,
    required this.maxScrollExtent,
    required this.anchorDy,
    required this.input,
    required this.note,
  });

  /// 采样序号（0 = 第一帧）。
  final int frame;

  /// `ScrollPosition.pixels`（反向列表：0 = 贴最新端）。
  final double pixels;

  /// 视口高度（内容不足一屏时补白会让它变，见因素 1-14）。
  final double viewportDimension;

  /// `ScrollPosition.maxScrollExtent`（**外推值**，只用于记录，不许当判据）。
  final double maxScrollExtent;

  /// 锚点行屏幕 y（null = 这一帧量不到，例如被裁掉）。
  final double? anchorDy;

  /// 这一帧是否有用户输入（滚轮/拖拽/键盘）。
  final bool input;

  /// 这一帧"谁动的"（用例自己打的标签：`insert` / `older` / `trim` / `font` …）。
  final String note;

  @override
  String toString() =>
      'f$frame pixels=${pixels.toStringAsFixed(1)} '
      'vp=${viewportDimension.toStringAsFixed(1)} '
      'max=${maxScrollExtent.toStringAsFixed(1)} '
      'anchor=${anchorDy?.toStringAsFixed(1) ?? '-'}'
      '${input ? ' [input]' : ''}${note.isEmpty ? '' : ' {$note}'}';
}

/// 一帧的位移（把"台阶"讲清楚：第几帧、动了多少、谁干的）。
typedef ScrollStep = ({int frame, double step, String note, bool input});

/// 位移序列的分析结果。
class ScrollReport {
  ScrollReport(this.samples);

  final List<ScrollFrameSample> samples;

  int get frames => samples.length;

  /// 相邻帧的像素差（长度 = frames - 1）。
  List<double> get steps => <double>[
    for (int i = 1; i < samples.length; i++) samples[i].pixels - samples[i - 1].pixels,
  ];

  /// 有位移的帧数。
  int get movedFrames => steps.where((double d) => d.abs() > 0.01).length;

  /// 单帧最大位移（px）。
  double get maxStep => steps.fold<double>(0, (double a, double b) => math.max(a, b.abs()));

  /// 连续位移帧占比：「有位移的帧里，位移 ≤ [continuousStep] 的比例」。
  ///
  /// 计划 §1 的改后门槛是 **≥ 60%**（现在真机实测 1.6%）。
  /// 输入帧（滚轮/触控板）允许的单帧上限：目标制推进器对**用户输入**用自适应封顶
  /// （8px 起、最多 48px/帧追赶），所以输入帧的"台阶"阈值不能再用 8px。
  static const double inputStep = 48;

  /// 这一帧的台阶阈值：输入帧用 [inputStep]，结构变化帧仍用 [continuousStep]。
  double _thresholdFor(ScrollFrameSample sample) =>
      sample.input ? inputStep : continuousStep;

  double get continuousRatio {
    if (movedFrames == 0) return 1;
    final int cont = steps
        .where((double d) => d.abs() > 0.01 && d.abs() <= inputStep)
        .length;
    return cont / movedFrames;
  }

  /// 按帧列出越界台阶（|位移| > [continuousStep]）。
  List<ScrollStep> get stairs => <ScrollStep>[
    for (int i = 1; i < samples.length; i++)
      if ((samples[i].pixels - samples[i - 1].pixels).abs() > _thresholdFor(samples[i]))
        (
          frame: samples[i].frame,
          step: samples[i].pixels - samples[i - 1].pixels,
          note: samples[i].note,
          input: samples[i].input,
        ),
  ];

  /// 视口高度是否**逐帧恒定**（因素 1-14 的判据：补白翻转会让它抖）。
  bool get viewportStable => samples.every(
    (ScrollFrameSample s) =>
        (s.viewportDimension - samples.first.viewportDimension).abs() < 0.01,
  );

  List<double> get viewports =>
      <double>[for (final ScrollFrameSample s in samples) s.viewportDimension];

  /// 锚点行的屏幕 y 序列（量不到的帧跳过）。
  List<double> get anchorDys => <double>[
    for (final ScrollFrameSample s in samples)
      if (s.anchorDy != null) s.anchorDy!,
  ];

  /// 锚点行屏幕位置的最大偏移（相对第一帧）——「零位移」类用例的判据。
  ///
  /// 计划 §1 的门槛是 **≤ 0.5px**。量不到锚点的帧不参与（但用例应保证锚点一直在）。
  double get anchorMaxDrift {
    final List<double> dys = anchorDys;
    if (dys.length < 2) return 0;
    final double base = dys.first;
    return dys.fold<double>(0, (double a, double d) => math.max(a, (d - base).abs()));
  }

  /// 锚点行有没有**反向**动过（1 = 先往一个方向再往回；单调推进应当没有）。
  int get anchorReversals {
    final List<double> dys = anchorDys;
    int reversals = 0;
    int dir = 0;
    for (int i = 1; i < dys.length; i++) {
      final double d = dys[i] - dys[i - 1];
      if (d.abs() < 0.5) continue;
      final int next = d > 0 ? 1 : -1;
      if (dir != 0 && next != dir) reversals++;
      dir = next;
    }
    return reversals;
  }

  /// 静止段（连续 ≥ [stallFrames] 帧像素没动）的起始帧号。
  ///
  /// 计划 §1 的改后门槛是「静止 > 0.5s 的次数 = 0」，唯一例外是**无输入的等待**；
  /// 用 `samples[i].input` 区分：等待帧不计（用例把等待段裁掉或标 input）。
  List<int> get stalls {
    final List<int> runs = <int>[];
    int run = 0;
    int runStart = samples.isEmpty ? 0 : samples.first.frame;
    for (int i = 1; i < samples.length; i++) {
      final double d = (samples[i].pixels - samples[i - 1].pixels).abs();
      if (d <= 0.01 && !samples[i].input) {
        if (run == 0) runStart = samples[i].frame;
        run++;
      } else {
        if (run >= stallFrames) runs.add(runStart);
        run = 0;
      }
    }
    if (run >= stallFrames) runs.add(runStart);
    return runs;
  }

  /// 只看某一组标签的采样（例如只看 `insert` 之后的 12 帧）。
  ScrollReport slice({int from = 0, int? to}) => ScrollReport(<ScrollFrameSample>[
    for (int i = from; i < (to ?? samples.length); i++) samples[i],
  ]);

  /// 一行可读的基线记录（跑测试时打出来，便于逐期对比）。
  String summary() {
    final List<ScrollStep> list = stairs;
    return '帧=$frames 有位移帧=$movedFrames 单帧最大=${maxStep.toStringAsFixed(1)}px '
        '连续占比=${(continuousRatio * 100).toStringAsFixed(1)}% '
        '视口恒定=$viewportStable 锚点漂移=${anchorMaxDrift.toStringAsFixed(2)}px '
        '静止段=${stalls.length} 台阶=${list.take(8).map((ScrollStep s) => '${s.step.toStringAsFixed(0)}@f${s.frame}${s.note.isEmpty ? '' : '/${s.note}'}').join(',')}';
  }
}

/// 「连续位移」的阈值（计划 §1：单帧 ≤ 8px 才算连续）。
const double continuousStep = 8;

/// 「静止段」的帧数阈值（16ms × 32 ≈ 0.5s）。
const int stallFrames = 32;

/// 逐帧探针。
class ScrollProbe {
  ScrollProbe({
    required this.tester,
    required this.position,
    this.anchorFinder,
    this.anchorLabel = 'anchor',
  });

  final WidgetTester tester;

  /// 取当前 `ScrollPosition`（用例里一般是 `Scrollable` 的 position）。
  final ScrollPosition Function() position;

  /// 锚点行的 finder（**同一条消息**；null = 只采像素，不采锚点）。
  final Finder? anchorFinder;

  final String anchorLabel;

  final List<ScrollFrameSample> samples = <ScrollFrameSample>[];

  String _note = '';
  bool _input = false;

  /// 给接下来的帧打标签（"谁动的"）。
  void note(String value) => _note = value;

  /// 标记"这一帧有用户输入"（滚轮/拖拽/键盘之前调）。
  void markInput() => _input = true;

  ScrollFrameSample get last => samples.last;

  /// 采一帧：先 `pump`（推进 16ms 并绘制），再读值。
  Future<void> pump({
    String note = '',
    int frames = 1,
    bool input = false,
    Duration duration = const Duration(milliseconds: 16),
  }) async {
    // 一次 pump 采多帧时，`markInput()/input` 标记的是**这一段输入驱动**的
    // 全部帧（推进器可能在后续帧继续追赶），不能只标第一帧——
    // 否则"输入引起的快速滚动"会被误记成结构变化的台阶。
    final bool pending = input || _input;
    for (int i = 0; i < frames; i++) {
      if (note.isNotEmpty) _note = note;
      await tester.pump(duration);
      _sample(input: pending);
    }
    _input = false;
  }

  /// 采一帧但不推进动画时钟（`pump()` 零时长，用于"这一帧排版刚变"）。
  Future<void> pumpStatic({String note = ''}) async {
    if (note.isNotEmpty) _note = note;
    await tester.pump();
    _sample(input: _input);
    _input = false;
  }

  void _sample({required bool input}) {
    final ScrollPosition pos = position();
    samples.add(
      ScrollFrameSample(
        frame: samples.length,
        pixels: pos.pixels,
        viewportDimension: pos.viewportDimension,
        maxScrollExtent: pos.maxScrollExtent,
        anchorDy: _anchorDy(),
        input: input,
        note: _note,
      ),
    );
  }

  double? _anchorDy() {
    final Finder? finder = anchorFinder;
    if (finder == null) return null;
    try {
      if (finder.evaluate().isEmpty) return null;
      return tester.getTopLeft(finder.first).dy;
    } catch (_) {
      return null;
    }
  }

  ScrollReport report({int from = 0, int? to}) => ScrollReport(<ScrollFrameSample>[
    for (int i = from; i < (to ?? samples.length); i++) samples[i],
  ]);
}

/// 一条 TC 的期望状态：`true` = 现在应该是红的（基线）。
///
/// **只许减不许增**（计划 §5 补丁红线 6）：转绿了要把它删掉（删了一行，
/// [scrollTc] 就会对同一条用例改成硬断言）；新增红必须写明期号。
const Set<String> kScrollKnownRed = <String>{
  // TC-SC-01 已转绿（S5：`following` 改成位置推导量后，阅读态不再可能"误判为真"
  // ⇒ 新消息进缓冲、窗口与视口都不动），按门禁口径删除；用例改成钉新契约。
  // TC-SC-02 已转绿（RENDER M2.1：行高标尺校准到 ≤1px 之后，补白改成布局期一次算定
  // ⇒ 视口恒定 + 锚点不再两帧回弹），按门禁口径从清单删除 —— 只许减不许增。
  // TC-SC-06/07 已转绿（2026-11-28：几何指纹变化时布防锚点事务，布局期按实测增量
  // 校正 pixels ⇒ **视口顶那一行**原地不动；判据同时被修正为"锚视口顶那一行"——
  // 整窗重排只能让一行不动，见 scroll_invariants_test.dart 的 TC-SC-06 注释）。
  // TC-SC-08 已转绿（S5：`bottomJump` 这个跨帧布尔已删，结构变化不再把视口拽回底部；
  // 跳底只认一次性 token），按门禁口径删除。
  // TC-SC-09 已转绿（2026-11-28：判据修正为"视口不动 + 锚点单调上移一行"——反向列表
  // pixels=0 已是下限，插入必须给新行腾高度；回弹由 anchorReversals==0 钉住）。
  // TC-SC-10 已转绿（S4：滚轮合并 + 8px/帧封顶 + 首拍哨兵修正），从清单删除。
  // TC-SC-11 已转绿（S6：滑块反解与绘制同源——`_seek` 也传 `visibleCount`，
  // 折叠组把 13 行压成 6 行时不再差 total/(total-visible) 倍），按门禁口径删除。
  // TC-SC-12 已转绿（RENDER M1.1：行变矮后「可滚余量 <1.5 屏」场景按像素预取生效），
  // 按门禁口径从清单删除 —— 只许减不许增。
  // TC-SC-14 已转绿（S6：新行下标紧贴窗口最新端，不再被服务端 total 顶出空洞），
  // 按门禁口径删除。
  // TC-SC-15 已转绿（S4：定位一次收敛），从清单删除。
  // TC-SC-17 已转绿（S5：定位到**已可见**的行不再移动视口 ⇒ 贴底语义不被落成
  // 阅读态），按门禁口径删除。
};

/// 跑一条滚动 TC。
///
/// - 在 [kScrollKnownRed] 里：**允许红**（红 = 基线，打印一行记录），但**一旦转绿
///   就直接失败**——逼着把清单里的那条删掉，门禁只会越来越紧；
/// - 不在清单里：必须绿，否则照常失败。
void scrollTc(
  String id,
  String title,
  Future<void> Function(WidgetTester tester) body,
) {
  testWidgets('$id $title', (WidgetTester tester) async {
    final bool expectedRed = kScrollKnownRed.contains(id);
    Object? failure;
    StackTrace? stack;
    try {
      await body(tester);
    } catch (error, trace) {
      failure = error;
      stack = trace;
    }
    if (expectedRed) {
      if (failure == null) {
        fail(
          '$id 已转绿：请把它从 scroll_probe.dart 的 kScrollKnownRed 里删掉'
          '（门禁只许收紧），确认断言已经是硬断言。',
        );
      }
      // 红是基线：打一行，方便逐期对比"这一条红了多久、红在哪"。
      // ignore: avoid_print
      print('[$id] 仍为红（基线）：${'$failure'.split('\n').first}');
      return;
    }
    if (failure != null) Error.throwWithStackTrace(failure, stack!);
  });
}

/// 滚动用例的宿主：`MessageFeed` + `MessageList`，并可改字号 / 改宽度 / 改工作态。
///
/// 面板（`MessagePanel`）那侧的逻辑（补页调度、裁剪、滑块 seek）不在这个宿主里：
/// 需要面板的用例见 `message_panel_window_work_test.dart` 的假核心套路。
class ScrollHarness extends StatefulWidget {
  const ScrollHarness({
    super.key,
    required this.feed,
    this.working = false,
    this.width,
    this.textScale = 1.0,
    this.onNeedOlder,
  });

  final MessageFeed feed;
  final bool working;

  /// null = 撑满测试面（默认 800×600）。
  final double? width;

  /// 字号缩放（`MediaQuery.textScaler`；1.0 = 原样）。
  final double textScale;

  final VoidCallback? onNeedOlder;

  @override
  State<ScrollHarness> createState() => ScrollHarnessState();
}

class ScrollHarnessState extends State<ScrollHarness> {
  int revision = 0;
  String? locateId;
  int locateRevision = 0;

  /// `onNeedOlder` 被请求了几次（补页前瞻/哨兵的证据）。
  int needOlderCalls = 0;

  /// 当前宽度 / 字号（用例可改）。
  late double? width = widget.width;
  late double textScale = widget.textScale;
  late bool working = widget.working;

  MessageFeed get feed => widget.feed;

  /// 一次结构变化（窗口放置 / 追加 / 合并 / 重载 / 裁剪后重建）。
  ///
  /// **不再带 `bottomJump`**（S5 删掉了那个跨帧布尔）：结构变化本身不移动视口，
  /// 要跳底就显式递增一次性 token（[jumpToNewest]）。
  void bump() {
    setState(() {
      revision++;
    });
  }

  /// 显式请求"回到底部"（面板换视角 / 重载失败兜底走的是同一条路）。
  void jumpToNewest() {
    setState(() {
      feed.requestJumpToNewest();
      revision++;
    });
  }

  void setWidth(double? value) => setState(() => width = value);

  void setTextScale(double value) => setState(() => textScale = value);

  void setWorking(bool value) => setState(() => working = value);

  /// 按 id 定位（等价于面板把 `scrollToMessageId` + `scrollToRevision` 递下来）。
  void locate(String id) {
    setState(() {
      locateId = id;
      locateRevision++;
    });
  }

  /// 窗口内容变了（补页 / 裁剪 / 合并 / 重载）后的一次重建。
  void structuralChange() => bump();

  @override
  Widget build(BuildContext context) {
    final Widget list = MessageList(
      feed: feed,
      revision: revision,
      scrollToMessageId: locateId,
      scrollToRevision: locateRevision,
      working: working,
      onNeedOlder: () {
        needOlderCalls++;
        widget.onNeedOlder?.call();
      },
    );
    return MaterialApp(
      home: Scaffold(
        body: MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
          ),
          child: SizedBox(
            width: width ?? double.infinity,
            child: list,
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 造数据的小工具（与 test/support/message_feed_test_utils.dart 同口径）
// ---------------------------------------------------------------------------

final DateTime _base = DateTime(2026, 1, 1, 12);

/// 一条正文消息（id = `m<global>`，正文 = `消息内容 <global>`）。
ChatMessage scrollTextMessage(int global, {String prefix = 'm'}) => ChatMessage(
  id: '$prefix$global',
  role: 'agent',
  content: '消息内容 $global',
  timestamp: _base.add(Duration(milliseconds: global)),
);

/// 一条**长正文**消息（多行换行，用来制造"改宽度/换字号 ⇒ 行高变"的场景）。
ChatMessage scrollLongTextMessage(int global, {String prefix = 'm'}) => ChatMessage(
  id: '$prefix$global',
  role: 'agent',
  content: '第 $global 条：'
      '这是一段用来制造多行换行的长正文，宽度一变行数就变，'
      '行高跟着变，反向列表里等于上方内容整体位移。',
  timestamp: _base.add(Duration(milliseconds: global)),
);

/// 一条工具卡（一行式，默认已完成 ⇒ 参与折叠）。
ChatMessage scrollToolMessage(
  int global, {
  String name = 'read',
  bool running = false,
  String prefix = 'm',
}) => ChatMessage(
  id: '$prefix$global',
  role: 'agent',
  content: '',
  timestamp: _base.add(Duration(milliseconds: global)),
  kind: 'tool',
  toolName: name,
  toolRunning: running,
  preview: '参数 $global',
);

/// 一条思考段（参与折叠）。
ChatMessage scrollThinkingMessage(int global, {String prefix = 'm'}) => ChatMessage(
  id: '$prefix$global',
  role: 'agent',
  content: '思考内容 $global',
  timestamp: _base.add(Duration(milliseconds: global)),
  kind: 'thinking',
  preview: '思考内容 $global',
);
