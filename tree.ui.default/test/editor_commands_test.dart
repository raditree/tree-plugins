import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/services/editor_commands.dart';

/// 插座⑦ `EditorCommands`：**键位表唯一真源 + 注册/派发/可用性**。
///
/// 钉三件事：
/// 1. 键位表与"菜单里写的提示"同源（不会出现菜单写 Ctrl+F、实际绑 Ctrl+G）；
/// 2. 注册 / 注销 / 重复注册的语义（热重建会重复 initState）；
/// 3. 派发只给**可用**的持有者（分屏两个窗格时不能都收到 —— Ctrl+W 广播会把两个
///    tab 都关掉）。
void main() {
  setUp(() {
    EditorCommands.instance.resetForTest();
  });

  tearDown(() {
    EditorCommands.instance.resetForTest();
  });

  group('键位表', () {
    test('五条命令都在表里，且每条都有 Ctrl 与 Cmd 两个变体', () {
      final Map<EditorCommand, int> counts = <EditorCommand, int>{};
      for (final MapEntry<ShortcutActivator, EditorCommand> e
          in kEditorShortcuts.entries) {
        counts[e.value] = (counts[e.value] ?? 0) + 1;
      }
      expect(
        counts.keys.toSet(),
        EditorCommand.values.toSet(),
        reason: '每条命令都必须有键位（没有键位的命令不该进这个枚举）',
      );
      for (final EditorCommand command in EditorCommand.values) {
        expect(counts[command], 2, reason: '$command 应有 Ctrl 与 Cmd 两个变体');
      }
    });

    test('具体键位与分册 C §5 的表一致', () {
      final Map<LogicalKeyboardKey, EditorCommand> byKey =
          <LogicalKeyboardKey, EditorCommand>{};
      for (final MapEntry<ShortcutActivator, EditorCommand> e
          in kEditorShortcuts.entries) {
        final SingleActivator activator = e.key as SingleActivator;
        // 只收 Ctrl 变体（Cmd 变体与它一一对应，上面那条用例已经数过）
        if (!activator.control) continue;
        byKey[activator.trigger] = e.value;
      }
      expect(byKey[LogicalKeyboardKey.keyS], EditorCommand.save);
      expect(byKey[LogicalKeyboardKey.keyF], EditorCommand.find);
      expect(byKey[LogicalKeyboardKey.keyH], EditorCommand.replace);
      expect(byKey[LogicalKeyboardKey.keyO], EditorCommand.revealInExplorer);
      expect(byKey[LogicalKeyboardKey.keyW], EditorCommand.closeTab);
      expect(
        byKey.containsKey(LogicalKeyboardKey.keyP),
        isFalse,
        reason: 'Ctrl+P 打印 v1 不做，键位不许占（分册 C §5 拍板）',
      );
    });

    test('菜单文案与快捷键提示同源：hint 就是表里那个键', () {
      // 每条命令的 hint 必须能在表里找到对应 Ctrl 变体（防"菜单写一套、绑定另一套"）
      final Map<EditorCommand, LogicalKeyboardKey> ctrlKeyOf =
          <EditorCommand, LogicalKeyboardKey>{};
      for (final MapEntry<ShortcutActivator, EditorCommand> e
          in kEditorShortcuts.entries) {
        final SingleActivator a = e.key as SingleActivator;
        if (a.control) ctrlKeyOf[e.value] = a.trigger;
      }
      for (final EditorCommand command in EditorCommand.values) {
        final LogicalKeyboardKey key = ctrlKeyOf[command]!;
        final String expected =
            'Ctrl+${key.keyLabel.toUpperCase()}';
        expect(command.hint, expected, reason: '$command');
      }
    });

    test('editorShortcutBindings：按表逐条生成，点到哪条派发哪条', () {
      final List<EditorCommand> fired = <EditorCommand>[];
      for (final EditorCommand command in EditorCommand.values) {
        EditorCommands.instance.register(
          command,
          fired.add,
          available: () => true,
        );
      }
      final Map<ShortcutActivator, VoidCallback> bindings =
          editorShortcutBindings();
      expect(bindings.length, kEditorShortcuts.length);
      for (final MapEntry<ShortcutActivator, EditorCommand> e
          in kEditorShortcuts.entries) {
        fired.clear();
        bindings[e.key]!();
        expect(fired, <EditorCommand>[e.value], reason: '${e.key}');
      }
    });
  });

  group('注册 / 注销', () {
    test('没注册时 isAvailable 为假、dispatch 返回 false（不抛）', () {
      expect(EditorCommands.instance.isAvailable(EditorCommand.save), isFalse);
      expect(EditorCommands.instance.dispatch(EditorCommand.save), isFalse);
    });

    test('注册后可派发；注销后不可；重复注册只保留一份', () {
      final List<EditorCommand> fired = <EditorCommand>[];
      void handler(EditorCommand c) => fired.add(c);

      EditorCommands.instance.register(
        EditorCommand.save,
        handler,
        available: () => true,
      );
      expect(EditorCommands.instance.isAvailable(EditorCommand.save), isTrue);
      expect(EditorCommands.instance.dispatch(EditorCommand.save), isTrue);
      expect(fired, <EditorCommand>[EditorCommand.save]);

      // 热重建 / build 会重复调 initState ⇒ register 同 handler 两次不该派发两次
      EditorCommands.instance.register(
        EditorCommand.save,
        handler,
        available: () => true,
      );
      fired.clear();
      EditorCommands.instance.dispatch(EditorCommand.save);
      expect(fired.length, 1, reason: '同一 handler 重复注册只留一份');

      EditorCommands.instance.unregister(EditorCommand.save, handler);
      expect(EditorCommands.instance.isAvailable(EditorCommand.save), isFalse);
      // 注销一个没注册的也不抛
      EditorCommands.instance.unregister(EditorCommand.find, handler);
    });

    test('available 是实时判据：每次问都重算', () {
      bool allowed = false;
      EditorCommands.instance.register(
        EditorCommand.replace,
        (EditorCommand _) {},
        available: () => allowed,
      );
      expect(EditorCommands.instance.isAvailable(EditorCommand.replace), isFalse);
      allowed = true;
      expect(EditorCommands.instance.isAvailable(EditorCommand.replace), isTrue);
    });
  });

  group('派发：只给可用的那一份（分屏 / 无 tab 等）', () {
    test('多个持有者都可用时只派给最后注册的那一个（不广播）', () {
      final List<String> fired = <String>[];
      EditorCommands.instance.register(
        EditorCommand.closeTab,
        (EditorCommand _) => fired.add('第一格'),
        available: () => true,
      );
      EditorCommands.instance.register(
        EditorCommand.closeTab,
        (EditorCommand _) => fired.add('第二格'),
        available: () => true,
      );
      expect(EditorCommands.instance.dispatch(EditorCommand.closeTab), isTrue);
      expect(
        fired,
        <String>['第二格'],
        reason: 'Ctrl+W 广播会把两个 tab 都关掉——必须只给一个',
      );
    });

    test('最后一个不可用 ⇒ 退到可用的那个；全都不可用 ⇒ false 且谁都不收到', () {
      final List<String> fired = <String>[];
      EditorCommands.instance.register(
        EditorCommand.find,
        (EditorCommand _) => fired.add('可用'),
        available: () => true,
      );
      EditorCommands.instance.register(
        EditorCommand.find,
        (EditorCommand _) => fired.add('不可用'),
        available: () => false,
      );
      expect(EditorCommands.instance.dispatch(EditorCommand.find), isTrue);
      expect(fired, <String>['可用']);

      EditorCommands.instance.unregister(
        EditorCommand.find,
        (EditorCommand _) {},
      );
      // 手动把两张都换成不可用
      fired.clear();
      EditorCommands.instance.resetForTest();
      EditorCommands.instance.register(
        EditorCommand.find,
        (EditorCommand _) => fired.add('不可用'),
        available: () => false,
      );
      expect(EditorCommands.instance.dispatch(EditorCommand.find), isFalse);
      expect(fired, isEmpty, reason: '不可用时不许"顺手做一下"');
    });

    test('注册 / 注销会通知监听者（按钮可用性跟着刷新）', () {
      int notified = 0;
      void listener() => notified++;
      EditorCommands.instance.addListener(listener);
      addTearDown(() => EditorCommands.instance.removeListener(listener));

      void handler(EditorCommand _) {}
      EditorCommands.instance.register(
        EditorCommand.find,
        handler,
        available: () => true,
      );
      expect(notified, 1);
      EditorCommands.instance.unregister(EditorCommand.find, handler);
      expect(notified, 2);
    });
  });
}
