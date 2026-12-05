/// 文件面板的 git 工作区状态：解析、结果模型与本机执行。
///
/// **契约**（`GET /api/files/{workspaceId}/git-status`，与 2026-10-25 下线前逐字一致）：
/// `{is_repo: bool, entries: [{path, status}], truncated: bool}`。
/// 不是仓库 / 找不到 git **不是错误**：`is_repo=false` + 空列表，前端静默不着色。
///
/// 解析规则与桌面仓 `packages/tree_local_exec/lib/src/git_output.dart` 的
/// `GitOutput.parseStatus` **同口径**（那份原来给核心旧 FileService 用，现已无出口）：
/// 这里是 files 插件自带的一份，`test/git_status_test.dart` 把规则钉住，
/// 两边若要改必须同时改（改一处而漏另一处会表现为"SSH 着了色、本机不着"）。
library;

import 'dart:convert';
import 'dart:io';

/// 一条工作区状态。
class GitStatusEntry {
  const GitStatusEntry({required this.path, required this.status});

  /// 工作空间相对路径（正斜杠；重命名取**新名**；未跟踪目录去掉 git 补的尾斜杠）。
  final String path;

  /// 面板口径的单字母状态：`M` / `U` / `A` / `D` / `R` / `I`。
  final String status;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'path': path,
    'status': status,
  };
}

/// 一次 `git status` 的结果（REST 形状见类注释）。
class GitStatusOutcome {
  const GitStatusOutcome({
    required this.isRepo,
    required this.entries,
    required this.truncated,
  });

  /// 不是仓库 / 拿不到状态时的安全默认值：**完全不着色**。
  const GitStatusOutcome.notRepo()
    : isRepo = false,
      entries = const <GitStatusEntry>[],
      truncated = false;

  /// 工作空间是否是一个 git 仓库（= `git status` 退出码 0）。
  final bool isRepo;

  final List<GitStatusEntry> entries;

  /// 条目数触顶被截断（大仓库不把面板拖死）。
  final bool truncated;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'is_repo': isRepo,
    'entries': <Map<String, dynamic>>[
      for (final GitStatusEntry entry in entries) entry.toJson(),
    ],
    'truncated': truncated,
  };
}

/// git porcelain v1 输出的解析（纯函数，单测直接喂字符串）。
abstract final class GitStatusParser {
  /// 条目上限：2000 条足够覆盖正常工作空间，超大仓库也不至于把回包撑爆
  /// （与 `LocalFiles.maxListEntries` 同一口径）。
  static const int maxEntries = 2000;

  /// `git status` 的参数向量（不含可执行文件名）。
  ///
  /// `-z` 是刻意的：路径以 NUL 分隔且**不被引号包裹**——带空格 / 中文 / 引号的
  /// 路径不会碎（非 `-z` 时 git 会写成 `"a\tb"` 这类 C 风格转义，解析方还得
  /// 再实现一遍 git 的 quote 规则）。`ignored` 打开才带 `--ignored`（`!!` 条目）：
  /// 大仓库里列被忽略文件既慢又吵，默认关。
  static List<String> statusArgs({bool ignored = false}) => <String>[
    'status',
    '--porcelain=v1',
    '-z',
    if (ignored) '--ignored',
  ];

  /// porcelain 的 `XY` 两位 → 面板口径的一个字母。
  ///
  /// - `??` → `U`（未跟踪）、`!!` → `I`（被忽略）；
  /// - 两侧都有改动时取**更显眼**的：`M` 优先于 `A`（`AM` = 新文件暂存后又改过 → `M`），
  ///   `A` 优先于 `D`；`T`（类型变化）按 `M` 处理；
  /// - 任一侧是 `U`（未合并冲突）→ `U`；`C`（复制）与 `R` 同归 `R`；
  /// - 认不出的组合返回 null：调用方**跳过**，宁可少一条也不猜。
  static String? reduceStatus(String x, String y) {
    if (x == '!' || y == '!') return 'I';
    if (x == '?' || y == '?') return 'U';
    if (x == 'U' || y == 'U') return 'U';
    if (x == 'M' || y == 'M' || x == 'T' || y == 'T') return 'M';
    if (x == 'A' || y == 'A') return 'A';
    if (x == 'R' || y == 'R' || x == 'C' || y == 'C') return 'R';
    if (x == 'D' || y == 'D') return 'D';
    return null;
  }

  /// 解析 `git status --porcelain=v1 -z` 的输出。
  ///
  /// `-z` 的字段规则（真 git 实测，不是凭文档）：每条记录是 `XY <path>`，记录之间
  /// 以 NUL 分隔；**重命名 / 复制**的记录后面紧跟着**一条原始（旧）路径**字段——
  /// 它是上一条记录的补充，不是独立条目（必须消费掉）。
  ///
  /// 只在 git 退出码为 0 时调用（非仓库时 stdout 是报错文本，硬解析只会造垃圾）。
  /// 非法 / 不完整输入**不抛异常**：认不出的记录直接跳过。
  static ({List<GitStatusEntry> entries, bool truncated}) parseStatus(
    String stdout, {
    int maxEntries = GitStatusParser.maxEntries,
  }) {
    final List<GitStatusEntry> entries = <GitStatusEntry>[];
    if (stdout.isEmpty) return (entries: entries, truncated: false);
    final List<String> fields = stdout.split('\u0000');
    bool truncated = false;
    int index = 0;
    while (index < fields.length) {
      final String field = fields[index++];
      // 最短的合法记录是 `XY ` + 一个字符的路径；末尾那个空字段（-z 以 NUL 结尾）在这里跳过。
      if (field.length < 4 || field[2] != ' ') continue;
      final String x = field[0];
      final String y = field[1];
      final String rawPath = field.substring(3);
      // 重命名 / 复制：下一条字段是**旧路径**，不是新条目。
      if (x == 'R' || x == 'C') {
        if (index < fields.length) index++;
      }
      final String? status = reduceStatus(x, y);
      if (status == null) continue;
      final String path = stripTrailingSlash(rawPath);
      if (path.isEmpty) continue;
      if (entries.length >= maxEntries) {
        truncated = true;
        break;
      }
      entries.add(GitStatusEntry(path: path, status: status));
    }
    return (entries: entries, truncated: truncated);
  }

  /// 去掉 git 给未跟踪**目录**补的尾斜杠（`?? build/` → `build`），
  /// 让面板口径里的路径都是「不带尾斜杠的相对路径」。
  static String stripTrailingSlash(String path) {
    String out = path;
    while (out.length > 1 && out.endsWith('/')) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }
}

/// 本机工作空间的 git 状态（`Process.run` 直接跑 git）。
///
/// 为什么插件自己跑而不是经执行站：files 插件的本机分支本来就是直接 dart:io
/// （打包时也自己调 `tar`），git 只读、不写盘，且不需要租约；SSH 分支仍走执行站。
class LocalGitStatus {
  LocalGitStatus(this.root, {this.log});

  final String root;
  final void Function(String message)? log;

  /// 读一次状态。
  ///
  /// 三种"拿不到"都归到 [GitStatusOutcome.notRepo]：不是仓库（退出码非 0）、
  /// 本机没有 git（`ProcessException`）、根目录不存在。**都不抛异常**——
  /// 状态着色是锦上添花，不能因为它把整棵树变成错误页。
  Future<GitStatusOutcome> read({bool ignored = false}) async {
    if (root.isEmpty || !Directory(root).existsSync()) {
      return const GitStatusOutcome.notRepo();
    }
    final ProcessResult result;
    try {
      result = await Process.run(
        'git',
        <String>['-C', root, ...GitStatusParser.statusArgs(ignored: ignored)],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
    } on ProcessException catch (error) {
      log?.call('本机没有可用的 git，文件面板不着色：${error.message}');
      return const GitStatusOutcome.notRepo();
    }
    if (result.exitCode != 0) {
      // `fatal: not a git repository` 也走这里：不是仓库不是错误。
      return const GitStatusOutcome.notRepo();
    }
    final String stdout = result.stdout is String
        ? result.stdout as String
        : utf8.decode(result.stdout as List<int>, allowMalformed: true);
    final ({List<GitStatusEntry> entries, bool truncated}) parsed =
        GitStatusParser.parseStatus(stdout);
    return GitStatusOutcome(
      isRepo: true,
      entries: parsed.entries,
      truncated: parsed.truncated,
    );
  }
}
