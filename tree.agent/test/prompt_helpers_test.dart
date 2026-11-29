import 'package:test/test.dart';
import 'package:tree_agent_loop/src/agent/attachment_prompt.dart';
import 'package:tree_agent_loop/src/agent/tool_result_repair.dart';
import 'package:tree_agent_loop/src/tool/station_tool_runner.dart'
    show hotRestartChannelClosedText;

/// 提示词小件：附件说明段与工具结果自动修复文案（从核心平移）。
void main() {
  group('附件路径与提示词后缀', () {
    test('无附件 / 空路径条目被剔除，顺序保持', () {
      expect(attachmentPaths(null), isEmpty);
      expect(attachmentPaths(<Map<String, dynamic>>[]), isEmpty);
      expect(
        attachmentPaths(<Map<String, dynamic>>[
          <String, dynamic>{'path': '.input/a.png'},
          <String, dynamic>{'path': '   '},
          <String, dynamic>{'name': '没有路径'},
          <String, dynamic>{'path': '.input/b.pdf'},
        ]),
        <String>['.input/a.png', '.input/b.pdf'],
      );
    });

    test('没有任何有效路径 ⇒ 空串（调用方原样跳过）', () {
      expect(attachmentsPromptSuffix(null), '');
      expect(
        attachmentsPromptSuffix(<Map<String, dynamic>>[
          <String, dynamic>{'name': 'x'},
        ]),
        '',
      );
    });

    test('逐字形态：标题 + 逐条路径；纯文本类只给"用 read 读"', () {
      expect(
        attachmentsPromptSuffix(<Map<String, dynamic>>[
          <String, dynamic>{'path': '.input/a.txt'},
          <String, dynamic>{'path': '.input/b.md'},
        ]),
        '\n\n[用户上传的附件（已保存到工作空间，路径相对工作空间根）]\n'
        '- .input/a.txt\n'
        '- .input/b.md\n'
        '需要时用 read 等文件工具按上述相对路径读取。',
      );
    });

    test('图片：标类型 + 说明"已随消息送达，看不到再用 read"（2026-11-28）', () {
      final String text = attachmentsPromptSuffix(<Map<String, dynamic>>[
        <String, dynamic>{'path': '.input/a.png', 'type': 'png'},
      ]);
      expect(text, contains('- .input/a.png（图片）'));
      expect(text, contains('已作为图像内容随本条消息一起送达'));
      expect(text, contains('不要只凭文件名就说"无法查看"'));
      expect(text, isNot(contains('视频 / 音频 / 文档')));
    });

    test('混合（图 + 视频）：逐条标签 + 两类策略都在', () {
      // 真实现场（2026-11-28）：3 张图 + 1 个 mp4 ⇒ agent 直接回"无法查看"。
      final String text = attachmentsPromptSuffix(<Map<String, dynamic>>[
        <String, dynamic>{'path': '.input/a.png', 'type': 'png'},
        <String, dynamic>{'path': '.input/b.png', 'type': 'png'},
        <String, dynamic>{'path': '.input/c.png', 'type': 'png'},
        <String, dynamic>{'path': '.input/d.mp4', 'type': 'mp4'},
      ]);
      expect(text, contains('- .input/a.png（图片）'));
      expect(text, contains('- .input/d.mp4（视频，不能解析画面）'));
      expect(text, contains('已作为图像内容随本条消息一起送达'));
      expect(text, contains('这里没有解析它们的链路'));
      expect('（视频'.allMatches(text).length, 1);
    });

    test('类型标签：音频 / 文档 / 未知扩展名', () {
      expect(attachmentKindLabel('mp3'), contains('音频'));
      expect(attachmentKindLabel('pdf'), contains('文档'));
      expect(attachmentKindLabel('pptx'), contains('文档'));
      expect(attachmentKindLabel('txt'), isEmpty);
    });
  });

  group('工具结果自动修复文案', () {
    test('如实说明失败并给出自处建议；名字/call_id 去空白', () {
      final String text = autoRepairToolResultText(
        toolName: '  read  ',
        toolCallId: ' call_1 ',
      );
      expect(text, contains('【自动修复】'));
      expect(text, contains('read（call_id=call_1）'));
      expect(text, contains('结果永远拿不到'));
      expect(text, contains('按**失败**收尾'));
      expect(text, contains('不要假设它成功'));
    });

    test('缺名字与 call_id 时有明确占位，不编造内容', () {
      final String text = autoRepairToolResultText(
        toolName: '',
        toolCallId: '  ',
      );
      expect(text, contains('（未知工具）（call_id=（没有 call_id））'));
      expect(text.contains('退出码'), isFalse);
    });

    test('热重启那一类中断要说明是"预期、别重试"（读历史的是另一个世代）', () {
      // 续跑后读这段历史的是新一世（甚至别的 agent）：它不知道现场发生了什么，
      // 只看到"结果没拿到"，很容易把热重启当故障再重启一次。
      final String text = autoRepairToolResultText(
        toolName: 'plugin__self_updater__plugin_hot_restart',
        toolCallId: 'call_rh',
      );
      expect(text, contains('plugin_hot_restart'));
      expect(text, contains('预期'));
      expect(text, contains('不要重试'));
      expect(
        text,
        contains('tree.agent'),
        reason: '要点名是**哪个插件**被重启，否则模型分不清、会去四处查证',
      );
    });
  });

  group('热重启的通道关闭文案', () {
    test('保留原始失败原因，并补齐"预期 / 别重试 / 怎么确认"', () {
      const String raw = '工具执行失败：通道已关闭';
      final String text = hotRestartChannelClosedText(raw);
      expect(text, startsWith(raw), reason: '原始原因不能被吞掉');
      expect(text, contains('不是故障'));
      expect(text, contains('不要重试这次重启'));
      expect(text, contains('action=state'));
      expect(text, contains('tree.agent 插件'), reason: '点名被重启的是 tree.agent');
    });
  });
}
