/// 可折叠行 / 可折叠块的**展开态唯一真源**（组件与标尺共用）。
///
/// 为什么必须共享：展开/收起会改行高，而标尺要在**布局之前**算高度，
/// 就必须读得到"这行现在是展开还是收起"。以前这份状态藏在 State 里，标尺只能瞎猜
/// （猜小了 ⇒ 补白偏大 ⇒ 底部几行被顶出视口；实测过：提问块展开时最旧那一组
/// 的控制条整个消失）。
///
/// ## 为什么单独一个文件（P6a）
/// 这份状态现在有三个消费者，分处**互相 import 的两侧**：
/// - 中栏行（`message_list` / `message_cards` / `hook_notice_card`）；
/// - 行高标尺（`row_metrics.dart`，它已经 import 了 `markdown/metrics.dart`）；
/// - Markdown 折叠块（`markdown/metrics.dart` 要跟着折叠态改预排高度）。
///
/// 若它继续留在 `row_metrics.dart` 里，`metrics.dart` 想读折叠态就得反向 import
/// `row_metrics.dart` —— 那是**环**。把它提到叶子文件之后：
/// `expand_store` ← `row_metrics` ← `message_list`，`expand_store` ← `markdown/metrics`
/// 都成立，没有环，也没有任何调用点要改（`row_metrics.dart` 有 `export` 兜住）。
library;

import 'package:flutter/foundation.dart';

/// 可折叠物的展开态（`id` 由调用方给，语义由调用方定）。
final class RowExpandStore extends ChangeNotifier {
  RowExpandStore._();

  static final RowExpandStore instance = RowExpandStore._();

  final Map<String, bool> _byId = <String, bool>{};

  /// 这一行是否展开（[fallback] = 组件自己的默认口径）。
  bool isExpanded(String id, {bool fallback = false}) =>
      _byId[id] ?? fallback;

  /// 记一个显式展开态（用户点过之后以它为准）。
  void set(String id, bool value) {
    if (id.isEmpty || _byId[id] == value) return;
    if (_byId.length > 800) _byId.clear(); // 长会话防胀；状态可丢（只是展开态）
    _byId[id] = value;
    notifyListeners();
  }

  /// 清掉（换会话 / 测试隔离用）。
  void clear() {
    if (_byId.isEmpty) return;
    _byId.clear();
    notifyListeners();
  }
}
