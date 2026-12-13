import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';

import 'support/message_feed_test_utils.dart';

/// 反向窗口模型（[MessageFeed]）的行为（路线 2，用户 2026-11-22 拍板）。
///
/// 钉住四件事：
/// - **最新在前、连续一段**：局部下标 0 = 最新；全局下标存在每一行上；
/// - **向上补页零补偿**：更旧的页只追加在末尾，已渲染行不动；
/// - **阅读期尾巴冻结**：不在尾部时新消息进缓冲、视口下方的增量进 pending；
/// - **只裁旧侧**：限制缓存长度不改变视口那一侧。
void main() {
  ChatMessage msg(String id, {String? content}) => ChatMessage(
        id: id,
        role: 'agent',
        content: content ?? '正文 $id',
        timestamp: DateTime(2026, 1, 1),
      );

  group('末尾页（resetTail）', () {
    test('最新在前：局部 0 = 最新，全局下标逐行递减', () {
      final MessageFeed feed = feedOf(
        pageOf(160, 40),
        offset: 160,
        total: 200,
      );
      expect(feed.rows.length, 40);
      expect(feed.newestIndex, 199);
      expect(feed.oldestIndex, 160);
      expect(feed.rows.first.message!.id, 'm199');
      expect(feed.rows.last.message!.id, 'm160');
      expect(feed.total, 200);
      expect(feed.atTail, isTrue);
      expect(feed.hasOlder, isTrue);
      expect(feed.exhausted, isFalse);
    });

    test('已加载到全局 0：exhausted，不再有更旧的页', () {
      final MessageFeed feed = feedOf(pageOf(0, 40), total: 40);
      expect(feed.exhausted, isTrue);
      expect(feed.hasOlder, isFalse);
      expect(feed.atTail, isTrue);
    });

    test('loadedList 是最旧在前（旧窗口口径，同步 SubagentTranscript 用）', () {
      final MessageFeed feed = feedOf(pageOf(0, 3), total: 3);
      expect(
        feed.loadedList.map((ChatMessage m) => m.id).toList(),
        <String>['m0', 'm1', 'm2'],
      );
    });

    test('resetTail 递增 jumpStamp：列表据此跳回最新端', () {
      final MessageFeed feed = MessageFeed();
      final int before = feed.jumpStamp;
      feed.resetTail(offset: 0, total: 2, messages: pageOf(0, 2));
      expect(feed.jumpStamp, before + 1);
    });
  });

  group('实时追加（appendTail）', () {
    test('跟随：直接插到最前，全局下标顺延', () {
      final MessageFeed feed = feedOf(pageOf(0, 3), total: 3);
      feed.appendTail(msg('m3'));
      expect(feed.newestIndex, 3);
      expect(feed.rows.first.message!.id, 'm3');
      expect(feed.total, 4);
      expect(feed.atTail, isTrue);
      expect(feed.indexOfId('m3'), 0);
    });

    test('阅读：新消息进缓冲，窗口最新端与 total 分开', () {
      final MessageFeed feed = feedOf(pageOf(0, 3), total: 3);
      feed.observeViewportAtOrigin(false);
      feed.appendTail(msg('m3'));
      expect(feed.newestIndex, 2, reason: '窗口里的最新一条没变');
      expect(feed.bufferedCount, 1);
      expect(feed.total, 4, reason: '滑块分母要跟着涨');
      expect(feed.atTail, isFalse);
      expect(feed.byId('m3'), isNotNull, reason: '缓冲里的新消息也要能按 id 找到');
    });

    test('mergeBuffered：一次合并回来、贴回尾部并请求跳底', () {
      final MessageFeed feed = feedOf(pageOf(0, 3), total: 3);
      feed.observeViewportAtOrigin(false);
      feed.appendTail(msg('m3'));
      feed.appendTail(msg('m4'));
      final int stamp = feed.jumpStamp;
      expect(feed.mergeBuffered(), 2);
      expect(feed.bufferedCount, 0);
      expect(feed.newestIndex, 4);
      expect(feed.atTail, isTrue);
      // S5：`following` 是"视口在原点 && 窗口贴尾"的推导量，合并不写它；
      // 列表把视口送回原点后再观测一次才为真（同一份状态机，不留残留意图）。
      expect(feed.following, isFalse, reason: '视口还在阅读位置');
      expect(feed.observeViewportAtOrigin(true), isTrue, reason: '跟随状态确实变了');
      expect(feed.following, isTrue);
      expect(feed.jumpStamp, stamp + 1);
    });

    test('atTailIgnoringBuffer：缓冲非空仍判贴尾（滚回底部该合并，2026-11-25 热修 H4）', () {
      final MessageFeed feed = feedOf(pageOf(0, 3), total: 3);
      feed.observeViewportAtOrigin(false);
      feed.appendTail(msg('m3'));
      feed.appendTail(msg('m4'));
      expect(feed.atTail, isFalse, reason: '旧判据在缓冲非空时恒假 ⇒ 贴底不合并');
      expect(feed.atTailIgnoringBuffer, isTrue,
          reason: '窗口最新端就是会话末尾：滚到底应恢复跟随');
    });

    // ── 空会话首条（2026-12-13）────────────────────────────────────────────
    //
    // 用户报的"第一次输入之后跳转"的主因：空窗口下 `following` 恒假，于是
    // 首条及后续所有新消息全进缓冲，而合并只在"following 翻转沿"发生 ⇒ 自锁，
    // 只能靠手点「回到底部 · N 条新消息」。下面三条钉住那个自锁不再存在。
    group('空会话（窗口一行都没有）', () {
      test('resetTail 空页 ⇒ 判贴尾、跟随为真（不再是恒假）', () {
        final MessageFeed feed = feedOf(const <ChatMessage?>[]);
        expect(feed.rows, isEmpty);
        expect(feed.atTailIgnoringBuffer, isTrue,
            reason: '窗口空 ⇒ 外面没有更旧的可保护内容 ⇒ 算贴尾');
        expect(feed.following, isTrue,
            reason: '视口在原点 + 贴尾 ⇒ 跟随，首条消息才会直接进窗口而不是缓冲');
        expect(feed.isEmpty, isTrue);
      });

      test('空页后 appendTail 直接进 rows，不进缓冲', () {
        final MessageFeed feed = feedOf(const <ChatMessage?>[]);
        feed.appendTail(msg('m0'));
        expect(feed.bufferedCount, 0, reason: '空会话的首条不许进缓冲（那是自锁的起点）');
        expect(feed.rows.length, 1);
        expect(feed.rows.first.message!.id, 'm0');
        expect(feed.newestIndex, 0);
        expect(feed.total, 1);

        // 第二条（agent 回复）也一样
        feed.appendTail(msg('m1'));
        expect(feed.bufferedCount, 0);
        expect(feed.rows.length, 2);
        expect(feed.isEmpty, isFalse);
      });

      test('视口不在原点时报的观测仍能让它转成"不跟随"', () {
        // 防止把上一条改成"空窗口恒跟随"这种粗暴口径：观测量仍有一票否决。
        final MessageFeed feed = feedOf(const <ChatMessage?>[]);
        expect(feed.observeViewportAtOrigin(false), isTrue,
            reason: '从跟随转到不跟随，列表要据此重建按钮');
        expect(feed.following, isFalse);
        feed.appendTail(msg('m0'));
        expect(feed.bufferedCount, 1, reason: '用户明确不在底部时，新消息仍应进缓冲');
      });
    });

    test('atTailIgnoringBuffer：定位重锚（窗口不在末尾）不判贴尾', () {
      final MessageFeed feed = feedOf(pageOf(0, 3), total: 3);
      feed.resetAround(offset: 40, total: 100, messages: pageOf(40, 3));
      expect(feed.atTailIgnoringBuffer, isFalse,
          reason: '中段窗口 pixels=0 不是贴底，不许误恢复跟随');
    });
  });

  group('向上补页（appendOlder）', () {
    test('连续：追加在末尾，窗口最新端与已渲染行都不动', () {
      final MessageFeed feed = feedOf(
        pageOf(160, 40),
        offset: 160,
        total: 200,
      );
      final FeedRow newestBefore = feed.rows.first;
      final bool ok = feed.appendOlder(
        offset: 109,
        total: 200,
        messages: pageOf(109, 51),
      );
      expect(ok, isTrue);
      expect(feed.rows.length, 91);
      expect(feed.oldestIndex, 109);
      expect(identical(feed.rows.first, newestBefore), isTrue,
          reason: '已有行不能被重建：反向列表靠它零补偿');
      expect(feed.rows.last.message!.id, 'm109');
      expect(feed.hasOlder, isTrue);
    });

    test('接不上（下标漂移）：返回 false 且一行都不改（调用方整窗重载自愈）', () {
      final MessageFeed feed = feedOf(
        pageOf(160, 40),
        offset: 160,
        total: 200,
      );
      final int rowsBefore = feed.rows.length;
      final bool ok = feed.appendOlder(
        offset: 120,
        total: 200,
        messages: pageOf(120, 51),
      );
      expect(ok, isFalse);
      expect(feed.rows.length, rowsBefore);
      expect(feed.oldestIndex, 160);
    });

    test('空页 = 更旧的方向到头（不再问）', () {
      final MessageFeed feed = feedOf(
        pageOf(160, 40),
        offset: 160,
        total: 200,
      );
      expect(
        feed.appendOlder(offset: 109, total: 200, messages: <ChatMessage>[]),
        isTrue,
      );
      expect(feed.exhausted, isTrue);
      expect(feed.hasOlder, isFalse);
    });

    test('补到全局 0：exhausted', () {
      final MessageFeed feed = feedOf(pageOf(10, 30), offset: 10, total: 40);
      expect(
        feed.appendOlder(offset: 0, total: 40, messages: pageOf(0, 10)),
        isTrue,
      );
      expect(feed.oldestIndex, 0);
      expect(feed.exhausted, isTrue);
    });

    test('exhausted 以服务端 has_more 为准（S6：不再靠"空页"猜）', () {
      final MessageFeed feed = feedOf(pageOf(160, 40), offset: 160, total: 200);
      expect(feed.exhausted, isFalse);
      // 老服务端预算截短：这一页只回了 10 条、还在中段，但服务端说没有更早的了
      expect(
        feed.appendOlder(
          offset: 150,
          total: 200,
          messages: pageOf(150, 10),
          hasMore: false,
        ),
        isTrue,
      );
      expect(feed.exhausted, isTrue, reason: 'has_more=false 就是到头了');
      expect(feed.hasOlder, isFalse);
    });

    test('has_more=true 时不因"这一页很短"提前认定到头', () {
      final MessageFeed feed = feedOf(pageOf(160, 40), offset: 160, total: 200);
      expect(
        feed.appendOlder(
          offset: 155,
          total: 200,
          messages: pageOf(155, 5),
          hasMore: true,
        ),
        isTrue,
      );
      expect(feed.exhausted, isFalse);
      expect(feed.hasOlder, isTrue);
    });

    test('缺口（markGap / clearGap）：失败的页不许改动窗口，接上就清掉', () {
      final MessageFeed feed = feedOf(pageOf(160, 40), offset: 160, total: 200);
      expect(feed.hasGap, isFalse);
      // 接不上：一行都不改（调用方保留窗口、只记缺口）
      expect(
        feed.appendOlder(offset: 128, total: 200, messages: pageOf(128, 20)),
        isFalse,
      );
      expect(feed.oldestIndex, 160);
      expect(feed.hasGap, isFalse, reason: '窗口没动过，缺口由调用方记');
      feed.markGap();
      expect(feed.hasGap, isTrue);
      expect(feed.gapAt, 160, reason: '缺口默认记在窗口最旧端');
      // 重新接上：缺口自动清掉
      expect(
        feed.appendOlder(offset: 109, total: 200, messages: pageOf(109, 51)),
        isTrue,
      );
      expect(feed.hasGap, isFalse);
    });
  });

  group('阅读期冻结（appendChunk / setVisibleFirstLocal）', () {
    test('跟随：增量直接写进正文', () {
      final MessageFeed feed = feedOf(<ChatMessage?>[msg('a', content: '')]);
      expect(feed.appendChunk('a', '你'), isTrue);
      expect(feed.byId('a')!.content, '你');
    });

    test('阅读：视口下方（local < firstVisible）的增量先进 pending，进视口才合并', () {
      final MessageFeed feed = feedOf(
        <ChatMessage?>[
          msg('m0', content: ''),
          msg('m1', content: ''),
          msg('m2', content: ''),
          msg('m3', content: ''),
          msg('m4', content: ''),
        ],
      );
      feed.observeViewportAtOrigin(false);
      feed.setVisibleFirstLocal(2); // 视口 [2..]
      // 局部 0/1 在视口下方：冻结
      expect(feed.appendChunk('m4', 'A'), isTrue);
      expect(feed.appendChunk('m3', 'B'), isTrue);
      expect(feed.byId('m4')!.content, '');
      expect(feed.byId('m3')!.content, '');
      // 局部 4 在视口上方：可以立刻长高（只影响更旧方向）
      expect(feed.appendChunk('m0', 'C'), isTrue);
      expect(feed.byId('m0')!.content, 'C');

      // 视口滚到包含局部 1 ⇒ 那一带的 pending 合并进正文
      feed.setVisibleFirstLocal(1);
      expect(feed.byId('m4')!.content, '');
      expect(feed.byId('m3')!.content, 'B');
    });

    test('回到底部时 pending 清空、缓冲合并（同帧不画中间态）', () {
      final MessageFeed feed = feedOf(<ChatMessage?>[msg('a', content: '')]);
      feed.observeViewportAtOrigin(false);
      feed.setVisibleFirstLocal(1);
      feed.appendChunk('a', 'x');
      expect(feed.byId('a')!.content, '');
      feed.mergeBuffered();
      expect(feed.byId('a')!.content, '');
      // `following` 是位置推导量：合并自己不写它，列表把视口送回原点后才为真
      // （S5：以前 `mergeBuffered` 顺手把 following 置 true，那是第二套状态机）。
      feed.observeViewportAtOrigin(true);
      expect(feed.following, isTrue);
      feed.appendChunk('a', 'y');
      expect(feed.byId('a')!.content, 'y', reason: '回到尾部后不再冻结');
    });

    test('增量走 appendContent：contentVersion 递增（R7 卡片级重建信号）', () {
      final MessageFeed feed = feedOf(<ChatMessage?>[
        msg('a', content: ''),
        msg('b', content: ''),
      ]);
      final ChatMessage a = feed.byId('a')!;
      final ChatMessage b = feed.byId('b')!;
      int aNotified = 0;
      int bNotified = 0;
      a.contentVersion.addListener(() => aNotified++);
      b.contentVersion.addListener(() => bNotified++);
      feed.appendChunk('a', '你');
      expect(a.content, '你');
      expect(aNotified, 1);
      expect(bNotified, 0, reason: '只有被写正文的那条该收到通知');
      // pending 合并进视口时同样走 appendContent（局部 1=a 在视口下方 ⇒ 冻结）
      feed.observeViewportAtOrigin(false);
      feed.setVisibleFirstLocal(2);
      feed.appendChunk('a', '好');
      expect(a.content, '你', reason: '冻结期不落正文');
      expect(aNotified, 1);
      feed.setVisibleFirstLocal(1);
      expect(a.content, '你好');
      expect(aNotified, 2);
    });
  });

  group('落库替换（replacePersisted）', () {
    test('同 id 换成落库版本；窗口外与未知 id 忽略', () {
      final MessageFeed feed = feedOf(
        <ChatMessage?>[msg('a'), msg('b')],
        total: 2,
      );
      final FeedRow row = feed.rows.first;
      final ChatMessage persisted = msg('b', content: '落库版');
      feed.replacePersisted(
        total: 2,
        messages: <ChatMessage>[persisted, msg('ghost')],
      );
      expect(identical(row.message, persisted), isTrue);
      expect(feed.byId('ghost'), isNull);
      expect(feed.rows.length, 2);
    });

    test('核心 total 更大时跟着涨（滑块分母）', () {
      final MessageFeed feed = feedOf(pageOf(0, 2), total: 2);
      feed.replacePersisted(total: 5, messages: <ChatMessage>[]);
      expect(feed.total, 5);
    });
  });

  group('旧侧裁剪（trimOlder）', () {
    test('只删最旧的一端，最新端与 total 不变', () {
      final MessageFeed feed = feedOf(pageOf(0, 100), total: 100);
      final int totalBefore = feed.total;
      final int removed = feed.trimOlder(10);
      expect(removed, 90);
      expect(feed.rows.length, 10);
      expect(feed.oldestIndex, 90);
      expect(feed.newestIndex, 99);
      expect(feed.total, totalBefore);
      expect(feed.indexOfId('m0'), -1);
      expect(feed.byId('m0'), isNull);
    });

    test('至少保留一行（keepRows 下限）', () {
      final MessageFeed feed = feedOf(pageOf(0, 3), total: 3);
      expect(feed.trimOlder(0), 2);
      expect(feed.rows.length, 1);
    });

    test('裁掉的旧端能再补页：撤销 exhausted，不能变成假顶端', () {
      // 真实会话的形状：首屏一次载入整段历史（offset=0 ⇒ exhausted=true），
      // 随后窗口裁剪把最旧的一段删掉——旧内容还在服务端，必须能按 `before=`
      // 再取回来（否则 `hasOlder=false`，列表停在半路且永远不补页）。
      final MessageFeed feed = feedOf(pageOf(0, 106), total: 106);
      expect(feed.exhausted, isTrue);
      expect(feed.oldestIndex, 0);

      final int removed = feed.trimOlder(52);
      expect(removed, 54);
      expect(feed.oldestIndex, 54);
      expect(feed.exhausted, isFalse, reason: '旧端只是被裁掉，服务端还有');
      expect(feed.hasOlder, isTrue);

      // 接着按 before=m54 那一页补回来（offset 4 + 50 条 = 54，连续）
      final bool ok =
          feed.appendOlder(offset: 4, total: 106, messages: pageOf(4, 50));
      expect(ok, isTrue);
      expect(feed.oldestIndex, 4);
      expect(feed.hasOlder, isTrue);

      final bool ok2 = feed.appendOlder(
        offset: 0,
        total: 106,
        messages: pageOf(0, 4),
        hasMore: false,
      );
      expect(ok2, isTrue);
      expect(feed.exhausted, isTrue, reason: '真的补到下标 0 才到底');
    });

    test('单元模式裁掉旧端后同样能再补页', () {
      final MessageFeed feed = MessageFeed();
      feed.resetTailUnits(
        offset: 0,
        total: 106,
        units: <FeedRow>[
          for (int i = 0; i < 106; i++)
            FeedRow(
              message: pageOf(i, 1).single,
              globalIndex: i,
              unitId: 'msg:m$i',
            ),
        ],
        hasMore: false,
      );
      expect(feed.exhausted, isTrue);

      expect(feed.trimOlder(52), 54);
      expect(feed.oldestIndex, 54);
      expect(feed.hasOlder, isTrue);
      expect(feed.oldestUnitId, 'msg:m54');

      final List<FeedRow> older = <FeedRow>[
        for (int i = 4; i < 54; i++)
          FeedRow(
            message: pageOf(i, 1).single,
            globalIndex: i,
            unitId: 'msg:m$i',
          ),
      ];
      expect(feed.appendOlderUnits(offset: 4, total: 106, units: older), isTrue);
      expect(feed.oldestIndex, 4);
    });
  });

  group('定位重锚（resetAround）', () {
    test('窗口换成含目标的一页：不贴底、不递增 jumpStamp', () {
      final MessageFeed feed = MessageFeed();
      final int stamp = feed.jumpStamp;
      feed.resetAround(offset: 50, total: 300, messages: pageOf(50, 51));
      expect(feed.newestIndex, 100);
      expect(feed.oldestIndex, 50);
      expect(feed.atTail, isFalse);
      expect(feed.following, isFalse);
      expect(feed.jumpStamp, stamp, reason: '定位重锚不能被列表拽回最新端');
    });
  });

  group('下标换算', () {
    test('local <-> global：窗口外的全局下标返回 -1', () {
      final MessageFeed feed = feedOf(pageOf(100, 30), offset: 100, total: 300);
      expect(feed.localOfGlobal(129), 0);
      expect(feed.localOfGlobal(100), 29);
      expect(feed.localOfGlobal(99), -1);
      expect(feed.localOfGlobal(130), -1);
      expect(feed.globalOfLocal(0), 129);
      expect(feed.globalOfLocal(29), 100);
    });

    test('空 id 不进索引（流式占位消息没有 id）', () {
      final MessageFeed feed = feedOf(<ChatMessage?>[
        ChatMessage(
          id: '',
          role: 'agent',
          content: '无 id',
          timestamp: DateTime(2026, 1, 1),
        ),
      ]);
      expect(feed.containsId(''), isFalse);
      expect(feed.byId(''), isNull);
      expect(feed.indexOfId(''), -1);
    });
  });
}
