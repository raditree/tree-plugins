import 'package:flutter/foundation.dart';

import 'workspace_paths.dart';

/// 「在右栏文件窗打开某个工作区文件」的**全局请求**。
///
/// 为什么需要它：点击发生在中栏消息流 / Markdown 预览的深处理解器里（一个
/// `TapGestureRecognizer`），真正打开文件的地方在右栏 [FilePanel]，中间隔着
/// 三栏骨架与窗口宿主。本仓库对这类跨栏通信已有固定范式（[DetailSelection]、
/// [TerminalToggleRequest]），这里沿用「一个全局对象 + 单向写入」。
///
/// 分工：
/// - 中栏 Markdown 里点到路径 → [FileOpenRequest.instance.open]；
/// - MainPage 监听它，把右栏展开并聚焦「文件」窗；
/// - FilePanel 监听它，按 [workspaceId] 认领请求（[claim]）并在自己的 tab 条里
///   打开文件。
class FileOpenRequest extends ChangeNotifier {
  FileOpenRequest._();

  /// 全局单例（点它的地方在中栏，落地的地方在右栏）
  static final FileOpenRequest instance = FileOpenRequest._();

  /// 行号后缀：`foo.dart:12` / `foo.dart:12:5`（Windows 盘符的冒号不在结尾）。
  static final RegExp _lineSuffix = RegExp(r':(\d+)(?::\d+)?$');

  /// 路径文本里的行号后缀（没有 ⇒ 0）。
  static int _lineSuffixIn(String rawPath) {
    final RegExpMatch? m = _lineSuffix.firstMatch(rawPath.trim());
    if (m == null) return 0;
    return int.tryParse(m.group(1) ?? '') ?? 0;
  }

  /// 绝对路径（Windows 盘符或 POSIX 根）。
  static final RegExp _absolute = RegExp(r'^(?:[A-Za-z]:/|/)');

  /// 当前作用域：右栏文件窗正在浏览哪个工作区、它的绝对根目录。
  String _workspaceId = '';
  String _workspaceRoot = '';

  String _path = '';
  int _line = 0;
  String _needle = '';
  bool _selectLine = false;
  int _revision = 0;

  /// 已经落地的请求序号（[claim] 用，避免同一个请求被重复打开）。
  int _claimedRevision = 0;

  /// 右栏文件窗当前的工作区 ID（与 `FilePanel.workspaceId` 同口径）。
  String get workspaceId => _workspaceId;

  /// 请求要打开的工作区相对路径。
  String get path => _path;

  /// 打开后要**定位到第几行**（1 基；0 = 不定位，从文件开头看）。
  ///
  /// 来源有三种：调用方显式给的（`read` 的 `start_line`、详情页 diff 的 `startLine`）、
  /// 路径文本自带的 `foo.dart:12` 后缀（Markdown 里点的那条路径），以及
  /// [needle] 在文件里现找出来的那一行（`edit` 的行内点击——它事先不知道行号）。
  int get line => _line;

  /// 「到了文件里再自己找这一行」用的锚点文本（`edit` 的 `new_text`）。
  ///
  /// 为什么要它：工具行里点 `edit` 的文件名时，行号要读文件后才算得出来
  /// （`buildEditDiff` 那套定位在详情页里做）。把锚点交给右栏、由
  /// [FileViewerState.revealLine] 在加载完内容后 indexOf 一次，比在点击处同步读一次
  /// 文件更快也更准（读的是**用户马上要看的**那份内容）。空串 = 不用锚点。
  String get needle => _needle;

  /// 定位到那一行之后要不要**框选整行**（用户 2026-12-06：「对应行要框选」）。
  ///
  /// `read` / `edit` 打开是为了"看这一处"，框选住才好一眼找到；`write` 是整篇新写，
  /// 框第 1 行没有意义，所以它是 false。
  bool get selectLine => _selectLine;

  /// 请求序号（每次 [open] 自增；监听方据此判断「这是一次新请求」）。
  int get revision => _revision;

  /// 由 MainPage 在每帧构建时同步当前文件作用域（**不通知监听者**）。
  void updateScope({required String workspaceId, required String workspaceRoot}) {
    _workspaceId = workspaceId;
    _workspaceRoot = workspaceRoot;
  }

  /// 认领一次请求：同一条请求只落地一次。
  bool claim(int revision) {
    if (revision <= _claimedRevision) return false;
    _claimedRevision = revision;
    return true;
  }

  /// 请求打开 [rawPath]；返回 false 表示当前作用域解析不出工作区路径。
  ///
  /// [baseDir] 是「相对路径的基准目录」（工作区相对路径）：Markdown 文件预览里
  /// 的相对链接按该文件所在目录解析；中栏对话没有这个概念（null = 工作区根）。
  ///
  /// [line] 是打开后要定位到的行（1 基；0 = 不定位）。传 0 时仍认路径文本自带的
  /// `foo.dart:12` 后缀——那是 Markdown 里点路径时的口径。
  /// [needle] / [selectLine] 见同名 getter。
  bool open(
    String rawPath, {
    String? baseDir,
    int line = 0,
    String needle = '',
    bool selectLine = false,
  }) {
    if (_workspaceId.isEmpty) return false;
    final String? resolved = resolve(rawPath, baseDir: baseDir);
    if (resolved == null) return false;
    _path = resolved;
    _line = line > 0 ? line : _lineSuffixIn(rawPath);
    _needle = needle;
    _selectLine = selectLine;
    _revision++;
    notifyListeners();
    return true;
  }

  /// 把用户看到的路径文本归一成**工作区相对路径**（解析不出时返回 null）。
  String? resolve(String rawPath, {String? baseDir}) {
    String path = rawPath.trim();
    if (path.isEmpty) return null;
    // 包裹的反引号 / 引号 / 尖括号（`` `a.md` ``、`"a.md"`、`<a.md>`）
    path = _stripWrappers(path);
    path = path.replaceAll('\\', '/');
    // 行号后缀只是定位信息，打开文件时用不到
    path = path.replaceFirst(_lineSuffix, '');
    if (path.isEmpty) return null;
    // 目录不带扩展名，本请求只处理文件
    if (path.endsWith('/')) return null;

    if (_absolute.hasMatch(path)) {
      final String root = _normalizeRoot(_workspaceRoot);
      if (root.isEmpty) return null;
      final String lowerPath = path.toLowerCase();
      final String lowerRoot = root.toLowerCase();
      if (lowerPath == lowerRoot) return null;
      if (!lowerPath.startsWith('$lowerRoot/')) return null;
      path = path.substring(root.length + 1);
    }

    final String? normalized = _collapse(baseDir ?? '', path);
    if (normalized == null || normalized.isEmpty) return null;
    return normalized;
  }

  static String _stripWrappers(String value) {
    String out = value;
    for (int i = 0; i < 2; i++) {
      if (out.length >= 2 &&
          ((out.startsWith('`') && out.endsWith('`')) ||
              (out.startsWith('"') && out.endsWith('"')) ||
              (out.startsWith("'") && out.endsWith("'")) ||
              (out.startsWith('<') && out.endsWith('>')))) {
        out = out.substring(1, out.length - 1).trim();
      }
    }
    return out;
  }

  static String _normalizeRoot(String root) {
    String out = root.trim().replaceAll('\\', '/');
    while (out.endsWith('/')) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  /// 拼接并折叠 `.` / `..`（越出工作区根时返回 null，避免把请求带到根外面）。
  static String? _collapse(String base, String relative) {
    final List<String> parts = <String>[];
    for (final String segment in workspacePathNormalize(base).split('/')) {
      if (segment.isNotEmpty) parts.add(segment);
    }
    for (final String segment in workspacePathNormalize(relative).split('/')) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        if (parts.isEmpty) return null;
        parts.removeLast();
        continue;
      }
      parts.add(segment);
    }
    return parts.join('/');
  }
}
