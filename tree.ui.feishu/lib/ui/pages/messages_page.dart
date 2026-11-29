import 'package:flutter/material.dart';

import '../app_state.dart';
import '../widgets.dart';

/// 消息页：推什么、保活怎么做、群聊是否放行。
class MessagesPage extends StatelessWidget {
  const MessagesPage({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    return PagePadding(
      child: ListView(
        children: <Widget>[
          const SectionTitle('消息'),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('推送工具调用'),
            subtitle: const HintText('默认只推 agent 的文本回复；打开后每调用一个工具都会发一条「🔧 调用工具：xxx」。'),
            value: state.config.pushToolCalls,
            onChanged: (bool value) async {
              await state.update(state.config.copyWith(pushToolCalls: value));
            },
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('推送思考过程'),
            subtitle: const HintText('打开后每段思考结束会作为卡片里的一条「💭 …」；通常不建议开。'),
            value: state.config.pushThinking,
            onChanged: (bool value) async {
              await state.update(state.config.copyWith(pushThinking: value));
            },
          ),
          const Divider(height: 24),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('工作中保活'),
            subtitle: const HintText('不新发消息，而是原地更新同一条「已工作 xxx min」，避免刷屏。'),
            value: state.config.keepaliveEnabled,
            onChanged: (bool value) async {
              await state.update(
                state.config.copyWith(keepaliveEnabled: value),
              );
            },
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            enabled: state.config.keepaliveEnabled,
            title: const Text('保活间隔'),
            trailing: DropdownButton<int>(
              value: _intervalValue(state.config.keepaliveSeconds),
              onChanged: state.config.keepaliveEnabled
                  ? (int? value) async {
                      if (value == null) return;
                      await state.update(
                        state.config.copyWith(keepaliveSeconds: value),
                      );
                    }
                  : null,
              items: const <DropdownMenuItem<int>>[
                DropdownMenuItem<int>(value: 30, child: Text('30 秒')),
                DropdownMenuItem<int>(value: 60, child: Text('1 分钟')),
                DropdownMenuItem<int>(value: 120, child: Text('2 分钟')),
                DropdownMenuItem<int>(value: 300, child: Text('5 分钟')),
              ],
            ),
          ),
          const Divider(height: 24),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('允许群聊控制'),
            subtitle: const HintText('默认只允许单聊。开启后群里必须 @机器人 才会响应，且只认绑定时的那个账号。'),
            value: state.config.groupsEnabled,
            onChanged: (bool value) async {
              await state.update(state.config.copyWith(groupsEnabled: value));
            },
          ),
          const SizedBox(height: 8),
          const HintText(
            '绑定会话在 TREE 里的执行都会自动推送到飞书（含桌面端发起、唤醒后继续跑）：\n'
            '所有推送都写进同一张会话卡片（最近十条消息，按位次阶梯截断）；\n'
            '运行中也能切 agent / 切会话 / 继续发消息（旧卡收口，新卡接管推送）；\n'
            '最终答复超过 3000 字会分片补发全文。',
          ),
          if (state.saveError.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              state.saveError,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
    );
  }

  /// 下拉只提供 30/60/120/300；其它历史值就近落到 60。
  static int _intervalValue(int seconds) {
    const List<int> allowed = <int>[30, 60, 120, 300];
    if (allowed.contains(seconds)) return seconds;
    int best = allowed.first;
    for (final int value in allowed) {
      if ((value - seconds).abs() < (best - seconds).abs()) best = value;
    }
    return best;
  }
}
