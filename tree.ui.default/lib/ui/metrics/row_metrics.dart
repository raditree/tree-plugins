/// 中栏**每一类行**的排版常量与高度标尺（RENDER M2 / 滚动修复的前置）。
///
/// 为什么要有这一层：滚动层过去只能"渲染完再量高度"（`item.size.height`）——
/// 量到的时候这一帧已经画完，底部补白与锚点只能**帧后猜**（
/// `docs/scroll-jitter-fix-plan.md` §3-S3 的实施笔记：帧后测量必然滞后一帧）。
/// 自研渲染之后行结构是我们自己的，于是可以在**布局之前**把高度算出来：
///
/// * [RowStyle] 是**唯一一份**排版常量：工具行 / 思考行 / 折叠控制条 / 系统提示 /
///   提问块的 widget 全部引用它，标尺也引用它 —— 常量改一处，两边一起变；
/// * [RowMetrics] 按行类型给高度（`text` / `user` / `tool` / `thinking` /
///   `notice` / `ask` / `collapseRun`），并给每类行的**行间留白**（列表里的
///   `Padding(bottom:)`，与 `message_list` 同源）。
///
/// 口径与限制：
/// - **单行类行**（工具 / 思考 / 折叠条 / 系统提示头 / 提问头）是精确的；
/// - **正文类行**（agent / 用户消息）走 [MdMetrics.measureHeight]（`TextPainter`
///   预排，实测一致性 ≤0.5px）；
/// - 系统提示 / 提问块的**展开子块**高度不进标尺（那是组件内部展开态，标尺读不到）：
///   消费方（S3）对这两类展开态用"已测高度优先、其余按收起态估"。
library;

import 'dart:math' as math;

import 'package:flutter/painting.dart';

import 'package:flutter/foundation.dart';

import '../models/message.dart';
import '../rail_style_service.dart';
import '../text/markdown/metrics.dart';
import '../text/markdown/styles.dart';

/// 中栏行的排版常量（**唯一真源**：widget 与标尺共用）。
abstract final class RowStyle {
  // ── 时间线行（工具 / 思考 / 折叠控制条 / 系统提示头 / 提问头） ──
  /// 行内文字字号（中文短名 / 关键参数 / 控制条）。
  static const double rowFontSize = 12.5;

  /// 行内文字行高倍数：**显式给 height 才能算准**（不给就由字体度量决定，
  /// 标尺与实测会差出 1~2px）。
  static const double rowHeight = 1.35;

  /// 行尾标记（`>` / `V`）字号与行高。
  static const double markerFontSize = 12;
  static const double markerHeight = 1.1;

  /// 行首图标尺寸。
  static const double rowIconSize = 15;

  /// 行与行之间的**竖向连接线**（[TimelineSpine]）与「下一级」缩进（[TimelineIndent]）：
  /// 线宽、线在行内的横坐标（= 行首图标中线）、两端的收口留白（不顶到图标上）。
  ///
  /// 线宽**真源在「设置 → 外观 → 时间线连接线」**（[RailStyleService.instance]）：
  /// - 连接轨与分级线**各有自己的宽度**（用户 2026-12-06：「分级线太粗了，两个改成
  ///   分开设置」）：[spineWidth] 管行间那条竖线，[indentWidth] 管缩进块的左侧竖线；
  /// - 出厂 1.5 / 1.0：连接轨 1px 在缩放过的 Windows 屏上会被抗锯齿打薄成"半透明
  ///   一根"（用户原话「太细太暗了」），所以给 1.5；分级线离正文更近、又是一整块的
  ///   左边框，同宽显得更粗，出厂回到 1.0；
  /// - 都是运行期可改的值，所以这里只能是 getter（不能 const）。
  static double get spineWidth => RailStyleService.instance.spineWidth;
  static double get indentWidth => RailStyleService.instance.indentWidth;
  static const double spineInset = 5;

  /// 行的纵向内边距（横向为 0：纯文本口径）。
  ///
  /// 2026-12-06 定档 4：行间不靠"垫空白"撑，留白由**竖向连接线**穿过
  /// （用户：「用竖线连接以防间隔太过生硬」），所以留白可以给得松一些。
  static const double rowPadV = 4;

  // ── 元信息 / 等宽块 ──
  static const double metaFontSize = 11;
  static const double metaHeight = 1.3;
  static const double monoFontSize = 11.5;
  static const double monoHeight = 1.35;

  /// 等宽块的内边距（浅底）。
  static const double monoPadH = 8;
  static const double monoPadV = 6;

  /// 系统提示子块之间的间距 / 标签与正文的间距 / 日志尾部限高。
  static const double blockGap = 8;
  static const double labelGap = 4;
  static const double tailMaxHeight = 240;

  // ── 提问块 ──
  static const double questionFontSize = 13.5;
  static const double questionHeight = 1.4;
  static const double optionFontSize = 13;
  static const double optionHeight = 1.35;

  /// 题与题之间的留白。
  static const double questionGap = 4;

  /// 选项行的纵向内边距（[TimelineRow] 的 padding）。
  static const double optionPadV = 1;

  /// 选项圆点的字号 / 行高。
  static const double dotFontSize = 11;
  static const double dotHeight = 1.2;

  /// 单行输入框的高度（`TextField` dense + 上下 6 的 contentPadding）。
  static const double inputRowHeight = 32;

  /// 「提交全部回答」那一行的高度（`FilledButton` 的 Material3 最小高度 + 上方 6 留白）。
  /// 提交按钮本体高度（FilledButton.styleFrom(minimumSize:) 钉死）
  static const double submitButtonHeight = 38;

  /// 提交行总高（上方 6 留白 + 按钮）。
  static const double submitRowHeight = 6 + submitButtonHeight;

  // ── 行间留白（列表里每条消息底部的 Padding(bottom:)） ──
  //
  // 2026-12-06：留白给到 10——**它不是空白，是连接线的一截**（[TimelineSpine] 在
  // 这段留白里画竖线，把相邻行连成一条脊柱），所以可以比"硬空白"更松
  // （用户：「用竖线连接以防间隔太过生硬」）。
  static const double gapTool = 8;
  static const double gapThinking = 8;
  static const double gapCollapseRun = 8;

  /// 展开组**组员**的行间留白（Task 5.3）：比普通时间线行再多一点呼吸。
  static const double gapMember = 12;
  static const double gapNotice = 8;
  static const double gapAsk = 12;
  static const double gapText = 12;
  static const double gapUser = 12;

  /// 「身份条」（整轮回复的起始标记：品牌标 + agent 名 + 时间）的高度：Row 20 + 下留白 6。
  static const double turnHeaderHeight = 26;
}

/// 可折叠行（系统提示 / 提问块）的**展开态**：组件与标尺共用同一份。
///
/// 为什么必须共享：展开/收起会改行高，而标尺要在**布局之前**算高度，
/// 就必须读得到"这行现在是展开还是收起"。以前这份状态藏在 State 里，标尺只能瞎猜
/// （猜小了 ⇒ 补白偏大 ⇒ 底部几行被顶出视口；实测过：提问块展开时最旧那一组
/// 的控制条整个消失）。
///
/// 变更会 [notifyListeners]：消息列表据此重算补白，组件自己也监听（独立使用时
/// 仍能自行重画）。
final class RowExpandStore extends ChangeNotifier {
  RowExpandStore._();

  static final RowExpandStore instance = RowExpandStore._();

  final Map<String, bool> _byId = <String, bool>{};

  /// 这一行是否展开（[fallback] = 组件自己的默认口径）。
  bool isExpanded(String id, {bool fallback = false}) =>
      _byId[id] ?? fallback;

  /// 记一个显式展开态（用户点过之后以它为准）。
  void set(String id, bool value) {
    if (id.isEmpty || _byId[id] == value) return;
    if (_byId.length > 800) _byId.clear(); // 长会话防胀；状态可丢（只是展开态）
    _byId[id] = value;
    notifyListeners();
  }

  /// 清掉（换会话 / 测试隔离用）。
  void clear() {
    if (_byId.isEmpty) return;
    _byId.clear();
    notifyListeners();
  }
}

/// 行类型（标尺按它分派）。
enum RowKind { user, text, tool, thinking, notice, ask, collapseRun }

/// 一行的高度标尺：**布局之前**就能算出来的行高（不含行间留白）。
abstract final class RowMetrics {
  /// 单行文字的高度（同一样式、同一字体度量 ⇒ 与 [Text] 渲染一致）。
  static double lineHeight(TextStyle style) => _painter('X', style).height;

  /// 一段文字在 [width] 下折行后的高度。
  static double textHeight(String text, TextStyle style, double width) {
    if (text.isEmpty) return lineHeight(style);
    final _MeasuredPainter painter = _painter(text, style);
    painter.layoutWidth(width);
    return painter.height;
  }

  /// 时间线行（工具 / 思考 / 折叠控制条 / 系统提示头 / 提问头）的高度。
  ///
  /// 工具行也是**一行**：标签与关键数据同一行（`命令已执行  <自述>`），
  /// 行与行之间由 [RowStyle.gapTool] 那一段留白 + 竖向连接线（`TimelineSpine`）分开。
  static double timelineRowHeight() =>
      math.max(RowStyle.rowIconSize, lineHeight(_rowStyle)) +
      RowStyle.rowPadV * 2;

  /// 一行文字的样式（工具行 / 思考行 / 控制条共用）。
  static const TextStyle _rowStyle = TextStyle(
    fontSize: RowStyle.rowFontSize,
    height: RowStyle.rowHeight,
  );

  /// 正文类行（agent 消息）：markdown 预排高度。
  static double textRowHeight(String content, double width, MdStyles styles) =>
      content.trim().isEmpty ? 0 : MdMetrics.of(content).measureHeight(width, styles);

  /// 用户消息：气泡内边距 + 正文 + 时间行。
  static double userRowHeight(String content, double width, MdStyles styles) {
    // 用户气泡最宽 = 可用宽度的 93%（见 `_MessageBubble` 的 ConstrainedBox），
    // 横向内边距各 14：正文可用宽度要按**气泡**算，不能按行宽算。
    final double bubble = width * 0.93;
    final double inner = math.max(0, bubble - 28);
    final double body = textRowHeight(content, inner, styles);
    final double time =
        4 + lineHeight(const TextStyle(fontSize: 11, height: 1.3));
    return body + time + 20; // 上下内边距各 10
  }

  /// 系统提示行：收起态 = 一行头；展开态 = 头 + 子块（子块高度由组件自己决定，
  /// 这里只给"头 + 一行 mono"的下界估算）。
  static double noticeRowHeight({
    required double width,
    required bool expanded,
    required String content,
  }) {
    final double head = timelineRowHeight();
    if (!expanded) return head;
    // 展开态与 HookNoticeCard 的子块**逐行对齐**（顺序、间距、限高都取自 RowStyle）
    final double label = lineHeight(
      const TextStyle(
        fontSize: RowStyle.metaFontSize,
        height: RowStyle.metaHeight,
      ),
    );
    final double monoLine = lineHeight(
      const TextStyle(
        fontSize: RowStyle.monoFontSize,
        height: RowStyle.monoHeight,
      ),
    );
    double total = head;
    final List<String> lines = content.split('\n');
    // 日志尾部 = `--- 日志尾部 ---` 标记之后的那些行（标记行本身不渲染）
    int tailLines = 0;
    for (int i = 0; i < lines.length; i++) {
      final String line = lines[i].trim();
      if (line.startsWith('---') && line.contains('日志尾部')) {
        tailLines = lines.length - i - 1;
        break;
      }
    }
    // 命令块（收起态只剩一行头，展开后是「命令」标签 + 单行命令）
    total += label + RowStyle.labelGap + (RowStyle.monoPadV * 2 + monoLine);
    if (tailLines > 0) {
      final double tail = RowStyle.monoPadV * 2 + tailLines * monoLine;
      total += RowStyle.blockGap +
          label +
          RowStyle.labelGap +
          math.min(tail, RowStyle.tailMaxHeight);
    }
    // task_id / 日志路径那一行 meta
    if (content.contains('task_id:') || content.contains('日志文件：')) {
      total += RowStyle.blockGap + label;
    }
    return total;
  }

  /// 提问块：收起 = 一行头；展开 = 头 + 每题（题行 + 选项 + 输入）+ 提交行。
  static double askRowHeight({
    required ChatMessage message,
    required double width,
    required bool expanded,
  }) {
    final double head = timelineRowHeight();
    if (!expanded) return head;
    final bool multi = message.hasMultipleQuestions;
    final double inner = math.max(0, width - 20); // 时间线缩进
    const TextStyle questionStyle = TextStyle(
      fontSize: RowStyle.questionFontSize,
      height: RowStyle.questionHeight,
    );
    const TextStyle optionStyle = TextStyle(
      fontSize: RowStyle.optionFontSize,
      height: RowStyle.optionHeight,
    );
    const TextStyle answerStyle = TextStyle(
      fontSize: RowStyle.rowFontSize,
      height: RowStyle.rowHeight,
    );
    final double markerLine = RowStyle.markerFontSize * RowStyle.markerHeight;
    final double dotLine = RowStyle.dotFontSize * RowStyle.dotHeight;
    double total = head;
    for (int i = 0; i < message.questions.length; i++) {
      final AskQuestionItem item = message.questions[i];
      if (i > 0) total += RowStyle.questionGap;
      final String label =
          multi ? '${i + 1}. ${item.question}' : item.question;
      // 题行：TimelineRow（上下各 rowPadV）+ Row(题面 / 行尾标记) 取高者
      total += RowStyle.rowPadV * 2 +
          math.max(
            textHeight(label, questionStyle, math.max(0, inner - 20)),
            markerLine,
          );
      if (message.answered) {
        // 答案行：Padding(top: 2) + 一行文字
        total += 2 + textHeight('回答：XX', answerStyle, inner);
        continue;
      }
      for (final String option in item.options) {
        // 选项行：TimelineRow（上下各 optionPadV）+ Row(圆点 / 选项文字) 取高者
        total += RowStyle.optionPadV * 2 +
            math.max(
              dotLine,
              textHeight(option, optionStyle, math.max(0, inner - 18)),
            );
      }
      if (item.options.isNotEmpty) total += 2; // SizedBox(height: 2)
      total += RowStyle.inputRowHeight;
    }
    if (multi && !message.answered) total += RowStyle.submitRowHeight;
    return total;
  }

  /// 任一类行的**行自身高度**（不含行间留白）。
  ///
  /// [collapsedRun] 为 true 表示这条消息在折叠组里、只画控制条——那由调用方
  /// 直接按 [timelineRowHeight] 算，不走这里。
  static double rowHeight({
    required ChatMessage message,
    required RowKind kind,
    required double width,
    required MdStyles styles,
    bool expanded = false,
  }) {
    switch (kind) {
      case RowKind.user:
        return userRowHeight(message.content, width, styles);
      case RowKind.text:
        return textRowHeight(message.content, width, styles);
      case RowKind.tool:
      case RowKind.thinking:
      case RowKind.collapseRun:
        return timelineRowHeight();
      case RowKind.notice:
        return noticeRowHeight(
          width: width,
          expanded: expanded,
          content: message.content,
        );
      case RowKind.ask:
        return askRowHeight(
          message: message,
          width: width,
          expanded: expanded,
        );
    }
  }

  /// 行间留白（与 `message_list` 里每条消息的 `Padding(bottom:)` 同源）。
  static double gapOf(RowKind kind) {
    switch (kind) {
      case RowKind.user:
        return RowStyle.gapUser;
      case RowKind.text:
        return RowStyle.gapText;
      case RowKind.tool:
        return RowStyle.gapTool;
      case RowKind.thinking:
        return RowStyle.gapThinking;
      case RowKind.notice:
        return RowStyle.gapNotice;
      case RowKind.ask:
        return RowStyle.gapAsk;
      case RowKind.collapseRun:
        return RowStyle.gapCollapseRun;
    }
  }

  /// 一条消息该用哪一类行（`kind` → [RowKind]）。
  static RowKind kindOf(ChatMessage message) {
    switch (message.kind) {
      case 'tool':
        return RowKind.tool;
      case 'thinking':
        return RowKind.thinking;
      case 'notice':
        return RowKind.notice;
      case 'ask_user_question':
        return RowKind.ask;
      default:
        return message.isUser ? RowKind.user : RowKind.text;
    }
  }
}

/// 带宽度缓存的 `TextPainter`（只算不画）。
class _MeasuredPainter {
  _MeasuredPainter(this.text, this.style)
    : _painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        maxLines: null,
      )..layout() {
    _height = _painter.height;
  }

  final String text;
  final TextStyle style;
  final TextPainter _painter;

  double _width = double.infinity;
  double _height = 0;

  /// 按 [width] 折行后的高度（同宽度重复调用不重排）。
  double layoutWidth(double width) {
    if (width == _width) return _height;
    _width = width;
    _painter.layout(maxWidth: width <= 0 ? 1 : width);
    _height = _painter.height;
    return _height;
  }

  double get height {
    if (_width != double.infinity) return _height;
    _width = double.infinity;
    _height = _painter.height;
    return _height;
  }
}

/// 简单的按 (文本, 样式) 缓存：标尺每帧/每类行都会被问一次，别每次新建 TextPainter。
final Map<String, _MeasuredPainter> _painters = <String, _MeasuredPainter>{};

_MeasuredPainter _painter(String text, TextStyle style) {
  final String key = '${style.fontSize}|${style.height}|${style.fontWeight}|$text';
  return _painters.putIfAbsent(key, () => _MeasuredPainter(text, style));
}
