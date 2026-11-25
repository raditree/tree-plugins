import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 一个飞书会话 ↔ 一个 agent 会话的绑定。
class ChatBinding {
  ChatBinding({
    required this.chatId,
    this.chatType = '',
    this.openId = '',
    this.agentId = '',
    this.sessionId = '',
    this.title = '',
    this.boundAt = 0,
    this.activeMessageId = '',
    this.activeStartedAt = 0,
    this.activeStatus = '',
  });

  final String chatId;
  String chatType;

  /// 绑定时记录的主人 open_id；之后只认这个人（群聊里也防别人接管）。
  String openId;
  String agentId;
  String sessionId;
  String title;
  int boundAt;

  /// 正在执行的那一轮占位消息（`已工作 xxx min` 更新的就是它）。
  String activeMessageId;
  int activeStartedAt;

  /// `working` / `waiting` / `failed` / 空。
  String activeStatus;

  bool get isBound => boundAt > 0;

  bool get hasActive => activeMessageId.isNotEmpty;

  void clearActive() {
    activeMessageId = '';
    activeStartedAt = 0;
    activeStatus = '';
  }

  ChatBinding copyWith({
    String? chatType,
    String? openId,
    String? agentId,
    String? sessionId,
    String? title,
    int? boundAt,
  }) => ChatBinding(
    chatId: chatId,
    chatType: chatType ?? this.chatType,
    openId: openId ?? this.openId,
    agentId: agentId ?? this.agentId,
    sessionId: sessionId ?? this.sessionId,
    title: title ?? this.title,
    boundAt: boundAt ?? this.boundAt,
    activeMessageId: activeMessageId,
    activeStartedAt: activeStartedAt,
    activeStatus: activeStatus,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'chat_id': chatId,
    'chat_type': chatType,
    'open_id': openId,
    'agent_id': agentId,
    'session_id': sessionId,
    'title': title,
    'bound_at': boundAt,
    'active_message_id': activeMessageId,
    'active_started_at': activeStartedAt,
    'active_status': activeStatus,
  };

  static ChatBinding fromJson(String chatId, Map<String, dynamic> json) {
    String str(String key) => '${json[key] ?? ''}'.trim();
    int num_(String key) => (json[key] as num?)?.toInt() ?? 0;
    return ChatBinding(
      chatId: chatId,
      chatType: str('chat_type'),
      openId: str('open_id'),
      agentId: str('agent_id'),
      sessionId: str('session_id'),
      title: str('title'),
      boundAt: num_('bound_at'),
      activeMessageId: str('active_message_id'),
      activeStartedAt: num_('active_started_at'),
      activeStatus: str('active_status'),
    );
  }
}

/// `<插件数据目录>/chats.json`：会话绑定的唯一持久化位置。
class ChatBindingStore {
  ChatBindingStore(this.dir);

  final Directory dir;
  final Map<String, ChatBinding> _chats = <String, ChatBinding>{};

  /// 最近一次读写失败的可读原因（界面显示用；空 = 正常）。
  String lastError = '';

  File get _file => File(p.join(dir.path, 'chats.json'));

  List<ChatBinding> get all => _chats.values.toList(growable: false);

  List<ChatBinding> get bound =>
      _chats.values.where((ChatBinding c) => c.isBound).toList(growable: false);

  void load() {
    _chats.clear();
    lastError = '';
    final File file = _file;
    if (!file.existsSync()) return;
    try {
      final Object? decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return;
      final Object? chats = decoded['chats'];
      if (chats is! Map) return;
      chats.forEach((Object? key, Object? value) {
        if (value is! Map) return;
        final String chatId = '$key'.trim();
        if (chatId.isEmpty) return;
        _chats[chatId] = ChatBinding.fromJson(
          chatId,
          value.map((Object? k, Object? v) => MapEntry(k.toString(), v)),
        );
      });
    } catch (error) {
      lastError = '读取 chats.json 失败：$error';
      _chats.clear();
    }
  }

  ChatBinding? get(String chatId) => _chats[chatId];

  Future<void> put(ChatBinding binding) async {
    _chats[binding.chatId] = binding;
    await save();
  }

  Future<void> remove(String chatId) async {
    _chats.remove(chatId);
    await save();
  }

  /// 原子写：先写 `.tmp`，成功后再替换旧文件（与 `ConfigStore` 同口径）。
  Future<void> save() async {
    try {
      dir.createSync(recursive: true);
      final File tmp = File('${_file.path}.tmp');
      tmp.writeAsStringSync(
        jsonEncode(<String, dynamic>{
          'version': 1,
          'chats': <String, dynamic>{
            for (final MapEntry<String, ChatBinding> entry in _chats.entries)
              entry.key: entry.value.toJson(),
          },
        }),
        flush: true,
      );
      if (_file.existsSync()) _file.deleteSync();
      tmp.renameSync(_file.path);
      lastError = '';
    } catch (error) {
      lastError = '写入 chats.json 失败：$error';
    }
  }
}
