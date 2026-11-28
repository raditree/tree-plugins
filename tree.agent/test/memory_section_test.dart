import 'package:test/test.dart';

import 'package:tree_agent_loop/src/memory/memory_section.dart';

void main() {
  group('提示词分段与记忆段提取（M4 快照查看器）', () {
    const String prompt = 'agent 自己的提示词\n\n'
        '## 工作空间（软约束）\n\n- 根目录说明\n\n'
        '## Spec 索引（任务型规范）\n\n- `general-task` 简单任务\n\n'
        '## 已选 Spec 全文（本会话挂的 hook）\n\n### Spec: x\n正文\n\n'
        '## 记忆（本次快照，按 score 排序）\n\n'
        '### 长期记忆（L0，显式）\n- mem_1 [preference] 深色主题 — 用户偏好深色\n';

    test('每个分段都带 source', () {
      final List<Map<String, dynamic>> sections = splitPromptSections(prompt);
      final Map<String, String> byName = <String, String>{
        for (final Map<String, dynamic> s in sections)
          '${s['name']}': '${s['source']}',
      };
      expect(byName['agent 提示词源（基础 + 自身）'], 'agent 提示词源');
      expect(byName['工作空间（软约束）'], '工作空间段');
      expect(byName['Spec 索引（任务型规范）'], 'Spec 索引');
      expect(byName['已选 Spec 全文（本会话挂的 hook）'], '已选 Spec 全文');
      expect(byName['记忆（本次快照，按 score 排序）'], '记忆（L0/L1/L2）');
    });

    test('memorySectionOfPrompt 从标题取到末尾', () {
      final String section = memorySectionOfPrompt(prompt);
      expect(section, startsWith(kMemorySectionTitle));
      expect(section, contains('深色主题'));
      expect(section, isNot(contains('工作空间（软约束）')));
    });

    test('没有记忆段时返回空串', () {
      expect(memorySectionOfPrompt('只有 agent 提示词'), isEmpty);
      expect(
        memorySectionOfPrompt('## 工作空间（软约束）\n\n- 根目录'),
        isEmpty,
      );
    });
  });
}
