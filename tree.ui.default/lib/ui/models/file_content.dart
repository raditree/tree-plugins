/// 文件内容 + 元信息（编辑要用它做「外部改动」检测：见 ApiService.saveFileContent 的 ifSize）。
///
/// 为什么单独一个类型：老的 `getFileContent` 只回字符串，把 `size` 与
/// `truncated`（大文件只回前一段）都丢了——编辑一旦不知道这两个，就会把
/// 「只读到一半的内容」当全文写回去，直接把文件毁掉。
class FileContentInfo {
  const FileContentInfo({
    required this.content,
    required this.size,
    this.truncated = false,
    this.path = '',
    this.startLine = 1,
    this.totalLines = 0,
    this.binary = false,
    this.encoding = 'utf-8',
  });

  /// 文件内容（二进制/图片按既有口径 base64；这里只用纯文本那条路）
  final String content;

  /// 文件**真实**字节数（不是 [content] 的长度）
  final int size;

  /// 内容是否被截断（大文件只回前一段）——截断的内容**不允许编辑保存**
  final bool truncated;

  /// 工作空间相对路径（核心回显）
  final String path;

  /// 本次内容的起始行（1 基）。分块浏览时是"这一块从第几行开始"
  final int startLine;

  /// 文件总行数（0 = 插件没给，只可能出现在不带行参数的老路径上）
  final int totalLines;

  /// 插件判定的"是二进制"（前 4 KB 探到 NUL）。
  ///
  /// **前端不再自己重扫字节**：分块浏览时手上只有一段，扫一段没有 NUL 不代表整份没有
  /// （docs/tmarkdown/C-file-explorer.md §4 的判定顺序）。
  final bool binary;

  /// [content] 的编码：`base64`（图片走的这条）/ `utf-8`（其余）。
  ///
  /// **为什么 P5 才补上这个字段**：文件面板一直只读 `content` 当文本，编码无所谓；
  /// 但 `MediaProbe`（音频时长 / 封面）要拿**原始字节**去解析容器头，而
  /// `content` 对非图片是"文本"形态——插件先试 `utf8.decode`、失败退 `latin1.decode`，
  /// 两条分支的还原方式不同。插件一直在回这个字段（`local_files.dart` 的
  /// `_contentJson`），只是前端把它丢了；这里补上，还原逻辑见
  /// `ui/services/media_probe.dart` 的 `mediaBytesOf`（**不是**自己重解一遍文本）。
  final String encoding;

  /// 内容是否完整（不截断时才好编辑）
  bool get complete => !truncated;
}
