/// Markdown 里的 href → "这是不是一个可以内嵌 / 打开的工作区文件"（P5 的判定出口）。
///
/// 为什么单独一个文件：同一个问题（"这个 href 是工作区路径还是外部链接"）在 P5 里有
/// **三个**消费者——解析侧（决定产 `MdEmbed` 还是退化成 `MdLink`）、渲染侧（决定出卡片还是
/// 一行文本）、链接侧（`[文字](p)` 的可点行为）。三处各写一份就必然漂（本仓"三套扩展名表"
/// 的教训，见 `lib/README.md` 不变量 40），所以收成一个纯函数。
///
/// **纯函数、不碰 IO、不碰工作区**：它只回答"语法上像不像文件路径"，
/// "这个路径在当前工作区里能不能打开"由 `FileOpenRequest.resolve` 回答（那里才知道
/// 工作区根、才知道是否越界）。两层分工是硬的：解析结果要按原文记忆化（见
/// `block_parser.dart` 的 `parseMarkdownMemo`），一旦混进工作区状态就缓存错了。
library;

/// 带 scheme 的 URL（`http:` / `https:` / `mailto:` …）与页内锚点（`#小节`）一律返回 null：
/// 本仓没有外部打开器，也不该悄悄联网（主索引 §7「本轮不做」）。
///
/// 这里**不判目录**、不判空 label —— 那是 [embeddablePathOf] 的事。
String? linkPathOf(String href) {
  final String raw = _stripWrappers(href.trim());
  if (raw.isEmpty || raw.startsWith('#')) return null;
  // Windows 盘符绝对路径（`E:\work\a.md`）在 `Uri` 眼里像 scheme `e:`，
  // 但它其实是路径（`FileOpenRequest` 支持工作区内的绝对路径），所以先认盘符。
  if (_isWindowsAbsolute(raw)) return raw;
  final Uri? uri = Uri.tryParse(raw);
  if (uri != null && uri.hasScheme) return null;
  // `docs/a.md#小节` / `docs/a.md?x=1`：只取路径部分（`Uri.path` 已做百分号解码）
  final String path = _stripWrappers(
    (uri != null && uri.path.isNotEmpty) ? uri.path : raw,
  );
  return path.isEmpty ? null : path;
}

/// `[](路径)` / `![](路径)` 能不能**内嵌成卡片**：能就给可打开的路径，不能给 null。
///
/// 在 [linkPathOf] 之上再加两条（都是"出卡片"这个形态特有的约束）：
/// 1. **目录不出卡**（`docs/` 这类以 `/` 结尾的）：卡片是"一个文件"的形状，
///    目录点了也没有可看的内容，所以让它保持今天的一行文本；
/// 2. 归一化后为空 ⇒ 不出卡（`[](.)` 这类写法）。
///
/// 外部链接 / 锚点在 [linkPathOf] 已经挡掉，这里不再重写一遍（单一事实来源）。
String? embeddablePathOf(String href) {
  final String? path = linkPathOf(href);
  if (path == null) return null;
  final String normalized = path.replaceAll('\\', '/');
  if (normalized.isEmpty || normalized.endsWith('/')) return null;
  return path;
}

/// 去掉包裹的反引号 / 引号 / 尖括号（`` `a.md` ``、`"a.md"`、`<a.md>`）。
///
/// 与 `FileOpenRequest._stripWrappers` 同口径，**只做解析层的容错**：
/// 权威归一化（`.`/`..` 折叠、越界判定）仍在 `FileOpenRequest.resolve` 里做一次，
/// 这里不复制那套逻辑，也绝不自己拼绝对路径。
String _stripWrappers(String value) {
  String out = value;
  for (int i = 0; i < 2; i++) {
    if (out.length >= 2 &&
        ((out.startsWith('`') && out.endsWith('`')) ||
            (out.startsWith('"') && out.endsWith('"')) ||
            (out.startsWith("'") && out.endsWith("'")) ||
            (out.startsWith('<') && out.endsWith('>')))) {
      out = out.substring(1, out.length - 1).trim();
    }
  }
  return out;
}

bool _isWindowsAbsolute(String raw) =>
    raw.length >= 2 &&
    raw.codeUnitAt(1) == 0x3A && // ':'
    ((raw.codeUnitAt(0) >= 0x41 && raw.codeUnitAt(0) <= 0x5A) || // A-Z
        (raw.codeUnitAt(0) >= 0x61 && raw.codeUnitAt(0) <= 0x7A)); // a-z
