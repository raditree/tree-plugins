// EXTREME-COLLAPSE-01（用户 2026-11-15 点名）。
//
// 现场：**20 组工具调用、每组 121 条工具**；用户输入 3 次；terminal hook 提示 7 次；
// 提问 3 次（一问 / 三问 / 五问）；**分隔用的正文按真实体量给**（多段 + 列表 + 代码块
// + 表格，最高一万多像素——一条回答比一屏高好几倍是常态，见 [_answerMarkdown]）。
// 展开**第 11 组**，然后匀速从底部滚到顶部、再折返滚到底部。全程三条判据：
//
//  ① **页面不跳（布局那一帧也不跳）**：每个 120px 步进里，"视口顶附近某一格**高度没变**
//     的内容"在屏幕上的位移必须正好是一个步长（±1px）。只看像素位移不可靠：补页/淘汰
//     会让内容总高在一帧里变上万像素，`pixels` 跟着补偿是**正确**行为，用户看到的是
//     那一格有没有被推走。**必须量布局那一帧**：帧后校正（`_retryShift` /
//     `_assertShiftTarget`）虽然最终把位置摆对，但中间那一帧已经画给用户看了。
//  ② **拇指不异常抖动**：均匀滚动下，拇指相邻帧的位移 ≤ 8px、长度变化 ≤ 2px，
//     且方向不反复。
//  ③ 顶/底**各一屏内只做诊断、不判**：那一带 `pixels` 会被 `maxScrollExtent` 夹住，
//     夹住时"内容位移 = 步长"不成立。`maxScrollExtent` 的估算已改成"按槽位逐格累加"
//     （`_MessageChildDelegate`，取代 SDK 的"已建段平均高 × 剩余条数"），摆动量不再
//     随剩余条数放大；剩下的 2 条都在**距底 0**（贴底时脚下那几格换血，内容真的在变），
//     属于窗口化懒加载的固有边界。实测 120px 步进 ~2000 次采样 / 40px ~5000 次里各 2 条。
//
// 这条用例是"长工具组折叠 + 窗口化懒加载"的压力闸门，钉住的六处修法：
//  · **坐标口径**改成"真正与视口相交的显示行"（`MessageList._visibleRangeFromRenderTree`）：
//    按"本帧构建到的下标区间"算时，折叠的零高度组员会把区间撑大成百格，拇指跟着跳；
//  · **补偿目标是绝对值**（`_BottomAnchorScrollController.shiftBasePixels`）：布局期间
//    框架自己也会做一次 `scrollOffsetCorrection`（`ViewportOffset.correctBy` 直接改
//    `_pixels`），按"当前 pixels + 位移"叠加就会补两遍，视口反而被推走；
//  · **拇指显示位置限速 + 反向死区**（`MessageScrollbar._smoothTop`）：补页把一片占位槽
//    换成折叠组员时，屏幕内容不动但"视口顶那一格"的全局下标会一次跳几十格；
//  · **"整段在视口上方"的补页有兜底锚点**（`_resolveShiftAbove(aboveOnly: true)`）：
//    长正文/长工具组把视口占满时，下一条子项根本不在这一趟布局里，常规锚点量不到 ⇒
//    整帧放弃补偿 ⇒ 视口被推走（实测 294px，用户 2026-11-15「滚着滚着往下跳」）；
//  · **淘汰也按落在视口哪一侧发信号**（`MessagePanel._evictFarSlots` + `MessageWindow.lastEvicted`）：
//    淘汰全在视口上方时改发 `padAboveStamp`（那是"上方变了"的同一种情形，兜底锚点也
//    适用）；全在下方照旧发 `contentShiftStamp`（实测补偿量就是 0，但去掉这个信号后
//    估算范围会缩回、pixels 被框架夹住，40px 步进里出现 531px 弹跳）。
//  · **`maxScrollExtent` 的估算逐格累加**（`_MessageChildDelegate`）：SDK 的
//    "已建段平均高 × 剩余条数"在窗口化列表里会被单条长正文放大成十万像素级摆动；
//  · **拇指长度按"真正画在屏幕上的条数"**（`MessageWindowCoordinate.rendered`）：
//    121 条的工具组折叠后只占一行却占 121 个下标，按下标跨度算会让长度忽长忽短。

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/io/websocket_service.dart';
import 'package:tree_ui_default/ui/models/agent.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/message_panel.dart';
import 'package:tree_ui_default/ui/widgets/message_scrollbar.dart';

/// 现场规模
const int _groupCount = 20;
const int _toolsPerGroup = 121;
const int _expandedGroup = 10; // 第 11 组（0 基）

/// 假核心：会话列表 + 历史分页（`from` / `limit` 与真核心同形）。
class _FakeCore {
  _FakeCore._(this._http, this.rows);

  final HttpServer _http;
  final List<Map<String, dynamic>> rows;

  int get total => rows.length;

  static Future<_FakeCore> start(List<Map<String, dynamic>> rows) async {
    final HttpServer http = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final _FakeCore core = _FakeCore._(http, rows);
    http.listen(core._handle);
    return core;
  }

  String get baseUrl => 'http://127.0.0.1:${_http.port}';

  Future<void> close() => _http.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final String path = Uri.decodeComponent(request.uri.path);
    if (WebSocketTransformer.isUpgradeRequest(request)) {
      final WebSocket socket = await WebSocketTransformer.upgrade(request);
      socket.listen((dynamic _) {}, onError: (Object _) {}, cancelOnError: true);
      return;
    }
    final Map<String, String> q = request.uri.queryParameters;
    Map<String, dynamic> payload = <String, dynamic>{'success': true};
    if (path.endsWith('/sessions')) {
      payload = <String, dynamic>{
        'sessions': <Map<String, dynamic>>[
          <String, dynamic>{
            'session_id': 'session_default',
            'title': '极端场景',
            'message_count': total,
          },
        ],
      };
    } else if (path.contains('/conversations/')) {
      final int limit = int.tryParse(q['limit'] ?? '') ?? 51;
      final int? from = int.tryParse(q['from'] ?? '');
      final int start = (from ?? (total - limit)).clamp(0, total);
      final int count = limit.clamp(0, total - start);
      payload = <String, dynamic>{
        'agent_id': 'a1',
        'session_id': q['session_id'] ?? 'session_default',
        'messages': rows.sublist(start, start + count),
        'total': total,
        'offset': start,
        'has_more': start > 0,
      };
    }
    request.response.statusCode = 200;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(payload));
    await request.response.close();
  }
}

/// 一条**真实体量**的 agent 回答（标题 + 多段 + 列表 + 代码块 + 表格）。
///
/// [paragraphs] 决定高度：每段约 3 行 × 22px，长短组之间差一个数量级——
/// 这正是真机会话的形状（内容高度不规则，单条可能比一屏高好几倍）。
String _answerMarkdown(int g, int paragraphs) {
  final StringBuffer b = StringBuffer('## 第 $g 组收尾\n\n');
  for (int i = 0; i < paragraphs; i++) {
    b.write(
      '第 ${i + 1} 段：这一轮把「组 $g」的 ${i + 1} 号问题定位到渲染层，'
      '视口顶那一格在补页前后高度不同，补偿量只能按实测锚点算；'
      '按估算值补会一次推走上千像素，按"当前 pixels + 位移"补又会补两遍。\n\n',
    );
    if (i == 2) {
      b.write('- 锚点：视口里第一条**这一帧高度没变**的内容\n');
      b.write('- 补偿：锚点底边的实测位移（绝对值，不叠加）\n');
      b.write('- 淘汰：整段钉住展开组，别让组首换人\n\n');
    }
    if (i == 5 && g.isEven) {
      b.write('```dart\nvoid sweep() {\n');
      for (int k = 0; k < 6; k++) {
        b.write('  pos.jumpTo(pos.pixels + $k); // 第 $k 步采样\n');
      }
      b.write('}\n```\n\n');
    }
  }
  b.write('| 指标 | 值 |\n| --- | --- |\n| 组 | $g |\n| 段数 | $paragraphs |\n');
  return b.toString();
}

/// 20 组 × 121 工具 + 20 条分隔（3 用户 / 7 hook 提示 / 3 提问 + 7 正文）。
List<Map<String, dynamic>> _scenario() {
  final List<Map<String, dynamic>> rows = <Map<String, dynamic>>[];
  int seq = 0;
  String t() => DateTime(2026, 1, 1).add(Duration(seconds: seq++)).toIso8601String();

  Map<String, dynamic> text(String content, {String role = 'agent'}) =>
      <String, dynamic>{
        'id': 'm${seq + 100000}',
        'role': role,
        'content': content,
        'timestamp': t(),
        'kind': 'text',
      };

  Map<String, dynamic> hookNotice(int n) => <String, dynamic>{
        'id': 'm${seq + 100000}',
        'role': 'agent',
        'kind': 'notice',
        'timestamp': t(),
        'content': '[terminal hook] 后台命令已结束：flutter test --name hook$n\n'
            'task_id: t$n｜退出码 0\n'
            '日志文件：.output/t$n.log（用 read 查看完整输出）\n'
            '--- 日志尾部 ---\n'
            '结束：退出码 0，耗时 36s',
      };

  Map<String, dynamic> ask(int id, int questionCount) => <String, dynamic>{
        'id': 'm${seq + 100000}',
        'role': 'agent',
        'kind': 'ask_user_question',
        'timestamp': t(),
        'content': '请选择第 $id 组方案？',
        'questions': <Map<String, dynamic>>[
          for (int i = 0; i < questionCount; i++)
            <String, dynamic>{
              'question': '第 $id 组第 ${i + 1} 问：选哪个？',
              'options': <String>['方案 A', '方案 B', '方案 C'],
            },
        ],
      };

  // 分隔序列：用户 3 次、hook 7 次、提问 3 次（1/3/5 问），其余用正文分隔
  //
  // 正文**按真实体量给**（用户 2026-11-15）：一行字的"正文"只有 60~90px，等于把
  // "一条回答比一屏还高"这一档整个漏掉——实际会话里 agent 的回答常常几千像素，
  // 视口里只有一两行真实内容、补页/淘汰一次就是成百上千像素的高度差。这里按
  // [5, 80, 10, 120, 30, 90, 6, 150] 段轮换（约 200px ~ 1.2 万 px，长短不规则）。
  final Set<int> userAt = <int>{2, 8, 15};
  final Set<int> hookAt = <int>{0, 3, 6, 9, 12, 16, 19};
  final Map<int, int> askAt = <int, int>{5: 1, 11: 3, 17: 5};
  int hookNo = 0;
  int askNo = 0;

  for (int g = 0; g < _groupCount; g++) {
    for (int i = 0; i < _toolsPerGroup; i++) {
      rows.add(<String, dynamic>{
        'id': 'g${g}t$i',
        'role': 'agent',
        'kind': 'tool',
        'timestamp': t(),
        'content': '',
        'tool_name': <String>['read', 'grep', 'edit', 'terminal', 'write'][i % 5],
        'preview': '组 $g 目标 $i',
      });
    }
    // 每组之后一条分隔（切断折叠组；同时也是"用户输入 / hook / 提问"的落点）
    if (userAt.contains(g)) {
      rows.add(text(_answerMarkdown(g, 2), role: 'user'));
    } else if (hookAt.contains(g)) {
      rows.add(hookNotice(++hookNo));
    } else if (askAt.containsKey(g)) {
      rows.add(ask(++askNo, askAt[g]!));
    } else {
      rows.add(text(_answerMarkdown(g, const <int>[5, 80, 10, 120, 30, 90, 6, 150][g % 8])));
    }
  }
  return rows;
}

ScrollPosition _pos(WidgetTester tester) {
  final Finder list = find
      .descendant(of: find.byType(MessageList), matching: find.byType(ListView))
      .first;
  return tester
      .state<ScrollableState>(
        find.descendant(of: list, matching: find.byType(Scrollable)).first,
      )
      .position;
}

/// 消息列表的 [RenderSliverList]（懒构建子项都挂在它下面）。
RenderSliverList? _sliverList(WidgetTester tester) {
  final RenderObject root = tester.renderObject(
    find
        .descendant(of: find.byType(MessageList), matching: find.byType(ListView))
        .first,
  );
  RenderSliverList? found;
  void visit(RenderObject node) {
    if (found != null) return;
    if (node is RenderSliverList) {
      found = node;
      return;
    }
    node.visitChildren(visit);
  }

  if (root is RenderSliverList) {
    found = root;
  } else {
    root.visitChildren(visit);
  }
  return found;
}

/// 某一格的**内容坐标**顶边（只能对已布局过的子项取）。
double? _childOffset(WidgetTester tester, Finder finder) {
  final RenderSliverList? list = _sliverList(tester);
  if (list == null) return null;
  RenderObject? ro = tester.element(finder).renderObject;
  // 找到 sliver 的直接子项（行内部还有自己的 RenderBox 层级）
  while (ro != null && ro.parentData is! SliverMultiBoxAdaptorParentData) {
    ro = ro.parent;
  }
  if (ro == null) return null;
  return list.childScrollOffset(ro);
}

/// 消息列表这一趟**真正布局过**的下标区间（与 `_builtRangeFromRenderTree` 同口径）。
({int first, int last})? _builtRange(WidgetTester tester) {
  final RenderSliverList? list = _sliverList(tester);
  if (list == null) return null;
  int? first;
  int? last;
  RenderBox? item = list.firstChild;
  while (item != null) {
    if (list.childScrollOffset(item) != null) {
      final ParentData? data = item.parentData;
      if (data is SliverMultiBoxAdaptorParentData && data.index != null) {
        first ??= data.index;
        last = data.index;
      }
    }
    item = list.childAfter(item);
  }
  if (first == null || last == null) return null;
  return (first: first, last: last);
}

/// 视口顶附近**前几条**已布局子项（下标 / 屏幕 y / 高度），按顶边从下往上排。
///
/// "页面不跳"只认**高度没变**的那一条：补页/淘汰把视口顶那一格从占位槽换成真消息时，
/// 它自己的顶边会被补偿挪动（设计口径：保住它**以下**整段），不算页面跳。
List<({int index, double y, double h})> _visibleAnchors(
  WidgetTester tester, {
  int count = 4,
}) {
  final RenderSliverList? list = _sliverList(tester);
  if (list == null || !list.attached) return const <({int index, double y, double h})>[];
  final double viewportTop = list.constraints.scrollOffset;
  final List<({double top, int index, RenderBox box})> built =
      <({double top, int index, RenderBox box})>[];
  RenderBox? item = list.firstChild;
  while (item != null) {
    final double? top = list.childScrollOffset(item);
    final ParentData? data = item.parentData;
    if (top != null &&
        data is SliverMultiBoxAdaptorParentData &&
        data.index != null) {
      final double bottom = top + item.size.height;
      if (bottom > viewportTop + 0.01) {
        built.add((top: top, index: data.index!, box: item));
      }
    }
    item = list.childAfter(item);
  }
  built.sort((({double top, int index, RenderBox box}) a,
          ({double top, int index, RenderBox box}) b) =>
      a.top.compareTo(b.top));
  return <({int index, double y, double h})>[
    for (final ({double top, int index, RenderBox box}) e
        in built.take(count))
      (
        index: e.index,
        y: e.box.localToGlobal(Offset.zero).dy,
        h: e.box.size.height,
      ),
  ];
}

/// 某个下标此刻的屏幕 y（不在已布局范围内返回 null）。
double? _screenYOfIndex(WidgetTester tester, int index) {
  final RenderSliverList? list = _sliverList(tester);
  if (list == null) return null;
  RenderBox? item = list.firstChild;
  while (item != null) {
    final ParentData? data = item.parentData;
    if (data is SliverMultiBoxAdaptorParentData &&
        data.index == index &&
        list.childScrollOffset(item) != null) {
      return item.localToGlobal(Offset.zero).dy;
    }
    item = list.childAfter(item);
  }
  return null;
}

/// 某个下标此刻的高度（不在已布局范围内返回 null）。
double? _heightOfIndex(WidgetTester tester, int index) {
  final RenderSliverList? list = _sliverList(tester);
  if (list == null) return null;
  RenderBox? item = list.firstChild;
  while (item != null) {
    final ParentData? data = item.parentData;
    if (data is SliverMultiBoxAdaptorParentData &&
        data.index == index &&
        list.childScrollOffset(item) != null) {
      return item.size.height;
    }
    item = list.childAfter(item);
  }
  return null;
}

Rect? _thumb(WidgetTester tester) {
  final Finder f = find.byKey(messageScrollbarThumbKey);
  if (f.evaluate().isEmpty) return null;
  return tester.getRect(f);
}

/// 让真 socket 上的请求飞完（fake async 不会推进真实 I/O），并各推进一帧。
Future<void> _flyIO(WidgetTester tester, {int rounds = 4}) async {
  for (int i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
}

void main() {
  late _FakeCore core;

  setUp(() async {
    HttpOverrides.global = null;
    core = await _FakeCore.start(_scenario());
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    WebSocketService.baseUrl = core.baseUrl.replaceFirst('http://', 'ws://');
  });

  tearDown(() async {
    await core.close();
    ApiService.setToken(null);
    ApiService.baseUrl = 'http://127.0.0.1:0';
    WebSocketService.baseUrl = 'ws://127.0.0.1:0';
  });

  testWidgets(
    'EXTREME-COLLAPSE-01：20 组 × 121 工具 + 3 用户 + 7 hook + 3 提问（1/3/5 问），'
    '展开第 11 组，底部↔顶部匀速往返：页面不跳、拇指不抖',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MessagePanel(
              selectedAgent: Agent(
                id: 'a1',
                name: 'A1',
                type: 'normal',
                lastMessage: '',
              ),
            ),
          ),
        ),
      );
      await _flyIO(tester, rounds: 16);
      final ScrollPosition pos = _pos(tester);
      final Finder msgList = find
          .descendant(
            of: find.byType(MessageList),
            matching: find.byType(ListView),
          )
          .first;

      // 进入阅读模式：首载的贴底收敛会吞掉早期的滚动通知，反复试到"确实离开底部"
      for (int i = 0; i < 30; i++) {
        await tester.drag(msgList, const Offset(0, 400));
        await tester.pump();
        await _flyIO(tester, rounds: 2);
        if (pos.maxScrollExtent - pos.pixels > 600) break;
      }
      expect(
        pos.maxScrollExtent - pos.pixels,
        greaterThan(600),
        reason: '测试前提：要进入阅读模式（否则每次补页都会被贴底拽回去）',
      );

      // 翻到第 11 组：按渲染树的"已布局下标区间"决定往哪边滚（像素是估算值，不可靠）
      const int headIndex = _expandedGroup * (_toolsPerGroup + 1);
      final Finder onStage = find.byKey(
        const ValueKey<String>('collapsed-run-g${_expandedGroup}t0'),
      );
      final Finder anywhere = find.byKey(
        const ValueKey<String>('collapsed-run-g${_expandedGroup}t0'),
        skipOffstage: false,
      );
      for (int i = 0; i < 400 && onStage.evaluate().isEmpty; i++) {
        // 已构建但还在 cache 区（不在视口里）：直接按它的内容坐标落过去
        if (anywhere.evaluate().isNotEmpty) {
          final double? off = _childOffset(tester, anywhere);
          if (off != null) {
            pos.jumpTo(
              (off + 12 - 80).clamp(0.0, pos.maxScrollExtent),
            );
            await tester.pump();
            continue;
          }
        }
        final ({int first, int last})? range = _builtRange(tester);
        if (range == null) {
          await tester.pump();
          await _flyIO(tester, rounds: 1);
          continue;
        }
        if (headIndex < range.first) {
          pos.jumpTo(math.max(0, pos.pixels - 700));
        } else if (headIndex > range.last) {
          pos.jumpTo(math.min(pos.maxScrollExtent, pos.pixels + 700));
        } else {
          // 目标落在已布局区间里：等这一趟补页/构建落地
          await _flyIO(tester, rounds: 2);
          continue;
        }
        await tester.pump();
        if (i % 2 == 0) await _flyIO(tester, rounds: 1);
      }
      expect(
        onStage,
        findsOneWidget,
        reason: '测试前提：第 11 组要能被翻到并点开'
            '（pixels=${pos.pixels.toStringAsFixed(0)} / max=${pos.maxScrollExtent.toStringAsFixed(0)}；'
            'range=${_builtRange(tester)}）',
      );
      // 「找到」不等于「点得到」：滚到它附近时这一行可能刚好卡在视口边缘被裁掉半截，
      // tap 的中心点落在裁剪区外就会点空（报 `would not hit test`）。消息卡片的高度
      // 一变（比如卡片底部多了动作行），落点就差这几像素——先把它摆进视口再点。
      await tester.ensureVisible(onStage);
      await tester.pump();
      await tester.tap(onStage);
      await tester.pump();
      await _flyIO(tester, rounds: 3);
      expect(
        find.textContaining('点击收起', skipOffstage: false),
        findsOneWidget,
        reason: '测试前提：第 11 组进入展开态'
            '（pixels=${pos.pixels.toStringAsFixed(0)}）',
      );

      // 回到最底部（粗定位，不计入匀速采样）
      for (int i = 0; i < 40; i++) {
        final double max = pos.maxScrollExtent;
        if ((max - pos.pixels).abs() <= 1) break;
        pos.jumpTo(max);
        await tester.pump();
        await _flyIO(tester, rounds: 2);
      }

      // ── 匀速往返采样 ───────────────────────────────────────────────
      const double step = 120;
      final List<String> jumps = <String>[];
      final List<String> firstFrameJumps = <String>[];
      final List<String> edgeJumps = <String>[];
      final List<double> thumbSteps = <double>[];
      final List<double> thumbLenDeltas = <double>[];
      final List<String> thumbReversals = <String>[];
      int pageSamples = 0;
      int tallVisibleSteps = 0;
      double maxVisibleH = 0;

      Future<void> sweep({required bool up}) async {
        for (int i = 0; i < 4000; i++) {
          final double before = pos.pixels;
          final List<({int index, double y, double h})> anchors =
              _visibleAnchors(tester);
          final Rect? thumb0 = _thumb(tester);
          final MessageList w0 = tester.widget<MessageList>(
            find.byType(MessageList),
          );
          final int stamp0 =
              w0.revision + w0.padAboveStamp + w0.contentShiftStamp;
          final double max = pos.maxScrollExtent;
          final double target = up
              ? math.max(0, before - step)
              : math.min(max, before + step);
          if ((target - before).abs() < 0.5) break;
          // 顶/底那一步会被夹住（不足一个步长）：不参与步长判据
          final bool clamped = up ? target <= 0.01 : target >= max - 0.01;

          pos.jumpTo(target);
          // 三帧：①布局 + 帧后刷新视口坐标 ②拇指按新坐标重绘 ③帧后核对补偿目标后
          // 再排一次布局（`MessageList` 的 `_assertShiftTarget` / `_retryShift` 在帧后
          // 才校正偏移，那一帧的位移要下一帧才画出来——少这一帧，恰好被校的步会被误判）
          await tester.pump();

          // ①' **用户真正看到的第一帧**：补偿必须在这一帧就位。
          //
          // 帧后校正（`_retryShift` / `_assertShiftTarget`）虽然最终把位置摆对，但中间
          // 那一帧已经画给用户看了——高度差越大（长正文 / 长工具组）越显眼，观感就是
          // "滚着滚着突然往下跳一下"。所以位移判据必须量**布局那一帧**，不是三帧之后。
          // 边界（顶/底一屏内）不判：那两处视口**没有地方可以让补偿**
          // （贴近底时 pixels 会被估算的最大范围夹住，贴近顶时只能停在 0），
          // "内容位移 = 步长"本来就不成立。
          final double edge0 = pos.viewportDimension;
          final bool atEdge0 = pos.pixels < edge0 ||
              pos.pixels > pos.maxScrollExtent - edge0 ||
              before < edge0 ||
              before > max - edge0;
          if (!clamped && !atEdge0) {
            final double expected0 = up ? step : -step;
            for (final ({int index, double y, double h}) a in anchors) {
              final double? y1 = _screenYOfIndex(tester, a.index);
              final double? h1 = _heightOfIndex(tester, a.index);
              if (y1 == null || h1 == null) continue;
              if ((h1 - a.h).abs() > 0.5) continue;
              final double moved = y1 - a.y;
              if ((moved - expected0).abs() > 1.0) {
                final MessageList wf = tester.widget<MessageList>(
                  find.byType(MessageList),
                );
                firstFrameJumps.add(
                  '第 $i 步（${up ? '上' : '下'}滚）首帧下标 ${a.index} 的屏幕位移 '
                  '${moved.toStringAsFixed(1)}px ≠ ${expected0.toStringAsFixed(0)}px'
                  '（revΔ ${wf.revision - w0.revision} '
                  'padΔ ${wf.padAboveStamp - w0.padAboveStamp} '
                  'shiftΔ ${wf.contentShiftStamp - w0.contentShiftStamp}）',
                );
              }
              break;
            }
          }

          await tester.pump();
          await tester.pump();
          if (i % 3 == 0) await _flyIO(tester, rounds: 1);

          // 观测：这一趟视口顶那一格有多高（钉住"长正文真的进过视口"）
          for (final ({int index, double y, double h}) a in anchors) {
            if (a.h > maxVisibleH) maxVisibleH = a.h;
          }
          if (anchors.isNotEmpty && anchors.first.h > 300) tallVisibleSteps++;

          // ① 页面不跳：视口顶附近**某一格高度没变**的内容，屏幕位移必须正好等于步长
          //    （上滚 = 内容整体往下走 = 屏幕 y 变大）
          //
          //    边界附近（顶/底一屏内）不判：走到顶之后视口**没有地方可以让补偿**
          //    （内容在顶上长高也只能把 pixels 夹在 0，"逼近底时会被估算的最大范围夹住"），
          //    "内容位移 = 步长"本来就不成立；这一带也没有"滚动到一段内容中间"的语义
          //    （那些行就是列表的开头/结尾）。
          final bool atEdge = pos.pixels < pos.viewportDimension ||
              pos.pixels > pos.maxScrollExtent - pos.viewportDimension ||
              before < pos.viewportDimension ||
              before > max - pos.viewportDimension;
          if (!clamped) {
            final double expected = up ? step : -step;
            for (final ({int index, double y, double h}) a in anchors) {
              final double? afterY = _screenYOfIndex(tester, a.index);
              final double? afterH = _heightOfIndex(tester, a.index);
              if (afterY == null || afterH == null) continue;
              if ((afterH - a.h).abs() > 0.5) {
                // 这一格自己刚被换过（占位 → 真消息 / 展开 / 收起）：
                // 设计口径只保证它**以下**整段不动，换下一格当锚
                continue;
              }
              final double moved = afterY - a.y;
              if (atEdge) {
                // 边界带：只做诊断（判据不覆盖），用来确认这一带到底有没有"真跳"
                if ((moved - expected).abs() > 1.0) {
                  edgeJumps.add(
                    '第 $i 步（${up ? '上' : '下'}滚）下标 ${a.index} 位移 '
                    '${moved.toStringAsFixed(0)} ≠ ${expected.toStringAsFixed(0)}'
                    '（pixels ${before.toStringAsFixed(0)} → '
                    '${pos.pixels.toStringAsFixed(0)}；'
                    '距顶 ${pos.pixels.toStringAsFixed(0)}；'
                    '距底 ${(pos.maxScrollExtent - pos.pixels).toStringAsFixed(0)}；'
                    'max ${max.toStringAsFixed(0)} → '
                    '${pos.maxScrollExtent.toStringAsFixed(0)}）',
                  );
                }
                break;
              }
              pageSamples++;
              if ((moved - expected).abs() > 1.0) {
                final MessageList w1 = tester.widget<MessageList>(
                  find.byType(MessageList),
                );
                final int stamp1 =
                    w1.revision + w1.padAboveStamp + w1.contentShiftStamp;
                jumps.add(
                  '第 $i 步（${up ? '上' : '下'}滚）下标 ${a.index} 的屏幕位移 '
                  '${moved.toStringAsFixed(1)}px ≠ ${expected.toStringAsFixed(0)}px'
                  '（pixels $before → ${pos.pixels.toStringAsFixed(0)}；'
                  'max ${max.toStringAsFixed(0)} → '
                  '${pos.maxScrollExtent.toStringAsFixed(0)}；'
                  '信号 ${stamp0 == stamp1 ? '无' : '有'} '
                  'revΔ ${w1.revision - w0.revision} '
                  'padΔ ${w1.padAboveStamp - w0.padAboveStamp} '
                  'shiftΔ ${w1.contentShiftStamp - w0.contentShiftStamp}）',
                );
              }
              break;
            }
          }

          // ② 拇指：均匀滚动下位移/长度变化有界、方向不反复
          final Rect? thumb1 = _thumb(tester);
          if (thumb0 != null && thumb1 != null) {
            final double dTop = thumb1.top - thumb0.top;
            final double dLen = thumb1.height - thumb0.height;
            thumbSteps.add(dTop.abs());
            thumbLenDeltas.add(dLen.abs());
            final bool reversed = up ? dTop > 1.0 : dTop < -1.0;
            if (reversed) {
              thumbReversals.add(
                '第 $i 步拇指反向：${up ? '上滚' : '下滚'} dTop=${dTop.toStringAsFixed(1)}px',
              );
            }
          }
          if (clamped) break;
        }
      }

      await sweep(up: true);
      // 折返：先到底，再匀速往下滚回底部
      pos.jumpTo(0);
      await tester.pump();
      await _flyIO(tester, rounds: 2);
      await sweep(up: false);

      // 打印现场，便于失败时定位（不靠日志也能从断言消息看到数字）
      final double maxThumbStep =
          thumbSteps.isEmpty ? 0 : thumbSteps.reduce(math.max);
      final double maxThumbLen =
          thumbLenDeltas.isEmpty ? 0 : thumbLenDeltas.reduce(math.max);
      // ignore: avoid_print
      print(
        'EXTREME-COLLAPSE-01 采样：页面判据取样 $pageSamples 次、跳变 ${jumps.length} 条；'
        '拇指最大单步位移 ${maxThumbStep.toStringAsFixed(1)}px；'
        '拇指最大长度变化 ${maxThumbLen.toStringAsFixed(1)}px；'
        '拇指反向 ${thumbReversals.length} 次；'
        '视口顶格最高 ${maxVisibleH.toStringAsFixed(0)}px、>300px 的步 $tallVisibleSteps 次；'
        '边界带诊断 ${edgeJumps.length} 条'
        '${edgeJumps.isEmpty ? '' : '：${edgeJumps.take(6).join(' ｜ ')}'}',
      );
      for (final String j in jumps.take(6)) {
        // ignore: avoid_print
        print('EXTREME-COLLAPSE-01 页面：$j');
      }
      for (final String j in thumbReversals.take(6)) {
        // ignore: avoid_print
        print('EXTREME-COLLAPSE-01 拇指：$j');
      }

      // ── 判据 ──────────────────────────────────────────────────────
      expect(
        firstFrameJumps,
        isEmpty,
        reason: '布局那一帧就跳了（共 ${firstFrameJumps.length} 条）：'
            '${firstFrameJumps.take(6).join(' ｜ ')}',
      );
      expect(
        jumps,
        isEmpty,
        reason: '页面跳了（共 ${jumps.length} 条）：${jumps.take(6).join(' ｜ ')}',
      );
      expect(
        maxThumbStep,
        lessThanOrEqualTo(8.0),
        reason: '拇指异常抖动：均匀 ${step.toStringAsFixed(0)}px 滚动中出现 '
            '${maxThumbStep.toStringAsFixed(1)}px 的单步位移（上限 8px）',
      );
      expect(
        maxThumbLen,
        lessThanOrEqualTo(2.0),
        reason: '拇指异常抖动：单步长度变化 ${maxThumbLen.toStringAsFixed(1)}px（上限 2px）',
      );
      expect(
        thumbReversals,
        isEmpty,
        reason: '拇指方向反复（共 ${thumbReversals.length} 次）：'
            '${thumbReversals.take(6).join(' ｜ ')}',
      );

      // 收尾：烧掉面板里的超时定时器，别留 pending timer
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 6));
    },
    // 全量跑时同机并发多个测试文件，这条压力用例本身要两分钟左右 ⇒ 给足超时
    timeout: const Timeout(Duration(minutes: 8)),
  );
}
