import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// W-5 的**护栏**：不允许再出现裸 `showMenu` / `PopupMenuButton` 直调。
///
/// 为什么需要一条扫源码的用例：菜单样式散在 13 处正是"又大又丑又慢"的根因，
/// 而这类回归没有运行时表现——下一处新菜单**看起来能用**，只是又变高变慢了一点，
/// 靠人眼与普通 widget 测试都抓不住。这条用例让它当场红。
///
/// 允许的三种形态：
/// 1. 走 `showContextMenu`（右键，弹在鼠标位置）；
/// 2. 走 `TreeMenuButton`（左键下拉，保留锚点定位与键盘导航）；
/// 3. 保留 `PopupMenuButton` 但**套同款样式常量**（`popUpAnimationStyle` 等），
///    并在上一行写 `// context-menu-ok: <理由>` —— 有些按钮一旦换掉包装层，
///    自身尺寸/树深度会变，进而影响周边布局（`mode_switch.dart` 就是活例子）。
///
/// **踩过的坑（别改回去）**：最初用 `text.contains('showMenu(')` 做匹配，
/// 结果一条都没抓到 —— 真实调用几乎都带泛型实参（`showMenu<String>(`、
/// `PopupMenuButton<String>(`），字面量里根本没有 `(` 紧跟其后的形态。
/// 这条用例因此**假绿**过一轮。现在用正则允许中间有 `<…>`，并加了扫描器自检。
void main() {
  /// UI 源码根（flutter test 的工作目录是插件根）
  final Directory libDir = Directory('lib');

  /// 唯一允许直调的文件
  const String only = 'lib/ui/widgets/context_menu.dart';

  /// `showMenu(` / `showMenu<T>(`，但**不匹配** `showContextMenu`
  final RegExp showMenuCall = RegExp(r'(?<![A-Za-z])showMenu(?:<[^;()]*>)?\s*\(');

  /// `PopupMenuButton(` / `PopupMenuButton<T>(`
  final RegExp popupMenuButtonCall =
      RegExp(r'(?<![A-Za-z])PopupMenuButton(?:<[^;()]*>)?\s*\(');

  List<File> dartFiles() => libDir
      .listSync(recursive: true)
      .whereType<File>()
      .where((File f) => f.path.endsWith('.dart'))
      .toList();

  String rel(File f) => f.path.replaceAll('\\', '/');

  /// 按行扫，跳过注释行（`/// … showMenu` 这种说明不该算违规）
  List<({int line, String text})> hits(File file, RegExp pattern) {
    final List<({int line, String text})> out = <({int line, String text})>[];
    final List<String> lines = file.readAsLinesSync();
    for (int i = 0; i < lines.length; i++) {
      final String text = lines[i];
      final String trimmed = text.trimLeft();
      if (trimmed.startsWith('//')) continue; // 注释里提到不算
      if (!pattern.hasMatch(text)) continue;
      // 豁免标记：本行或上一行写了 // context-menu-ok: 理由
      final bool exempt =
          text.contains('context-menu-ok:') ||
          (i > 0 && lines[i - 1].contains('context-menu-ok:'));
      if (exempt) continue;
      out.add((line: i + 1, text: trimmed));
    }
    return out;
  }

  test('扫描器自检：正则能认出带泛型实参的调用（防假绿）', () {
    // 这两条是真实源码里的形态；如果正则认不出它们，下面的用例会永远绿
    expect(showMenuCall.hasMatch('final x = await showMenu<String>('), isTrue);
    expect(showMenuCall.hasMatch('showMenu('), isTrue);
    expect(popupMenuButtonCall.hasMatch('return PopupMenuButton<String>('), isTrue);
    expect(popupMenuButtonCall.hasMatch('PopupMenuButton('), isTrue);
    // 但唯一的入口不能被误伤
    expect(showMenuCall.hasMatch('showContextMenu<String>('), isFalse);
    expect(popupMenuButtonCall.hasMatch('TreeMenuButton<String>('), isFalse);
  });

  test('不允许裸调 showMenu（唯一入口是 context_menu.dart 的 showContextMenu）', () {
    final List<String> offenders = <String>[];
    for (final File file in dartFiles()) {
      if (rel(file) == only) continue;
      for (final ({int line, String text}) hit in hits(file, showMenuCall)) {
        offenders.add('${rel(file)}:${hit.line}  ${hit.text}');
      }
    }
    expect(
      offenders,
      isEmpty,
      reason:
          '菜单必须走 showContextMenu（统一行高/动画/描边）。\n'
          '确实需要自己管定位的，在上一行写 // context-menu-ok: <理由>。\n'
          '违规处：\n${offenders.join('\n')}',
    );
  });

  test('不允许裸用 PopupMenuButton（走 TreeMenuButton，或套同款常量 + 豁免）', () {
    final List<String> offenders = <String>[];
    for (final File file in dartFiles()) {
      if (rel(file) == only) continue;
      for (final ({int line, String text}) hit in hits(file, popupMenuButtonCall)) {
        offenders.add('${rel(file)}:${hit.line}  ${hit.text}');
      }
    }
    expect(
      offenders,
      isEmpty,
      reason:
          '下拉菜单统一走 TreeMenuButton（同款行高/动画），'
          '否则同一个应用里会有两种菜单长相。\n'
          '确实要保留 PopupMenuButton 结构的（换包装层会影响周边布局时），'
          '套上 popUpAnimationStyle/menuPadding/elevation 并在上一行写 '
          '// context-menu-ok: <理由>。\n'
          '违规处：\n${offenders.join('\n')}',
    );
  });

  test('唯一入口本身必须真的把三个"变矮变快"的参数传下去', () {
    final String src = File(only).readAsStringSync();
    // 少传任何一个都会退回 M2 默认观感（48px / 300ms / 竖向 8）
    expect(src, contains('popUpAnimationStyle:'));
    expect(src, contains('menuPadding:'));
    expect(src, contains('elevation:'));
    expect(src, contains('kContextMenuRowHeight'));
    expect(src, contains('kContextMenuAnimation'));
    expect(
      src,
      contains('height: height ?? (subtitle == null ? kContextMenuRowHeight'),
    );
  });

  test('定值与分册 D 的表一致（改这里必须同步文档）', () {
    final String src = File(only).readAsStringSync();
    expect(src, contains('const double kContextMenuRowHeight = 28;'));
    expect(src, contains('const double kContextMenuFontSize = 13;'));
    expect(
      src,
      contains('const Duration kContextMenuDuration = Duration(milliseconds: 90);'),
    );
    expect(src, contains('const double kContextMenuElevation = 4;'));
  });
}
