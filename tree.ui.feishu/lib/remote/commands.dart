/// 一条飞书命令（`/new 标题` → name=`new`, args=`标题`）。
class FeishuCommand {
  const FeishuCommand(this.name, this.args);

  final String name;
  final String args;

  bool get hasArgs => args.isNotEmpty;
}

/// 解析以 `/` 开头的命令；不是命令返回 null。
///
/// 群聊里飞书会把命令补成 `/help@机器人名`，这里把 `@` 之后的部分当参数
/// 分隔符处理（`/help@bot` ≡ `/help`），与主流机器人习惯一致。
FeishuCommand? parseCommand(String text) {
  final String trimmed = text.trim();
  if (!trimmed.startsWith('/')) return null;
  final String body = trimmed.substring(1);
  final int space = body.indexOf(RegExp(r'\s'));
  String name = space < 0 ? body : body.substring(0, space);
  final String args = space < 0 ? '' : body.substring(space + 1).trim();
  final int at = name.indexOf('@');
  if (at >= 0) {
    name = name.substring(0, at);
    // `/help@bot arg` 的参数在空格之后，已由上面的 args 取到。
  }
  name = name.toLowerCase();
  if (name.isEmpty) return null;
  return FeishuCommand(name, args);
}

/// `/help` 的固定文案（命令页与飞书回复共用同一份，避免两处漂移）。
const String kHelpText = '''
可用命令：
/help            查看命令
/agents          卡片选择 agent（下拉只显示名字）
/sessions        卡片切换会话（最近 10 个，可加载更早 / 新建）
/new [标题]      新建会话（当前 agent）
/agent <名字>     切换 agent（文本方式，会新开会话）
/stop            停止当前执行
/status          查看当前状态
/bind <6位码>     绑定本会话（首次）
/unbind          解除绑定
''';
