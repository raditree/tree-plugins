// **内置工具归 agent 配置 → 工具配置 tab**（用户 2026-12-13 拍板）。
//
// **为什么要有这一组**：`BuiltinToolsPicker` 早就有、也有自己的勾选测试，但在一段时间里
// **没有任何地方引用它**——界面上一片空白，用户无从下手，而所有测试都是绿的。
// 这是"组件测试全绿、功能全无"的典型形态，靠跑 widget test 抓不到，只能钉**接线**
// 这个事实本身。所以这里读源码断言接线点存在。
//
// 同时钉三态语义：`null`（没配过，不下发键）/ `[]`（显式全关，下发空表）/ 非空。
// 混了会让"我没动它"变成"我关了它"。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 相对仓库根定位一个源文件（测试工作目录是插件根）。
String _read(String relative) {
  final File file = File(relative);
  if (!file.existsSync()) {
    fail('找不到文件：$relative（工作目录：${Directory.current.path}）');
  }
  return file.readAsStringSync();
}

void main() {
  group('接线：内置工具必须在 agent 配置页的工具 tab 里', () {
    test('model_info_panel 引用了 BuiltinToolsPicker（不是只定义了组件）', () {
      final String source = _read('lib/ui/widgets/model_info_panel.dart');
      expect(source, contains('BuiltinToolsPicker('),
          reason: '组件存在但没人引用 = 界面上一片空白、测试全绿，这种坑只能钉接线');
      expect(source, contains('agent-config-builtin-tools'),
          reason: '要能被测试与用户找到（稳定 key）');
    });

    test('内置工具挂在「工具配置」分支里，不是模型详情卡', () {
      final String source = _read('lib/ui/widgets/model_info_panel.dart');
      // _buildToolsBody 是工具 tab 的入口；内置工具那段必须在它之后、
      // _buildMemoryModelsSection 之前（就是工具 tab 的末尾）。
      final int toolsBody = source.indexOf('Widget _buildToolsBody');
      final int picker = source.indexOf('BuiltinToolsPicker(');
      final int memory = source.indexOf('Widget _buildMemoryModelsSection');
      expect(toolsBody, greaterThan(-1));
      expect(picker, greaterThan(toolsBody), reason: '要在 _buildToolsBody 之后');
      expect(picker, lessThan(memory), reason: '还在工具 tab 内，没跑到记忆段里去');
    });

    test('它不属于模型池编辑器（那是另一回事，且已撤掉）', () {
      final String modelPool = _read('lib/ui/services/model_pool.dart');
      expect(modelPool, isNot(contains('builtin_tools')),
          reason: '模型池的 payload 不该带它——内置工具是 agent 级配置');
      final String settings = _read('lib/ui/pages/settings_page.dart');
      expect(settings, isNot(contains('BuiltinToolsPicker')),
          reason: '设置页不是它的落点（用户 2026-12-13 明确：在右侧 agent 配置页）');
    });
  });

  group('三态：null / [] / 非空 必须能区分', () {
    test('保存时：没改过就不下发（保持"未配置"）', () {
      final String source = _read('lib/ui/widgets/model_info_panel.dart');
      expect(source, contains('_builtinTouched'),
          reason: '没有"改过没"的标记，保存就会把"未配置"写成"全关"');
      expect(
        source,
        contains('builtinTools: _builtinTouched'),
        reason: '三态判断要落在保存处',
      );
    });

    test('API 层用 `?` 而不是空判：null 省略键、[] 照常下发', () {
      final String api = _read('lib/io/api_service.dart');
      expect(api, contains("'builtin_tools': ?builtinTools"),
          reason: "用 `if (x != null)` 写法也行，但 `?` 的语义正好是"
              '"null 省略、空表下发"，与三态一一对应');
    });

    test('取消全部勾选时 tool_choice 一并清空（没有工具可强制）', () {
      final String source = _read('lib/ui/widgets/model_info_panel.dart');
      expect(source, contains("if (tools.isEmpty) _builtinToolChoice = "),
          reason: '留着 tool_choice 是无效参数，后端会拒');
    });
  });

  group('系统提示词：全局那份只是种子', () {
    test('prompt tab 展示种子并提供"用作起点"', () {
      final String source = _read('lib/ui/widgets/agent_prompt_panel.dart');
      expect(source, contains('prompt-seed-preview'),
          reason: '用户看不见上面压着什么，就没法判断该改全局还是改自己的');
      expect(source, contains('prompt-use-seed'),
          reason: '"用作起点"是让"每个 agent 单独改"有起点的入口');
      expect(source, contains('ApiService.getSystemPrompt'),
          reason: '种子内容来自全局那份（数据根 config/system_prompt.md）');
    });

    test('种子区是只读预览，不是第二个编辑框', () {
      final String source = _read('lib/ui/widgets/agent_prompt_panel.dart');
      final int seedSection = source.indexOf('Widget _buildSeedSection');
      final int snapshot = source.indexOf('Widget _buildSnapshotSection');
      expect(seedSection, greaterThan(-1));
      final String body = source.substring(seedSection, snapshot);
      expect(body, contains('SelectableText'),
          reason: '只读但可选中复制');
      expect(body, isNot(contains('TextField(')),
          reason: '编辑全局那份的入口在设置页；这里再放一个编辑框会让两处抢同一份文件');
    });
  });
}
