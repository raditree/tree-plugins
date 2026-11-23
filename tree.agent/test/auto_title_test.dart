import 'package:test/test.dart';
import 'package:tree_agent_loop/src/agent/auto_title.dart';
import 'package:tree_agent_loop/src/store/records.dart';

/// 会话自动命名的纯函数自检（TITLE-AUTO T1，TC-TITLE-01~04 / 08 / 15）。
void main() {
  group('规则标题 autoTitleFromMessage', () {
    test('普通中文：去尾部标点，保留原文', () {
      expect(autoTitleFromMessage('帮我看看这个 bug 怎么修'), '看看这个 bug 怎么修');
      expect(autoTitleFromMessage('会话标题为什么总是新会话？'), '会话标题为什么总是新会话');
    });

    test('Markdown 围栏整段丢弃，行内代码保留内容', () {
      expect(
        autoTitleFromMessage('```dart\nvoid main() {}\n```\n帮我查下崩溃'),
        '查下崩溃',
      );
      expect(autoTitleFromMessage('`tree.agent` 启动失败'), 'tree.agent 启动失败');
    });

    test('链接保留文字，图片与裸 URL 丢弃', () {
      expect(autoTitleFromMessage('[登录页](https://x.dev/a) 白屏'), '登录页 白屏');
      expect(
        autoTitleFromMessage('看下 https://example.com/a?b=1 这个报错'),
        '看下 这个报错',
      );
      expect(autoTitleFromMessage('![](https://x.dev/a.png) 排版错乱'), '排版错乱');
    });

    test('空串 / 纯符号不出标题', () {
      expect(autoTitleFromMessage(''), isEmpty);
      expect(autoTitleFromMessage('   '), isEmpty);
      expect(autoTitleFromMessage('？？？！'), isEmpty);
      expect(autoTitleFromMessage('```\nonly code\n```'), isEmpty);
    });

    test('超长中文按 24 字截断并加省略号', () {
      final String title = autoTitleFromMessage('一' * 40);
      expect(title.runes.length, autoTitleMaxChars + 1);
      expect(title.endsWith('…'), isTrue);
    });

    test('英文按词边界截断，不超过上限', () {
      final String title = autoTitleFromMessage(
        'please investigate why the desktop application crashes on startup '
        'when the plugin host is missing',
      );
      expect(title.length, lessThanOrEqualTo(autoTitleMaxLatinChars + 1));
      expect(title.endsWith('…'), isTrue);
    });

    test('弱前缀剥离但保留足够信息', () {
      expect(autoTitleFromMessage('帮我修一下登录崩溃'), '修一下登录崩溃');
      expect(autoTitleFromMessage('帮我'), '帮我');
    });
  });

  group('精修标题 cleanRefinedTitle', () {
    test('去引号 / 书名号 / 标题前缀 / 尾标点', () {
      expect(cleanRefinedTitle('「会话自动命名」'), '会话自动命名');
      expect(cleanRefinedTitle('标题：修复登录崩溃。'), '修复登录崩溃');
      expect(cleanRefinedTitle('**标题**：重构存储层\n说明文字'), '重构存储层');
      expect(cleanRefinedTitle('  "启动白屏排查"  '), '启动白屏排查');
    });

    test('空输出 / 纯符号返回空串', () {
      expect(cleanRefinedTitle(''), isEmpty);
      expect(cleanRefinedTitle('。。。'), isEmpty);
    });

    test('超长按 16 字截断', () {
      final String title = cleanRefinedTitle('会' * 30);
      expect(title.runes.length, autoTitleRefineMaxChars + 1);
    });
  });

  group('精修提示词 buildAutoTitleRefinePrompt', () {
    test('包含首条用户消息与首轮回复，超长按上限截断', () {
      final String prompt = buildAutoTitleRefinePrompt(
        userMessage: '帮我看下登录白屏',
        agentReply: '已定位到 CSS 变量缺失',
      );
      expect(prompt, contains('【用户首条消息】'));
      expect(prompt, contains('帮我看下登录白屏'));
      expect(prompt, contains('已定位到 CSS 变量缺失'));

      final String long = buildAutoTitleRefinePrompt(
        userMessage: 'u' * 5000,
        agentReply: 'a' * 5000,
      );
      expect(long, isNot(contains('u' * (autoTitleMaxUserChars + 1))));
      expect(long, isNot(contains('a' * (autoTitleMaxReplyChars + 1))));
    });
  });

  group('title_source 序列化与旧数据回填', () {
    CoreSession session({String title = '新会话', String source = ''}) =>
        CoreSession(
          sessionId: 'ses_1',
          agentId: 'agt',
          title: title,
          titleSource: source,
          createdAt: 1,
          updatedAt: 1,
        );

    test('非空来源落盘，空来源不写键', () {
      expect(session(source: CoreSession.titleSourceAuto).toJson()['title_source'],
          CoreSession.titleSourceAuto);
      expect(session().toJson().containsKey('title_source'), isFalse);
    });

    test('旧数据缺字段：占位标题回填空，其余回填 manual', () {
      final CoreSession placeholder = CoreSession.fromJson(
        <String, dynamic>{'title': '默认会话'},
      );
      expect(placeholder.titleSource, isEmpty);

      final CoreSession renamed = CoreSession.fromJson(
        <String, dynamic>{'title': '我自己起的'},
      );
      expect(renamed.titleSource, CoreSession.titleSourceManual);
    });

    test('已有 title_source 时原样读回', () {
      final CoreSession parsed = CoreSession.fromJson(
        <String, dynamic>{
          'title': '旧标题',
          'title_source': CoreSession.titleSourceAutoFinal,
        },
      );
      expect(parsed.titleSource, CoreSession.titleSourceAutoFinal);
    });
  });
}
