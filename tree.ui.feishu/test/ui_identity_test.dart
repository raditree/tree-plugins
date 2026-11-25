import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tree_ui_feishu/io/ui_identity.dart';

void main() {
  test('没有 plugin.json 时不发 hello（开发期 flutter run）', () async {
    final Directory dir = await Directory.systemTemp.createTemp('feishu_id_');
    addTearDown(() => dir.delete(recursive: true));

    final UiIdentity identity = UiIdentity.load(appDir: dir);

    expect(identity.fromManifest, isFalse);
    expect(identity.pluginId, UiIdentity.defaultPluginId);
    expect(identity.helloFrame(windowId: 'w1'), isNull);
  });

  test('hello 帧带 plugin_id / version / capabilities，且不申报 branding', () async {
    final Directory dir = await Directory.systemTemp.createTemp('feishu_id_');
    addTearDown(() => dir.delete(recursive: true));
    File(p.join(dir.path, 'plugin.json')).writeAsStringSync(
      jsonEncode(<String, Object>{'id': 'tree.ui.feishu', 'version': '0.2.0'}),
    );

    final UiIdentity identity = UiIdentity.load(appDir: dir);
    final Map<String, dynamic> frame = identity.helloFrame(windowId: 'w1')!;
    final Map<String, dynamic> data = frame['data'] as Map<String, dynamic>;

    expect(identity.fromManifest, isTrue);
    expect(frame['type'], 'ui.hello');
    expect(data['plugin_id'], 'tree.ui.feishu');
    expect(data['version'], '0.2.0');
    expect(data['capabilities'], <String>['plugin.manage']);
    expect(data['window_id'], 'w1');
    expect(data.containsKey('branding'), isFalse);
  });

  test('plugin.json 坏掉时退回内置身份且不发 hello', () async {
    final Directory dir = await Directory.systemTemp.createTemp('feishu_id_');
    addTearDown(() => dir.delete(recursive: true));
    File(p.join(dir.path, 'plugin.json')).writeAsStringSync('{ not json');

    final UiIdentity identity = UiIdentity.load(appDir: dir);

    expect(identity.fromManifest, isFalse);
    expect(identity.error, isNotEmpty);
    expect(identity.helloFrame(), isNull);
  });
}
