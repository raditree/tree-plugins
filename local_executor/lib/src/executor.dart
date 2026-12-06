import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:tree_local_exec/tree_local_exec.dart'
    show PlatformTextDecoder, Shell;

/// 自建执行站的**站名段**（核心拼成 `plugin.local_executor.execute.local`）。
const String kLocalWorkspaceStationName = 'local';

/// `local.lease.register`：登记一条**本机工作空间租约**（tree.agent 第一次用某个
/// 本机工作空间时发一次；之后所有命令只带 `local_lease_id`）。
const String kLocalLeaseRegisterCommand = 'local.lease.register';

/// 本机执行站的命令表。
///
/// **与 `ssh_executor` 逐字对称**（[docs/exec_station_contract.md] §8.1）：后缀同一套，
/// 只换限定词 `local.` / `ssh.`，限定词正是 `StationScope.mode_key` 的两个取值。
/// 命令名全局唯一（核心按名字查自建站），所以本机族**不能**再叫 `file.*`——
/// 那既分不清本机还是远端，也和 A5 之后"核心不认识执行器"的口径不符。
const List<String> kLocalWorkspaceCommands = <String>[
  kLocalLeaseRegisterCommand,
  'local.file.read',
  'local.file.write',
  'local.file.list',
  'local.file.grep',
  'local.file.delete',
  'local.file.mkdir',
  'local.file.writeBytes',
  'local.file.rename',
  'local.exec.command',
  // 取消一次正在跑的本机命令（`{run_id}`）：与 `local.exec.command` 的可选键
  // `run_id` 配对，让 agent 的「正在执行的 tool → 关闭」真的能停掉进程树。
  'local.exec.cancel',
];

/// 租约未登记 / 插件重启过：调用方应重新 `local.lease.register` 再重试一次。
///
/// 这个码是**契约**（与 `ssh_executor` 的同一个 `lease_unknown` 同一角色，契约 §4.2）：
/// 调用方只在看到它时才丢弃缓存租约、重登记并重试；其它失败可能是写了一半，
/// **绝不重试**。
const String kLeaseUnknownCode = 'lease_unknown';

/// 租约归属不符：登记方与调用方不是同一个插件，**fail-closed 拒绝且不重试**。
///
/// 为什么这条必须在插件侧：核心过去替本机看着"租约只能登记方自己用"
/// （`workspace/register` 那套簿记），租约统一到插件侧后这个判断只剩这里一个落点。
const String kLeaseDeniedCode = 'lease_denied';

/// 本机执行器产生的稳定错误码（值逐字对齐 `tree_protocol` 的
/// `ExecStationErrorCodes`；插件仓不 import 协议包，一致性由桌面仓的码表门禁
/// 扫字面量兜住）。
abstract final class LocalCodes {
  static const String commandUnknown = 'command_unknown';
  static const String invalidArguments = 'invalid_arguments';
  static const String fileNotFound = 'file_not_found';
  static const String notAFile = 'not_a_file';
  static const String dirNotEmpty = 'dir_not_empty';
  static const String targetExists = 'target_exists';
  static const String badBase64 = 'bad_base64';
}

/// `local.file.read` **文本模式**单次最多读的原文（8 MiB，与 SSH 侧同口径）。
const int _kMaxReadBytes = 8 * 1024 * 1024;

/// `local.file.read` 返回文本的上限（512 KiB，与 SSH 侧同口径）。
const int _kMaxReadTextChars = 512 * 1024;

/// grep 默认跳过的依赖 / 构建产物目录（非隐藏目录里最常把一次搜索拖成分钟级的）。
///
/// 显式传 `include_ignored: true` 可关掉这层过滤；隐藏目录（`.` 开头）由
/// `include_hidden` 单独控制。
const Set<String> _kGrepIgnoredDirs = <String>{
  'node_modules',
  'bower_components',
  'build',
  'dist',
  'out',
  'target',
  'coverage',
  'vendor',
};

/// 单次 grep 默认最多扫描的文件数：到点截断并如实回 `truncated`，
/// 避免在超大树上把执行器的事件循环占住几分钟（心跳会被判丢）。
const int _kMaxGrepFiles = 20000;

/// 单次 grep 默认跳过的单文件大小（2 MiB）：大文件通常是产物 / 数据，
/// 读进来做正则既慢又几乎没有搜索价值。
const int _kMaxGrepFileBytes = 2 * 1024 * 1024;

/// 核心拼出的自建站 id（与 `PluginBus.selfBuiltStationId` 同形；自检/测试可用）。
String localWorkspaceStationId(String pluginId) =>
    'plugin.$pluginId.execute.$kLocalWorkspaceStationName';

/// 执行器错误：带可读中文原因与**稳定错误码**（契约 §4：失败必带码，禁空）。
class ExecutorError implements Exception {
  ExecutorError(this.message, {required this.code})
    : assert(code.isNotEmpty, 'ExecutorError 必须带错误码');
  final String message;

  /// 稳定错误码（值必须是 `tree_protocol` 码表里的一条）。
  final String code;
  @override
  String toString() => message;
}

/// 一条本机工作空间租约：绝对根目录 + 登记方插件 id（插件进程内有效）。
class _LocalLease {
  _LocalLease({
    required this.leaseId,
    required this.root,
    required this.registrant,
  });

  final String leaseId;

  /// 本机**绝对**工作空间根（越界校验的基线）。
  final String root;

  /// 登记方的插件 id（空 = 核心登记的）；只有它自己能再用这条租约。
  final String registrant;
}

/// 本机执行器：只认**自己登记的租约**与相对路径，**不认 agent/team/mode 身份**。
///
/// `root` 的唯一来源是租约表：arguments 里出现的 `root` / `workspace_root` 一律忽略
/// （核心 `sanitizeStationArguments` 也会剥掉调用方自带的那份，两道都不靠调用方自觉）。
class LocalExecutor {
  LocalExecutor();

  final Map<String, _HookTask> _hooks = <String, _HookTask>{};
  final Map<String, _LocalLease> _leases = <String, _LocalLease>{};
  int _hookSeq = 0;

  /// 可由 `local.exec.cancel` 取消的执行（`run_id` → 进程或 hook 任务）。
  ///
  /// 为什么要这张表：agent 侧只拿得到"这次工具调用"的句柄，进程句柄在本插件内部
  /// （同步执行 / 软超时 hook 两条路径）。没有它，"关闭正在执行的 terminal"只能
  /// 让调用方停止等待，**命令照旧跑完**（用户 2026-11-28 报的就是这一条）。
  /// 表是纯内存的，插件重启即清空；句柄失效一律如实回 `cancelled:false`。
  final Map<String, _RunningExec> _runs = <String, _RunningExec>{};

  /// 已登记的租约数（诊断 / 自检）。
  int get leaseCount => _leases.length;

  Future<Map<String, dynamic>> execute(
    String command,
    Map<String, dynamic> arguments, {
    String sourcePluginId = '',
  }) async {
    if (command == kLocalLeaseRegisterCommand) {
      return _registerLease(arguments, sourcePluginId);
    }
    final String root = _rootOf(arguments, sourcePluginId);
    switch (command) {
      case 'local.file.read':
        return _read(root, arguments);
      case 'local.file.write':
        return _write(root, arguments);
      case 'local.file.list':
        return _list(root, arguments);
      case 'local.file.grep':
        return _grep(root, arguments);
      case 'local.file.delete':
        return _delete(root, arguments);
      case 'local.file.mkdir':
        return _mkdir(root, arguments);
      case 'local.file.writeBytes':
        return _writeBytes(root, arguments);
      case 'local.file.rename':
        return _rename(root, arguments);
      case 'local.exec.command':
        return _terminal(root, arguments);
      case 'local.exec.cancel':
        return _cancelExec(arguments);
      default:
        throw ExecutorError(
          '本机执行器不支持命令：$command',
          code: LocalCodes.commandUnknown,
        );
    }
  }

  /// `local.lease.register`：`{dir, local_lease_id?}` → `{ok, lease_id, root}`。
  ///
  /// 目录键刻意叫 `dir` 而不是 `root`：核心的 `sanitizeStationArguments` 会把
  /// `root` / `workspace_root` 从 arguments 里剥掉，用那两个键**根本到不了插件**。
  Future<Map<String, dynamic>> _registerLease(
    Map<String, dynamic> arguments,
    String sourcePluginId,
  ) async {
    final String requested =
        (arguments['local_lease_id'] ?? '').toString().trim();
    final String raw = (arguments['dir'] ?? '').toString().trim();
    if (raw.isEmpty || !p.isAbsolute(raw)) {
      throw ExecutorError(
        'local.lease.register 需要绝对路径 dir（本机工作空间根）',
        code: LocalCodes.invalidArguments,
      );
    }
    final String normalized = p.normalize(raw);
    if (!Directory(normalized).existsSync()) {
      throw ExecutorError(
        '工作空间根目录不存在：$normalized',
        code: LocalCodes.fileNotFound,
      );
    }
    final String leaseId = requested.isNotEmpty
        ? requested
        : _leaseIdFor(normalized);
    final _LocalLease? existing = _leases[leaseId];
    if (existing != null && existing.registrant != sourcePluginId) {
      throw ExecutorError(
        '租约 $leaseId 由插件 '
        '${existing.registrant.isEmpty ? '核心' : existing.registrant} 登记，'
        '${sourcePluginId.isEmpty ? '核心' : sourcePluginId} 不能顶掉它'
        '（fail-closed）',
        code: kLeaseDeniedCode,
      );
    }
    _leases[leaseId] = _LocalLease(
      leaseId: leaseId,
      root: normalized,
      registrant: sourcePluginId,
    );
    return <String, dynamic>{
      'ok': true,
      'lease_id': leaseId,
      'root': normalized,
    };
  }

  /// 命令进来的第一道：租约必须存在、必须是自己人登记、根目录必须还在。
  String _rootOf(Map<String, dynamic> args, String sourcePluginId) {
    final String id = (args['local_lease_id'] ?? '').toString().trim();
    if (id.isEmpty) {
      throw ExecutorError(
        '缺少 local_lease_id（先 local.lease.register 登记工作空间根）',
        code: LocalCodes.invalidArguments,
      );
    }
    final _LocalLease? lease = _leases[id];
    if (lease == null) {
      throw ExecutorError(
        '租约 $id 未登记（插件进程可能重启过；请重新 local.lease.register）',
        code: kLeaseUnknownCode,
      );
    }
    if (lease.registrant != sourcePluginId) {
      throw ExecutorError(
        '租约 $id 由插件 '
        '${lease.registrant.isEmpty ? '核心' : lease.registrant} 登记，'
        '${sourcePluginId.isEmpty ? '核心' : sourcePluginId} 不能用它'
        '（fail-closed）',
        code: kLeaseDeniedCode,
      );
    }
    if (!Directory(lease.root).existsSync()) {
      throw ExecutorError(
        '工作空间根目录不存在：${lease.root}',
        code: LocalCodes.fileNotFound,
      );
    }
    return lease.root;
  }

  /// 确定性租约 id（同一目录复用同一条；Windows 大小写不敏感）。
  String _leaseIdFor(String normalizedRoot) {
    final String identity =
        normalizedRoot.replaceAll('\\', '/').toLowerCase();
    return 'local_ws_${base64Url.encode(utf8.encode(identity)).replaceAll('=', '')}';
  }

  String _resolve(String root, String relative) {
    final String rel = relative.trim();
    if (rel.isEmpty) {
      throw ExecutorError(
        '缺少 path（工作空间内相对路径）',
        code: LocalCodes.invalidArguments,
      );
    }
    if (p.isAbsolute(rel)) {
      throw ExecutorError(
        'path 必须是工作空间内相对路径：$rel',
        code: LocalCodes.invalidArguments,
      );
    }
    final String joined = p.normalize(p.join(root, rel));
    if (joined != root && !p.isWithin(root, joined)) {
      throw ExecutorError(
        'path 越出工作空间根目录：$rel',
        code: LocalCodes.invalidArguments,
      );
    }
    return joined;
  }

  String _relative(String root, String absolute) =>
      p.relative(absolute, from: root).replaceAll('\\', '/');

  Future<Map<String, dynamic>> _read(
    String root,
    Map<String, dynamic> args,
  ) async {
    final String relative = (args['path'] ?? args['file_path'] ?? '').toString();
    final String path = _resolve(root, relative);
    final File file = File(path);
    if (!file.existsSync()) {
      throw ExecutorError(
        '文件不存在：$relative',
        code: LocalCodes.fileNotFound,
      );
    }
    if (FileSystemEntity.typeSync(path) == FileSystemEntityType.directory) {
      throw ExecutorError(
        '目标是目录，不能读取：$relative',
        code: LocalCodes.notAFile,
      );
    }
    final int size = file.lengthSync();
    // **分块下载通道**（`raw: true`）：二进制原样回 base64，不做行处理、不受
    // 8 MiB 的文本读取上限约束——调用方按 `offset` 递进、按 `eof` 收口。
    if (args['raw'] == true) {
      final int startOffset =
          ((args['offset'] as num?)?.toInt() ?? 0).clamp(0, 1 << 62);
      final int? length = (args['length'] as num?)?.toInt();
      final int want = length != null && length > 0 ? length : _kMaxReadBytes;
      final List<int> chunk = <int>[];
      if (startOffset < size) {
        final RandomAccessFile raf = file.openSync();
        try {
          raf.setPositionSync(startOffset);
          final int remaining = size - startOffset;
          final int take = remaining < want ? remaining : want;
          chunk.addAll(raf.readSync(take));
        } finally {
          raf.closeSync();
        }
      }
      return <String, dynamic>{
        'path': _relative(root, path),
        'base64': base64Encode(chunk),
        'offset': startOffset,
        'size': size,
        'eof': startOffset + chunk.length >= size,
      };
    }
    List<int> rawBytes;
    if (size > _kMaxReadBytes) {
      final RandomAccessFile raf = file.openSync();
      try {
        rawBytes = raf.readSync(_kMaxReadBytes);
      } finally {
        raf.closeSync();
      }
    } else {
      rawBytes = await file.readAsBytes();
    }
    final bool cappedBySize = rawBytes.length < size;
    String text;
    String? base64;
    try {
      text = utf8.decode(rawBytes);
    } on FormatException {
      text = '';
      base64 = base64Encode(rawBytes);
    }
    final List<String> lines = text.split('\n');
    final int total = text.isEmpty ? 0 : lines.length;
    final int start = ((args['start_line'] as num?)?.toInt() ?? 1);
    final int first = start < 1 ? 1 : (start > total ? total : start);
    final int? count = (args['line_count'] as num?)?.toInt();
    final int end = count != null && count > 0
        ? (first + count - 1 > total ? total : first + count - 1)
        : total;
    final String content = total == 0
        ? ''
        : lines.sublist(first - 1, end).join('\n');
    final bool truncated =
        cappedBySize || content.length > _kMaxReadTextChars;
    return <String, dynamic>{
      'path': _relative(root, path),
      // 字节数：调用方要靠它区分「空文件」与「非 UTF-8 的二进制」
      // （2026-11-21：一张 11 KB 的 PNG 因为这里没有 size 被上层报成了空文件）。
      'size': size,
      'content': content.length > _kMaxReadTextChars
          ? content.substring(0, _kMaxReadTextChars)
          : content,
      'total_lines': total,
      'start_line': total == 0 ? 1 : first,
      'truncated': truncated,
      'base64': ?base64,
    };
  }

  Future<Map<String, dynamic>> _write(
    String root,
    Map<String, dynamic> args,
  ) async {
    final String relative = (args['path'] ?? args['file_path'] ?? '').toString();
    final String path = _resolve(root, relative);
    final String content = (args['content'] ?? '').toString();
    final File file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsString(content, flush: true);
    return <String, dynamic>{
      'path': _relative(root, path),
      'bytes_written': utf8.encode(content).length,
    };
  }

  Future<Map<String, dynamic>> _list(
    String root,
    Map<String, dynamic> args,
  ) async {
    final String relative = (args['path'] ?? '.').toString();
    final String base = _resolve(root, relative);
    final int maxDepth = ((args['max_depth'] as num?)?.toInt() ?? 2).clamp(0, 32);
    final int maxEntries = ((args['max_entries'] as num?)?.toInt() ?? 500).clamp(1, 5000);
    final bool includeHidden = args['include_hidden'] == true;
    final List<String> entries = <String>[];
    // 与 `entries` 同序的元信息（文件面板要 size / mtime；`entries` 保持纯字符串
    // 是为了兼容既有调用方：tree.agent 的 WorkspaceIO 只吃字符串表）。
    final List<Map<String, dynamic>> details = <Map<String, dynamic>>[];
    void addDetail(FileSystemEntity entity, String rel, String type) {
      final FileStat stat = entity.statSync();
      details.add(<String, dynamic>{
        'name': rel,
        'type': type,
        if (type != 'dir') 'size': stat.size,
        'mtime_ms': stat.modified.millisecondsSinceEpoch,
      });
    }
    void walk(Directory dir, int depth) {
      if (entries.length >= maxEntries) return;
      final List<FileSystemEntity> children = dir.listSync(followLinks: false)
        ..sort((FileSystemEntity a, FileSystemEntity b) => a.path.compareTo(b.path));
      for (final FileSystemEntity child in children) {
        if (entries.length >= maxEntries) return;
        // 默认排除 `.git` / `.dart_tool` / `.output` 这类隐藏项（与 grep 同口径）；
        // 显式要看隐藏项时传 include_hidden=true。
        if (!includeHidden && p.basename(child.path).startsWith('.')) {
          continue;
        }
        final String rel = _relative(root, child.path);
        if (child is Directory) {
          entries.add('$rel/');
          addDetail(child, rel, 'dir');
          if (depth < maxDepth) walk(child, depth + 1);
        } else if (child is File) {
          entries.add(rel);
          addDetail(child, rel, 'file');
        }
      }
    }
    final FileSystemEntityType type = FileSystemEntity.typeSync(base);
    if (type == FileSystemEntityType.directory) {
      walk(Directory(base), 0);
    } else if (type == FileSystemEntityType.file) {
      entries.add(_relative(root, base));
      addDetail(File(base), _relative(root, base), 'file');
    } else {
      throw ExecutorError(
        '路径不存在：$relative',
        code: LocalCodes.fileNotFound,
      );
    }
    return <String, dynamic>{
      'path': relative,
      'root': root,
      'entries': entries,
      'details': details,
      'count': entries.length,
      'truncated': entries.length >= maxEntries,
    };
  }

  Future<Map<String, dynamic>> _delete(
    String root,
    Map<String, dynamic> args,
  ) async {
    final String relative = (args['path'] ?? '').toString();
    final String path = _resolve(root, relative);
    final FileSystemEntityType type = FileSystemEntity.typeSync(path);
    if (type == FileSystemEntityType.notFound) {
      throw ExecutorError(
        '路径不存在：$relative',
        code: LocalCodes.fileNotFound,
      );
    }
    final bool recursive = args['recursive'] == true;
    if (type == FileSystemEntityType.directory) {
      final Directory dir = Directory(path);
      if (!recursive && dir.listSync().isNotEmpty) {
        throw ExecutorError(
          '目录非空，删除需要 recursive=true：$relative',
          code: LocalCodes.dirNotEmpty,
        );
      }
      dir.deleteSync(recursive: recursive);
    } else {
      File(path).deleteSync();
    }
    return <String, dynamic>{'path': relative, 'deleted': true};
  }

  Future<Map<String, dynamic>> _mkdir(
    String root,
    Map<String, dynamic> args,
  ) async {
    final String relative = (args['path'] ?? '').toString();
    final String path = _resolve(root, relative);
    final Directory dir = Directory(path);
    if (!dir.existsSync()) {
      dir.createSync(recursive: args['recursive'] != false);
    }
    return <String, dynamic>{'path': relative, 'created': true};
  }

  Future<Map<String, dynamic>> _writeBytes(
    String root,
    Map<String, dynamic> args,
  ) async {
    final String relative = (args['path'] ?? '').toString();
    final String path = _resolve(root, relative);
    final String encoded = (args['base64'] ?? args['content_base64'] ?? '')
        .toString();
    if (encoded.isEmpty) {
      throw ExecutorError(
        'local.file.writeBytes 需要 base64（要写入的二进制）',
        code: LocalCodes.invalidArguments,
      );
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw ExecutorError(
        'local.file.writeBytes 的 base64 非法',
        code: LocalCodes.badBase64,
      );
    }
    final File file = File(path);
    await file.parent.create(recursive: true);
    // `append: true` = 分块写的后续块（第一块用默认 write 截断重建）。
    final bool append = args['append'] == true;
    await file.writeAsBytes(
      bytes,
      mode: append ? FileMode.append : FileMode.write,
      flush: true,
    );
    return <String, dynamic>{
      'path': _relative(root, path),
      'bytes_written': bytes.length,
      'appended': append,
    };
  }

  /// 原子重命名（与 SSH 侧同口径：源不存在 / 目标已存在都显式报错，绝不覆盖）。
  Future<Map<String, dynamic>> _rename(
    String root,
    Map<String, dynamic> args,
  ) async {
    final String from = (args['from'] ?? args['path'] ?? '').toString();
    final String to = (args['to'] ?? args['new_path'] ?? '').toString();
    if (from.trim().isEmpty || to.trim().isEmpty) {
      throw ExecutorError(
        'local.file.rename 需要 from 与 to',
        code: LocalCodes.invalidArguments,
      );
    }
    final String source = _resolve(root, from);
    final String target = _resolve(root, to);
    final FileSystemEntityType type = FileSystemEntity.typeSync(source);
    if (type == FileSystemEntityType.notFound) {
      throw ExecutorError(
        '文件不存在：$from',
        code: LocalCodes.fileNotFound,
      );
    }
    if (FileSystemEntity.typeSync(target) != FileSystemEntityType.notFound) {
      throw ExecutorError(
        '目标已存在，rename 不覆盖：$to',
        code: LocalCodes.targetExists,
      );
    }
    final String parent = p.dirname(target);
    if (!Directory(parent).existsSync()) {
      Directory(parent).createSync(recursive: true);
    }
    final FileSystemEntity moved = type == FileSystemEntityType.directory
        ? Directory(source).renameSync(target)
        : File(source).renameSync(target);
    return <String, dynamic>{
      'path': _relative(root, moved.path),
      'from': _relative(root, source),
      'to': _relative(root, moved.path),
    };
  }

  Future<Map<String, dynamic>> _grep(
    String root,
    Map<String, dynamic> args,
  ) async {
    final String pattern = (args['pattern'] ?? '').toString();
    if (pattern.isEmpty) {
      throw ExecutorError(
        'local.file.grep 需要 pattern',
        code: LocalCodes.invalidArguments,
      );
    }
    final bool regex = args['regex'] == true;
    final bool ignoreCase = args['ignore_case'] == true;
    final RegExp matcher = regex
        ? RegExp(pattern, caseSensitive: !ignoreCase)
        : RegExp(RegExp.escape(pattern), caseSensitive: !ignoreCase);
    final String relative = (args['path'] ?? '.').toString();
    final String base = _resolve(root, relative);
    final int maxDepth = ((args['max_depth'] as num?)?.toInt() ?? 0).clamp(0, 64);
    final int maxResults = ((args['max_results'] as num?)?.toInt() ?? 200).clamp(1, 5000);
    final int maxFiles =
        ((args['max_files'] as num?)?.toInt() ?? _kMaxGrepFiles).clamp(
          1,
          200000,
        );
    final int maxFileBytes =
        ((args['max_file_bytes'] as num?)?.toInt() ?? _kMaxGrepFileBytes).clamp(
          1,
          64 * 1024 * 1024,
        );
    final bool includeHidden = args['include_hidden'] == true;
    final bool includeIgnored = args['include_ignored'] == true;
    final List<Map<String, dynamic>> matches = <Map<String, dynamic>>[];
    int scanned = 0;
    bool truncated = false;

    Future<void> scanFile(File file) async {
      if (matches.length >= maxResults || scanned >= maxFiles) return;
      final String rel = _relative(root, file.path);
      try {
        if (await file.length() > maxFileBytes) return;
      } catch (_) {
        return;
      }
      List<int> bytes;
      try {
        bytes = await file.readAsBytes();
      } catch (_) {
        return;
      }
      scanned++;
      String text;
      try {
        text = utf8.decode(bytes);
      } catch (_) {
        return;
      }
      final List<String> lines = text.split('\n');
      for (int i = 0; i < lines.length; i++) {
        if (matcher.hasMatch(lines[i])) {
          matches.add(<String, dynamic>{
            'path': rel,
            'line': i + 1,
            'text': lines[i],
          });
          if (matches.length >= maxResults) {
            truncated = true;
            return;
          }
        }
      }
    }

    Future<void> walk(Directory dir, int depth) async {
      if (matches.length >= maxResults || scanned >= maxFiles) return;
      // **异步遍历 + 异步读文件**：每读一个文件都让出事件循环，执行器的心跳与
      // 其它 station 请求因此不会被一次 grep 长时间堵住（同步 listSync/readSync
      // 在超大树上会把整个插件判成"心跳丢失"）。
      await for (final FileSystemEntity child in dir.list(followLinks: false)) {
        if (matches.length >= maxResults || scanned >= maxFiles) return;
        final String name = p.basename(child.path);
        if (!includeHidden && name.startsWith('.')) continue;
        if (child is Directory) {
          if (!includeIgnored &&
              _kGrepIgnoredDirs.contains(name.toLowerCase())) {
            continue;
          }
          if (depth >= maxDepth && maxDepth > 0) continue;
          await walk(child, depth + 1);
        } else if (child is File) {
          await scanFile(child);
        }
      }
    }

    if (FileSystemEntity.typeSync(base) == FileSystemEntityType.directory) {
      await walk(Directory(base), 0);
    } else if (FileSystemEntity.typeSync(base) == FileSystemEntityType.file) {
      await scanFile(File(base));
    } else {
      throw ExecutorError(
        '路径不存在：$relative',
        code: LocalCodes.fileNotFound,
      );
    }
    return <String, dynamic>{
      'pattern': pattern,
      'count': matches.length,
      'matches': matches,
      'truncated': truncated || scanned >= maxFiles,
      'scanned_file_count': scanned,
    };
  }

  Future<Map<String, dynamic>> _terminal(
    String root,
    Map<String, dynamic> args,
  ) async {
    final String command = (args['command'] ?? '').toString().trim();
    // 调用方（agent 的工具层）给的可取消句柄：给了就登记，`local.exec.cancel`
    // 因此能按这次调用精确杀进程树；不给 = 与改动前逐字一致（不可取消）。
    final String runId = (args['run_id'] ?? '').toString().trim();
    final String hookAction =
        (args['hook_action'] ?? '').toString().trim().toLowerCase();
    if (hookAction.isNotEmpty) {
      final String taskId = (args['task_id'] ?? '').toString().trim();
      final _HookTask? task = _hooks[taskId];
      if (task == null) {
        throw ExecutorError(
          '未知 task_id：$taskId（现有：${_hooks.keys.join('、')}）',
          code: LocalCodes.invalidArguments,
        );
      }
      if (hookAction == 'cancel') {
        if (!task.running) return task.statusPayload();
        await task.cancel();
        return task.statusPayload(prefix: '已请求终止');
      }
      if (hookAction == 'status') return task.statusPayload();
      throw ExecutorError(
        '未知 hook_action：$hookAction（可用：status / cancel）',
        code: LocalCodes.invalidArguments,
      );
    }
    if (args['hook'] == true) {
      if (command.isEmpty) {
        throw ExecutorError('command 不能为空', code: LocalCodes.invalidArguments);
      }
      final Map<String, dynamic> started = await _startHook(root, command);
      final _HookTask? task = _hooks[(started['task_id'] ?? '').toString()];
      if (task != null) {
        _trackRun(
          runId,
          _RunningExec(runId: runId, command: command, hook: task),
        );
        unawaited(task.exitCode!.whenComplete(() => _untrackRun(runId)));
      }
      return started;
    }
    if (command.isEmpty) {
      throw ExecutorError(
        'local.exec.command 需要 command',
        code: LocalCodes.invalidArguments,
      );
    }
    final int softTimeout =
        ((args['timeout_seconds'] as num?)?.toInt() ?? 0);
    if (softTimeout > 0) {
      final Map<String, dynamic> started = await _startHook(root, command);
      final String taskId = (started['task_id'] ?? '').toString();
      final _HookTask task = _hooks[taskId]!;
      _trackRun(
        runId,
        _RunningExec(runId: runId, command: command, hook: task),
      );
      try {
        final int code = await task.exitCode!.timeout(
          Duration(seconds: softTimeout),
        );
        final String output = await task.readLog();
        _hooks.remove(taskId);
        _untrackRun(runId);
        return <String, dynamic>{
          'text': <String>[
            '退出码 $code',
            if (output.isNotEmpty) '--- 输出 ---',
            if (output.isNotEmpty) output.trimRight(),
          ].join('\n'),
          'is_error': code != 0,
          'exit_code': code,
        };
      } on TimeoutException {
        // 转后台：这次调用的"可取消句柄"到此结束（后台任务走 task_id 那条口）。
        _untrackRun(runId);
        return <String, dynamic>{
          'text':
              '[terminal] 命令超过软超时 ${softTimeout}s，未终止；已转后台。\ntask_id: $taskId\n日志：${task.logRelative}（用 read 查看，或 hook_action=status + task_id 查询）',
          'is_error': false,
          'task_id': taskId,
          'log_relative': task.logRelative,
          'adopted': true,
        };
      }
    }
    final int timeout = ((args['timeout'] as num?)?.toInt() ?? 0);
    final Process process = await Process.start(
      Shell.executable,
      Shell.argsFor(command),
      workingDirectory: root,
      runInShell: false,
    );
    _trackRun(
      runId,
      _RunningExec(runId: runId, command: command, process: process),
    );
    // 子进程 stdin 立刻关掉：任何"等输入"的命令（Read-Host / pause / git 凭据）
    // 都会立刻拿到 EOF 报错，而不是静默挂到软超时（`date` 这类 cmd 内建命令同理）。
    await process.stdin.close();
    final Future<List<int>> stdout = _collectBytes(process.stdout);
    final Future<List<int>> stderr = _collectBytes(process.stderr);
    int code;
    try {
      if (timeout > 0) {
        code = await process.exitCode.timeout(
          Duration(seconds: timeout),
          onTimeout: () {
            process.kill();
            return -1;
          },
        );
      } else {
        code = await process.exitCode;
      }
    } finally {
      _untrackRun(runId);
    }
    final String out = PlatformTextDecoder.decodeToString(await stdout);
    final String err = PlatformTextDecoder.decodeToString(await stderr);
    final String text = <String>[
      if (out.isNotEmpty) out.trimRight(),
      if (err.isNotEmpty) err.trimRight(),
    ].join('\n');
    return <String, dynamic>{
      'text': text,
      'is_error': code != 0,
      'exit_code': code,
    };
  }

  /// 登记 / 注销"可被 `local.exec.cancel` 取消"的执行（`run_id` 空 = 不登记）。
  void _trackRun(String runId, _RunningExec exec) {
    if (runId.isEmpty) return;
    _runs[runId] = exec;
  }

  void _untrackRun(String runId) {
    if (runId.isEmpty) return;
    _runs.remove(runId);
  }

  /// `local.exec.cancel {run_id}`：按调用句柄终止本机进程树（**不杀远端**）。
  ///
  /// 与 `hook_action=cancel` 的分工：那条按**后台任务 id**，这条按**一次工具调用**
  /// （agent 的工具层只知道后者）。句柄失效（已结束 / 插件重启过）⇒ `cancelled:false`
  /// + 可读原因，不假装杀成功。
  Future<Map<String, dynamic>> _cancelExec(Map<String, dynamic> args) async {
    final String runId = (args['run_id'] ?? '').toString().trim();
    if (runId.isEmpty) {
      throw ExecutorError(
        'local.exec.cancel 需要 run_id',
        code: LocalCodes.invalidArguments,
      );
    }
    final _RunningExec? exec = _runs.remove(runId);
    if (exec == null) {
      return <String, dynamic>{
        'text':
            '句柄失效（$runId）：这次执行已经结束，或本执行器重启过。'
            '它可能仍在系统里跑——请用 terminal 复查进程（tasklist / ps）。',
        'cancelled': false,
      };
    }
    final String note = await exec.kill();
    return <String, dynamic>{
      'text': note,
      'cancelled': true,
      'pid': exec.pid,
      'command': exec.command,
    };
  }

  Future<Map<String, dynamic>> _startHook(
    String root,
    String command,
  ) async {
    final String id =
        'hook_${++_hookSeq}_${DateTime.now().millisecondsSinceEpoch}';
    final String relative = '.self/hooks/$id.log';
    final File logFile = File(p.join(root, relative));
    await logFile.parent.create(recursive: true);
    final IOSink sink = logFile.openWrite();
    final Process process = await Process.start(
      Shell.executable,
      Shell.argsFor(command),
      workingDirectory: root,
      runInShell: false,
    );
    // 与同步路径同口径：后台任务也不该跟用户要输入（否则一直挂到软超时）。
    unawaited(process.stdin.close());
    final _HookTask task = _HookTask(
      id: id,
      command: command,
      process: process,
      logFile: logFile,
      logRelative: relative,
      sink: sink,
      startedAt: DateTime.now(),
    );
    _hooks[id] = task;
    // 两路输出都经 `task.appendLog`：add 抛异常时只留痕、不外抛（见该方法的注释）。
    // 同时在 listen 时就挂上"读完了"的 Completer —— `closeSink` 用它决定何时可以 flush。
    void wire(Stream<List<int>> stream) {
      final Completer<void> done = Completer<void>();
      final StreamSubscription<List<int>> sub = stream.listen(
        task.appendLog,
        onError: (Object _) {},
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
      );
      task.subscriptions.add(sub);
      task.drained.add(done.future);
    }

    wire(process.stdout);
    wire(process.stderr);
    task.exitCode = process.exitCode.then((int code) async {
      task.running = false;
      task.code = code;
      await task.closeSink();
      return code;
    });
    return <String, dynamic>{
      'text':
          '[terminal hook] 已在后台启动。\ntask_id: $id\n日志：$relative（用 read 查看，或 hook_action=status + task_id 查询）',
      'is_error': false,
      'running': true,
      'task_id': id,
      'log_relative': relative,
    };
  }

}

/// 一次可由 `local.exec.cancel` 取消的本机执行（同步进程 / 软超时 hook 任务）。
///
/// 两条路径的进程都由本插件持有：同步路径是 `Process.start` 的返回值，软超时路径
/// 包在 [_HookTask] 里。取消一律**先尽力杀进程树**（Windows `taskkill /T /F`，
/// 其它平台 `SIGTERM`），再如实回报一句可读说明——不假装"已经停了"。
class _RunningExec {
  _RunningExec({
    required this.runId,
    required this.command,
    this.process,
    this.hook,
  });

  /// 调用方（agent 工具层）给的句柄（= 工具运行登记表的 `handle`）。
  final String runId;

  /// 命令原文（回报里带上，便于人核对杀的是哪条）。
  final String command;

  /// 同步执行路径的进程（与 [hook] 二选一）。
  final Process? process;

  /// 软超时 / 后台 hook 路径的任务（与 [process] 二选一）。
  final _HookTask? hook;

  int get pid => process?.pid ?? hook!.process.pid;

  bool get running => process != null || (hook?.running ?? false);

  /// 终止进程树并回一句可读说明（成功与失败都如实）。
  Future<String> kill() async {
    final Process? direct = process;
    if (direct != null) {
      if (Platform.isWindows) {
        try {
          final ProcessResult result = await Process.run('taskkill', <String>[
            '/PID',
            direct.pid.toString(),
            '/T',
            '/F',
          ]);
          final String out =
              '${result.stdout}${result.stderr}'.trim();
          return '已终止本机进程树（pid=${direct.pid}，taskkill exit=${result.exitCode}）'
              '${out.isEmpty ? '' : '：$out'}';
        } catch (error) {
          return '终止本机进程树失败（pid=${direct.pid}）：$error';
        }
      }
      final bool ok = direct.kill(ProcessSignal.sigterm);
      return ok
          ? '已向本机进程发送 SIGTERM（pid=${direct.pid}）'
          : '向本机进程发送 SIGTERM 失败（pid=${direct.pid}，可能已退出）';
    }
    final _HookTask? task = hook;
    if (task == null) return '没有可终止的进程句柄（命令可能仍在跑）';
    if (!task.running) {
      return '该任务已结束（exit_code=${task.code?.toString() ?? '未知'}），无需终止';
    }
    try {
      await task.cancel();
      return '已请求终止本机后台任务（task_id=${task.id}，pid=${task.process.pid}）';
    } catch (error) {
      return '终止本机后台任务失败（task_id=${task.id}）：$error';
    }
  }
}

class _HookTask {
  _HookTask({
    required this.id,
    required this.command,
    required this.process,
    required this.logFile,
    required this.logRelative,
    required this.sink,
    required this.startedAt,
  });

  final String id;
  final String command;
  final Process process;
  final File logFile;
  final String logRelative;
  final IOSink sink;
  final DateTime startedAt;

  /// 两路输出（stdout / stderr）的订阅：`closeSink` 靠它们判断"数据是否真的读完"。
  final List<StreamSubscription<List<int>>> subscriptions =
      <StreamSubscription<List<int>>>[];

  /// 两路输出"读完了"的信号，**在 `listen` 时挂上**。
  ///
  /// 不能事后用 `subscription.asFuture()`：订阅已经 onDone 之后它永远不完成
  /// （实测 3s 硬超时挂住，把软超时路径整条打成"转后台"）。
  final List<Future<void>> drained = <Future<void>>[];
  bool running = true;
  int? code;
  Future<int>? exitCode;
  bool _sinkDropLogged = false;

  /// 把一路输出安全地追加进日志 sink —— **绝不外抛**。
  ///
  /// `IOSink.flush()` 会把 sink 标成 `_isBound = true`，直到挂起数据全部 dispatch 完
  /// 才复位（SDK `io_sink.dart:191`）；这期间任何 `add` 都抛
  /// `Bad state: StreamSink is bound to a stream`。该异常发生在**订阅回调里**，
  /// `closeSink` 的 try/catch 抓不到 ⇒ 未捕获异步异常 ⇒ 整个插件进程直接退出
  /// （现场 4 次崩溃栈同形，见 known-issues #71：并行跑测试/构建的 agent 一起失去
  /// 文件与终端工具）。日志少写一段是小事，执行器死掉是大事。
  void appendLog(List<int> bytes) {
    try {
      sink.add(bytes);
    } catch (error) {
      if (!_sinkDropLogged) {
        _sinkDropLogged = true;
        stderr.writeln(
          '[local_executor] 后台任务 $id 日志写入跳过（sink 正在收尾）：$error',
        );
      }
    }
  }

  Future<void> closeSink() async {
    // 先等两路输出真正读完，再 flush/close。
    //
    // 实测 `process.exitCode` 通常在 stdout/stderr 关闭之后完成，但这条保证不写在
    // API 契约里，而 flush 的 bound 窗口正是崩溃的来源——所以收尾一律以"订阅已 onDone"
    // 为准。上限 10s 兜底"子进程已退、管道仍被孙进程持有"：等不到就跳过 flush 直接
    // close（flush 在 bound/closed 下会抛，close 的异常已在 catch 内）。
    bool drainedOk = true;
    if (drained.isNotEmpty) {
      try {
        await Future.wait<void>(drained).timeout(
          const Duration(seconds: 10),
        );
      } catch (_) {
        drainedOk = false;
      }
    }
    try {
      if (drainedOk) await sink.flush();
      await sink.close();
    } catch (_) {}
  }

  Future<String> readLog() async {
    try {
      return PlatformTextDecoder.decodeToString(await logFile.readAsBytes());
    } catch (_) {
      return '';
    }
  }

  Future<void> cancel() async {
    if (!running) return;
    if (Platform.isWindows) {
      await Process.run('taskkill', <String>[
        '/PID',
        process.pid.toString(),
        '/T',
        '/F',
      ]);
    } else {
      process.kill(ProcessSignal.sigterm);
    }
  }

  Future<Map<String, dynamic>> statusPayload({String prefix = ''}) async {
    String tail = '';
    try {
      if (logFile.existsSync()) {
        final String all = await readLog();
        tail = all.length > 4000 ? all.substring(all.length - 4000) : all;
      }
    } catch (_) {}
    final String state = running
        ? '运行中'
        : '已结束（exit_code=${code?.toString() ?? '未知'}）';
    return <String, dynamic>{
      'text': <String>[
        if (prefix.isNotEmpty) prefix,
        'task_id: $id',
        '状态：$state',
        '命令：$command',
        '日志：$logRelative',
        if (tail.isNotEmpty) '--- 日志尾部 ---',
        if (tail.isNotEmpty) tail.trimRight(),
      ].join('\n'),
      'is_error': false,
      'running': running,
      if (code != null) 'exit_code': code,
    };
  }
}

/// 收齐一条命令输出流（**不能**直接 `utf8.decoder`：Windows 上 cmd 的报错/内建命令
/// 输出是系统代码页字节，严格 UTF-8 解码会抛异常，整段输出就丢了）。
///
/// 解码交给 [PlatformTextDecoder]（严格 UTF-8 → 系统 ANSI 代码页 → latin1 兜底），
/// 与桌面仓本机执行层同一条链——插件不再自带第二份解码实现。
Future<List<int>> _collectBytes(Stream<List<int>> stream) =>
    stream.fold<List<int>>(<int>[], (List<int> acc, List<int> chunk) {
      acc.addAll(chunk);
      return acc;
    });
