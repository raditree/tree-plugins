import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../app_version.dart';

/// UI 插件的**身份**（`ui.hello` 的来源）。
///
/// 身份优先读可执行体同目录的 `plugin.json`（插件安装后的真实形态）；
/// 开发期 `flutter run` 没有清单，则退回内置默认 id 并**不发送 hello**——
/// 未在 `plugins.yaml` 声明的 id 会让核心拒绝整条连接。
///
/// 与默认界面不同：本插件**不申报 branding**（品牌图标归默认界面），
/// 能力固定声明 `plugin.manage`（悬浮球配置窗承担 UI 类插件的最小启停管理）。
class UiIdentity {
  const UiIdentity({
    required this.pluginId,
    required this.version,
    required this.capabilities,
    required this.fromManifest,
    this.error = '',
  });

  /// 打包清单里的默认 id（与 `plugin.json` 一致）。
  static const String defaultPluginId = 'tree.ui.feishu';

  /// 本界面实现了插件管理（UI 类插件的启用 / 停用）。
  static const String capabilityPluginManage = 'plugin.manage';

  /// `ui.hello` 的帧类型名。
  static const String helloType = 'ui.hello';

  final String pluginId;
  final String version;

  /// 能力声明（固定 `plugin.manage`）。
  final List<String> capabilities;

  /// 是否来自同目录 `plugin.json`（只有 true 才发 `ui.hello`）。
  final bool fromManifest;

  /// 清单读取失败的可读原因（仅诊断用，不阻断启动）。
  final String error;

  /// 连上核心后要发的握手帧；[fromManifest] 为 false 时返回 null（不发）。
  Map<String, dynamic>? helloFrame({String windowId = ''}) {
    if (!fromManifest || pluginId.isEmpty) return null;
    return <String, dynamic>{
      'type': helloType,
      'data': <String, dynamic>{
        'plugin_id': pluginId,
        'version': version,
        'capabilities': capabilities,
        if (windowId.isNotEmpty) 'window_id': windowId,
      },
    };
  }

  /// 读取身份：默认从 `Platform.resolvedExecutable` 同目录的 `plugin.json` 取。
  ///
  /// [appDir] / [manifestPath] 仅供测试注入。
  static UiIdentity load({Directory? appDir, String? manifestPath}) {
    final Directory baseDir = appDir ?? File(Platform.resolvedExecutable).parent;
    final String path = manifestPath ?? p.join(baseDir.path, 'plugin.json');
    final File file = File(path);
    if (!file.existsSync()) {
      return const UiIdentity(
        pluginId: defaultPluginId,
        version: kAppVersion,
        capabilities: <String>[capabilityPluginManage],
        fromManifest: false,
      );
    }
    try {
      final Object? decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return _fallback('$path 不是 JSON 对象');
      final Object? rawId = decoded['id'];
      final String id = rawId == null ? '' : rawId.toString().trim();
      if (id.isEmpty) return _fallback('$path 缺少 id');
      final Object? rawVersion = decoded['version'];
      final String version = rawVersion == null
          ? kAppVersion
          : rawVersion.toString().trim();
      return UiIdentity(
        pluginId: id,
        version: version.isEmpty ? kAppVersion : version,
        capabilities: const <String>[capabilityPluginManage],
        fromManifest: true,
      );
    } catch (error) {
      return _fallback('读 $path 失败：$error');
    }
  }

  static UiIdentity _fallback(String error) => UiIdentity(
    pluginId: defaultPluginId,
    version: kAppVersion,
    capabilities: const <String>[capabilityPluginManage],
    fromManifest: false,
    error: error,
  );
}
