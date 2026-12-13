import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_radius.dart';

/// 查看器内的**查找 / 替换条**（插座⑦的 UI 半身，分册 C §5）。
///
/// 它是一个**纯受控控件**：不持有被查找的文本、不改文档，只负责"用户要什么"——
///   - 输入查找词 / 替换词；
///   - 上一条 / 下一条 / 第几条命中（`当前/总数`）；
///   - 替换当前一处 / 全部替换；
///   - 区分大小写开关；
///   - 关闭。
///
/// 真正的"在文本里找 / 替换"由**查看器**做（它持有内容与控制器），命中位次与总数据此
/// 回传过来。为什么不把匹配逻辑放进来：替换必须改**同一份**文档（共享缓冲的控制器），
/// 在条子里再拿一份文本就成了两处真源，双开窗格时会互相覆盖（不变量 13 的教训）。
///
/// 为什么`替换`与`全部替换`是**由外部传 enabled**：只读文件、分块浏览态下不能改盘
/// （写回去会把文件截短），这条判断归查看器（它知道 `_readOnlyReason`）。这里只把
/// "不能做"如实画成置灰 + tooltip，**不隐藏**（整颗消失会被读成"这个功能不适用"）。
class FindBar extends StatefulWidget {
  const FindBar({
    super.key,
    this.visible = true,
    required this.currentCount,
    required this.totalCount,
    required this.onQueryChanged,
    required this.onNext,
    required this.onPrevious,
    required this.onClose,
    this.replaceMode = false,
    this.canReplace = false,
    this.replaceDisabledReason = '',
    this.hasQuery = false,
    this.onReplaceOne,
    this.onReplaceAll,
    this.onToggleReplaceMode,
    this.caseSensitive = false,
    this.onToggleCaseSensitive,
    this.focusNode,
  });

  /// 是否显示（关着时**不占位**，但控件类型不变 ⇒ 关 / 开之间 State 与已输入的词都留着）
  final bool visible;

  /// 当前是第几条命中（1 基；0 = 没有命中）
  final int currentCount;

  /// 一共几条命中（0 = 没有匹配）
  final int totalCount;

  /// 查找词变化（含清空）
  final ValueChanged<String> onQueryChanged;

  /// 跳到下一条 / 上一条命中（循环）
  final VoidCallback onNext;
  final VoidCallback onPrevious;

  /// 关闭查找条（Esc / 关闭键）
  final VoidCallback onClose;

  /// 是否处于替换模式（展开第二行）
  final bool replaceMode;

  /// 能不能替换（只读 / 截断 / 分块浏览态为 false）
  final bool canReplace;

  /// 不能替换时的可读原因（空 = 能替换）
  final String replaceDisabledReason;

  /// 查找框里**有没有**词（决定计数位显示空还是「无匹配」）。
  ///
  /// 由外部直接给，而不是读自己那个 [TextEditingController]：这个控件重开时
  /// 输入框是空的，但**查找词还在**（查看器保留着上次的词，下次打开接着用），
  /// 读本地控制器就会把"有词但没重建输入框"误判成"还没输入"。
  final bool hasQuery;

  final ValueChanged<String>? onReplaceOne;
  final ValueChanged<String>? onReplaceAll;

  /// 切换替换模式（Ctrl+H 与那颗"展开/收起替换"键都走它）
  final VoidCallback? onToggleReplaceMode;

  /// 区分大小写
  final bool caseSensitive;
  final VoidCallback? onToggleCaseSensitive;

  /// 聚焦查找框的节点（打开时由查看器把焦点给它）
  final FocusNode? focusNode;

  @override
  State<FindBar> createState() => _FindBarState();
}

class _FindBarState extends State<FindBar> {
  late final TextEditingController _query = TextEditingController();
  late final TextEditingController _replacement = TextEditingController();
  late final FocusNode _fallbackFocus = FocusNode(debugLabel: 'find_bar_query');

  FocusNode get _focus => widget.focusNode ?? _fallbackFocus;

  /// Esc = 关掉查找条；Enter = 下一条。
  ///
  /// **直接挂在查找框的 TextField 上**（`TextField.onKeyEvent` 直接落在它自己的
  /// FocusNode 上）。此前试过两层更"干净"的位置，都不行，写清楚免得再绕回去：
  /// ① `Actions` + `Intent` —— 要求焦点链上有 `Shortcuts` 映射，对话框 / 测试里未必有；
  /// ② 外面包一层 `Focus(onKeyEvent:)` —— 那层的节点若 `canRequestFocus:false`，
  ///    它在按键分发里根本不是 primary；即使它挂着 `[PRIMARY FOCUS]`，按键也先在
  ///    TextField 的 EditableText 里被判掉，Enter 到不了外层。
  /// 挂在 TextField 上则一定收得到（它就是 primary），且要先于 EditableText 的默认处理。
  KeyEventResult _onQueryKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.escape:
        widget.onClose();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
        if (widget.totalCount == 0) return KeyEventResult.handled;
        widget.onNext();
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  @override
  void dispose() {
    _query.dispose();
    _replacement.dispose();
    _fallbackFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 关着 = 不占位（`SizedBox.shrink`），但**控件本身还在树上**：
    // 类型恒为 [FindBar] 才能让 Element 与两个控制器跨开 / 关复用。
    if (!widget.visible) return const SizedBox.shrink();
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool hasQuery = widget.hasQuery;
    final bool noMatch = hasQuery && widget.totalCount == 0;
    return Focus(
      // 这一层只做视觉分组，**不参与按键分发**（按键在查找框自己的 onKeyEvent 里接）
      canRequestFocus: false,
      skipTraversal: true,
      includeSemantics: false,
      child: Container(
        // 贴着查看器顶部的一条工具带：与 tab 条同色系，不抢正文的注意力
        decoration: BoxDecoration(
          color: Theme.of(context).scaffoldBackgroundColor,
          border: Border(bottom: BorderSide(color: Theme.of(context).dividerColor)),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              height: 28,
              child: Row(
                children: <Widget>[
                  Icon(Icons.search, size: 15, color: cs.onSurfaceVariant),
                  const SizedBox(width: 6),
                  Expanded(
                    // 查找框外面包一层 Focus，**与 TextField 共用同一个 FocusNode**
                    // （`focusNode: _focus`）：按键先到这里，Esc / Enter 都接得住，
                    // 而输入照旧落在搜索框里。TextField 本身没有 onKeyEvent 参数
                    // （这就是包这一层的原因）；外层若另起一个 FocusNode，焦点会跑到
                    // 外面去、按键收不到（试过）。
                    child: Focus(
                      onKeyEvent: _onQueryKey,
                      child: TextField(
                        key: const ValueKey<String>('find-bar-query'),
                        controller: _query,
                        focusNode: _focus,
                        onChanged: widget.onQueryChanged,
                        style: const TextStyle(fontSize: 12),
                        // 单行输入框：Enter 必须是"提交"（= 下一条）而不是换行。
                        maxLines: 1,
                        textInputAction: TextInputAction.search,
                        // Enter 的两条到达路径都接：真机走 onSubmitted（输入法提交），
                        // 测试 / 部分输入法走按键事件。两条都指 onNext，重复触发
                        // 只是多跳一条，不会坏状态。
                        onSubmitted: (String _) => widget.onNext(),
                        decoration: _fieldDecoration(cs, '查找').copyWith(
                          // 没有命中时输入框描边转成 error 色：一眼看出"搜不到"
                          enabledBorder: _border(
                            noMatch ? cs.error : cs.outlineVariant,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 72,
                    child: Text(
                      _countLabel(hasQuery),
                      key: const ValueKey<String>('find-bar-count'),
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontSize: 11,
                        color: noMatch ? cs.error : cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  _iconButton(
                    cs,
                    icon: Icons.keyboard_arrow_up,
                    tooltip: '上一个匹配（Shift+Enter）',
                    onPressed: widget.totalCount == 0 ? null : widget.onPrevious,
                  ),
                  _iconButton(
                    cs,
                    icon: Icons.keyboard_arrow_down,
                    tooltip: '下一个匹配（Enter）',
                    onPressed: widget.totalCount == 0 ? null : widget.onNext,
                  ),
                  _iconButton(
                    cs,
                    icon: Icons.text_fields,
                    tooltip: widget.caseSensitive ? '区分大小写：开' : '区分大小写：关',
                    active: widget.caseSensitive,
                    onPressed: widget.onToggleCaseSensitive,
                  ),
                  _iconButton(
                    cs,
                    icon: widget.replaceMode
                        ? Icons.unfold_less
                        : Icons.unfold_more,
                    tooltip: widget.replaceMode ? '收起替换（Ctrl+H）' : '替换（Ctrl+H）',
                    onPressed: widget.onToggleReplaceMode,
                  ),
                  _iconButton(
                    cs,
                    icon: Icons.close,
                    tooltip: '关闭（Esc）',
                    onPressed: widget.onClose,
                  ),
                ],
              ),
            ),
            if (widget.replaceMode) ...<Widget>[
              const SizedBox(height: 4),
              SizedBox(
                height: 28,
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.find_replace,
                      size: 15,
                      color: cs.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: TextField(
                        key: const ValueKey<String>('find-bar-replace'),
                        controller: _replacement,
                        style: const TextStyle(fontSize: 12),
                        maxLines: 1,
                        textInputAction: TextInputAction.done,
                        decoration: _fieldDecoration(cs, '替换为'),
                        onSubmitted: (String _) {
                          if (widget.canReplace) _replaceOne();
                        },
                      ),
                    ),
                    const SizedBox(width: 6),
                    _textButton(
                      cs,
                      label: '替换',
                      key: const ValueKey<String>('find-bar-replace-one'),
                      tooltip: widget.canReplace
                          ? '替换当前一处'
                          : widget.replaceDisabledReason,
                      onPressed: widget.canReplace ? _replaceOne : null,
                    ),
                    const SizedBox(width: 4),
                    _textButton(
                      cs,
                      label: '全部替换',
                      key: const ValueKey<String>('find-bar-replace-all'),
                      tooltip: widget.canReplace
                          ? '替换全部（命中 ${widget.totalCount} 处）'
                          : widget.replaceDisabledReason,
                      onPressed: widget.canReplace
                          ? () => widget.onReplaceAll?.call(_replacement.text)
                          : null,
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  void _replaceOne() {
    if (_replacement.text.isEmpty && widget.totalCount == 0) return;
    widget.onReplaceOne?.call(_replacement.text);
  }

  /// 命中计数文案：`3/12`、`无匹配`、空（还没输入）
  String _countLabel(bool hasQuery) {
    if (!hasQuery) return '';
    if (widget.totalCount == 0) return '无匹配';
    return '${widget.currentCount}/${widget.totalCount}';
  }

  InputDecoration _fieldDecoration(ColorScheme cs, String hint) =>
      InputDecoration(
        isDense: true,
        hintText: hint,
        hintStyle: TextStyle(fontSize: 12, color: cs.outline),
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        enabledBorder: _border(cs.outlineVariant),
        focusedBorder: _border(cs.primary),
      );

  OutlineInputBorder _border(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppRadius.sm),
    borderSide: BorderSide(color: color),
  );

  Widget _iconButton(
    ColorScheme cs, {
    required IconData icon,
    required String tooltip,
    required VoidCallback? onPressed,
    bool active = false,
  }) {
    final Color color = onPressed == null
        ? cs.outline
        : (active ? cs.primary : cs.onSurfaceVariant);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
          child: Icon(icon, size: 16, color: color),
        ),
      ),
    );
  }

  Widget _textButton(
    ColorScheme cs, {
    required String label,
    required Key key,
    required String tooltip,
    required VoidCallback? onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      child: TextButton(
        key: key,
        onPressed: onPressed,
        style: TextButton.styleFrom(
          minimumSize: const Size(0, 24),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          textStyle: const TextStyle(fontSize: 12),
        ),
        child: Text(label),
      ),
    );
  }
}

/// 「按 Esc 关掉查找条」的意图（见 [FindBar] 的 initState）
class EscapeFindBarIntent extends Intent {
  const EscapeFindBarIntent();
}
