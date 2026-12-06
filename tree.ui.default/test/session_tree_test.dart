import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_default/ui/models/session.dart';
import 'package:tree_ui_default/ui/services/session_tree.dart';

/// 左栏会话树的分组口径（用户 2026-12-06：「按类型（pinned/未置顶）、
/// 时间（今天/一周内/一月内/更早）做两级」）。
///
/// 这里钉住的是**纯分组**：一级类型、二级时间桶、桶内顺序不重排、空组不出现。
void main() {
  ChatSession session(String id, {int updatedAt = 0}) => ChatSession(
    sessionId: id,
    title: id,
    updatedAt: updatedAt,
  );

  int at(DateTime time) => time.millisecondsSinceEpoch;

  final DateTime now = DateTime(2026, 12, 6, 12);

  group('时间桶', () {
    test('今天按日历日算（不是 24 小时窗口）', () {
      expect(
        sessionBucketOf(at(DateTime(2026, 12, 6, 0, 1)), now: now),
        SessionTimeBucket.today,
      );
      expect(
        sessionBucketOf(at(DateTime(2026, 12, 5, 23, 59)), now: now),
        SessionTimeBucket.week,
        reason: '昨天 23:59 不属于「今天」，但还在一周内',
      );
    });

    test('一周内 / 一月内 / 更早的边界', () {
      expect(
        sessionBucketOf(at(DateTime(2026, 12, 1)), now: now),
        SessionTimeBucket.week,
      );
      expect(
        sessionBucketOf(at(DateTime(2026, 11, 20)), now: now),
        SessionTimeBucket.month,
        reason: '16 天前 → 一月内',
      );
      expect(
        sessionBucketOf(at(DateTime(2026, 6, 1)), now: now),
        SessionTimeBucket.older,
      );
      expect(
        sessionBucketOf(0, now: now),
        SessionTimeBucket.older,
        reason: 'updatedAt = 0 的老数据 / 从未活跃 → 更早',
      );
    });

    test('时间戳在未来（时钟漂移）：算今天，不许甩进「更早」', () {
      expect(
        sessionBucketOf(at(DateTime(2026, 12, 7)), now: now),
        SessionTimeBucket.today,
      );
    });
  });

  group('两级树', () {
    test('置顶组排最前且不再分桶；未置顶按今天/一周内/一月内/更早分桶', () {
      final List<ChatSession> sessions = <ChatSession>[
        session('today_a', updatedAt: at(DateTime(2026, 12, 6, 9))),
        session('pinned_a', updatedAt: at(DateTime(2026, 5, 1))),
        session('week_a', updatedAt: at(DateTime(2026, 12, 2))),
        session('today_b', updatedAt: at(DateTime(2026, 12, 6, 11))),
        session('older_a'),
        session('month_a', updatedAt: at(DateTime(2026, 11, 15))),
      ];
      final List<SessionGroup> tree = buildSessionTree(
        sessions,
        isPinned: (ChatSession s) => s.sessionId.startsWith('pinned'),
        now: now,
      );

      expect(tree.map((SessionGroup g) => g.kind), <SessionGroupKind>[
        SessionGroupKind.pinned,
        SessionGroupKind.unpinned,
      ]);
      expect(tree.first.sessions.map((ChatSession s) => s.sessionId),
          <String>['pinned_a']);
      expect(tree.first.buckets, isEmpty, reason: '置顶是用户亲手挑的一小撮，不再切碎');
      expect(tree.first.count, 1);
      expect(tree[1].count, 5);

      final List<SessionBucket> buckets = tree[1].buckets;
      expect(buckets.map((SessionBucket b) => b.bucket), <SessionTimeBucket>[
        SessionTimeBucket.today,
        SessionTimeBucket.week,
        SessionTimeBucket.month,
        SessionTimeBucket.older,
      ]);
      expect(
        buckets.first.sessions.map((ChatSession s) => s.sessionId),
        <String>['today_a', 'today_b'],
        reason: '桶内保持入参顺序（中栏发布的就是最近活跃倒序），不重排',
      );
      expect(buckets[1].sessions.single.sessionId, 'week_a');
      expect(buckets[2].sessions.single.sessionId, 'month_a');
      expect(buckets[3].sessions.single.sessionId, 'older_a');
    });

    test('没有置顶会话：不出现「置顶」这一级（不留空标题）', () {
      final List<SessionGroup> tree = buildSessionTree(
        <ChatSession>[session('a', updatedAt: at(DateTime(2026, 12, 6, 8)))],
        isPinned: (ChatSession _) => false,
        now: now,
      );
      expect(tree.map((SessionGroup g) => g.kind), <SessionGroupKind>[
        SessionGroupKind.unpinned,
      ]);
    });

    test('空列表 / 只有空桶：返回空树', () {
      expect(
        buildSessionTree(const <ChatSession>[],
            isPinned: (ChatSession _) => false),
        isEmpty,
      );
    });
  });
}
