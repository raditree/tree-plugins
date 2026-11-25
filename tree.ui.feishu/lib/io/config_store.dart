import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 本插件的本地配置。
///
/// 刻意保持"纯数据 + JSON"：S1 只有开关与选择项；S2 起飞书凭据也放这里
/// （凭据只落本机数据根，不写进插件清单，避免随发行物泄漏）。
class FeishuConfig {
  FeishuConfig({
    this.appId = '',
    this.appSecret = '',
    this.agentId = '',
    this.pushToolCalls = false,
    this.pushThinking = false,
    this.keepaliveEnabled = true,
    this.keepaliveSeconds = 60,
    this.groupsEnabled = false,
  });

  /// 飞书自建应用凭据（S2 扫码 / 手动注册后写入）。
  String appId;
  String appSecret;

  /// 要远程控制的 agent id；空串 = 未选择。
  String agentId;

  /// 是否把工具调用 / 思考过程也推到飞书（默认只推 agent 文本消息）。
  bool pushToolCalls;

  /// 是否把模型的思考摘要推到飞书（默认关闭，避免刷屏）。
  bool pushThinking;

  /// 工作中是否每分钟原地更新同一条"已工作 xxx min"保活消息。
  bool keepaliveEnabled;

  /// 保活间隔（秒）；界面上按分钟显示，范围 15~600。
  int keepaliveSeconds;

  /// 群聊是否允许远程控制（默认关闭；开启后仍需 @机器人）。
  bool groupsEnabled;

  FeishuConfig copyWith({
    String? appId,
    String? appSecret,
    String? agentId,
    bool? pushToolCalls,
    bool? pushThinking,
    bool? keepaliveEnabled,
    int? keepaliveSeconds,
    bool? groupsEnabled,
  }) => FeishuConfig(
    appId: appId ?? this.appId,
    appSecret: appSecret ?? this.appSecret,
    agentId: agentId ?? this.agentId,
    pushToolCalls: pushToolCalls ?? this.pushToolCalls,
    pushThinking: pushThinking ?? this.pushThinking,
    keepaliveEnabled: keepaliveEnabled ?? this.keepaliveEnabled,
    keepaliveSeconds: keepaliveSeconds ?? this.keepaliveSeconds,
    groupsEnabled: groupsEnabled ?? this.groupsEnabled,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'version': 1,
    'agentId': agentId,
    'pushToolCalls': pushToolCalls,
    'pushThinking': pushThinking,
    'keepaliveEnabled': keepaliveEnabled,
    'keepaliveSeconds': keepaliveSeconds,
    'groupsEnabled': groupsEnabled,
    'feishu': <String, dynamic>{
      'appId': appId,
      'appSecret': appSecret,
    },
  };

  /// 宽松解析：未知键忽略，缺键用默认值，类型不对也回默认值（配置坏了不能
  /// 让悬浮球起不来）。
  factory FeishuConfig.fromJson(Map<String, dynamic> json) {
    final Object? feishu = json['feishu'];
    final Map<String, dynamic> credentials = feishu is Map
        ? feishu.map((Object? k, Object? v) => MapEntry(k.toString(), v))
        : const <String, dynamic>{};
    return FeishuConfig(
      appId: _string(credentials['appId']),
      appSecret: _string(credentials['appSecret']),
      agentId: _string(json['agentId']),
      pushToolCalls: json['pushToolCalls'] == true,
      pushThinking: json['pushThinking'] == true,
      keepaliveEnabled: json['keepaliveEnabled'] != false,
      keepaliveSeconds: _clampSeconds(json['keepaliveSeconds']),
      groupsEnabled: json['groupsEnabled'] == true,
    );
  }

  static int _clampSeconds(Object? value) {
    if (value is! num) return 60;
    return value.toInt().clamp(15, 600);
  }

  static String _string(Object? value) => value == null ? '' : '$value'.trim();
}

/// `config.json` 的读写（原子替换；读失败回默认值并留下可读原因）。
class ConfigStore {
  ConfigStore(this.directory);

  /// 配置目录（生产环境是 `<TREE_DATA_ROOT>/tree.ui.feishu`）。
  final Directory directory;

  /// 最近一次读 / 写失败的原因（'' = 正常）。
  String lastError = '';

  File get file => File(p.join(directory.path, 'config.json'));

  Future<FeishuConfig> load() async {
    lastError = '';
    final File target = file;
    if (!target.existsSync()) return FeishuConfig();
    try {
      final Object? decoded = jsonDecode(await target.readAsString());
      if (decoded is! Map) {
        lastError = '${target.path} 不是 JSON 对象，已回默认配置';
        return FeishuConfig();
      }
      return FeishuConfig.fromJson(
        decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v)),
      );
    } catch (error) {
      lastError = '读取 ${target.path} 失败：$error';
      return FeishuConfig();
    }
  }

  Future<void> save(FeishuConfig config) async {
    lastError = '';
    try {
      directory.createSync(recursive: true);
      final File temp = File('${file.path}.tmp');
      await temp.writeAsString(
        const JsonEncoder.withIndent('  ').convert(config.toJson()),
        flush: true,
      );
      // Windows 上 rename 不能覆盖已存在的文件：先删再改名（失败回退直写）。
      if (file.existsSync()) file.deleteSync();
      temp.renameSync(file.path);
    } catch (error) {
      lastError = '保存 ${file.path} 失败：$error';
    }
  }
}
