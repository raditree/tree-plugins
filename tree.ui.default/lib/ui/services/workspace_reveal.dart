/// 工作区相对路径 → 本机绝对路径 / 系统动作（插座②）。
///
/// 为什么要有这个文件：三个能力以前**只**长在 `FileTree` 的私有方法里
/// （`_reveal` 25 行、`_copyPath` 4 行，见 `file_tree.dart:1518` / `:1548`），
/// 而 tab 右键与树右键都要用同一份判定 —— 各写一份就必然漂（本仓已经有过
/// "三套扩展名表"的前车之鉴，见分册 B §2）。
///
/// 三段判定（**本地能力是可判定的，不是猜的**）：
/// 1. 移动端：没有系统文件管理器入口 ⇒ 直说"移动端不支持"；
/// 2. SSH 远端：文件不在本机 ⇒ 直说"在远端，无法在本机定位"；
/// 3. 本地但**没有显式配置工作目录**：核心的默认工作空间在核心数据根下，
///    前端拿不到那个绝对路径 ⇒ 直说原因，不拼一个可能错的路径。
///
/// 三条都返回**可直接展示的中文原因**（null = 成功），调用方只管弹提示，不重复判断。
///
/// 为什么"算不出绝对路径"要返回原因而不是静默失败：用户会以为"这功能坏了"；
/// 如实说"该 agent 没配工作目录"才是可执行的（他会去配）。菜单项因此**置灰 + tooltip
/// 说原因**，而不是整条隐藏（整条消失会被读成"这个功能不适用于此文件"）。
library;

import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

import '../../io/local_executor_service.dart';
import '../../io/platform_support.dart';
import 'file_reveal.dart';
import 'workspace_paths.dart';

/// 一次"工作区路径的本地视角"解析结果。
///
/// **导出**：调用方（菜单）需要提前知道"能不能点"来置灰，
/// 而不是点了才收到一句错误。
class LocalPathResolution {
  /// 成功：拿到本机绝对路径（`reason` 为空）。
  const LocalPathResolution.ok(String path)
    : absolutePath = path,
      reason = '';

  /// 失败：`reason` 是可直接展示的中文原因。
  const LocalPathResolution.failed(String why)
    : absolutePath = null,
      reason = why;

  /// 本机绝对路径（相对工作区根解析后的）；失败时为 null。
  final String? absolutePath;

  /// 失败原因（空串 = 成功）。
  final String reason;

  bool get ok => absolutePath != null;
}

/// 工作区文件的本地视角与系统动作。**全站唯一入口**。
///
/// 全是静态方法：没有实例状态，唯一的外部依赖（执行器配置）本身就是全局单例。
class WorkspacePathService {
  const WorkspacePathService._();

  /// 解析 [relativePath] 在本机上的绝对路径。
  ///
  /// [teamId] 是**顶层 agent 的真 id**（不是 `ws_<id>` 那个 workspaceId）：
  /// 执行器配置是按 team 存的，见 `LocalExecutorService.isTeamEnabled`。
  ///
  /// 会先 `ensureTeam` 补齐一次配置（面板可能只读过缓存）——
  /// 否则"还没拉过配置"会被误报成"没配工作目录"。
  static Future<LocalPathResolution> resolveLocal({
    required String teamId,
    required String relativePath,
  }) async {
    if (relativePath.trim().isEmpty) {
      return const LocalPathResolution.failed('没有可定位的路径');
    }
    if (kIsWeb || isMobile) {
      return const LocalPathResolution.failed('移动端不支持在本地文件管理器中定位');
    }
    await LocalExecutorService.instance.ensureTeam(teamId);
    if (!LocalExecutorService.instance.isTeamEnabled(teamId)) {
      return const LocalPathResolution.failed(
        '该 agent 走 SSH 远端工作区，文件不在本机，无法在文件管理器中定位',
      );
    }
    final String root = LocalExecutorService.instance.teamWorkingDirectory(
      teamId,
    );
    if (root.isEmpty) {
      return const LocalPathResolution.failed(
        '该 agent 没有显式配置本地工作目录（核心默认工作空间在核心数据根下），前端算不出它的绝对路径',
      );
    }
    final String normalized = workspacePathNormalize(relativePath);
    final String absolute = normalized.isEmpty
        ? root
        : '$root${Platform.pathSeparator}${normalized.replaceAll('/', Platform.pathSeparator)}';
    return LocalPathResolution.ok(absolute);
  }

  /// 绝对路径（**不给**系统动作）：菜单「复制路径」用。
  ///
  /// 返回 `(path, reason)`：成功时 `path` 有值、`reason` 为 null；失败反之。
  static Future<({String? path, String? reason})> absolutePath({
    required String teamId,
    required String relativePath,
  }) async {
    final LocalPathResolution resolved = await resolveLocal(
      teamId: teamId,
      relativePath: relativePath,
    );
    return resolved.ok
        ? (path: resolved.absolutePath, reason: null)
        : (path: null, reason: resolved.reason);
  }

  /// 把绝对路径算出来（失败给原因），供菜单**提前置灰**用。
  ///
  /// 与 [absolutePath] 的差别只是形态更适合菜单：`null` = 可用。
  static Future<String?> unavailableReason({
    required String teamId,
    required String relativePath,
  }) async {
    final LocalPathResolution resolved = await resolveLocal(
      teamId: teamId,
      relativePath: relativePath,
    );
    return resolved.ok ? null : resolved.reason;
  }

  /// [unavailableReason] 的**同步版**：只读已缓存的执行器配置，不发请求。
  ///
  /// 为什么必须有这一版：菜单弹出的那一刻**不能等网络**。右键菜单的第一诉求是
  /// "立刻出现"（用户 2026-12-12 反馈的"平滑出现，太慢了"），为此在开菜单前
  /// `await` 一次 `GET /api/agents/{id}` 只会更慢——而且这个请求在 90% 的情况下
  /// 与"配置没变过"重复。
  ///
  /// 代价（写清楚，because 这是取舍不是疏忽）：
  /// - 配置**还没拉过**时返回"算不出绝对路径"（菜单项置灰）；
  /// - 用户点下去会走 [revealInExplorer] 的异步路径：那里会 `ensureTeam` 补齐配置，
  ///   真能算出来就正常定位 —— 即"置灰可能是保守的，但绝不会假装成功"。
  ///
  /// 这么做的净效果：菜单永远是瞬开的；置灰的判据最多保守一档（少亮一次），
  /// 不会把可用的功能藏起来（点下去仍能生效）。
  static String? unavailableReasonSync({
    required String teamId,
    required String relativePath,
  }) {
    if (relativePath.trim().isEmpty) return '没有可定位的路径';
    if (kIsWeb || isMobile) return '移动端不支持在本地文件管理器中定位';
    if (!LocalExecutorService.instance.isTeamConfigured(teamId)) {
      // 没拉过配置：保守判"算不出"，但点下去仍会尝试补齐（见下）
      return '还没读到该 agent 的执行器配置（点一下会再试一次）';
    }
    if (!LocalExecutorService.instance.isTeamEnabled(teamId)) {
      return '该 agent 走 SSH 远端工作区，文件不在本机，无法在文件管理器中定位';
    }
    if (LocalExecutorService.instance.teamWorkingDirectory(teamId).isEmpty) {
      return '该 agent 没有显式配置本地工作目录（核心默认工作空间在核心数据根下），前端算不出它的绝对路径';
    }
    return null;
  }

  /// 在系统文件管理器里**打开所在文件夹并选中该文件**（不是"用默认程序打开文件"）。
  ///
  /// 返回 null = 成功；否则是可展示原因。语义与用户 2026-12-07 的拍板一致：
  /// Windows `explorer /select,`、macOS `open -R`（见 [FileReveal]）。
  static Future<String?> revealInExplorer({
    required String teamId,
    required String relativePath,
  }) async {
    final LocalPathResolution resolved = await resolveLocal(
      teamId: teamId,
      relativePath: relativePath,
    );
    if (!resolved.ok) return resolved.reason;
    return FileReveal.reveal(resolved.absolutePath!);
  }

  /// 复制**绝对路径**到剪贴板（VS Code 的 "Copy Path" 口径）。
  ///
  /// 返回 null = 成功；否则是可展示原因（算不出绝对路径时**不复制一个假的**）。
  static Future<String?> copyPath({
    required String teamId,
    required String relativePath,
  }) async {
    final ({String? path, String? reason}) resolved = await absolutePath(
      teamId: teamId,
      relativePath: relativePath,
    );
    final String? path = resolved.path;
    if (path == null) return resolved.reason;
    await Clipboard.setData(ClipboardData(text: path));
    return null;
  }

  /// 复制**工作区相对路径**（VS Code 的 "Copy Relative Path" 口径）。
  ///
  /// 不需要任何 IO：相对路径本来就是调用方手上的形态，这里只做归一化，
  /// 保证"菜单复制出来的"与"树里显示的"是同一个字符串。返回 null = 成功。
  static Future<String?> copyRelativePath(String relativePath) async {
    final String normalized = workspacePathNormalize(relativePath);
    if (normalized.isEmpty) return '没有可复制的路径（这是工作区根目录）';
    await Clipboard.setData(ClipboardData(text: normalized));
    return null;
  }

  /// 用**系统默认程序**打开这个文件（与"在资源管理器中显示"是两件事）。
  ///
  /// 本轮只有两处用它：Markdown 的内嵌媒体卡（视频点了播放）与"不可预览"卡的
  /// 「用默认程序打开」。**不进右键菜单** —— 用户没要那个语义，留一个入口就够。
  static Future<String?> openWithSystem({
    required String teamId,
    required String relativePath,
  }) async {
    final LocalPathResolution resolved = await resolveLocal(
      teamId: teamId,
      relativePath: relativePath,
    );
    if (!resolved.ok) return resolved.reason;
    final String path = resolved.absolutePath!;
    final FileSystemEntityType type = await FileSystemEntity.type(path);
    if (type == FileSystemEntityType.notFound) {
      return '文件不存在或已被移动：$relativePath';
    }
    try {
      if (Platform.isWindows) {
        // 不用 `cmd /c start`：它对引号转义极敏感，路径带空格/中文时极易踩坑。
        // `rundll32 url.dll,FileProtocolHandler` 是 Windows 上等价的稳定入口。
        await Process.run('rundll32', <String>[
          'url.dll,FileProtocolHandler',
          path,
        ]);
      } else if (Platform.isMacOS) {
        await Process.run('open', <String>[path]);
      } else {
        await Process.run('xdg-open', <String>[path]);
      }
      return null;
    } on ProcessException catch (e) {
      return '打开失败：${e.message}';
    }
  }
}
