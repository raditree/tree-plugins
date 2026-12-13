import 'dart:io';

import 'package:path/path.dart' as p;

/// 开机自启动（设置页「个性化」第 4 个开关）的真源。
///
/// **口径**（用户 2026-12-13 拍板）：走 **Windows 注册表 Run 键**
/// `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`，值名固定 [valueName]。
/// 选它而不选"启动文件夹放快捷方式"的理由：
/// - 免管理员（HKCU 就是当前用户，不需要提权）；
/// - 一个值就是一条记录，**读回来即可判定真实状态**（快捷方式要解析 .lnk）；
/// - 卸载时 Inno 的 `[UninstallDelete]` 之外只剩一个注册表值——本类也提供
///   [uninstall] 供"关闭开关"与将来的卸载脚本调用。
///
/// **启动谁**：不是界面（`tree_ui.exe` 是被核心拉起的 UI 插件，单跑起不来），
/// 而是同目录的**引导壳 `Tree.exe`**——它拉核心、核心再拉界面插件
/// （见 `tool/installer/tree-desktop.iss` 的启动链说明）。所以目标路径 =
/// `Platform.resolvedExecutable` 同目录下的 `Tree.exe`。
///
/// **失败不静默**：所有方法都把可读原因返回给调用方（设置页就地显示），
/// 不抛异常、不假装成功——注册表写失败却显示"已开启"是最坏的一种谎。
class AutostartService {
  AutostartService._();

  /// 全局单例
  static final AutostartService instance = AutostartService._();

  /// 注册表 Run 键路径（HKCU = 当前用户，免提权）
  static const String runKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';

  /// 值名（固定，改它等于让老用户的开关"自己关了"）
  static const String valueName = 'Tree';

  /// 引导壳文件名（发行版布局：与 `tree_ui.exe` 同目录）
  static const String launcherName = 'Tree.exe';

  /// 最近一次操作的可读原因（成功时为 null）。设置页用它显示一行状态。
  String? lastError;

  /// 执行 `reg` 这个进程的缝（**测试注入用**）。
  ///
  /// 为什么要有它：本类唯一的外部依赖就是"起 reg 进程读 / 写注册表"。widget 测试
  /// 里既不该真读用户机器的注册表（结果随环境变），也不该真写（会污染系统）。
  /// 默认实现就是真跑 `reg`，测试把它换成一个记账用的假进程。
  Future<ProcessResult> Function(List<String> args) regRunner = _runReg;

  /// 引导壳路径的缝（测试注入用；默认按 `Platform.resolvedExecutable` 推）。
  String? Function() launcherResolver = _defaultLauncherPath;

  static Future<ProcessResult> _runReg(List<String> args) =>
      Process.run('reg', args);

  /// 当前是否**真的**在开机自启动列表里（读注册表，不读偏好）。
  ///
  /// 非 Windows 一律 false（本仓库只发 Windows 安装包；Linux / macOS 的自启
  /// 各有各的机制，不在本期范围）。
  Future<bool> isEnabled() async {
    if (!Platform.isWindows) return false;
    try {
      final ProcessResult result = await regRunner(<String>[
        'query',
        runKey,
        '/v',
        valueName,
      ]);
      if (result.exitCode != 0) {
        // 值不存在时 reg 回非 0（真机上是 1 + "找不到指定的注册表项或值"）。
        // 这**不是**错误：它正是"当前没开"的正常表达。
        lastError = null;
        return false;
      }
      lastError = null;
      return '${result.stdout}'.contains(valueName);
    } catch (error) {
      lastError = '读取开机自启动状态失败：$error';
      return false;
    }
  }

  /// 打开 / 关闭开机自启动。成功返回 true；失败返回 false 并写 [lastError]。
  Future<bool> setEnabled(bool enabled) async {
    if (!Platform.isWindows) {
      lastError = '当前系统（${Platform.operatingSystem}）不支持开机自启动';
      return false;
    }
    if (!enabled) return uninstall();
    final String? launcher = launcherPath();
    if (launcher == null) {
      lastError =
          '未找到引导壳 $launcherName（应与本程序同目录）。'
          '源码运行 / 非发行版布局下无法登记开机自启动。';
      return false;
    }
    try {
      final ProcessResult result = await regRunner(<String>[
        'add',
        runKey,
        '/v',
        valueName,
        '/t',
        'REG_SZ',
        '/d',
        // 带引号：安装目录可能含空格（`%LOCALAPPDATA%\Programs\Tree Desktop`）
        '"$launcher"',
        '/f',
      ]);
      if (result.exitCode != 0) {
        lastError = '写入注册表失败（退出码 ${result.exitCode}）：'
            '${'${result.stderr}'.trim()}';
        return false;
      }
      lastError = null;
      return true;
    } catch (error) {
      lastError = '写入注册表失败：$error';
      return false;
    }
  }

  /// 把开机自启动这一条删掉（关闭开关 / 卸载时用）。没有这一条也算成功（幂等）。
  Future<bool> uninstall() async {
    if (!Platform.isWindows) return true;
    try {
      final ProcessResult result = await regRunner(<String>[
        'delete',
        runKey,
        '/v',
        valueName,
        '/f',
      ]);
      if (result.exitCode != 0) {
        final String stderr = '${result.stderr}'.trim();
        // "找不到"= 本来就没有：幂等成功。
        if (stderr.contains('找不到') || stderr.contains('unable to find')) {
          lastError = null;
          return true;
        }
        lastError = '删除注册表值失败（退出码 ${result.exitCode}）：$stderr';
        return false;
      }
      lastError = null;
      return true;
    } catch (error) {
      lastError = '删除注册表值失败：$error';
      return false;
    }
  }

  /// 开机要启动的那个可执行文件（引导壳）的绝对路径；找不到返回 null。
  ///
  /// 判据是**同目录下真的有 `Tree.exe`**，而不是"猜一个路径"：开发期
  /// （`flutter run` 的 Debug 目录）没有引导壳，这时如实返回 null，让设置页
  /// 那行说明写清"当前形态不支持"，而不是往注册表里写一条注定起不来的路径。
  String? launcherPath() {
    try {
      return launcherResolver();
    } catch (_) {
      return null;
    }
  }

  /// 默认解析：`Platform.resolvedExecutable` 同目录下的 `Tree.exe`。
  static String? _defaultLauncherPath() {
    final String exe = Platform.resolvedExecutable;
    if (exe.isEmpty) return null;
    final String candidate = p.join(File(exe).parent.path, launcherName);
    if (!File(candidate).existsSync()) return null;
    return candidate;
  }

  /// 诊断用的当前描述（日志 / 测试断言用；不含机器绝对路径之外的信息）。
  String debugDescribe() {
    final String? launcher = launcherPath();
    return 'win=${Platform.isWindows} launcher=${launcher ?? '(未找到)'}';
  }
}
