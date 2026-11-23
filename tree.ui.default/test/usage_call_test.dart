import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/usage_call.dart';

/// 用量读数（`UsageCallView`）的**解析**口径：实时帧 usage map 与 `usage.jsonl`
/// 行两种形态归一到同一个模型。
///
/// 渲染侧（右栏「LLM 调用」窗）另有接线测试；这里只锁"数据怎么被读懂"。
void main() {
  // 实时帧形态：没有 source / model / at / duration_ms。
  final Map<String, dynamic> liveFrame = <String, dynamic>{
    'prompt_tokens': 4096,
    'completion_tokens': 128,
    'total_tokens': 4224,
    'max_tokens': 8192,
    'cached_tokens': 1024,
    'estimated': true,
    'trimmed_messages': 2,
  };
  // 落库形态（usage.jsonl 的一行）：cached_tokens 为 null = 端点没报这个字段。
  final Map<String, dynamic> storedRow = <String, dynamic>{
    'at': '2026-10-03T17:04:05.123Z',
    'source': 'compact',
    'model': 'claude-opus-4.7',
    'prompt_tokens': 12000,
    'cached_tokens': null,
    'completion_tokens': 800,
    'estimated': false,
    'duration_ms': 1830,
  };

  group('UsageCallView.fromUsage', () {
    test('实时帧形态：缺 source/model/at/duration_ms → turn/空串/null/null', () {
      final UsageCallView view = UsageCallView.fromUsage(liveFrame);
      expect(view.source, 'turn');
      expect(view.model, '');
      expect(view.promptTokens, 4096);
      expect(view.completionTokens, 128);
      expect(view.totalTokens, 4224);
      expect(view.cachedTokens, 1024);
      expect(view.estimated, isTrue);
      expect(view.durationMs, isNull);
      expect(view.at, isNull);
    });

    test('实时帧没带 cached_tokens → null（不是 0）', () {
      final UsageCallView view = UsageCallView.fromUsage(<String, dynamic>{
        'prompt_tokens': 100,
        'completion_tokens': 5,
      });
      expect(view.cachedTokens, isNull);
      expect(view.estimated, isFalse);
    });

    test('usage.jsonl 行形态：at 解 ISO、cached_tokens null、duration_ms 保留', () {
      final UsageCallView view = UsageCallView.fromUsage(storedRow);
      expect(view.at, DateTime.utc(2026, 10, 3, 17, 4, 5, 123));
      expect(view.source, 'compact');
      expect(view.model, 'claude-opus-4.7');
      expect(view.promptTokens, 12000);
      expect(
        view.cachedTokens,
        isNull,
        reason: 'null 表示端点没报，不能变成 0',
      );
      expect(view.completionTokens, 800);
      expect(view.estimated, isFalse);
      expect(view.durationMs, 1830);
    });

    test('source 缺失 / 为 null / 空白 → 一律 turn', () {
      expect(UsageCallView.fromUsage(<String, dynamic>{}).source, 'turn');
      expect(
        UsageCallView.fromUsage(<String, dynamic>{'source': null}).source,
        'turn',
      );
      expect(
        UsageCallView.fromUsage(<String, dynamic>{'source': '   '}).source,
        'turn',
      );
    });

    test('数值容错：int / double / 字符串数字 都能读', () {
      final UsageCallView view = UsageCallView.fromUsage(<String, dynamic>{
        'prompt_tokens': '1234',
        'completion_tokens': 12.0,
        'cached_tokens': ' 7 ',
        'duration_ms': '1800',
        'estimated': 'true',
      });
      expect(view.promptTokens, 1234);
      expect(view.completionTokens, 12);
      expect(view.cachedTokens, 7);
      expect(view.durationMs, 1800);
      expect(view.estimated, isTrue);
    });

    test('脏数据不抛异常：读不出一律退默认值', () {
      final UsageCallView view = UsageCallView.fromUsage(<String, dynamic>{
        'source': 7,
        'model': 42,
        'prompt_tokens': <String>[],
        'completion_tokens': null,
        'cached_tokens': '',
        'duration_ms': 'abc',
        'at': 'not-a-date',
        'estimated': <String>[],
      });
      expect(view.source, 'turn');
      expect(view.model, '');
      expect(view.promptTokens, 0);
      expect(view.completionTokens, 0);
      expect(view.cachedTokens, isNull);
      expect(view.durationMs, isNull);
      expect(view.at, isNull);
      expect(view.estimated, isFalse);
    });

    test('at 为 null / 缺失 → null', () {
      expect(
        UsageCallView.fromUsage(<String, dynamic>{'at': null}).at,
        isNull,
      );
      expect(UsageCallView.fromUsage(<String, dynamic>{}).at, isNull);
    });
  });

  group('UsageCallView.fromUsages', () {
    test('逐项解析并跳过非 Map 项（顺序保持不变）', () {
      final List<UsageCallView> views = UsageCallView.fromUsages(<Object?>[
        <String, dynamic>{'source': 'turn', 'prompt_tokens': 1},
        null,
        'oops',
        42,
        <dynamic, dynamic>{'source': 'plugin', 'prompt_tokens': 2},
      ]);
      expect(views.length, 2);
      expect(views[0].source, 'turn');
      expect(views[0].promptTokens, 1);
      expect(views[1].source, 'plugin');
      expect(views[1].promptTokens, 2);
    });

    test('空输入 → 空列表', () {
      expect(UsageCallView.fromUsages(const <Object?>[]), isEmpty);
    });
  });

  group('文案', () {
    test('来源映射：四种 + 未知原样', () {
      expect(usageSourceLabel('turn'), '对话');
      expect(usageSourceLabel('compact'), '内置压缩');
      expect(usageSourceLabel('llm.call'), '插件 llm.call');
      expect(usageSourceLabel('plugin'), '插件接管');
      expect(usageSourceLabel('whatever'), 'whatever');
    });

    test('千分位 / 耗时 / 紧凑 token', () {
      expect(formatTokenCount(1234567), '1,234,567');
      expect(formatTokenCount(0), '0');
      expect(formatDurationMs(832), '832ms');
      expect(formatDurationMs(1800), '1.8s');
      expect(formatCompactTokens(999), '999');
      expect(formatCompactTokens(12345), '12.3k');
      expect(formatCompactTokens(1234567), '1.2M');
    });
  });
}
