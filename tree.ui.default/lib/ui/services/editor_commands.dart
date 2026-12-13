import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show ShortcutActivator, SingleActivator;

/// 编辑器级**命令**（插座⑦）：键位、菜单项、可用性都由这里一处给出。
///
/// 为什么要有这个文件（反补丁纪律）：这批要加的键位是 `Ctrl+S`（已有）/ `Ctrl+F`
/// / `Ctrl+H` / `Ctrl+O` / `Ctrl+W` 五条，散着接就是**五个 widgets 各挂一份**
/// `CallbackShortcuts` + 五份"此刻能不能做"的判断。后果本仓已经吃过：菜单里能点、
/// 快捷键却没反应，或者两边对"只读时能不能替换"给出不同答案。
///
/// 所以这里只做三件事：
/// 1. **[kEditorShortcuts]** —— 键位表**唯一**真源（改键位改这一处）；
/// 2. **注册 / 注销处理器**——谁有资格响应谁注册（查看器注册 save/find/replace，
///    面板注册 revealInExplorer/closeTab）；
/// 3. **[dispatch]** —— 按**当前有没有处理器**决定响应与否，`isAvailable` 把同一个
///    答案交给菜单，于是"菜单能点 ⇔ 快捷键有反应"由构造保证，不靠人守。
///
/// 范式与 [TerminalToggleRequest] 一致（全局单例 + 单向派发），但多一层"键位表 +
/// 处理器注册"：终端是**广播**（谁来接谁接），命令是**寻址**（这件事归谁做是确定的）。
class EditorCommands extends ChangeNotifier {
  EditorCommands._();

  /// 全局单例
  static final EditorCommands instance = EditorCommands._();

  /// 已注册的处理器：命令 → 处理器集合（同一命令可以有多个持有者，例如分屏时
  /// 两个窗格都注册了 find，派发时**只该给当前活动的那一个**——见 [dispatch] 的说明）
  final Map<EditorCommand, List<_Binding>> _bindings =
      <EditorCommand, List<_Binding>>{};

  /// 注册一个处理器。[available] 是"此刻能不能做"的实时判据（每次问都重算）。
  void register(
    EditorCommand command,
    EditorCommandHandler handler, {
    required bool Function() available,
  }) {
    final List<_Binding> list =
        _bindings.putIfAbsent(command, () => <_Binding>[]);
    // 同一 handler 重复注册（热重建时 rebuild 会再调一次 initState）：替换判据即可
    list.removeWhere((_Binding b) => b.handler == handler);
    list.add(_Binding(handler, available));
    notifyListeners();
  }

  /// 注销（dispose 时调；handler 不在表里也不报错）
  void unregister(EditorCommand command, EditorCommandHandler handler) {
    final List<_Binding>? list = _bindings[command];
    if (list == null) return;
    list.removeWhere((_Binding b) => b.handler == handler);
    if (list.isEmpty) _bindings.remove(command);
    notifyListeners();
  }

  /// 此刻**有没有**能执行这条命令的持有者（菜单项与键位读同一份）。
  ///
  /// 注意"有持有者" ≠ "业务上允许"：查看器注册了 `save`，但文件干净时保存是空操作。
  /// 业务层面的可用性（只读时不能替换等）由**处理器的 `available` 判据**表达，
  /// 这里把它们一起算进来。
  bool isAvailable(EditorCommand command) {
    final List<_Binding>? list = _bindings[command];
    if (list == null || list.isEmpty) return false;
    for (final _Binding b in list) {
      if (b.available()) return true;
    }
    return false;
  }

  /// 派发一条命令；返回是否**真的**交给了某个处理器。
  ///
  /// 分屏时同一命令可能有两个持有者：只派给 `available()` 为真的那些——
  /// 约定"同一时刻只有一个窗格是活动可编辑的"（非活动窗格在分屏里仍可编辑，但
  /// 焦点只在一边；这里按注册顺序取**最后一个可用**的，即最近挂载/最外层触发的那位）。
  /// 之所以不广播：`Ctrl+W` 广播会把两个窗格的 tab 都关掉。
  bool dispatch(EditorCommand command) {
    final List<_Binding>? list = _bindings[command];
    if (list == null || list.isEmpty) return false;
    for (final _Binding b in list.reversed) {
      if (!b.available()) continue;
      b.handler(command);
      return true;
    }
    return false;
  }

  /// 测试用：清空注册表（用例之间不串台）
  @visibleForTesting
  void resetForTest() {
    _bindings.clear();
  }
}

/// 命令处理器（同步触发；异步动作由处理器自己 `unawaited`）
typedef EditorCommandHandler = void Function(EditorCommand command);

class _Binding {
  _Binding(this.handler, this.available);
  final EditorCommandHandler handler;
  final bool Function() available;
}

/// 编辑器命令。
///
/// **没有 `print`**：分册 C §5 拍板 v1 不做打印（不占键位，将来要做先拍板）。
enum EditorCommand {
  /// 保存当前文档（`Ctrl+S`，已有能力，接入统一派发）
  save,

  /// 打开查找条（`Ctrl+F`）
  find,

  /// 打开查找条并切到替换模式（`Ctrl+H`）
  replace,

  /// 在系统文件管理器中显示（`Ctrl+O`，走插座②）
  revealInExplorer,

  /// 关闭当前 tab（`Ctrl+W`）
  closeTab,
}

/// **键位表唯一真源**（分册 C §5 的表）。
///
/// 这里只写"键 → 命令"；命令落到哪个 widget 由注册方决定。
/// 平台差异由 [SingleActivator] 的 `control`/`meta` 处理：Windows/Linux 用 Ctrl，
/// macOS 用 Cmd——**同一张表**，不写两份。
const Map<ShortcutActivator, EditorCommand> kEditorShortcuts =
    <ShortcutActivator, EditorCommand>{
  SingleActivator(LogicalKeyboardKey.keyS, control: true): EditorCommand.save,
  SingleActivator(LogicalKeyboardKey.keyS, meta: true): EditorCommand.save,
  SingleActivator(LogicalKeyboardKey.keyF, control: true): EditorCommand.find,
  SingleActivator(LogicalKeyboardKey.keyF, meta: true): EditorCommand.find,
  SingleActivator(LogicalKeyboardKey.keyH, control: true): EditorCommand.replace,
  SingleActivator(LogicalKeyboardKey.keyH, meta: true): EditorCommand.replace,
  SingleActivator(LogicalKeyboardKey.keyO, control: true):
      EditorCommand.revealInExplorer,
  SingleActivator(LogicalKeyboardKey.keyO, meta: true):
      EditorCommand.revealInExplorer,
  SingleActivator(LogicalKeyboardKey.keyW, control: true): EditorCommand.closeTab,
  SingleActivator(LogicalKeyboardKey.keyW, meta: true): EditorCommand.closeTab,
};

/// 命令在菜单 / 提示里的**文案与快捷键标注**（与 [kEditorShortcuts] 同源）。
///
/// 菜单项写 `shortcut: EditorCommand.find.hint`，就不会出现"菜单写着 Ctrl+F、
/// 实际绑的是 Ctrl+G"这类漂移。
extension EditorCommandPresentation on EditorCommand {
  /// 菜单里显示在右侧的快捷键提示
  String get hint => switch (this) {
    EditorCommand.save => 'Ctrl+S',
    EditorCommand.find => 'Ctrl+F',
    EditorCommand.replace => 'Ctrl+H',
    EditorCommand.revealInExplorer => 'Ctrl+O',
    EditorCommand.closeTab => 'Ctrl+W',
  };

  /// 菜单里的条目文案
  String get label => switch (this) {
    EditorCommand.save => '保存',
    EditorCommand.find => '查找',
    EditorCommand.replace => '替换',
    EditorCommand.revealInExplorer => '在文件资源管理器中显示',
    EditorCommand.closeTab => '关闭',
  };
}

/// 便捷包装：把 [kEditorShortcuts] 交给 [CallbackShortcuts] 用。
///
/// 存在的理由：`CallbackShortcuts` 要 `Map<ShortcutActivator, VoidCallback>`，而我们的
/// 表是 `Map<ShortcutActivator, EditorCommand>`——转换写在这里，调用点就不会各自
/// 手抄一份键位。
Map<ShortcutActivator, VoidCallback> editorShortcutBindings() =>
    <ShortcutActivator, VoidCallback>{
      for (final MapEntry<ShortcutActivator, EditorCommand> entry
          in kEditorShortcuts.entries)
        entry.key: () => EditorCommands.instance.dispatch(entry.value),
    };
