/// 文件种类**唯一判定**（插座①）。
///
/// 为什么要有这个文件：同一件事（"这个扩展名是什么文件"）在本仓曾被**三张表**各说
/// 各话——查看器的 `_FileType` + 5 张 `const List`（`file_viewer.dart` 行 26~93）、
/// 树图标 3 个 `Set`（`file_tree_icon.dart` 的 `_imageExtensions` /
/// `_archiveExtensions` / `_textExtensions`）、以及 files 插件自己那份
/// （`local_files.dart` 的 `nonTextExtensions` / `imageExtensions`，不在本插件内）。
/// 三份表迟早会漂（已经漂了：`.mdx` 树里算 Markdown、查看器里算未知文本；
/// `.svg` 树里是图片图标、查看器里是可预览可编辑的 SVG）。
///
/// 所以这里收成**一份扩展名表 + 一个纯函数**，两个消费者各自"投影"成自己要的形状：
/// - 查看器只要"怎么渲染 / 能不能编辑"（[FileKindCapabilities]）；
/// - 树图标只要"画哪个形状"（[FileTreeKind] 由 `fileTreeVisualFor` 决定，
///   它的扩展名判断改读本文件）。
///
/// **降级契约**（主索引 §1 反补丁纪律 (b)）：解析不出 = [FileKind.unknown]，
/// 调用方一律走它**原本就有**的"当文本看"分支——绝不返回 null 让调用方崩，
/// 也绝不画"看着能点却没反应"的东西（未知类型今天就是可编辑的纯文本）。
///
/// 纯函数、无 IO、无 Flutter 依赖（只借 [languageForPath] 的语言表，单一事实来源：
/// 高亮认得的语言，种类判定也认得，不再抄第二张源码扩展名表）。
library;

import 'code_highlight.dart';

/// 文件种类（语义种类，不是"图标家族"）。
///
/// 取值口径：**每种取值都必须对应一组能力上真正不同的处理**，否则它就只是名字。
/// 例如 `.py` 与 `.js` 都是 [code]（查看器一视同仁：按语言着色 + 可编辑），
/// 而 `.png` 与 `.psd` 分成 [image] / [imageOther]——前者查看器能解码显示，
/// 后者只认得"是图片"（今天按文本兜底，见 [FileKindCapabilities.canEdit] 的说明）。
enum FileKind {
  /// 目录（[fileKindOf] 必须显式传 `isDirectory: true` 才可能得到它）
  directory,

  /// 纯文本家族：`.txt` / `.log` / `.csv` / `.tsv` / `.rst` …
  ///
  /// 与 [code] 的分界是"有没有专门的词法"：纯文本不着色，源码按语言着色。
  text,

  /// Markdown 家族：`.md` / `.markdown` / `.mdx`（可切"预览 / 源码"）
  markdown,

  /// SVG：既是图片（矢量）又有源码，查看器可预览可编辑
  svg,

  /// 位图图片，查看器**能解码渲染**：`.png` / `.jpg` / `.jpeg` / `.gif` / `.bmp` / `.webp`
  image,

  /// 其它图片格式：`.ico` / `.avif` / `.tif` / `.tiff` / `.heic` / `.psd`
  ///
  /// 树里与 [image] 同一个图标（"是图片"这个事实对用户成立），但查看器今天**不解码**
  /// 它们、按文本兜底——这条偏差是**已知且有意保留**的（P2 的判据是行为逐字节不变），
  /// 由 P3 的"二进制 / 不可预览卡"一并收口。
  imageOther,

  /// PDF（查看器用 pdfrx 渐进渲染，只读）
  pdf,

  /// Office 文档（复杂格式，只给信息卡 + 下载）
  office,

  /// 压缩包（只给信息卡；今天查看器按文本兜底，P3 收口）
  archive,

  /// 音频（P5 的内嵌卡要读时长 / 封面，今天查看器按文本兜底）
  audio,

  /// 视频（同上；不内嵌播放，只出卡）
  video,

  /// 源码 / 配置（高亮表认得的语言，见 [languageForPath]）
  code,

  /// 认不出来：无扩展名、`.` 开头的隐藏文件、以及表里没有的扩展名
  unknown,
}

/// 位图：查看器**能解码渲染**的那几种。
const Set<String> kImageExtensions = <String>{
  'png', 'jpg', 'jpeg', 'gif', 'bmp', 'webp',
};

/// 其它图片格式：树认它是图片，查看器不解码（见 [FileKind.imageOther]）。
///
/// 注意 `svg` **不在这里**（它有独立的 [FileKind.svg]：可预览、可编辑源码）。
const Set<String> kOtherImageExtensions = <String>{
  'ico', 'avif', 'tif', 'tiff', 'heic', 'psd',
};

/// 矢量图（独立种类：图片家族 + 有源码）
const Set<String> kSvgExtensions = <String>{'svg'};

/// PDF
const Set<String> kPdfExtensions = <String>{'pdf'};

/// Office 文档（查看器只给信息卡，不获取内容）
const Set<String> kOfficeExtensions = <String>{
  'docx', 'doc', 'odt', 'rtf', 'pptx', 'xlsx', 'xls',
};

/// 压缩包
const Set<String> kArchiveExtensions = <String>{
  'zip', 'tar', 'gz', 'tgz', 'bz2', 'xz', 'zst', '7z', 'rar', 'jar', 'war',
  'whl', 'deb', 'rpm', 'dmg', 'iso',
};

/// Markdown 家族。
///
/// `mdx` 归这里（它本来就是 Markdown + JSX）：2026-12-13 三表合一之前，树认它是
/// Markdown、查看器认它是未知文本——两处不一致本身是漂移，合并时取"它是什么"的
/// 事实口径。副作用：`.mdx` 在查看器里多了"预览 / 源码"切换（**行为变更一条**，
/// 见 CHANGELOG 1.0.25+1）。
const Set<String> kMarkdownExtensions = <String>{'md', 'markdown', 'mdx'};

/// 纯文本家族（不含源码：源码走 [languageForPath]）
const Set<String> kTextExtensions = <String>{
  'txt', 'log', 'text', 'csv', 'tsv', 'rst',
};

/// 音频
const Set<String> kAudioExtensions = <String>{
  'mp3', 'wav', 'flac', 'm4a', 'aac', 'ogg', 'wma', 'opus',
};

/// 视频
const Set<String> kVideoExtensions = <String>{
  'mp4', 'mov', 'avi', 'mkv', 'webm', 'm4v', 'wmv', 'flv',
};

/// 取路径的扩展名：**小写、不带点**；没有扩展名（含 `.gitignore` 这种点开头的名字）
/// 返回空串。
///
/// 与 [languageForPath] 同口径（Windows 反斜杠也认、只看最后一段）——
/// 这里单独导出一份，是因为"路径 → 扩展名"这件事在查看器 / 树 / 高亮三处各写过一遍。
String fileExtensionOf(String path) {
  final String name = path.replaceAll('\\', '/').split('/').last.toLowerCase();
  final int dot = name.lastIndexOf('.');
  // dot <= 0：没有扩展名，或 `.gitignore` 这类"点开头"的名字（那不是扩展名）
  return dot <= 0 ? '' : name.substring(dot + 1);
}

/// 路径 → [FileKind]（**纯函数**，全站唯一判定）。
///
/// 判定顺序（**文本白名单不优先、媒体优先**，与树图标的既有顺序一致，
/// 因为"这是什么文件"由内容格式决定，"能不能当文本编辑"是下游的事）：
/// 目录 → 位图 → SVG → 其它图片 → PDF → Office → 压缩包 → Markdown → 纯文本
/// → 音视频 → 源码（[languageForPath]）→ [FileKind.unknown]。
///
/// [isDirectory] 为真时直接返回 [FileKind.directory]（目录不参与扩展名判定）。
FileKind fileKindOf(String path, {bool isDirectory = false}) {
  if (isDirectory) return FileKind.directory;
  final String ext = fileExtensionOf(path);
  if (ext.isEmpty) return FileKind.unknown;

  if (kImageExtensions.contains(ext)) return FileKind.image;
  if (kSvgExtensions.contains(ext)) return FileKind.svg;
  if (kOtherImageExtensions.contains(ext)) return FileKind.imageOther;
  if (kPdfExtensions.contains(ext)) return FileKind.pdf;
  if (kOfficeExtensions.contains(ext)) return FileKind.office;
  if (kArchiveExtensions.contains(ext)) return FileKind.archive;
  if (kMarkdownExtensions.contains(ext)) return FileKind.markdown;
  if (kTextExtensions.contains(ext)) return FileKind.text;
  if (kAudioExtensions.contains(ext)) return FileKind.audio;
  if (kVideoExtensions.contains(ext)) return FileKind.video;
  // 源码 / 配置：**复用高亮表**（认不出的扩展开名 → plain，落到 unknown）
  if (languageForPath(path).id != 'plain') return FileKind.code;
  return FileKind.unknown;
}

/// [FileKind] 的能力谓词。
///
/// 这些是**种类层面**的答案（"这类文件能不能……"），不含内容层面的事实：
/// 被截断的大文件、内容含 NUL 的二进制、外部显式 `readOnly`——那三条是运行时才知道的，
/// 由查看器在加载完之后另判（见 lib/README.md 不变量 12）。
extension FileKindCapabilities on FileKind {
  /// 种类**本身是不是文本格式**（纯文本 / Markdown / SVG / 源码）。
  ///
  /// 与 [canEdit] 的分界：[unknown] 不是文本格式，但它今天按文本兜底打开
  /// 与 [canEdit] 的分界：[unknown] 不是文本格式，但它按文本兜底打开
  /// （所以 [canEdit] 为真）；[imageOther] / [archive] / [audio] / [video] 不是文本
  /// 格式，P3 起也不再按文本打开。
  bool get isTextual => switch (this) {
    FileKind.text ||
    FileKind.markdown ||
    FileKind.svg ||
    FileKind.code => true,
    _ => false,
  };

  /// 种类层面**能不能编辑**：与查看器的只读闸门逐条对齐
  /// （图片 / PDF / Office 不可编辑，见 lib/README.md 不变量 12）。
  ///
  /// **P3 之后（2026-12-13）**：[imageOther] / [archive] / [audio] / [video] 也翻成
  /// `false` —— 查看器对它们不再按文本兜底渲染，而是给「二进制文件不支持查看」卡
  /// （不变量 42）。这是一次**行为变更**（它们以前会被渲染成一屏乱码文本），
  /// 不是重构；`test/file_kind_test.dart` 的对应断言同步改了。
  bool get canEdit => switch (this) {
    FileKind.directory ||
    FileKind.image ||
    FileKind.imageOther ||
    FileKind.pdf ||
    FileKind.office ||
    FileKind.archive ||
    FileKind.audio ||
    FileKind.video => false,
    _ => true,
  };

  /// 查看器能不能把内容**渲染出来**（而不是只给源码或信息卡）
  bool get canPreview => switch (this) {
    FileKind.markdown || FileKind.svg => true, // 可切"预览 / 源码"
    FileKind.image || FileKind.pdf => true, // 直接渲染
    _ => false,
  };

  /// 能不能出缩略图 / 封面（内嵌卡、附件卡用）
  bool get hasThumbnail => switch (this) {
    FileKind.image || FileKind.svg || FileKind.video => true,
    _ => false,
  };

  /// 是不是**二进制格式**（不能当文本编辑，也不能按行分块读）。
  ///
  /// `svg` 是 XML 文本，不算二进制；`unknown` 要读内容才知道（不算）。
  bool get isBinaryKind => switch (this) {
    FileKind.image ||
    FileKind.imageOther ||
    FileKind.pdf ||
    FileKind.office ||
    FileKind.archive ||
    FileKind.audio ||
    FileKind.video => true,
    _ => false,
  };

  /// 中文类型名（悬停提示 / 内嵌卡标题用）。
  ///
  /// 与树图标的 label 不是同一件事：树的 label 是"图标这条长什么样"的说明
  /// （`Dart 文件` / `Shell 脚本`），这里是**种类**的名字。两处都从本文件取名字时，
  /// 树那边由 `fileTreeVisualFor` 自己给更细的名字（它要区分 dart/python/shell…）。
  String get label => switch (this) {
    FileKind.directory => '文件夹',
    FileKind.text => '文本',
    FileKind.markdown => 'Markdown',
    FileKind.svg => 'SVG',
    FileKind.image => '图片',
    FileKind.imageOther => '图片（不支持预览）',
    FileKind.pdf => 'PDF',
    FileKind.office => 'Office 文档',
    FileKind.archive => '压缩包',
    FileKind.audio => '音频',
    FileKind.video => '视频',
    FileKind.code => '源码',
    FileKind.unknown => '未知类型',
  };
}
