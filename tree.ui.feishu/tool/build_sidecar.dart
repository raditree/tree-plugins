// 把 `sidecar/` 里的 Go 源码编译成 `feishu_sidecar.exe`，落到 Flutter 发行目录。
//
// `tool/package_ui_plugin.dart` 在收集产物前会调用本脚本（约定路径
// `<ui-dir>/tool/build_sidecar.dart`），所以 sidecar 会随 UI 插件包一起分发。
//
// **必须用本脚本构建**（不要直接 `go build`）：官方 SDK 的 ws 客户端会丢弃
// `type=card` 的下行帧（卡片回调收不到），我们靠 `sidecar/sdkpatch/` 里的补丁
// 副本 + `go build -overlay` 覆盖模块缓存中的那一份。sidecar 源码里引用了补丁
// 导出的哨兵常量，所以没走 overlay 的构建会直接编译失败，而不是静默产出一个
// 「卡片点不动」的二进制。
//
// Go 可执行文件解析顺序：
//   1. 环境变量 `TREE_GO`（绝对路径）；
//   2. PATH 里的 `go`；
//   3. 常见安装位置（Windows：Program Files / D:\app\go）。
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 打了补丁的 SDK 包（overlay 的源）
const String _sdkPatchFile = 'client_message.go.txt';

/// 补丁作用的 SDK 模块与文件（相对模块根）
const String _sdkModule = 'github.com/larksuite/oapi-sdk-go/v3';
const String _sdkTargetFile = 'ws/client_message.go';

void main(List<String> args) {
  final Directory pluginDir = Directory.current;
  final Directory sidecarDir = Directory(p.join(pluginDir.path, 'sidecar'));
  if (!File(p.join(sidecarDir.path, 'go.mod')).existsSync()) {
    stderr.writeln('找不到 sidecar/go.mod（请在插件根目录运行本脚本）');
    exit(2);
  }
  String? out;
  for (int i = 0; i < args.length; i++) {
    if (args[i] == '--out' && i + 1 < args.length) out = args[i + 1];
  }
  out ??= p.join(
    pluginDir.path,
    'build',
    'windows',
    'x64',
    'runner',
    'Release',
    'feishu_sidecar.exe',
  );
  final String? go = _resolveGo();
  if (go == null) {
    stderr.writeln(
      '找不到 Go 工具链。安装 Go 后确保 `go` 在 PATH，或设置 TREE_GO 指向 go.exe。',
    );
    exit(3);
  }
  Directory(p.dirname(out)).createSync(recursive: true);
  stdout.writeln('== 编译 sidecar ==');
  stdout.writeln('   go：$go');
  _preparePatchedVendor(go, pluginDir, sidecarDir);
  stdout.writeln(
    '   SDK 补丁：sidecar/sdkpatch/$_sdkPatchFile → vendor/$_sdkModule/$_sdkTargetFile',
  );
  final ProcessResult result = Process.runSync(
    go,
    <String>[
      'build',
      '-mod=vendor',
      '-trimpath',
      '-ldflags',
      '-s -w',
      '-o',
      out,
      '.',
    ],
    workingDirectory: sidecarDir.path,
  );
  stdout.write(result.stdout);
  stderr.write(result.stderr);
  if (result.exitCode != 0) {
    stderr.writeln('sidecar 编译失败（exit=${result.exitCode}）');
    exit(result.exitCode);
  }
  final File binary = File(out);
  if (!binary.existsSync()) {
    stderr.writeln('编译成功但没有产物：$out');
    exit(4);
  }
  stdout.writeln(
    '   产物：$out（${(binary.lengthSync() / 1024 / 1024).toStringAsFixed(1)} MB）',
  );
}

/// 准备「打过补丁的 vendor 目录」，供 `go build -mod=vendor` 使用。
///
/// 为什么不是 `go build -overlay`：Go 明确禁止 overlay 替换 GOMODCACHE 下的文件
/// （`Files beneath GOMODCACHE must not be replaced`），所以只能把依赖 vendor 到
/// 插件目录里再动它。
///
/// 每次构建都重新 `go mod vendor`（用本地模块缓存，不需要联网），再把补丁副本覆盖
/// 到 `vendor/.../ws/client_message.go` —— 这样 `vendor/` 可以整个 gitignore，仓库
/// 里只保留一份可读的补丁（`sidecar/sdkpatch/`），也不会出现「改了 vendor 但下次
/// vendor 被冲掉」的隐形状态。
///
/// 找不到补丁 / vendor 目标文件一律直接失败：静默产出「卡片点不动」的 sidecar 会在
/// 用户手里表现成谜之 bug，远不如构建期就炸。
void _preparePatchedVendor(String go, Directory pluginDir, Directory sidecarDir) {
  final File patch = File(
    p.join(pluginDir.path, 'sidecar', 'sdkpatch', _sdkPatchFile),
  );
  if (!patch.existsSync()) {
    stderr.writeln('找不到 SDK 补丁文件：${patch.path}');
    exit(5);
  }
  final ProcessResult vendored = Process.runSync(
    go,
    <String>['mod', 'vendor'],
    workingDirectory: sidecarDir.path,
  );
  if (vendored.exitCode != 0) {
    stderr.writeln('go mod vendor 失败（exit=${vendored.exitCode}）');
    stderr.write(vendored.stderr);
    exit(6);
  }
  final File target = File(
    p.joinAll(<String>[
      sidecarDir.path,
      'vendor',
      ..._sdkModule.split('/'),
      ..._sdkTargetFile.split('/'),
    ]),
  );
  if (!target.existsSync()) {
    stderr.writeln(
      'vendor 里找不到要打补丁的文件：${target.path}\n'
      '  升级 oapi-sdk-go 后需要按新版本重新对一遍补丁（sidecar/sdkpatch/）。',
    );
    exit(7);
  }
  try {
    // `go mod vendor` 复制出来的文件常常继承模块缓存的只读位（Windows 上写不进去）。
    if (Platform.isWindows) {
      Process.runSync('attrib', <String>['-R', target.path], runInShell: true);
    }
    target.writeAsStringSync(patch.readAsStringSync());
  } catch (error) {
    stderr.writeln('写入 SDK 补丁失败：${target.path}\n  $error');
    exit(8);
  }
}

String? _resolveGo() {
  final String fromEnv = (Platform.environment['TREE_GO'] ?? '').trim();
  if (fromEnv.isNotEmpty && File(fromEnv).existsSync()) return fromEnv;
  final ProcessResult probe = Process.runSync(
    Platform.isWindows ? 'where.exe' : 'which',
    <String>['go'],
  );
  if (probe.exitCode == 0) {
    final String first = (probe.stdout as String)
        .split(RegExp(r'\r?\n'))
        .map((String line) => line.trim())
        .firstWhere((String line) => line.isNotEmpty, orElse: () => '');
    if (first.isNotEmpty) return first;
  }
  if (Platform.isWindows) {
    for (final String candidate in <String>[
      r'C:\Program Files\Go\bin\go.exe',
      r'D:\app\go\bin\go.exe',
      r'C:\Go\bin\go.exe',
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }
  }
  return null;
}
