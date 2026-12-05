import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:tree_files/tree_files.dart';

/// git 状态着色链路：porcelain 解析（纯函数）+ 本机执行器（真 git）。
///
/// 解析规则与桌面仓 `packages/tree_local_exec/lib/src/git_output.dart` 同口径；
/// 这里钉的是**面板契约**（单字母 + 无尾斜杠 + 重命名取新名 + 认不出就跳过）。
void main() {
  group('reduceStatus：两位 porcelain 码 → 面板单字母', () {
    test('未跟踪 / 被忽略 / 冲突', () {
      expect(GitStatusParser.reduceStatus('?', '?'), 'U');
      expect(GitStatusParser.reduceStatus('!', '!'), 'I');
      expect(GitStatusParser.reduceStatus('U', 'U'), 'U');
      expect(GitStatusParser.reduceStatus('U', 'D'), 'U');
    });

    test('取更显眼的那个：M > A > D，R/C 同归 R，T 按 M', () {
      expect(GitStatusParser.reduceStatus(' ', 'M'), 'M');
      expect(GitStatusParser.reduceStatus('A', 'M'), 'M', reason: 'AM = 暂存后又被改');
      expect(GitStatusParser.reduceStatus('A', ' '), 'A');
      expect(GitStatusParser.reduceStatus('A', 'D'), 'A');
      expect(GitStatusParser.reduceStatus(' ', 'D'), 'D');
      expect(GitStatusParser.reduceStatus('R', ' '), 'R');
      expect(GitStatusParser.reduceStatus('C', ' '), 'R');
      expect(GitStatusParser.reduceStatus('T', ' '), 'M');
    });

    test('认不出的组合返回 null（宁可不上色，也不猜）', () {
      expect(GitStatusParser.reduceStatus('Z', 'Z'), isNull);
      expect(GitStatusParser.reduceStatus(' ', ' '), isNull);
    });
  });

  group('parseStatus：-z 输出解析', () {
    test('M / U / A / D 四条与路径原样', () {
      const String stdout =
          ' M a.txt\u0000?? new.txt\u0000A  b.txt\u0000 D c.txt\u0000';
      final ({List<GitStatusEntry> entries, bool truncated}) parsed =
          GitStatusParser.parseStatus(stdout);
      expect(
        <String, String>{for (final GitStatusEntry e in parsed.entries) e.path: e.status},
        <String, String>{
          'a.txt': 'M',
          'new.txt': 'U',
          'b.txt': 'A',
          'c.txt': 'D',
        },
      );
      expect(parsed.truncated, isFalse);
    });

    test('重命名：紧跟的那条是旧路径，不能当成独立条目', () {
      const String stdout = 'R  dir/new name.dart\u0000dir/old name.dart\u0000';
      final ({List<GitStatusEntry> entries, bool truncated}) parsed =
          GitStatusParser.parseStatus(stdout);
      expect(parsed.entries, hasLength(1));
      expect(parsed.entries.single.path, 'dir/new name.dart');
      expect(parsed.entries.single.status, 'R');
    });

    test('未跟踪目录的尾斜杠被剥掉', () {
      final ({List<GitStatusEntry> entries, bool truncated}) parsed =
          GitStatusParser.parseStatus('?? build/\u0000');
      expect(parsed.entries.single.path, 'build');
      expect(parsed.entries.single.status, 'U');
    });

    test('被忽略（--ignored）→ I', () {
      final ({List<GitStatusEntry> entries, bool truncated}) parsed =
          GitStatusParser.parseStatus('!! .dart_tool/\u0000');
      expect(parsed.entries.single.status, 'I');
      expect(parsed.entries.single.path, '.dart_tool');
    });

    test('认不出的记录跳过、空输入不抛', () {
      final ({List<GitStatusEntry> entries, bool truncated}) parsed =
          GitStatusParser.parseStatus('ZZ x.txt\u0000garbage\u0000');
      expect(parsed.entries, isEmpty);
      expect(GitStatusParser.parseStatus('').entries, isEmpty);
    });

    test('条目触顶 → truncated', () {
      final String banner = List<String>.generate(
        5,
        (int i) => ' M f$i.txt\u0000',
      ).join();
      final ({List<GitStatusEntry> entries, bool truncated}) parsed =
          GitStatusParser.parseStatus(banner, maxEntries: 3);
      expect(parsed.entries, hasLength(3));
      expect(parsed.truncated, isTrue);
    });

    test('toJson 形状与面板契约一致', () {
      final GitStatusOutcome outcome = GitStatusOutcome(
        isRepo: true,
        entries: const <GitStatusEntry>[
          GitStatusEntry(path: 'src/a.dart', status: 'M'),
        ],
        truncated: true,
      );
      expect(outcome.toJson(), <String, dynamic>{
        'is_repo': true,
        'entries': <Map<String, dynamic>>[
          <String, dynamic>{'path': 'src/a.dart', 'status': 'M'},
        ],
        'truncated': true,
      });
      expect(const GitStatusOutcome.notRepo().toJson(), <String, dynamic>{
        'is_repo': false,
        'entries': <Map<String, dynamic>>[],
        'truncated': false,
      });
    });
  });

  group('LocalGitStatus：真 git 仓库', () {
    late Directory temp;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('files_git_');
    });

    tearDown(() {
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      } catch (_) {}
    });

    bool git(List<String> args) =>
        Process.runSync('git', <String>['-C', temp.path, ...args]).exitCode == 0;

    test('非仓库：is_repo=false，不抛异常', () async {
      final GitStatusOutcome outcome = await LocalGitStatus(temp.path).read();
      expect(outcome.isRepo, isFalse);
      expect(outcome.entries, isEmpty);
    });

    test('根不存在：is_repo=false，不抛异常', () async {
      final GitStatusOutcome outcome = await LocalGitStatus(
        p.join(temp.path, 'missing'),
      ).read();
      expect(outcome.isRepo, isFalse);
    });

    test('真仓库：跟踪文件改动 → M，新增未跟踪 → U', () async {
      expect(git(<String>['init']), isTrue, reason: '本机应当有 git');
      git(<String>['config', 'user.email', 'test@example.com']);
      git(<String>['config', 'user.name', 'test']);
      File(p.join(temp.path, 'tracked.txt')).writeAsStringSync('v1');
      git(<String>['add', '.']);
      git(<String>['commit', '-m', 'init']);
      // 改动跟踪文件 + 放一个未跟踪文件
      File(p.join(temp.path, 'tracked.txt')).writeAsStringSync('v2');
      File(p.join(temp.path, 'fresh.txt')).writeAsStringSync('new');

      final GitStatusOutcome outcome = await LocalGitStatus(temp.path).read();
      expect(outcome.isRepo, isTrue);
      final Map<String, String> byPath = <String, String>{
        for (final GitStatusEntry entry in outcome.entries)
          entry.path: entry.status,
      };
      expect(byPath['tracked.txt'], 'M');
      expect(byPath['fresh.txt'], 'U');
    });
  });
}
