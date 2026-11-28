/// 用户上传附件的提示词片段。
///
/// **为什么单独一个文件、且是纯函数**：这段文本在**两处**被使用——引擎装配请求
/// （`LlmAgentEngine._buildMessages`）与上下文压缩的 token 估算/摘要
/// （`CompactionService`）。两处必须逐字一致，否则会出现"估算说没超、端点说超了"
/// 这类阈值错位（项目里 `systemPromptWithWorkspace` 出于同一理由被两处共用）。
///
/// **2026-11-28 重写**（用户报「三张图 + 一个视频，agent 直接回无法查看，也没试 read」）：
/// 真机取证证明投递链路是好的（图片确实以图像块送达、模型思维链读出了图上文字），
/// 问题在**这段话的语义**——旧文案只说"已保存到工作空间，需要时用 read 读取"，
/// 模型于是把"消息里的图像块"与"附件路径清单"当成两件事，进而断言自己看不到图。
/// 现在逐条标类型，并写明三件事：图片已经随消息送达；看不到像素时先 `read` 再下结论；
/// 视频/音频/文档**本来就不能解析**，要如实说并给替代方案。
library;

import '../llm/vision_files.dart'
    show visionAttachmentExtension, visionImageExtensions;

/// 附件的工作空间相对路径列表（无有效路径的条目会被剔除）。
///
/// 只有 `path` 非空的附件才有意义：模型拿不到路径就等于拿不到文件。
List<String> attachmentPaths(List<Map<String, dynamic>>? attachments) {
  if (attachments == null || attachments.isEmpty) {
    return const <String>[];
  }
  final List<String> out = <String>[];
  for (final Map<String, dynamic> attachment in attachments) {
    final String path = (attachment['path'] ?? '').toString().trim();
    if (path.isEmpty) continue;
    out.add(path);
  }
  return out;
}

/// 视频扩展名（**不能解析画面**：不存在把它们变成模型可读内容的链路）。
const Set<String> attachmentVideoExtensions = <String>{
  'mp4',
  'mov',
  'webm',
  'mkv',
  'avi',
  'm4v',
};

/// 音频扩展名（不能解析声音）。
const Set<String> attachmentAudioExtensions = <String>{
  'mp3',
  'wav',
  'm4a',
  'ogg',
  'flac',
  'aac',
};

/// 文档类扩展名（只能按字节读，读不出正文结构）。
const Set<String> attachmentDocumentExtensions = <String>{
  'pdf',
  'doc',
  'docx',
  'xls',
  'xlsx',
  'ppt',
  'pptx',
};

/// 一条附件的**类型标签**（写进提示词，模型据此决定能不能看图 / 要不要说明）。
///
/// 空串 = 不标注（普通文本类文件，`read` 就能读）。
String attachmentKindLabel(String extension) {
  switch (extension) {
    case String ext when visionImageExtensions.contains(ext):
      return '图片';
    case String ext when attachmentVideoExtensions.contains(ext):
      return '视频，不能解析画面';
    case String ext when attachmentAudioExtensions.contains(ext):
      return '音频，不能解析声音';
    case String ext when attachmentDocumentExtensions.contains(ext):
      return '文档，只能按字节读（读不出正文结构）';
    default:
      return '';
  }
}

/// 附着在该条用户消息后面的附件说明段（空串 = 没有附件，调用方原样跳过）。
///
/// 形态（附图 + 视频时）：
/// ```
///
/// [用户上传的附件（已保存到工作空间，路径相对工作空间根）]
/// - .input/20261001/a.png（图片）
/// - .input/20261001/b.mp4（视频，不能解析画面）
/// 图片已作为图像内容随本条消息一起送达（你正在看的就是它）：先直接看图回答；
/// 若你确实看不到像素，再用 read 按上述路径读一次，然后如实说明"看到了什么 / 为什么看不到"，
/// 不要只凭文件名就说"无法查看"。
/// 视频 / 音频 / 文档：这里没有解析它们的链路，不要假装看过；如实告诉用户，
/// 并给出替代（截关键帧成图片、把内容转成文本或截图、按字节取 base64 自行核对）。
/// ```
///
/// 关键词"相对工作空间根"必须写出来：工具（read/write/grep…）的参数口径就是
/// 工作空间相对路径，与系统提示词里的《工作空间》一节一致，模型据此能直接调用。
String attachmentsPromptSuffix(List<Map<String, dynamic>>? attachments) {
  if (attachments == null || attachments.isEmpty) {
    return '';
  }
  final List<Map<String, dynamic>> usable = <Map<String, dynamic>>[
    for (final Map<String, dynamic> attachment in attachments)
      if ((attachment['path'] ?? '').toString().trim().isNotEmpty) attachment,
  ];
  if (usable.isEmpty) return '';
  final List<String> lines = <String>[];
  bool hasImage = false;
  bool hasUnreadable = false;
  for (final Map<String, dynamic> attachment in usable) {
    final String path = (attachment['path'] ?? '').toString().trim();
    final String label = attachmentKindLabel(
      visionAttachmentExtension(attachment),
    );
    if (label == '图片') hasImage = true;
    if (label.isNotEmpty && label != '图片') hasUnreadable = true;
    lines.add(label.isEmpty ? '- $path' : '- $path（$label）');
  }
  final StringBuffer buffer = StringBuffer(
    '\n\n[用户上传的附件（已保存到工作空间，路径相对工作空间根）]\n',
  );
  buffer.write(lines.join('\n'));
  if (hasImage) {
    buffer.write(
      '\n图片已作为图像内容随本条消息一起送达（你正在看的就是它）：先直接看图回答；'
      '若你确实看不到像素，再用 read 按上述路径读一次，然后如实说明"看到了什么 / '
      '为什么看不到"，不要只凭文件名就说"无法查看"。',
    );
  }
  if (hasUnreadable) {
    buffer.write(
      '\n视频 / 音频 / 文档：这里没有解析它们的链路，不要假装看过；如实告诉用户，'
      '并给出替代（截关键帧成图片、把内容转成文本或截图、按字节取 base64 自行核对）。',
    );
  }
  if (!hasImage && !hasUnreadable) {
    buffer.write('\n需要时用 read 等文件工具按上述相对路径读取。');
  }
  return buffer.toString();
}
