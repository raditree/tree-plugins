import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_default/ui/services/file_open_request.dart';

/// 「Markdown 里的路径点击 → 右栏打开文件」的路径归一与请求语义。
void main() {
  setUp(() {
    FileOpenRequest.instance.updateScope(workspaceId: '', workspaceRoot: '');
  });

  test('没有工作区作用域时不接受请求', () {
    expect(FileOpenRequest.instance.open('docs/a.md'), isFalse);
    expect(FileOpenRequest.instance.path, isEmpty);
  });

  test('相对路径：反斜杠归一、行号后缀剔除', () {
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws',
      workspaceRoot: r'E:\work\tree',
    );
    expect(
      FileOpenRequest.instance.resolve(r'lib\ui\widgets\a.dart:12'),
      'lib/ui/widgets/a.dart',
    );
    expect(
      FileOpenRequest.instance.resolve('docs/README.md:12:5'),
      'docs/README.md',
    );
  });

  test('外层反引号 / 引号会被剥掉', () {
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws',
      workspaceRoot: r'E:\work\tree',
    );
    expect(FileOpenRequest.instance.resolve('`docs/a.md`'), 'docs/a.md');
    expect(FileOpenRequest.instance.resolve('"docs/a.md"'), 'docs/a.md');
    expect(FileOpenRequest.instance.resolve('<docs/a.md>'), 'docs/a.md');
  });

  test('相对链接按基准目录折叠 . 与 ..；越出根返回 null', () {
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws',
      workspaceRoot: r'E:\work\tree',
    );
    expect(
      FileOpenRequest.instance.resolve('../work-log.md', baseDir: 'docs/pluginization'),
      'docs/work-log.md',
    );
    expect(
      FileOpenRequest.instance.resolve('./a.md', baseDir: 'docs'),
      'docs/a.md',
    );
    expect(
      FileOpenRequest.instance.resolve('../../a.md', baseDir: 'docs'),
      isNull,
    );
  });

  test('工作区内的绝对路径转成相对路径（大小写不敏感）；根外拒绝', () {
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws',
      workspaceRoot: r'E:\work\tree',
    );
    expect(
      FileOpenRequest.instance.resolve(r'E:\work\tree\docs\a.md'),
      'docs/a.md',
    );
    expect(
      FileOpenRequest.instance.resolve('e:/WORK/TREE/docs/a.md'),
      'docs/a.md',
    );
    expect(
      FileOpenRequest.instance.resolve(r'E:\other\docs\a.md'),
      isNull,
    );
  });

  test('目录 / 空路径不接受', () {
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws',
      workspaceRoot: r'E:\work\tree',
    );
    expect(FileOpenRequest.instance.resolve('docs/'), isNull);
    expect(FileOpenRequest.instance.resolve('   '), isNull);
  });

  test('open 成功后写路径并递增序号；同一序号只被认领一次', () {
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws',
      workspaceRoot: r'E:\work\tree',
    );
    final int before = FileOpenRequest.instance.revision;
    expect(FileOpenRequest.instance.open('docs/a.md'), isTrue);
    expect(FileOpenRequest.instance.path, 'docs/a.md');
    expect(FileOpenRequest.instance.revision, before + 1);
    expect(
      FileOpenRequest.instance.claim(FileOpenRequest.instance.revision),
      isTrue,
    );
    expect(
      FileOpenRequest.instance.claim(FileOpenRequest.instance.revision),
      isFalse,
      reason: '同一条请求不能被重复打开',
    );
  });
}
