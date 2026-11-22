/// 测试里造 [MessageFeed] 的小工具（路线 2 的反向窗口模型）。
///
/// 旧测试直接传 `slots:`（按全局下标寻址的槽位表）；新模型只认一段**连续**的
/// 反向窗口（最新在前），因此用一页消息 + 它自己的 `offset/total` 造出来即可。
library;

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';

/// 用一页消息造一个 feed（默认贴住末尾：`offset = 0`、`total = 条数`）。
///
/// [messages] 里的 null 直接丢掉（旧测试用 null 表示"占位槽"，新模型没有占位槽）。
/// [tail] = false 时走 [MessageFeed.resetAround]（定位重锚，不贴底）。
MessageFeed feedOf(
  List<ChatMessage?> messages, {
  int offset = 0,
  int? total,
  bool tail = true,
}) {
  final List<ChatMessage> list = <ChatMessage>[
    for (final ChatMessage? message in messages) ?message,
  ];
  final MessageFeed feed = MessageFeed();
  final int all = total ?? offset + list.length;
  if (tail) {
    feed.resetTail(offset: offset, total: all, messages: list);
  } else {
    feed.resetAround(offset: offset, total: all, messages: list);
  }
  return feed;
}

/// 一页按全局下标编号的消息（id = `[prefix]index`，正文 = `[textPrefix] index`）。
///
/// 反向窗口里全局下标仍然有意义（滑块、定位、连续段校验都读它），
/// 只是列表的**局部**下标是"最新 = 0"。
List<ChatMessage> pageOf(
  int from,
  int count, {
  String prefix = 'm',
  String textPrefix = '消息内容',
}) {
  return <ChatMessage>[
    for (int i = 0; i < count; i++)
      ChatMessage(
        id: '$prefix${from + i}',
        role: 'agent',
        content: '$textPrefix ${from + i}',
        timestamp: DateTime(2026, 1, 1, 12, (from + i) % 60),
      ),
  ];
}
