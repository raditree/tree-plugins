import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/message_scrollbar.dart';

import 'support/message_feed_test_utils.dart';

/// 中栏消息列表的跟随 / 阅读 / 分页行为（路线 2：反向 ListView）。
///
/// 口径变化（用户 2026-11-22 拍板）：
/// - 列表 `reverse: true`：`pixels == 0` = **最新端**（贴底跟随）；
/// - 向上看历史 = `pixels` 增大；阅读期新消息进缓冲，不顶走正在读的内容；
/// - 更旧的页只追加在窗口末尾 ⇒ 向上补页**零补偿**（视口像素与锚点都不动）；
/// - 滑块的几何只由全局下标与 total 决定，补页不改变它。
void main() {
  ScrollPosition positionOf(WidgetTester tester) => tester
      .state<ScrollableState>(find.byType(Scrollable).first)
      .position;

  double offsetOf(WidgetTester tester) => positionOf(tester).pixels;

  /// 获取「回到底部」按钮的显隐透明度（0=隐藏 / 1=显示）
  double buttonOpacity(WidgetTester tester) {
    final Finder f = find.ancestor(
      of: find.byIcon(Icons.arrow_downward),
      matching: find.byType(AnimatedOpacity),
    );
    return tester.widget<AnimatedOpacity>(f).opacity;
  }

  /// 「回到底部」按钮：点它的 InkWell（图标本身不参与命中测试，点 Icon 会 miss）。
  Finder bottomButton() => find
      .ancestor(
        of: find.byIcon(Icons.arrow_downward),
        matching: find.byType(InkWell),
      )
      .first;

  Future<GlobalKey<_HarnessState>> pumpList(
    WidgetTester tester, {
    VoidCallback? reloadTail,
  }) async {
    final GlobalKey<_HarnessState> k = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: k, reloadTail: reloadTail));
    await tester.pumpAndSettle();
    return k;
  }

  /// 视口里某条消息的屏幕位置（找不到返回 null）。
  double? textDy(WidgetTester tester, String text) {
    final Finder f = find.text(text);
    if (f.evaluate().isEmpty) return null;
    return tester.getTopLeft(f.first).dy;
  }

  testWidgets('贴底时新增消息保持贴底，回底按钮隐藏', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpList(tester);
    expect(offsetOf(tester), lessThanOrEqualTo(1));

    key.currentState!.addMessage();
    await tester.pumpAndSettle();

    expect(offsetOf(tester), lessThanOrEqualTo(1),
        reason: '反向列表里 pixels 0 = 最新端：新增后仍然贴底');
    expect(buttonOpacity(tester), 0);
  });

  testWidgets('阅读时新消息进缓冲：视口像素与锚点都零位移，按钮带条数', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpList(tester);

    // 往上翻 = 看更旧内容（反向列表：pixels 增大）
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(420);
    await tester.pumpAndSettle();
    expect(offsetOf(tester), greaterThan(150));
    expect(buttonOpacity(tester), 1);

    // 找一条可见锚点
    String? anchor;
    double? anchorDy;
    for (int i = 38; i >= 0; i--) {
      final double? dy = textDy(tester, '消息内容 $i');
      if (dy == null) continue;
      if (dy > 60 && dy < 520) {
        anchor = '消息内容 $i';
        anchorDy = dy;
        break;
      }
    }
    expect(anchor, isNotNull);
    final double pixelsBefore = pos.pixels;

    // 新消息到达：阅读期间必须进缓冲，不能把正在读的那一段顶走
    key.currentState!.addMessage();
    key.currentState!.touch();
    await tester.pumpAndSettle();

    expect(key.currentState!.feed.bufferedCount, 1);
    expect((pos.pixels - pixelsBefore).abs(), lessThan(0.5),
        reason: '阅读模式下属视口锁定，offset 不应发生任何漂移');
    expect((textDy(tester, anchor!)! - anchorDy!).abs(), lessThan(1));
    expect(find.text('1 条新消息'), findsOneWidget,
        reason: '缓冲里有新消息 ⇒ 回底按钮带角标（D1）');
  });

  testWidgets('只有完全压回最新端才恢复跟随（差一点仍是阅读）',
      (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpList(tester);
    final ScrollPosition pos = positionOf(tester);

    pos.jumpTo(400);
    await tester.pumpAndSettle();
    expect(buttonOpacity(tester), 1);

    pos.jumpTo(8);
    await tester.pumpAndSettle();
    expect(buttonOpacity(tester), 1, reason: '距最新端 8px：仍是阅读模式');

    pos.jumpTo(0);
    await tester.pumpAndSettle();
    expect(buttonOpacity(tester), 0);
    expect(key.currentState!.feed.following, isTrue);

    key.currentState!.addMessage();
    await tester.pumpAndSettle();
    expect(offsetOf(tester), lessThanOrEqualTo(1), reason: '恢复跟随后继续贴底');
    expect(key.currentState!.feed.bufferedCount, 0);
  });

  testWidgets('点击「回到底部」：合并缓冲并回到最新端', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpList(tester);
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(400);
    await tester.pumpAndSettle();

    key.currentState!.addMessage();
    await tester.pumpAndSettle();
    expect(key.currentState!.feed.bufferedCount, 1);
    expect(buttonOpacity(tester), 1);

    await tester.tap(bottomButton());
    await tester.pumpAndSettle();

    expect(offsetOf(tester), lessThanOrEqualTo(1));
    expect(buttonOpacity(tester), 0);
    expect(key.currentState!.feed.bufferedCount, 0);
    expect(find.text('新消息 0'), findsWidgets);
  });

  testWidgets('窗口不在最新端时的「回到底部」= 请面板重载末尾一段',
      (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = GlobalKey<_HarnessState>();
    int reloads = 0;
    await tester.pumpWidget(_Harness(
      key: key,
      reloadTail: () {
        reloads++;
        key.currentState!.reloadTail();
      },
    ));
    await tester.pumpAndSettle();

    key.currentState!.seekAway();
    await tester.pumpAndSettle();
    expect(key.currentState!.feed.atTail, isFalse);

    // 往上翻一点让按钮出现（窗口不在尾部）
    positionOf(tester).jumpTo(200);
    await tester.pumpAndSettle();
    expect(buttonOpacity(tester), 1);

    await tester.tap(bottomButton());
    await tester.pumpAndSettle();

    expect(reloads, 1, reason: '窗口不在尾部 ⇒ 重载末尾一段（落点确定）');
    expect(key.currentState!.feed.total, 40);
    expect(buttonOpacity(tester), 0, reason: '重载后回到最新（恢复跟随）');
    expect(offsetOf(tester), lessThanOrEqualTo(1));
  });

  testWidgets('首帧即底；切 agent 换窗口后仍然直接贴底', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpList(tester);
    expect(offsetOf(tester), lessThanOrEqualTo(1));
    expect(find.text('消息内容 39'), findsWidgets, reason: '首帧就画最新的那一段');

    key.currentState!.switchAgent();
    await tester.pumpAndSettle();

    expect(offsetOf(tester), lessThanOrEqualTo(1), reason: '换窗口后不能停在中段');
    expect(buttonOpacity(tester), 0);
    expect(find.text('新 agent 消息 39'), findsWidgets);
  });

  testWidgets('向上补页：视口像素与锚点零位移（反向列表的零补偿）',
      (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpList(tester);
    // 长会话：窗口只热末尾 40 条（160..199）
    key.currentState!.setTotal(200);
    await tester.pumpAndSettle();

    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(pos.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(key.currentState!.olderRequests, greaterThan(0),
        reason: '滚到已加载窗口的最旧端 ⇒ 末尾哨兵触发补页');

    String? anchor;
    double? anchorDy;
    for (int i = 0; i < 40; i++) {
      final double? dy = textDy(tester, '消息内容 ${160 + i}');
      if (dy == null) continue;
      if (dy > 60 && dy < 520) {
        anchor = '消息内容 ${160 + i}';
        anchorDy = dy;
        break;
      }
    }
    expect(anchor, isNotNull, reason: '测试前提：视口里有已加载消息');
    final double pixelsBefore = pos.pixels;

    // 更旧的一页（51 条）追加在窗口末尾
    key.currentState!.fillAbove(51);
    await tester.pumpAndSettle();

    expect(key.currentState!.feed.oldestIndex, 109);
    expect((pos.pixels - pixelsBefore).abs(), lessThan(0.5),
        reason: '旧页只追加在末尾：已布局子项的 scrollOffset 不变，列表无需补偿');
    expect((textDy(tester, anchor!)! - anchorDy!).abs(), lessThan(1.0),
        reason: '锚点被推走了：before=$anchorDy after=${textDy(tester, anchor)}');
  });

  testWidgets('滑块几何只随 total：补页不改变拇指长度', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpList(tester);
    key.currentState!.setTotal(600);
    await tester.pumpAndSettle();

    expect(find.byType(MessageScrollbar), findsOneWidget);
    final double before =
        tester.getSize(find.byKey(messageScrollbarThumbKey)).height;

    // 补 51 条更旧的行（total 不变）
    key.currentState!.fillAbove(51);
    await tester.pumpAndSettle();
    final double after =
        tester.getSize(find.byKey(messageScrollbarThumbKey)).height;

    expect((after - before).abs(), lessThan(1.0),
        reason: '拇指长度 = 可见条数 / total：补页不改变 total，不该忽长忽短');
    expect(key.currentState!.feed.total, 600);
  });

  testWidgets('定位到历史消息后进入阅读模式', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpList(tester);

    key.currentState!.locate('m5');
    await tester.pumpAndSettle();

    expect(offsetOf(tester), greaterThan(100)); // 已离开最新端
    expect(buttonOpacity(tester), 1); // 进入阅读模式
    expect(find.text('消息内容 5'), findsWidgets); // 目标消息已构建
  });

  testWidgets('历史整批重载：直达最新端并恢复跟随', (WidgetTester tester) async {
    final GlobalKey<_HarnessState> key = await pumpList(tester);
    positionOf(tester).jumpTo(400);
    await tester.pumpAndSettle();
    expect(buttonOpacity(tester), 1);

    key.currentState!.reload();
    await tester.pumpAndSettle();

    expect(offsetOf(tester), lessThanOrEqualTo(1));
    expect(buttonOpacity(tester), 0);
  });
}

/// 测试宿主：持有一个**稳定**的 [MessageFeed]（与真面板一样原地变更）。
class _Harness extends StatefulWidget {
  const _Harness({super.key, this.reloadTail});

  /// 面板的「重载末尾一段」（null = 不接：列表只能原地跳回最新端）
  final VoidCallback? reloadTail;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  final MessageFeed feed = MessageFeed();

  final List<ChatMessage> _messages = <ChatMessage>[];

  int revision = 0;
  bool bottomJump = false;
  String? _locateId;
  int _locateRevision = 0;
  int _live = 0;

  /// 整份会话多少条（窗口只覆盖末尾一段）
  int total = 40;

  /// 已加载那一段在全局下标里的起点
  int offset = 0;

  /// 帧后报上来的视口区间（-1 = 还没报过）
  int windowFirst = -1;
  int windowLast = -1;
  int rendered = 0;

  /// 末尾哨兵请求过几次更旧的页
  int olderRequests = 0;

  @override
  void initState() {
    super.initState();
    _messages.addAll(pageOf(0, total, textPrefix: '消息内容'));
    feed.resetTail(offset: 0, total: total, messages: _messages);
  }

  /// 造一个长会话：[n] 条，只有末尾 40 条是热的。
  void setTotal(int n) {
    final int count = _messages.length;
    final int newOffset = n - count;
    setState(() {
      total = n;
      offset = newOffset;
      _messages
        ..clear()
        ..addAll(pageOf(newOffset, count, textPrefix: '消息内容'));
      feed.resetTail(offset: offset, total: total, messages: _messages);
      revision++;
    });
  }

  /// 面板向上补页：[n] 条更旧的显示行追加在窗口末尾。
  void fillAbove(int n) {
    final int newOffset = offset - n;
    final List<ChatMessage> page = pageOf(
      newOffset,
      n,
      textPrefix: '消息内容',
    );
    final bool ok = feed.appendOlder(
      offset: newOffset,
      total: total,
      messages: page,
    );
    expect(ok, isTrue, reason: '测试宿主只造连续页');
    setState(() {
      offset = newOffset;
      _messages.insertAll(0, page);
      revision++;
    });
  }

  /// 把窗口换成中段（定位/滑块拖到窗口外之后的形态）：不在尾部。
  void seekAway() {
    setState(() {
      offset = 300;
      _messages
        ..clear()
        ..addAll(pageOf(300, 40, textPrefix: '消息内容'));
      feed.resetAround(offset: 300, total: 600, messages: _messages);
      revision++;
    });
  }

  /// 模拟面板的「重载末尾一段」：窗口换成一份末尾页并直达最新端
  void reloadTail() {
    setState(() {
      total = 40;
      offset = 0;
      _messages
        ..clear()
        ..addAll(pageOf(0, 40, textPrefix: '消息内容'));
      feed.resetTail(offset: 0, total: total, messages: _messages);
      revision++;
      bottomJump = true;
    });
  }

  /// 模拟新增消息（流式 msg_start / 新消息到达）
  void addMessage() {
    final int n = _live++;
    setState(() {
      final ChatMessage message = ChatMessage(
        id: 'live$n',
        role: 'agent',
        content: '新消息 $n',
        timestamp: DateTime(2026, 1, 1, 13, 0),
      );
      total += 1;
      _messages.add(message);
      feed.appendTail(message);
      revision++;
      bottomJump = false;
    });
  }

  /// 模拟 revision 变化但无新消息（如 msg_end / tool 卡片更新）
  void touch() {
    setState(() {
      revision++;
      bottomJump = false;
    });
  }

  /// 模拟历史整批重载（切会话 / 切 agent）
  void reload() {
    setState(() {
      revision++;
      bottomJump = true;
    });
  }

  /// 切 agent：窗口换成另一份内容（最新端贴底）
  void switchAgent() {
    setState(() {
      total = 40;
      offset = 0;
      _messages
        ..clear()
        ..addAll(pageOf(0, 40, prefix: 'n', textPrefix: '新 agent 消息'));
      feed.resetTail(offset: 0, total: total, messages: _messages);
      revision++;
    });
  }

  /// 模拟定位跳转到指定消息
  void locate(String id) {
    setState(() {
      _locateId = id;
      _locateRevision++;
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        body: MessageList(
          feed: feed,
          revision: revision,
          scrollToMessageId: _locateId,
          scrollToRevision: _locateRevision,
          bottomJump: bottomJump,
          onNeedOlder: () => olderRequests++,
          // 只记账：真面板会按这个区间做旧侧裁剪
          onWindowChanged: (int first, int last, int drawn) {
            windowFirst = first;
            windowLast = last;
            rendered = drawn;
          },
          onReloadTail: widget.reloadTail,
        ),
      ),
    );
  }
}
