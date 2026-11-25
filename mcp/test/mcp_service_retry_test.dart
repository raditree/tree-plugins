// 连接失败后的**后台重试**：连接只由三处触发（启动 / GET /api/mcp/services /
// tools/call），慢启动服务第一次连不上时，如果用户没打开 MCP 配置页，就再没人
// 尝试连接——agent 工具表里那家服务一直缺着，看上去像"功能坏了"。
//
// 用注入的连接工厂（第一次抛、之后接真假服务进程）把"先失败、后成功"确定下来，
// 不依赖网络。
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:tree_mcp/tree_mcp.dart';

void main() {
  late Directory temp;
  late String fakeServer;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('mcp_retry_');
    File(p.join(temp.path, 'config', 'mcp.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync('''
servers:
  - name: flaky
    command: npx
    enabled: true
''');
    fakeServer = p.join(
      Directory.current.path,
      'test',
      'fixtures',
      'fake_full_mcp_server.dart',
    );
  });

  tearDown(() {
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<McpProtocolClient> connectFake(McpServerConfig config) =>
      McpProtocolClient.connect(
        McpServerConfig(
          name: config.name,
          command: Platform.resolvedExecutable,
          args: <String>[fakeServer],
        ),
      );

  test('首次连接失败 ⇒ 后台按退避自动重试，成功后工具可见', () async {
    int attempts = 0;
    final McpService service = McpService(
      retryBaseDelay: const Duration(milliseconds: 60),
      connector: (McpServerConfig config) async {
        attempts++;
        if (attempts == 1) {
          throw McpException('模拟首次失败：握手超时');
        }
        return connectFake(config);
      },
    );
    addTearDown(service.close);
    await service.attach(temp.path);

    final McpProtocolClient? first = await service.ensureConnected('flaky');
    expect(first, isNull, reason: '第一次尝试必须失败');
    expect(service.errorOf('flaky'), contains('模拟首次失败'));
    expect(attempts, 1);

    // 不给任何外部触发（不 GET、不调工具），只等后台重试。
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 20));
    while (service.clients['flaky'] == null && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(attempts, greaterThanOrEqualTo(2), reason: '后台必须自己再试一次');
    expect(service.clients['flaky'], isNotNull, reason: '重试成功后连接要进缓存');
    expect(service.errorOf('flaky'), isNull);
    final List<dynamic> tools =
        service.listPayload()['tools'] as List<dynamic>? ?? const <dynamic>[];
    expect(tools, isNotEmpty, reason: '重试成功后工具表要能看到这家的工具');
  });

  test('关闭即取消后台重试（不留定时器：插件下线后不再拉起子进程）', () async {
    int attempts = 0;
    final McpService service = McpService(
      retryBaseDelay: const Duration(milliseconds: 30),
      connector: (McpServerConfig config) async {
        attempts++;
        throw McpException('一直失败');
      },
    );
    await service.attach(temp.path);
    await service.ensureConnected('flaky');
    final int afterFirst = attempts;
    await service.close();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(attempts, afterFirst, reason: 'close() 之后不应再有连接尝试');
    expect(service.isConnected('flaky'), isFalse);
  });
}
