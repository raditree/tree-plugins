import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/io/local_executor_service.dart';
import 'package:tree_ui_default/ui/services/workspace_reveal.dart';

import 'fake_tree_core.dart';

/// W-3：工作区路径 → 本机绝对路径 / 系统动作（插座②）。
///
/// 钉的是**三段判定的每一段都给可展示原因**（而不是静默失败或拼一个错的路径），
/// 以及"绝对路径 vs 相对路径"这两条复制口径（用户 2026-12-07 拍板 VS Code 同款）。
///
/// 不测真正拉起 explorer 的那一步（会污染桌面）——那一步由 [FileReveal] 自己的
/// 用例覆盖，这里只验"该不该走到它、走到了传的是什么"。
void main() {
  // 剪贴板走 platform channel：打桩前必须先初始化 binding（纯 `test()` 不会自动做）
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeTreeCore core;

  setUpAll(() {
    HttpOverrides.global = null;
  });

  setUp(() async {
    core = await FakeTreeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    // 执行器配置是全局缓存的，用例之间必须清干净（否则上一个用例的 has_ssh 会漏过来）
    LocalExecutorService.instance.resetForTest();
  });

  tearDown(() async {
    LocalExecutorService.instance.resetForTest();
    await core.close();
  });

  /// 登记一个 agent 的执行器配置
  void givenAgent(
    String id, {
    required bool hasSsh,
    required String workspaceDir,
  }) {
    core.agents[id] = <String, dynamic>{
      'id': id,
      'name': id,
      'has_ssh': hasSsh,
      'workspace_dir': workspaceDir,
    };
  }

  group('resolveLocal 的三段判定', () {
    test('空路径：直说没有可定位的路径（不去问核心）', () async {
      final LocalPathResolution r = await WorkspacePathService.resolveLocal(
        teamId: 'agt_1',
        relativePath: '   ',
      );
      expect(r.ok, isFalse);
      expect(r.reason, contains('没有可定位的路径'));
      expect(
        core.calls.where((c) => c.path.contains('/api/agents/')).isEmpty,
        isTrue,
        reason: '空路径不该触发任何网络请求',
      );
    });

    test('SSH 远端：说清"不在本机"，且不拼一个假路径', () async {
      givenAgent('agt_ssh', hasSsh: true, workspaceDir: '/home/dev/proj');
      final LocalPathResolution r = await WorkspacePathService.resolveLocal(
        teamId: 'agt_ssh',
        relativePath: 'docs/a.md',
      );
      expect(r.ok, isFalse);
      expect(r.absolutePath, isNull);
      expect(r.reason, contains('SSH'));
      expect(r.reason, contains('不在本机'));
    });

    test('本地但没配工作目录：说清算不出绝对路径（核心默认目录在前端不可知）', () async {
      givenAgent('agt_nodir', hasSsh: false, workspaceDir: '');
      final LocalPathResolution r = await WorkspacePathService.resolveLocal(
        teamId: 'agt_nodir',
        relativePath: 'docs/a.md',
      );
      expect(r.ok, isFalse);
      expect(r.reason, contains('没有显式配置本地工作目录'));
    });

    test('本地且配了工作目录：拼出绝对路径（分隔符按平台，子目录正确）', () async {
      final String root = Platform.isWindows
          ? r'C:\work\proj'
          : '/work/proj';
      givenAgent('agt_local', hasSsh: false, workspaceDir: root);
      final LocalPathResolution r = await WorkspacePathService.resolveLocal(
        teamId: 'agt_local',
        relativePath: 'docs/a.md',
      );
      expect(r.ok, isTrue);
      expect(r.reason, isEmpty);
      expect(r.absolutePath, isNotNull);
      expect(
        r.absolutePath!.endsWith(
          'docs${Platform.pathSeparator}a.md',
        ),
        isTrue,
        reason: '相对路径要按平台分隔符接在根后面',
      );
      expect(r.absolutePath!.startsWith(root), isTrue);
    });

    test('反斜杠 / 前导斜杠 / 多余分隔符都归一化（与树里显示的同一口径）', () async {
      final String root = Platform.isWindows ? r'C:\work\proj' : '/work/proj';
      givenAgent('agt_local2', hasSsh: false, workspaceDir: root);
      final LocalPathResolution r = await WorkspacePathService.resolveLocal(
        teamId: 'agt_local2',
        relativePath: r'\docs\sub\b.md',
      );
      expect(r.ok, isTrue);
      expect(r.absolutePath, contains('sub'));
      expect(
        r.absolutePath,
        isNot(contains(r'\docs\\')),
        reason: '不该留下重复分隔符',
      );
    });

    test('核心不可达（agent 404）：保留"未启用"状态，不伪造成功', () async {
      // 没登记 ⇒ 假核心回 404 ⇒ loadTeamSettings 静默保留上一次状态（空）
      final LocalPathResolution r = await WorkspacePathService.resolveLocal(
        teamId: 'agt_missing',
        relativePath: 'docs/a.md',
      );
      expect(r.ok, isFalse);
      expect(r.reason, isNotEmpty);
    });
  });

  group('复制口径（用户 2026-12-07 拍板：VS Code 同款）', () {
    String? clipboard;

    setUp(() {
      clipboard = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (
            MethodCall call,
          ) async {
            if (call.method == 'Clipboard.setData') {
              final Map<dynamic, dynamic> args =
                  call.arguments as Map<dynamic, dynamic>;
              clipboard = args['text'] as String?;
              return null;
            }
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    test('复制路径 = 绝对路径', () async {
      final String root = Platform.isWindows ? r'C:\work\proj' : '/work/proj';
      givenAgent('agt_copy', hasSsh: false, workspaceDir: root);
      final String? error = await WorkspacePathService.copyPath(
        teamId: 'agt_copy',
        relativePath: 'docs/a.md',
      );
      expect(error, isNull, reason: '本地且配了目录就该成功');
      expect(clipboard, isNotNull);
      expect(clipboard!.startsWith(root), isTrue, reason: '必须是绝对路径');
    });

    test('复制相对路径 = 工作区相对路径（不需要任何 IO）', () async {
      final String? error = await WorkspacePathService.copyRelativePath(
        '/docs/sub/b.md',
      );
      expect(error, isNull);
      expect(clipboard, 'docs/sub/b.md', reason: '要去掉前导斜杠并归一化');
      expect(
        core.calls.isEmpty,
        isTrue,
        reason: '复制相对路径不该产生任何网络请求',
      );
    });

    test('复制相对路径：工作区根给可展示原因（不复制空串）', () async {
      final String? error = await WorkspacePathService.copyRelativePath('');
      expect(error, isNotNull);
      expect(error, contains('根目录'));
      expect(clipboard, isNull, reason: '失败时不该动剪贴板');
    });

    test('复制路径：算不出绝对路径时**不复制一个假的**', () async {
      givenAgent('agt_ssh2', hasSsh: true, workspaceDir: '/home/dev/proj');
      final String? error = await WorkspacePathService.copyPath(
        teamId: 'agt_ssh2',
        relativePath: 'docs/a.md',
      );
      expect(error, isNotNull);
      expect(error, contains('SSH'));
      expect(clipboard, isNull, reason: 'SSH 远端没有本机绝对路径，不能拿相对路径冒充');
    });
  });

  group('菜单置灰判据', () {
    test('可用时 unavailableReason 为 null', () async {
      final String root = Platform.isWindows ? r'C:\work\p' : '/work/p';
      givenAgent('agt_ok', hasSsh: false, workspaceDir: root);
      expect(
        await WorkspacePathService.unavailableReason(
          teamId: 'agt_ok',
          relativePath: 'a.md',
        ),
        isNull,
      );
    });

    test('不可用时给的就是那句要显示在 tooltip 里的原因', () async {
      givenAgent('agt_ssh3', hasSsh: true, workspaceDir: '/home/x');
      final String? reason = await WorkspacePathService.unavailableReason(
        teamId: 'agt_ssh3',
        relativePath: 'a.md',
      );
      expect(reason, isNotNull);
      expect(reason, contains('SSH'));
    });
  });

  test('revealInExplorer：SSH 远端直接回原因，不去拉起 explorer', () async {
    givenAgent('agt_ssh4', hasSsh: true, workspaceDir: '/home/x');
    final String? error = await WorkspacePathService.revealInExplorer(
      teamId: 'agt_ssh4',
      relativePath: 'a.md',
    );
    expect(error, isNotNull);
    expect(error, contains('不在本机'));
  });

  test('openWithSystem：文件不存在时给可展示原因（不抛）', () async {
    if (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux) return;
    final String root = Platform.isWindows
        ? '${Directory.systemTemp.path}'
        : Directory.systemTemp.path;
    givenAgent('agt_open', hasSsh: false, workspaceDir: root);
    final String? error = await WorkspacePathService.openWithSystem(
      teamId: 'agt_open',
      relativePath: 'tree_missing_${DateTime.now().microsecondsSinceEpoch}.txt',
    );
    expect(error, isNotNull);
    expect(error, contains('不存在'));
  });
}
