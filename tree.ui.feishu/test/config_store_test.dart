import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_feishu/io/config_store.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('feishu_cfg_');
  });

  tearDown(() async {
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  test('没有 config.json 时用默认值（工具调用关、保活开）', () async {
    final ConfigStore store = ConfigStore(dir);
    final FeishuConfig config = await store.load();

    expect(config.agentId, '');
    expect(config.pushToolCalls, isFalse);
    expect(config.keepaliveEnabled, isTrue);
    expect(store.lastError, '');
  });

  test('保存后可原样读回', () async {
    final ConfigStore store = ConfigStore(dir);
    await store.save(
      FeishuConfig(
        appId: 'cli_123',
        appSecret: 'secret',
        agentId: 'agent-1',
        pushToolCalls: true,
        keepaliveEnabled: false,
      ),
    );
    expect(store.lastError, '');

    final FeishuConfig loaded = await ConfigStore(dir).load();
    expect(loaded.appId, 'cli_123');
    expect(loaded.agentId, 'agent-1');
    expect(loaded.pushToolCalls, isTrue);
    expect(loaded.keepaliveEnabled, isFalse);
  });

  test('坏 JSON 回默认值并留下可读原因', () async {
    File('${dir.path}${Platform.pathSeparator}config.json')
        .writeAsStringSync('{ broken');

    final ConfigStore store = ConfigStore(dir);
    final FeishuConfig config = await store.load();

    expect(config.pushToolCalls, isFalse);
    expect(store.lastError, contains('config.json'));
  });
}
