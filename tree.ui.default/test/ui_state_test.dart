import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_default/io/ui_state.dart';

/// UI 视图状态登记表（热重启）：序列化 / 版本 / 坏数据 / 上限。
///
/// 续跑是增强，不是启动前置：**任何坏输入都必须退化成"没有快照"**，不许抛。
void main() {
  group('UiStateRegistry', () {
    test('采集：信封带 schema 与各分片的键', () {
      final UiStateRegistry registry = UiStateRegistry();
      registry.register(
        _FakePart('selection', <String, dynamic>{'agent_id': 'a1'}),
      );
      registry.register(
        _FakePart('drafts', <String, dynamic>{
          'drafts': <String, dynamic>{
            'team|s1': <String, dynamic>{'text': '草稿', 'files': <String>[]},
          },
        }),
      );
      final Map<String, dynamic> snapshot = registry.snapshot();
      expect(snapshot['schema'], 1);
      expect(snapshot['selection'], <String, dynamic>{'agent_id': 'a1'});
      expect(snapshot['drafts'], isA<Map<String, dynamic>>());
    });

    test('版本不符 / 形状不对 ⇒ 当作没有快照（return false，不抛）', () {
      final UiStateRegistry registry = UiStateRegistry();
      expect(registry.adopt(<String, dynamic>{'schema': 2, 'drafts': {}}), isFalse);
      expect(registry.adopt('not a map'), isFalse);
      expect(registry.adopt(null), isFalse);
      expect(registry.hasPending, isFalse);
    });

    test('分片只喂一次：take 之后就没有了（peek 不影响消费位）', () {
      final UiStateRegistry registry = UiStateRegistry();
      expect(
        registry.adopt(<String, dynamic>{
          'schema': 1,
          'drafts': <String, dynamic>{
            'drafts': <String, dynamic>{},
          },
        }),
        isTrue,
      );
      expect(registry.peek('drafts'), isNotNull);
      expect(registry.take('drafts'), isNotNull);
      expect(registry.take('drafts'), isNull);
    });

    test('窗口几何：四元数组才认，坏形状返回 null', () {
      final UiStateRegistry registry = UiStateRegistry();
      registry.adopt(<String, dynamic>{
        'schema': 1,
        'window': <String, dynamic>{
          'bounds': <num>[10, 20, 800, 600],
          'maximized': true,
        },
        'middle': <String, dynamic>{'total': 12},
      });
      expect(registry.windowBounds(), <double>[10, 20, 800, 600]);
      expect(registry.windowMaximized(), isTrue);

      final UiStateRegistry bad = UiStateRegistry();
      bad.adopt(<String, dynamic>{
        'schema': 1,
        'window': <String, dynamic>{
          'bounds': <num>[1, 2, 3],
        },
        'middle': <String, dynamic>{'total': 1},
      });
      expect(bad.windowBounds(), isNull);
    });

    test('草稿上限：单条 8 KiB / 总量 256 KiB，超限丢弃并记一行', () {
      final List<String> logs = <String>[];
      final Map<String, dynamic> huge = <String, dynamic>{
        'drafts': <String, dynamic>{
          'big': <String, dynamic>{'text': 'x' * UiStateRegistry.maxDraftBytes},
        },
      };
      // 单条超限：整条丢弃
      expect(UiStateRegistry.capDrafts(huge, log: logs.add), isEmpty);
      expect(logs, isNotEmpty);

      final Map<String, dynamic> two = <String, dynamic>{
        for (int i = 0; i < 40; i++)
          'k$i': <String, dynamic>{'text': 'y' * 7000, 'files': <String>[]},
      };
      final Map<String, dynamic> capped = UiStateRegistry.capDrafts(two);
      expect(capped.length, lessThan(40), reason: '总量超限时丢最旧');
    });
  });
}

class _FakePart extends UiStatePart {
  // `onRestore` 只为断言语义留的钩子：目前没有一个用例给它传值（restore 的调用
  // 由 `restore` 自己的副作用观测），保留参数是为了将来钉"恢复时回填了什么"，
  // 所以显式声明成可选且允许未使用。
  // ignore: unused_element_parameter
  _FakePart(this.key, this.data, {this.onRestore});

  @override
  final String key;

  final Map<String, dynamic> data;
  final void Function(Map<String, dynamic> data)? onRestore;

  @override
  Map<String, dynamic> snapshot() => data;

  @override
  void restore(Map<String, dynamic> data) => onRestore?.call(data);
}
