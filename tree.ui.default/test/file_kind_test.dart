import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/services/code_highlight.dart';
import 'package:tree_ui_default/ui/services/file_kind.dart';

/// 插座① `FileKind`：**文件种类的唯一判定**。
///
/// 这一片（W-1）只建新文件 + 单测，不改任何调用方——所以这里的断言钉的是
/// "三张旧表合并后该有的样子"，其中一条（`.mdx`）刻意钉住了**一次行为变更**
/// （旧：树认 Markdown / 查看器认未知文本；新：两处都认 Markdown）。
///
/// 断言分四组：
/// 1. 每个 kind 至少 3 个扩展名样本（主索引 §4.1 W-1 的验收要求）；
/// 2. 边角输入：无扩展名 / 大写扩展名 / `.` 开头的隐藏文件 / Windows 反斜杠 / 完整路径；
/// 3. 能力谓词与**今天查看器的只读闸门逐条对齐**（这是 W-2"行为不变"的判据来源）；
/// 4. 与高亮语言表**同口径**（源码家族不抄第二张表）。
void main() {
  group('每种 kind 的扩展名样本', () {
    test('directory：只由 isDirectory 决定，与扩展名无关', () {
      expect(fileKindOf('src', isDirectory: true), FileKind.directory);
      expect(
        fileKindOf('weird.dart', isDirectory: true),
        FileKind.directory,
        reason: '叫 .dart 的目录也是目录',
      );
      expect(fileKindOf('src'), FileKind.unknown, reason: '没有扩展名且不是目录');
    });

    test('text：纯文本家族（不着色的那几种）', () {
      for (final String path in <String>[
        'a.txt',
        'a.log',
        'a.csv',
        'a.tsv',
        'a.rst',
        'a.text',
      ]) {
        expect(fileKindOf(path), FileKind.text, reason: path);
      }
    });

    test('markdown：md / markdown / mdx', () {
      for (final String path in <String>['a.md', 'a.markdown', 'a.mdx']) {
        expect(fileKindOf(path), FileKind.markdown, reason: path);
      }
    });

    test('svg 是独立种类（不是 image）', () {
      expect(fileKindOf('a.svg'), FileKind.svg);
      expect(fileKindOf('a.svg'), isNot(FileKind.image));
      expect(
        fileKindOf('a.svg').canEdit,
        isTrue,
        reason: 'SVG 有源码，查看器今天允许编辑',
      );
      expect(fileKindOf('a.svg').canPreview, isTrue);
    });

    test('image：查看器**能解码渲染**的位图', () {
      for (final String path in <String>[
        'a.png',
        'a.jpg',
        'a.jpeg',
        'a.gif',
        'a.bmp',
        'a.webp',
      ]) {
        expect(fileKindOf(path), FileKind.image, reason: path);
      }
    });

    test('imageOther：树认是图片，查看器不解码', () {
      for (final String path in <String>[
        'a.ico',
        'a.avif',
        'a.tif',
        'a.tiff',
        'a.heic',
        'a.psd',
      ]) {
        expect(fileKindOf(path), FileKind.imageOther, reason: path);
      }
    });

    test('pdf / office / archive / audio / video', () {
      expect(fileKindOf('a.pdf'), FileKind.pdf);
      for (final String path in <String>[
        'a.docx',
        'a.doc',
        'a.odt',
        'a.rtf',
        'a.pptx',
        'a.xlsx',
        'a.xls',
      ]) {
        expect(fileKindOf(path), FileKind.office, reason: path);
      }
      for (final String path in <String>[
        'a.zip',
        'a.tar',
        'a.tgz',
        'a.7z',
        'a.rar',
        'a.whl',
        'a.iso',
      ]) {
        expect(fileKindOf(path), FileKind.archive, reason: path);
      }
      for (final String path in <String>[
        'a.mp3',
        'a.wav',
        'a.flac',
        'a.m4a',
        'a.ogg',
      ]) {
        expect(fileKindOf(path), FileKind.audio, reason: path);
      }
      for (final String path in <String>[
        'a.mp4',
        'a.mov',
        'a.mkv',
        'a.webm',
      ]) {
        expect(fileKindOf(path), FileKind.video, reason: path);
      }
    });

    test('code：高亮表认得的语言（与 languageForPath 同口径）', () {
      for (final String path in <String>[
        'a.dart',
        'a.py',
        'a.js',
        'a.ts',
        'a.go',
        'a.rs',
        'a.c',
        'a.cpp',
        'a.java',
        'a.sh',
        'a.ps1',
        'a.sql',
        'a.json',
        'a.yaml',
        'a.toml',
        'a.html',
        'a.css',
        'a.bat',
      ]) {
        expect(fileKindOf(path), FileKind.code, reason: path);
      }
    });

    test('unknown：表里没有的扩展名', () {
      for (final String path in <String>['a.xyz', 'a.bin', 'a.qwerty']) {
        expect(fileKindOf(path), FileKind.unknown, reason: path);
      }
    });
  });

  group('边角输入', () {
    test('无扩展名 / 点开头的隐藏文件 → unknown，**不猜**', () {
      for (final String path in <String>[
        'LICENSE',
        'Makefile',
        '.gitignore',
        '.env',
        'noext',
        'a/b/c/README',
      ]) {
        expect(fileKindOf(path), FileKind.unknown, reason: path);
      }
    });

    test('大写扩展名一样认', () {
      expect(fileKindOf('A.DART'), FileKind.code);
      expect(fileKindOf('A.MD'), FileKind.markdown);
      expect(fileKindOf('A.PNG'), FileKind.image);
      expect(fileKindOf('A.PDF'), FileKind.pdf);
    });

    test('完整路径只看最后一段；Windows 反斜杠也认', () {
      expect(fileKindOf('lib/ui/main.dart'), FileKind.code);
      expect(fileKindOf(r'lib\ui\main.dart'), FileKind.code);
      expect(fileKindOf('docs/README.MD'), FileKind.markdown);
      expect(
        fileKindOf('a.b.png'),
        FileKind.image,
        reason: '最后一个点之后才是扩展名',
      );
    });

    test('空路径 → unknown（不抛）', () {
      expect(fileKindOf(''), FileKind.unknown);
    });

    test('fileExtensionOf：小写、不带点、无扩展名给空串', () {
      expect(fileExtensionOf('a.tar.gz'), 'gz');
      expect(fileExtensionOf('A.MD'), 'md');
      expect(fileExtensionOf(r'dir\a.log'), 'log');
      expect(fileExtensionOf('.gitignore'), '');
      expect(fileExtensionOf('Makefile'), '');
      expect(fileExtensionOf(''), '');
      expect(fileExtensionOf('a.b.png'), 'png');
    });
  });

  group('能力谓词与查看器今天的闸门逐条对齐', () {
    // W-2 的判据：file_viewer 的 `_documentReadOnlyReason` 今天只对
    // image / pdf / office 三类固定只读，其余（含 unknown）都还能编辑。
    test('canEdit=false 是 image / pdf / office（+ P3 起的三类二进制）', () {
      final List<FileKind> notEditable = FileKind.values
          .where((FileKind k) => !k.canEdit)
          .toList();
      expect(notEditable, <FileKind>[
        FileKind.directory,
        FileKind.image,
        FileKind.imageOther,
        FileKind.pdf,
        FileKind.office,
        FileKind.archive,
        FileKind.audio,
        FileKind.video,
      ]);
    });

    test('文本类都能编辑；二进制类都不行（P3：不再按文本兜底）', () {
      for (final FileKind kind in <FileKind>[
        FileKind.text,
        FileKind.markdown,
        FileKind.svg,
        FileKind.code,
        FileKind.unknown,
      ]) {
        expect(kind.canEdit, isTrue, reason: '$kind');
      }
      for (final FileKind kind in <FileKind>[
        FileKind.image,
        FileKind.imageOther,
        FileKind.pdf,
        FileKind.office,
        FileKind.archive,
        FileKind.audio,
        FileKind.video,
      ]) {
        expect(kind.canEdit, isFalse, reason: '$kind');
      }
    });

    test('已知的行为变更（P3）：imageOther / archive / audio / video 不再可编辑', () {
      // P2（W-2）时这条是反的：它们当时走"未知类型"的文本兜底，所以 canEdit 为真。
      // P3 给它们接上「二进制文件不支持查看」卡之后翻成 false——这是行为变更。
      for (final FileKind kind in <FileKind>[
        FileKind.imageOther,
        FileKind.archive,
        FileKind.audio,
        FileKind.video,
      ]) {
        expect(kind.canEdit, isFalse, reason: '$kind');
        expect(kind.isBinaryKind, isTrue, reason: '$kind');
      }
    });

    test('isTextual：只有 text / markdown / svg / code 是"文本格式"', () {
      for (final FileKind kind in <FileKind>[
        FileKind.text,
        FileKind.markdown,
        FileKind.svg,
        FileKind.code,
      ]) {
        expect(kind.isTextual, isTrue, reason: '$kind');
      }
      for (final FileKind kind in <FileKind>[
        FileKind.directory,
        FileKind.image,
        FileKind.imageOther,
        FileKind.pdf,
        FileKind.office,
        FileKind.archive,
        FileKind.audio,
        FileKind.video,
        FileKind.unknown,
      ]) {
        expect(kind.isTextual, isFalse, reason: '$kind');
      }
    });

    test('canPreview：markdown / svg / image / pdf', () {
      expect(FileKind.markdown.canPreview, isTrue);
      expect(FileKind.svg.canPreview, isTrue);
      expect(FileKind.image.canPreview, isTrue);
      expect(FileKind.pdf.canPreview, isTrue);
      for (final FileKind kind in <FileKind>[
        FileKind.text,
        FileKind.code,
        FileKind.office,
        FileKind.archive,
        FileKind.audio,
        FileKind.video,
        FileKind.unknown,
      ]) {
        expect(kind.canPreview, isFalse, reason: '$kind');
      }
    });

    test('hasThumbnail：图片 / SVG / 视频', () {
      expect(FileKind.image.hasThumbnail, isTrue);
      expect(FileKind.svg.hasThumbnail, isTrue);
      expect(FileKind.video.hasThumbnail, isTrue);
      expect(FileKind.pdf.hasThumbnail, isFalse, reason: 'PDF 首屏走 pdfrx，不出缩略图');
      expect(FileKind.audio.hasThumbnail, isFalse, reason: '音频封面来自 P5 的 MediaProbe');
      expect(FileKind.text.hasThumbnail, isFalse);
    });

    test('isBinaryKind：媒体与容器类，不包括 svg（XML 文本）与 unknown', () {
      for (final FileKind kind in <FileKind>[
        FileKind.image,
        FileKind.imageOther,
        FileKind.pdf,
        FileKind.office,
        FileKind.archive,
        FileKind.audio,
        FileKind.video,
      ]) {
        expect(kind.isBinaryKind, isTrue, reason: '$kind');
      }
      for (final FileKind kind in <FileKind>[
        FileKind.text,
        FileKind.markdown,
        FileKind.svg,
        FileKind.code,
        FileKind.unknown,
      ]) {
        expect(kind.isBinaryKind, isFalse, reason: '$kind');
      }
    });

    test('每种 kind 都有非空中文名，且两两不同', () {
      final List<String> labels = FileKind.values
          .map((FileKind k) => k.label)
          .toList();
      for (final String label in labels) {
        expect(label.trim(), isNotEmpty);
      }
      expect(labels.toSet().length, labels.length, reason: '名字要能区分种类');
    });
  });

  group('与高亮语言表同口径（源码家族不抄第二张表）', () {
    test('languageForPath 认得的扩展名，fileKindOf 一定不是 unknown/text', () {
      const List<String> extensions = <String>[
        'dart', 'py', 'pyw', 'js', 'mjs', 'cjs', 'jsx', 'ts', 'tsx',
        'java', 'kt', 'kts', 'cs', 'swift', 'go', 'rs', 'c', 'h', 'cc',
        'cpp', 'cxx', 'hpp', 'hh', 'sh', 'bash', 'zsh', 'fish', 'ps1',
        'psm1', 'sql', 'json', 'jsonl', 'yaml', 'yml', 'toml', 'ini',
        'cfg', 'conf', 'env', 'properties', 'html', 'htm', 'xml', 'vue',
        'css', 'scss', 'sass', 'less', 'bat', 'cmd',
      ];
      for (final String ext in extensions) {
        expect(
          fileKindOf('a.$ext'),
          FileKind.code,
          reason: 'a.$ext 高亮认得，种类也该认成源码',
        );
      }
    });

    test('反过来：判成 text / markdown / svg 的扩展名，高亮表一律给 plain 或专用语言', () {
      // 纯文本家族高亮给 plain（不着色），这是有意的：种类说"是文本"，
      // 高亮说"没有词法"——两件事，不是矛盾。
      for (final String ext in <String>['txt', 'log', 'csv', 'rst']) {
        expect(languageForPath('a.$ext').id, 'plain', reason: ext);
      }
      // markdown 今天不着色（plain），这是既有行为
      expect(languageForPath('a.md').id, 'plain');
      // svg 按 html 家族着色（既有行为，`_language` 走 languageForPath）
      expect(languageForPath('a.svg').id, 'html');
    });
  });

  group('纯函数', () {
    test('同一输入给同一个结果', () {
      expect(fileKindOf('a/b/c.dart'), fileKindOf('a/b/c.dart'));
      expect(
        fileKindOf('a/b/c.dart'),
        fileKindOf('x/y/c.DART'),
        reason: '扩展名判定与目录、大小写无关',
      );
    });

    test('已知的行为变更：.mdx 从"树认 md / 查看器认未知"统一成 Markdown', () {
      expect(fileKindOf('a.mdx'), FileKind.markdown);
      expect(
        fileKindOf('a.mdx').canPreview,
        isTrue,
        reason: '统一后 .mdx 在查看器里多了"预览 / 源码"切换（行为变更，见 CHANGELOG）',
      );
    });
  });
}
