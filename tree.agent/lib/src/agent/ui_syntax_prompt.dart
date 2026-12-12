/// **UI 渲染能力段**：把 UI 插件申报的"界面认哪些 Markdown / LaTeX 写法"读出来，
/// 拼成系统提示词的一节（用户 2026-12-12：UI 留接口，别把语法硬编码进 agent）。
///
/// 数据来源：`<数据根>/config/ui_render_syntax.json`，由 UI 插件在启动时写
/// （`plugins/tree.ui.default/lib/ui/text/render_syntax.dart` 的
/// `writeRenderSyntaxFile`）。**本文件不维护任何语法清单**——只读、只渲染。
///
/// 三条口径：
/// 1. **缺失 / 版本不认识 / 坏 JSON ⇒ 一句极短兜底**（"UI 渲染能力未声明，按通用
///    Markdown 写"）。绝不猜语法名：猜出来的清单会和真实渲染器漂，比没有更糟。
/// 2. **确定性**：同一份文件永远渲染出同一段字节（键序固定、不掺时间戳）——
///    系统提示词按会话钉住，字节一变就废掉整条前缀缓存（known-issues #8）。
/// 3. **不读盘**：与 `specIndexProvider` / `memorySectionProvider` 同款，
///    这里只读缓存；真正的读盘在 `promptStatePrewarm` 里 await（见
///    `agent_runtime.dart` 的接线）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 数据根里 UI 申报的文件名（与 UI 侧 `kUiRenderSyntaxFile` 同值）。
const String kUiRenderSyntaxFile = 'ui_render_syntax.json';

/// 认得的契约版本（UI 侧 `kUiRenderSyntaxVersion`）。更高版本按"不认识"处理。
const int kSupportedUiRenderSyntaxVersion = 1;

/// 一条"支持的写法"（只留渲染提示词需要的两个字段）。
class UiSyntaxItem {
  const UiSyntaxItem(this.syntax, this.meaning);

  final String syntax;
  final String meaning;
}

/// 解析出来的一份能力清单。
class UiRenderSyntaxSnapshot {
  const UiRenderSyntaxSnapshot({
    required this.pluginId,
    required this.pluginVersion,
    required this.blocks,
    required this.inlines,
    required this.latex,
    required this.latexUnsupported,
    required this.codeLanguages,
    required this.notes,
  });

  final String pluginId;
  final String pluginVersion;
  final List<UiSyntaxItem> blocks;
  final List<UiSyntaxItem> inlines;
  final List<UiSyntaxItem> latex;
  final List<String> latexUnsupported;
  final List<String> codeLanguages;
  final List<String> notes;

  /// 从 UI 写的 JSON 解析；**看不懂就返回 null**（调用方走兜底），绝不半信半疑地用。
  ///
  /// 宽容读法与站点/插件的既有口径一致：缺字段按空处理，但 `version` 必须是我们
  /// 认得的——未知版本意味着字段语义可能变了，照读只会骗模型。
  static UiRenderSyntaxSnapshot? tryParse(String text) {
    if (text.trim().isEmpty) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return null; // 半份 JSON（写到一半崩了）：宁可不用
    }
    if (decoded is! Map) return null;
    final Map<dynamic, dynamic> json = decoded;
    final int version = (json['version'] as num?)?.toInt() ?? 0;
    if (version <= 0 || version > kSupportedUiRenderSyntaxVersion) return null;
    final List<UiSyntaxItem> blocks = _itemsOf(json['blocks']);
    final List<UiSyntaxItem> inlines = _itemsOf(json['inlines']);
    final List<UiSyntaxItem> latex = _itemsOf(json['latex']);
    // 一条都没有 = 那份文件没意义（空清单只会让提示词说"什么都不支持"）。
    if (blocks.isEmpty && inlines.isEmpty && latex.isEmpty) return null;
    return UiRenderSyntaxSnapshot(
      pluginId: '${json['plugin_id'] ?? ''}'.trim(),
      pluginVersion: '${json['plugin_version'] ?? ''}'.trim(),
      blocks: blocks,
      inlines: inlines,
      latex: latex,
      latexUnsupported: _stringsOf(json['latex_unsupported']),
      codeLanguages: _stringsOf(json['code_languages']),
      notes: _stringsOf(json['notes']),
    );
  }

  static List<UiSyntaxItem> _itemsOf(Object? raw) {
    if (raw is! List) return const <UiSyntaxItem>[];
    final List<UiSyntaxItem> out = <UiSyntaxItem>[];
    for (final Object? item in raw) {
      if (item is! Map) continue;
      final String syntax = '${item['syntax'] ?? ''}'.trim();
      if (syntax.isEmpty) continue;
      out.add(UiSyntaxItem(syntax, '${item['meaning'] ?? ''}'.trim()));
    }
    return out;
  }

  static List<String> _stringsOf(Object? raw) {
    if (raw is! List) return const <String>[];
    return <String>[
      for (final Object? item in raw)
        if ('${item ?? ''}'.trim().isNotEmpty) '${item ?? ''}'.trim(),
    ];
  }
}

/// 数据根里那份文件的绝对路径。
String uiRenderSyntaxPath(String dataRoot) =>
    p.join(dataRoot, 'config', kUiRenderSyntaxFile);

/// 读一份快照（IO）。文件不存在 / 读失败 / 解析失败 ⇒ null。
Future<UiRenderSyntaxSnapshot?> readUiRenderSyntax(String dataRoot) async {
  final String root = dataRoot.trim();
  if (root.isEmpty) return null;
  try {
    final File file = File(uiRenderSyntaxPath(root));
    if (!await file.exists()) return null;
    return UiRenderSyntaxSnapshot.tryParse(await file.readAsString());
  } catch (_) {
    return null; // 读不到就是"没有"：不打断提示词拼装
  }
}

/// 把一条写法包成"可读的引用"。
///
/// 为什么不能无条件用反引号：围栏代码块的写法本身含反引号（```` ```dart ````），
/// 再包一层会变成四个反引号（```` `````dart` ````），提示词里读起来像乱码。
/// 含反引号时改用「」——中文正文里不歧义，模型也不会把它当成代码定界符。
String _quoteSyntax(String syntax) {
  if (syntax.contains('`')) return '「$syntax」';
  return '`$syntax`';
}

/// 把一份快照渲染成提示词段落。
///
/// [snapshot] 为 null ⇒ 一句兜底（**不含任何具体语法名**，因为真源不在我们手里）。
/// 非空 ⇒ 列出块级 / 行内 / 公式三组写法 + 负面清单 + 代码语言标识。
///
/// **字节确定性**：只依赖 [snapshot] 的内容，不掺时间 / 不掺路径。
String uiSyntaxSection(UiRenderSyntaxSnapshot? snapshot) {
  if (snapshot == null) {
    return '\n\n## UI 渲染能力（未声明）\n\n'
        '本机的界面插件还没有申报它能渲染哪些语法。按通用 Markdown 写即可：'
        '标题 / 列表 / 围栏代码块 / 引用 / 表格 / 链接都能排；'
        '公式（`\$…\$`）与其它扩展语法**未经验证**，不要依赖它们传达关键信息。';
  }
  final StringBuffer out = StringBuffer('\n\n## UI 渲染支持的语法\n');
  out.write('（由界面插件 ${snapshot.pluginId.isEmpty ? '（未署名）' : snapshot.pluginId}');
  if (snapshot.pluginVersion.isNotEmpty) {
    out.write(' ${snapshot.pluginVersion}');
  }
  out.write(' 申报；这里没列出的写法不要用）\n');

  void section(String title, List<UiSyntaxItem> items) {
    if (items.isEmpty) return;
    out.write('\n**$title**\n');
    for (final UiSyntaxItem item in items) {
      out.write('- ${_quoteSyntax(item.syntax)}');
      if (item.meaning.isNotEmpty) out.write('：${item.meaning}');
      out.write('\n');
    }
  }

  section('块级', snapshot.blocks);
  section('行内', snapshot.inlines);
  section('公式（LaTeX）', snapshot.latex);

  if (snapshot.codeLanguages.isNotEmpty) {
    out.write('\n**代码块语言标识**（围栏后写这些词才有高亮；不写也能排，纯文本样式）\n');
    out.write('- ${snapshot.codeLanguages.join(' / ')}\n');
  }
  if (snapshot.latexUnsupported.isNotEmpty) {
    out.write('\n**不支持**（写了会按原文显示，别指望它排版）\n');
    for (final String item in snapshot.latexUnsupported) {
      out.write('- $item\n');
    }
  }
  if (snapshot.notes.isNotEmpty) {
    out.write('\n**注意**\n');
    for (final String note in snapshot.notes) {
      out.write('- $note\n');
    }
  }
  return out.toString().trimRight();
}
