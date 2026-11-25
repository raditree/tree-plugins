import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../remote/chat_bindings.dart';
import '../app_state.dart';
import '../widgets.dart';

/// 安全页：绑定码、已绑定会话白名单、凭据与日志口径。
class SecurityPage extends StatefulWidget {
  const SecurityPage({super.key, required this.state});

  final AppState state;

  @override
  State<SecurityPage> createState() => _SecurityPageState();
}

class _SecurityPageState extends State<SecurityPage> {
  String _code = '';

  AppState get _state => widget.state;

  Future<void> _generate() async {
    final String code = _state.remote?.generateBindCode() ?? '';
    setState(() => _code = code);
  }

  Future<void> _unbind(ChatBinding binding) async {
    await _state.remote?.unbind(binding.chatId);
    _state.reloadBindings();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final List<ChatBinding> bound =
        _state.bindings?.bound ?? const <ChatBinding>[];
    return PagePadding(
      child: ListView(
        children: <Widget>[
          const SectionTitle('绑定码'),
          InfoCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        _code.isEmpty ? '尚未生成' : _code,
                        style: theme.textTheme.headlineSmall?.copyWith(
                          letterSpacing: 6,
                          fontFeatures: const <FontFeature>[
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
                    ),
                    FilledButton.tonal(
                      onPressed: _generate,
                      child: Text(_code.isEmpty ? '生成绑定码' : '重新生成'),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                const HintText(
                  '生成后在飞书里给机器人发送 /bind <6位码>，绑定成功前任何消息都不会驱动 agent。'
                  '\n绑定码 10 分钟有效，只能使用一次；重新生成会让旧码立即失效。',
                ),
                if (_code.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 6),
                  TextButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: _code));
                    },
                    icon: const Icon(Icons.copy, size: 16),
                    label: const Text('复制绑定码'),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 20),
          SectionTitle('已绑定会话（${bound.length}）'),
          if (bound.isEmpty)
            const InfoCard(child: Text('还没有绑定任何飞书会话。'))
          else
            for (final ChatBinding binding in bound)
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  dense: true,
                  title: Text(
                    binding.chatType == 'group' ? '群聊' : '单聊',
                    style: theme.textTheme.bodyMedium,
                  ),
                  subtitle: Text(
                    '会话：${_shortId(binding.chatId)}\n'
                    'agent：${binding.agentId.isEmpty ? '(未选择)' : binding.agentId}'
                    '${binding.sessionId.isEmpty ? '' : '\n会话 id：${binding.sessionId}'}',
                  ),
                  isThreeLine: true,
                  trailing: TextButton(
                    onPressed: () => _unbind(binding),
                    child: const Text('解除'),
                  ),
                ),
              ),
          const SizedBox(height: 16),
          const SectionTitle('凭据与日志'),
          const InfoCard(
            child: HintText(
              '· App Secret 只存在于本机 config.json 与 sidecar 进程内存；\n'
              '· sidecar 的错误文案会做凭据抹除，日志不打印 token / secret；\n'
              '· 未绑定会话不会驱动 agent，只会收到一条绑定提示。',
            ),
          ),
          const SizedBox(height: 12),
          const HintText(
            '飞书消息会直接驱动本机 agent，请只绑定自己的账号；'
            '群聊默认关闭，开启后仍需 @机器人 且只认绑定账号。',
          ),
        ],
      ),
    );
  }

  static String _shortId(String id) =>
      id.length <= 12 ? id : '${id.substring(0, 6)}…${id.substring(id.length - 6)}';
}
