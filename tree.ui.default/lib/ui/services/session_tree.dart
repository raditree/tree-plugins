import '../models/session.dart';

/// 左栏会话列表的**树状分组口径**（用户 2026-12-06：「做树状列表，不再扁平铺开，
/// 按类型（pinned/未置顶）、时间（今天/一周内/一月内/更早）做两级」）。
///
/// 为什么抽成纯函数：分组只回答"这些会话该挂在哪一级下面"，与 Flutter 无关；
/// 独立后可以直接测边界（今天 / 一周内 / 一月内 / 更早、`updatedAt = 0` 的老数据、
/// 时间戳在未来）而不用 pump 界面。
///
/// 结构是两级：
/// ```
/// ▾ 置顶 (2)            ← 一级：类型
///     默认会话
///     迁移方案
/// ▾ 未置顶 (13)          ← 一级：类型
///   ▾ 今天 (3)          ← 二级：时间
///        …
///   ▸ 一周内 (5)
///   ▸ 一月内 (4)
///   ▸ 更早 (1)
/// ```
///
/// 两条口径：
/// 1. **置顶组不再按时间分桶**——置顶是用户亲手挑出来的一小撮，排序意图就是"我说了算"，
///    再按今天 / 一周内切碎只会让它们散开（也因此置顶组恒排在最前）；
/// 2. **桶内保持原顺序**（中栏发布的是"最近活跃倒序"），本文件只做分组、不重排。

/// 时间桶（顺序即显示顺序）。
enum SessionTimeBucket {
  /// 今天（含时间戳在未来 / 刚刚，避免时钟漂移把新会话甩到别的桶）。
  today,

  /// 一周内（不含今天）。
  week,

  /// 一月内（不含上面两个）。
  month,

  /// 更早（含 `updatedAt = 0` 的老数据 / 从未活跃）。
  older;

  /// 给用户看的名字。
  String get label {
    switch (this) {
      case SessionTimeBucket.today:
        return '今天';
      case SessionTimeBucket.week:
        return '一周内';
      case SessionTimeBucket.month:
        return '一月内';
      case SessionTimeBucket.older:
        return '更早';
    }
  }

  /// 稳定的键（widget key / 折叠状态都按它记）。
  String get key => 'bucket-$name';
}

/// 时间桶的判定：按**本地日历日**算"今天"，不按 24 小时窗口。
///
/// [now] 是测试注入点（生产不传）；[updatedAt] 是毫秒时间戳。
SessionTimeBucket sessionBucketOf(int updatedAt, {DateTime? now}) {
  if (updatedAt <= 0) return SessionTimeBucket.older;
  final DateTime reference = now ?? DateTime.now();
  final DateTime time = DateTime.fromMillisecondsSinceEpoch(updatedAt);
  final bool sameDay =
      reference.year == time.year &&
      reference.month == time.month &&
      reference.day == time.day;
  if (sameDay) return SessionTimeBucket.today;
  final Duration age = reference.difference(time);
  if (age.isNegative) return SessionTimeBucket.today;
  if (age.inDays < 7) return SessionTimeBucket.week;
  if (age.inDays < 30) return SessionTimeBucket.month;
  return SessionTimeBucket.older;
}

/// 一级组（类型）：置顶 / 未置顶。
enum SessionGroupKind {
  pinned,
  unpinned;

  String get label {
    switch (this) {
      case SessionGroupKind.pinned:
        return '置顶';
      case SessionGroupKind.unpinned:
        return '未置顶';
    }
  }

  String get key => 'group-$name';
}

/// 二级节点：一个时间桶 + 落在里面的会话（顺序即入参顺序）。
class SessionBucket {
  const SessionBucket({required this.bucket, required this.sessions});

  final SessionTimeBucket bucket;
  final List<ChatSession> sessions;

  String get label => bucket.label;
  String get key => bucket.key;
}

/// 一级节点：一个类型组。
///
/// 置顶组只有 [sessions]（不再分桶，见文件头口径 1）；未置顶组用 [buckets]。
class SessionGroup {
  const SessionGroup({
    required this.kind,
    required this.sessions,
    required this.buckets,
  });

  final SessionGroupKind kind;

  /// 置顶组的成员（未置顶组恒为空）。
  final List<ChatSession> sessions;

  /// 未置顶组的时间桶（置顶组恒为空）。
  final List<SessionBucket> buckets;

  String get label => kind.label;
  String get key => kind.key;

  /// 组里一共几个会话（标题上的计数）。
  int get count => kind == SessionGroupKind.pinned
      ? sessions.length
      : buckets.fold<int>(0, (int sum, SessionBucket b) => sum + b.sessions.length);
}

/// 把一份会话列表切成树。
///
/// - 空组不返回（没有置顶会话时就不出现「置顶」这一级，避免每次都是空标题）；
/// - 置顶判定由调用方传入（[isPinned]），因为置顶状态存在界面侧的 `SessionPinStore`，
///   不在会话本体里。
List<SessionGroup> buildSessionTree(
  List<ChatSession> sessions, {
  required bool Function(ChatSession session) isPinned,
  DateTime? now,
}) {
  final List<ChatSession> pinned = <ChatSession>[];
  final Map<SessionTimeBucket, List<ChatSession>> byBucket =
      <SessionTimeBucket, List<ChatSession>>{
        for (final SessionTimeBucket b in SessionTimeBucket.values)
          b: <ChatSession>[],
      };
  for (final ChatSession session in sessions) {
    if (isPinned(session)) {
      pinned.add(session);
    } else {
      byBucket[sessionBucketOf(session.updatedAt, now: now)]!.add(session);
    }
  }
  return <SessionGroup>[
    if (pinned.isNotEmpty)
      SessionGroup(
        kind: SessionGroupKind.pinned,
        sessions: pinned,
        buckets: const <SessionBucket>[],
      ),
    if (byBucket.values.any((List<ChatSession> list) => list.isNotEmpty))
      SessionGroup(
        kind: SessionGroupKind.unpinned,
        sessions: const <ChatSession>[],
        buckets: <SessionBucket>[
          for (final SessionTimeBucket b in SessionTimeBucket.values)
            if (byBucket[b]!.isNotEmpty)
              SessionBucket(bucket: b, sessions: byBucket[b]!),
        ],
      ),
  ];
}

