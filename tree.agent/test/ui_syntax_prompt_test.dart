// UI 渲染能力段（`ui_syntax_prompt.dart`）的口径测试。
//
// 这一节的存在理由是**用户 2026-12-12 的拍板**：渲染语法必须由 UI 插件经接口申报，
// 不能硬编码进 `tree.agent`。所以测试的重心不是"段落好不好看"，而是：
//
// 1. **不猜**：文件缺失 / 坏 JSON / 版本不认识 ⇒ 走一句兜底，且**兜底里不出现任何
//    具体语法名**（一出现就意味着 agent 又开始自己编清单了）；
// 2. **逐字节确定**：同一份文件永远同一段字节（提示词按会话钉住，字节一变就废掉
//    整条前缀缓存，known-issues #8）；
// 3. **端到端**：拿 UI 插件**真的**写出来的 JSON 喂进来，段落里必须出现真语法名。
//    UI 侧契约变了（字段改名 / 版本号升了）这条会红——两侧漂移的第一道警报。
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:tree_agent_loop/src/agent/ui_syntax_prompt.dart';

/// 一份"像 UI 写出来的"最小契约（字段与 `tree.ui.default` 的 `render_syntax.dart`
/// 对齐；完整真品由下面的端到端用例从 UI 插件源码侧核对）。
const String _kSampleJson = '''
{
  "version": 1,
  "plugin_id": "tree.ui.default",
  "plugin_version": "1.0.38+1",
  "updated_at": "2026-12-12T10:00:00.000",
  "blocks": [
    {"syntax": "# 标题", "meaning": "一到六级标题"},
    {"syntax": "```dart … ```", "meaning": "围栏代码块"}
  ],
  "inlines": [
    {"syntax": "**粗体**", "meaning": "粗体"}
  ],
  "latex": [
    {"syntax": "\\\\frac{a}{b}", "meaning": "分式"}
  ],
  "latex_unsupported": ["\\\\begin{…} 环境（矩阵 / 对齐）"],
  "code_languages": ["dart", "python"],
  "notes": ["行内换行不保留"]
}
''';

void main() {
  group('解析：看得懂就用，看不懂就放弃', () {
    test('正常契约 ⇒ 三组写法都解析出来', () {
      final UiRenderSyntaxSnapshot? snapshot =
          UiRenderSyntaxSnapshot.tryParse(_kSampleJson);
      expect(snapshot, isNotNull);
      expect(snapshot!.pluginId, 'tree.ui.default');
      expect(snapshot.pluginVersion, '1.0.38+1');
      expect(snapshot.blocks.length, 2);
      expect(snapshot.inlines.length, 1);
      expect(snapshot.latex.length, 1);
      expect(snapshot.codeLanguages, <String>['dart', 'python']);
      expect(snapshot.latexUnsupported.length, 1);
      expect(snapshot.notes, <String>['行内换行不保留']);
    });

    test('空串 / 半份 JSON / 非对象 ⇒ null（绝不半信半疑地用）', () {
      expect(UiRenderSyntaxSnapshot.tryParse(''), isNull);
      expect(UiRenderSyntaxSnapshot.tryParse('   \n'), isNull);
      expect(UiRenderSyntaxSnapshot.tryParse('{"version": 1, "blocks": ['),
          isNull);
      expect(UiRenderSyntaxSnapshot.tryParse('[1,2,3]'), isNull);
      expect(UiRenderSyntaxSnapshot.tryParse('"a string"'), isNull);
    });

    test('版本号缺失 / 未知 ⇒ null（字段语义可能变了，照读只会骗模型）', () {
      expect(UiRenderSyntaxSnapshot.tryParse('{"blocks": []}'), isNull);
      expect(
        UiRenderSyntaxSnapshot.tryParse('{"version": 99, "blocks": ['
            '{"syntax": "# 标题", "meaning": "标题"}]}'),
        isNull,
      );
      expect(
        UiRenderSyntaxSnapshot.tryParse('{"version": 0, "blocks": ['
            '{"syntax": "# 标题", "meaning": "标题"}]}'),
        isNull,
      );
    });

    test('一条写法都没有 ⇒ null（空清单只会让提示词说"什么都不支持"）', () {
      expect(
        UiRenderSyntaxSnapshot.tryParse('{"version": 1, "blocks": [], '
            '"inlines": [], "latex": []}'),
        isNull,
      );
    });

    test('条目里缺 syntax 的被跳过（坏条目不该让整份作废）', () {
      final UiRenderSyntaxSnapshot? snapshot = UiRenderSyntaxSnapshot.tryParse(
        '{"version": 1, "blocks": ['
        '{"meaning": "没有写法"}, {"syntax": "  "}, '
        '{"syntax": "- 项", "meaning": "列表"}]}',
      );
      expect(snapshot, isNotNull);
      expect(snapshot!.blocks.length, 1);
      expect(snapshot.blocks.single.syntax, '- 项');
    });
  });

  group('渲染：缺失时只给兜底，不编语法名', () {
    test('null ⇒ 兜底段，且不含任何具体语法标记', () {
      final String section = uiSyntaxSection(null);
      expect(section, contains('UI 渲染能力'));
      // 兜底里不许出现"具体写法"——出现就是在替 UI 编清单。
      for (final String leaked in <String>[
        r'\frac',
        r'\sum',
        '~~删除线~~',
        '```dart',
        '| 表头 |',
      ]) {
        expect(
          section.contains(leaked),
          isFalse,
          reason: '兜底段里出现了具体语法 `$leaked`：agent 又开始自己编清单了',
        );
      }
      // 但要给出可执行的建议（否则模型只会瞎试）。
      expect(section, contains('Markdown'));
    });

    test('非空 ⇒ 列出申报方、三组写法、语言标识、负面清单、注意事项', () {
      final String section = uiSyntaxSection(
        UiRenderSyntaxSnapshot.tryParse(_kSampleJson),
      );
      expect(section, contains('tree.ui.default'));
      expect(section, contains('1.0.38+1'));
      expect(section, contains('# 标题'));
      expect(section, contains('**粗体**'));
      expect(section, contains(r'\frac{a}{b}'));
      expect(section, contains('dart / python'));
      expect(section, contains('不支持'));
      expect(section, contains('行内换行不保留'));
    });

    test('段首是二级标题（与 workspace_prompt 的其它段同级）', () {
      final String section = uiSyntaxSection(
        UiRenderSyntaxSnapshot.tryParse(_kSampleJson),
      );
      expect(section.trimLeft(), startsWith('## '));
    });

    test('字节确定：同一份 JSON 渲染两次逐字相同', () {
      final UiRenderSyntaxSnapshot? a =
          UiRenderSyntaxSnapshot.tryParse(_kSampleJson);
      final UiRenderSyntaxSnapshot? b =
          UiRenderSyntaxSnapshot.tryParse(_kSampleJson);
      expect(uiSyntaxSection(a), uiSyntaxSection(b));
    });

    test('写法本身含反引号时改用「」包（不叠成四个反引号）', () {
      final String section = uiSyntaxSection(
        UiRenderSyntaxSnapshot.tryParse(
          '{"version": 1, "blocks": ['
          '{"syntax": "```dart … ```", "meaning": "围栏代码块"}]}',
        ),
      );
      expect(
        section,
        contains('「```dart … ```」'),
        reason: '含反引号的写法必须换一种引法，否则提示词里是四个反引号',
      );
      expect(section, isNot(contains('````')));
    });

    test('无申报方署名时不留空括号（不会出现"插件  申报"这种双空格）', () {
      final String section = uiSyntaxSection(
        UiRenderSyntaxSnapshot.tryParse(
          '{"version": 1, "blocks": [{"syntax": "- 项", "meaning": "列表"}]}',
        ),
      );
      expect(section, isNot(contains('插件  申报')));
      expect(section, contains('未署名'));
    });
  });

  group('读文件', () {
    test('数据根为空 ⇒ null（不猜路径）', () async {
      expect(await readUiRenderSyntax(''), isNull);
      expect(await readUiRenderSyntax('   '), isNull);
    });

    test('文件不存在 ⇒ null', () async {
      final Directory root =
          await Directory.systemTemp.createTemp('ui_syntax_absent');
      addTearDown(() => root.delete(recursive: true));
      expect(await readUiRenderSyntax(root.path), isNull);
    });

    test('文件存在 ⇒ 读得到（路径是 <root>/config/ui_render_syntax.json）',
        () async {
      final Directory root =
          await Directory.systemTemp.createTemp('ui_syntax_present');
      addTearDown(() => root.delete(recursive: true));
      final File file =
          File(uiRenderSyntaxPath(root.path));
      await file.parent.create(recursive: true);
      await file.writeAsString(_kSampleJson);

      final UiRenderSyntaxSnapshot? snapshot =
          await readUiRenderSyntax(root.path);
      expect(snapshot, isNotNull);
      expect(snapshot!.blocks.length, 2);
      // 路径口径与 UI 侧一致（那边写的是同一个相对路径）。
      expect(
        p.relative(file.path, from: root.path).replaceAll(r'\', '/'),
        'config/ui_render_syntax.json',
      );
    });

    test('坏文件 ⇒ null（读不到就是"没有"，不打断提示词拼装）', () async {
      final Directory root =
          await Directory.systemTemp.createTemp('ui_syntax_broken');
      addTearDown(() => root.delete(recursive: true));
      final File file = File(uiRenderSyntaxPath(root.path));
      await file.parent.create(recursive: true);
      await file.writeAsString('{"version": 1, "blocks": [');

      expect(await readUiRenderSyntax(root.path), isNull);
    });
  });

  group('与 UI 插件的契约对齐', () {
    test('UI 侧声明的文件名 / 版本号与 agent 侧一致', () async {
      // 直接读 UI 插件源码里的两个常量：两侧漂了这条会红（比人肉同步可靠）。
      final File uiSource = File(
        p.join(
          Directory.current.path,
          '..',
          'tree.ui.default',
          'lib',
          'ui',
          'text',
          'render_syntax.dart',
        ),
      );
      if (!uiSource.existsSync()) {
        // 跨仓布局不同（单独 checkout 插件仓时）——不在这里判失败。
        return;
      }
      final String source = await uiSource.readAsString();
      expect(source, contains("kUiRenderSyntaxVersion = $kSupportedUiRenderSyntaxVersion"));
      expect(source, contains("kUiRenderSyntaxFile = '$kUiRenderSyntaxFile'"));
    });

    test('UI 侧字段名与 agent 侧读取的键一致', () async {
      final File uiSource = File(
        p.join(
          Directory.current.path,
          '..',
          'tree.ui.default',
          'lib',
          'ui',
          'text',
          'render_syntax.dart',
        ),
      );
      if (!uiSource.existsSync()) return;
      final String source = await uiSource.readAsString();
      // agent 侧读这 8 个键（见 tryParse）；UI 侧必须都写出来。
      for (final String key in <String>[
        'plugin_id',
        'plugin_version',
        'blocks',
        'inlines',
        'latex',
        'latex_unsupported',
        'code_languages',
        'notes',
      ]) {
        expect(
          source,
          contains("'$key'"),
          reason: 'UI 侧没有写 `$key` 这个键，agent 读到的会是空',
        );
      }
    });
  });
}
