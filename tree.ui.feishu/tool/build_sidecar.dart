// 把 `sidecar/` 里的 Go 源码编译成 `feishu_sidecar.exe`，落到 Flutter 发行目录。
//
// `tool/package_ui_plugin.dart` 在收集产物前会调用本脚本（约定路径
// `<ui-dir>/tool/build_sidecar.dart`），所以 sidecar 会随 UI 插件包一起分发。
//
// Go 可执行文件解析顺序：
//   1. 环境变量 `TREE_GO`（绝对路径）；
//   2. PATH 里的 `go`；
//   3. 常见安装位置（Windows：Program Files / D:\app\go）。
import 'dart:io';

import 'package:path/path.dart' as p;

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
  final ProcessResult result = Process.runSync(
    go,
    <String>[
      'build',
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
