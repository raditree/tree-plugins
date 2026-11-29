import 'package:flutter/material.dart';

import '../widgets.dart';

/// 命令页：飞书里能用的特殊命令（清单与实现同源，便于对照）。
class CommandsPage extends StatelessWidget {
  const CommandsPage({super.key});

  static const List<(String, String)> commands = <(String, String)>[
    ('/help', '查看可用命令'),
    ('/agents', '卡片选择 agent（下拉只显示名字）'),
    ('/sessions', '卡片切换会话（最近 10 个，可加载更早 / 新建）'),
    ('/new [标题]', '为当前 agent 新建一个会话'),
    ('/agent <名字>', '文本方式切换 agent（卡片回调不可用时兜底）'),
    ('/stop', '取消当前正在跑的一轮'),
    ('/status', '查看当前 agent、会话与执行状态'),
    ('/bind <6位码>', '首次绑定本会话（悬浮球 → 安全页生成）'),
    ('/unbind', '解除绑定'),
  ];

  @override
  Widget build(BuildContext context) {
    return PagePadding(
      child: ListView(
        children: <Widget>[
          const SectionTitle('命令'),
          ...commands.map(
            ((String, String) command) => ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                Icons.chevron_right,
                size: 18,
                color: Theme.of(context).colorScheme.outline,
              ),
              title: Text(
                command.$1,
                style: const TextStyle(
                  fontFamily: 'Consolas',
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Text(command.$2),
            ),
          ),
          const SizedBox(height: 8),
          const HintText(
            '群聊里飞书会补成 /help@机器人名，同样可用。\n'
            '非命令文本按普通消息发给选中的 agent；回答提问时直接回序号或内容。',
          ),
        ],
      ),
    );
  }
}
