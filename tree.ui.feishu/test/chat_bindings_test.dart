import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_feishu/remote/chat_bindings.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('feishu_bindings_test');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('保存后重新加载能还原绑定与进行中的消息', () async {
    final ChatBindingStore store = ChatBindingStore(dir);
    final ChatBinding binding = ChatBinding(
      chatId: 'c1',
      chatType: 'p2p',
      openId: 'u1',
      agentId: 'a1',
      sessionId: 's1',
      boundAt: 123,
    )
      ..activeMessageId = 'm1'
      ..activeStartedAt = 456
      ..activeStatus = 'working';
    await store.put(binding);

    final ChatBindingStore reloaded = ChatBindingStore(dir)..load();
    final ChatBinding? back = reloaded.get('c1');
    expect(back, isNotNull);
    expect(back!.openId, 'u1');
    expect(back.agentId, 'a1');
    expect(back.sessionId, 's1');
    expect(back.activeMessageId, 'm1');
    expect(back.activeStatus, 'working');
    expect(reloaded.bound.length, 1);
  });

  test('坏 JSON 不抛错，只记 lastError', () async {
    File('${dir.path}${Platform.pathSeparator}chats.json')
        .writeAsStringSync('{oops');
    final ChatBindingStore store = ChatBindingStore(dir)..load();
    expect(store.get('c1'), isNull);
    expect(store.lastError, contains('chats.json'));
  });

  test('解绑后不再出现在 bound 列表', () async {
    final ChatBindingStore store = ChatBindingStore(dir);
    await store.put(ChatBinding(chatId: 'c1', boundAt: 1));
    await store.remove('c1');
    expect(store.bound, isEmpty);
    expect(store.lastError, isEmpty);
  });
}
