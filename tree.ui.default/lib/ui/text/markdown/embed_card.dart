/// 内嵌文件卡 / 内嵌预览（P5 的 T3-2 / T3-3：`[](路径)` 与 `![](路径)` 的渲染侧）。
///
/// 一张卡承担三种形态，**按 [FileKind] 取档**（不是按"元信息拿到了没有"取档——
/// 后者是异步的，卡会在信息到达的瞬间变高，而中栏是反向列表 + 补白模型，
/// 一行变高就会把视界顶走，见 `docs/scroll-jitter-fix-plan.md`）：
///
/// | 档 | 行数 | 触发 | 长什么样 |
/// | --- | --- | --- | --- |
/// | 紧凑 | 2 | 种类未知 | 图标 + 文件名 |
/// | 标准 | 3 | 其余文件卡 | 图标 + 文件名 / `大小 · 种类` |
/// | 媒体 | 4 | `![]()` 且是图片 / 视频 / 音频 | 缩略图或封面 + 文件名 / 元信息 |
///
/// ## 三级降级（绝不画"看着能点却没反应"的东西）
///
/// 1. **路径**解析不出（外链 / 越界 / 目录）⇒ 在 `render.dart` 就退化成一行的文本，
///    根本不会构造本控件；
/// 2. **元信息**拿不到（目录没回、文件不在了）⇒ 卡片只显示文件名，
///    **不显示假大小**（`FileMeta.hasSize`）；
/// 3. **媒体信息**拿不到（时长 / 封面）⇒ 媒体区退化成大图标，行数不变
///    （行数变了一切补白都要重算，见上）。
///
/// 点击语义全站统一：**在右栏文件窗打开**（`FileOpenRequest`）。视频不内嵌播放
/// （用户 2026-12-07 拍板），卡上只有一枚播放角标作提示；真正"用默认程序打开"的
/// 入口在查看器那张卡的按钮上（`file_viewer.dart`），本卡不复制第二个入口——
/// 复制入口就是下一次漂移的种子。
library;

import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../app_radius.dart';
import '../../services/file_kind.dart';
import '../../services/file_meta_cache.dart';
import '../../services/file_open_request.dart';
import '../../services/media_probe.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/file_tree_icon.dart';
import 'ast.dart';
import 'styles.dart';

/// 卡的宽度上限：正文很宽（全屏 2000px）时一张卡拉满整行反而难读，
/// 与「表格单元格 360」是同一类理由。
const double kEmbedMaxWidth = 420;

/// 内嵌卡的**档位**（行数）。标尺（`metrics.dart`）读它算高度，渲染读它排版。
enum MdEmbedTier {
  /// 2 行：种类未知（无扩展名 / 点开头的隐藏文件）
  compact,

  /// 3 行：普通文件卡
  standard,

  /// 4 行：图片缩略图 / 视频封面 / 音频
  media,
}

/// 一个种类 + 是否"想内嵌预览" ⇒ 档位（**纯函数**，渲染与标尺共用）。
MdEmbedTier embedTierOf(FileKind kind, {required bool image}) {
  if (!image) {
    return kind == FileKind.unknown ? MdEmbedTier.compact : MdEmbedTier.standard;
  }
  return switch (kind) {
    FileKind.image || FileKind.video || FileKind.audio => MdEmbedTier.media,
    // `![](路径)` 指向一个非媒体文件（`.md` / `.zip` / 未知）⇒ 就是文件卡，
    // 与 `[](路径)` 同档：语法写错了不该给一张更矮 / 更高的怪卡。
    _ => kind == FileKind.unknown ? MdEmbedTier.compact : MdEmbedTier.standard,
  };
}

/// 这个种类**值不值得出缩略图 / 封面**（是否要读图片字节去渲染一张图）。
///
/// 为什么单独一个判据而不是复用 [embedTierOf]：档位回答"卡有几行"，
/// 这个回答"要不要真的去取图"。两者对**非媒体**的答案是同一个（不取图、走文件卡档），
/// 但对**媒体**必须一致——历史上曾经不一致：`embedTierOf(kind, image: true)` 会给
/// 媒体 4 行，而调用方（对话页附件卡）传的是 `image: false` ⇒ 卡片按文件卡画、
/// 图片附件永远只显示一枚图标（用户 2026-12-13：「没有显示缩略图」）。
///
/// 所以：**调用方想不想看图**（[wantsThumbnail]）与**值不值得看**在这里合成一个答案，
/// 附件卡与 `![](路径)` 用同一条判据，不会再各判一次。
bool wantsThumbnail(FileKind kind) => switch (kind) {
  FileKind.image || FileKind.svg || FileKind.video || FileKind.audio => true,
  _ => false,
};

/// 档位 × 正文行高 ⇒ 卡高（渲染与标尺共用同一算式）。
double embedTierHeight(MdEmbedTier tier, MdStyles styles) {
  final int lines = switch (tier) {
    MdEmbedTier.compact => 2,
    MdEmbedTier.standard => 3,
    MdEmbedTier.media => 4,
  };
  return lines * styles.embedLineHeight;
}

/// 段落里的一个"运行"：一段连续的行内文字，**或**一张内嵌卡。
///
/// 为什么段落要拆成运行：内嵌卡有 2~4 行高，**不能塞进 `TextSpan` 流**——
/// `WidgetSpan` 会把卡当成"一个占位字符"，而它的高度远大于行高，于是
/// 行高、基线、跨行框选全部错位（前者让补白算不准，后者让选区在卡那一行断掉）。
/// 拆成"文字段 / 卡"交替铺进 `Column` 之后，每一段各自是一行（或几行）正常文字，
/// 卡是独立的一行 widget —— 语义与视觉都对，而且**框选仍然连续**
/// （`SelectionArea` 认的是整棵子树，不是单个 `Text`）。
///
/// 这个类是 `render.dart` 与 `metrics.dart` **共用**的：拆法只有一份，
/// 所以"标尺预排的高度"和"真实排出来的高度"必然是同一个结构。
sealed class MdFlowRun {
  const MdFlowRun();
}

/// 一段连续的行内文字（可能为空：段落首尾是卡时）。
final class MdTextRun extends MdFlowRun {
  const MdTextRun(this.inlines);

  final List<MdInline> inlines;
}

/// 一张内嵌卡（[MdEmbed] 单独成一段）。
final class MdEmbedRun extends MdFlowRun {
  const MdEmbedRun(this.embed);

  final MdEmbed embed;
}

/// 把一段行内序列拆成"文字段 / 卡"交替的序列（**纯函数**）。
///
/// 单张卡也单独成段（前后各补一个空文字段），这样"卡与卡之间"、"卡与文字之间"
/// 的间距规则只有一条（相邻运行之间补 [MdStyles.embedGap]），不必在渲染与标尺里
/// 各写一遍边界判断。
List<MdFlowRun> splitEmbedRuns(List<MdInline> inlines) {
  final List<MdFlowRun> out = <MdFlowRun>[];
  List<MdInline> pending = <MdInline>[];

  void flush() {
    out.add(MdTextRun(List<MdInline>.unmodifiable(pending)));
    pending = <MdInline>[];
  }

  for (final MdInline inline in inlines) {
    if (inline is MdEmbed) {
      flush();
      out.add(MdEmbedRun(inline));
    } else {
      pending.add(inline);
    }
  }
  flush();
  return out;
}

/// 内嵌卡（文件卡 / 媒体卡）。
class MdEmbedCard extends StatefulWidget {
  const MdEmbedCard({
    super.key,
    required this.path,
    required this.styles,
    this.label = '',
    this.image = false,
    this.knownMeta,
    this.onOpen,
  });

  /// **已解析**的工作区相对路径（`FileOpenRequest.resolve` 的结果）。
  ///
  /// 空串 = 这个卡没有可打开的路径（对话页的老附件可能没有 `path`）：
  /// 那种情况卡片照样显示文件名，但**不挂点击**（绝不画"看着能点却没反应"的东西）。
  final String path;

  /// 方括号里的文字（空 = 用文件名当标题）。
  final String label;

  /// `![](p)`（想内嵌预览）。
  final bool image;

  /// **已知的元信息**（对话页附件卡自带 name/size/type，不必再问目录）。
  ///
  /// 给了它就**不发目录列举**：附件消息里已经有大小，再问一次既慢又可能问不到
  /// （附件在 `.input/<date>/` 下，历史附件未必还在盘上——那时卡片仍要显示大小）。
  final FileMeta? knownMeta;

  final MdStyles styles;

  /// 点击落点（默认 [FileOpenRequest.open]；对话页附件卡可传自己的处理器）。
  final void Function(String path)? onOpen;

  @override
  State<MdEmbedCard> createState() => _MdEmbedCardState();
}

class _MdEmbedCardState extends State<MdEmbedCard> {
  /// 文件元信息（null = 还没回来 / 拿不到）。
  FileMeta? _meta;

  /// 缩略图字节（图片本身 / 视频封面）。
  Uint8List? _imageBytes;

  /// 媒体探测结果（音频时长 / 视频封面）。
  MediaInfo? _media;

  @override
  void initState() {
    super.initState();
    _meta = widget.knownMeta;
    _load();
  }

  @override
  void didUpdateWidget(covariant MdEmbedCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 路径或"要不要缩略图"变了才重问（滚动 / 流式帧会反复更新 widget，
    // 每次都重问等于每帧发请求）
    if (oldWidget.path != widget.path || oldWidget.image != widget.image) {
      _meta = widget.knownMeta;
      _imageBytes = null;
      _media = null;
      _load();
    }
  }

  Future<void> _load() async {
    // 没有可打开的路径就不用问任何东西（老附件没有 path）
    if (widget.path.trim().isEmpty) return;
    final String workspaceId = FileOpenRequest.instance.workspaceId;
    if (workspaceId.isEmpty) return; // 没有工作区：只有文件名，不问了
    if (widget.knownMeta == null) {
      final FileMeta? meta = await FileMetaCache.instance.lookup(
        workspaceId: workspaceId,
        path: widget.path,
      );
      if (!mounted) return;
      if (meta != null) setState(() => _meta = meta);
    }
    if (!widget.image) return;

    final FileKind kind = _meta?.kind ?? fileKindOf(widget.path);
    if (kind == FileKind.image || kind == FileKind.svg) {
      final Uint8List? bytes = await FileMetaCache.instance.imageBytes(
        workspaceId: workspaceId,
        path: widget.path,
      );
      if (!mounted) return;
      if (bytes != null) setState(() => _imageBytes = bytes);
      return;
    }
    final MediaInfo? media = await MediaProbe.probe(
      workspaceId: workspaceId,
      path: widget.path,
      kind: kind,
    );
    if (!mounted) return;
    if (media != null) setState(() => _media = media);
  }

  /// 这张卡能不能点（没有路径 / 没有工作区都点不出东西）。
  bool get _clickable =>
      widget.path.trim().isNotEmpty &&
      FileOpenRequest.instance.resolve(widget.path) != null;

  void _open() {
    if (!_clickable) return;
    final void Function(String)? handler = widget.onOpen;
    if (handler != null) {
      handler(widget.path);
      return;
    }
    if (FileOpenRequest.instance.open(widget.path)) return;
    if (!mounted) return;
    AppToast.auto(
      context,
      '无法在当前工作区打开：${widget.path}',
      duration: const Duration(seconds: 2),
    );
  }

  @override
  Widget build(BuildContext context) {
    final FileKind kind = _meta?.kind ?? fileKindOf(widget.path);
    final MdEmbedTier tier = embedTierOf(kind, image: widget.image);
    final FileTreeVisual visual = fileTreeVisualFor(widget.path);
    final String title = _title;
    final Widget card = Container(
      height: embedTierHeight(tier, widget.styles),
      constraints: const BoxConstraints(maxWidth: kEmbedMaxWidth),
      padding: widget.styles.embedPadding,
      decoration: BoxDecoration(
        color: widget.styles.embedBackground,
        borderRadius: MdStyles.embedRadius,
        border: Border.all(color: widget.styles.embedBorder),
      ),
      child: _content(context, kind, tier, visual, title),
    );
    if (!_clickable) return card; // 不可点：连手型光标都不给
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: _open,
        // 卡里全是非交互内容（图标 + 文字 + 图），点击交给外层
        behavior: HitTestBehavior.opaque,
        child: card,
      ),
    );
  }

  /// 卡内布局。三档的差别只在这里（高度由外层给死，**卡内不许溢出**）。
  Widget _content(
    BuildContext context,
    FileKind kind,
    MdEmbedTier tier,
    FileTreeVisual visual,
    String title,
  ) {
    final double iconSize = tier == MdEmbedTier.compact ? 14 : 18;
    final Widget icon = Icon(
      visual.icon,
      size: iconSize,
      color: fileTreeIconColor(Theme.of(context).colorScheme),
    );

    if (tier == MdEmbedTier.media) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AspectRatio(
            aspectRatio: MdStyles.embedThumbAspect,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.xs),
              child: _thumbnail(context, kind),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                _titleRow(title),
                const SizedBox(height: 2),
                _metaLine(visual.label),
              ],
            ),
          ),
        ],
      );
    }

    if (tier == MdEmbedTier.compact) {
      return Row(
        children: <Widget>[
          icon,
          const SizedBox(width: 8),
          Expanded(child: _titleRow(title)),
        ],
      );
    }

    return Row(
      children: <Widget>[
        icon,
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _titleRow(title),
              const SizedBox(height: 2),
              _metaLine(visual.label),
            ],
          ),
        ),
      ],
    );
  }

  /// 文件名行：省略号截断（卡片有固定宽度上限，文件名可以很长）。
  Widget _titleRow(String title) => Text(
    title,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: widget.styles.embedTitle,
  );

  /// 元信息行：`大小 · 时长 · 种类`；**拿不到的那几项直接不出现**
  /// （不显示 `0 B`、不显示 `00:00`——分册 E §2 的口径）。
  Widget _metaLine(String kindLabel) {
    final List<String> parts = <String>[
      if (_meta?.hasSize ?? false) _meta!.formattedSize,
      if ((_media?.durationText ?? '').isNotEmpty) _media!.durationText,
      if (kindLabel.isNotEmpty) kindLabel,
    ];
    return Text(
      parts.join(' · '),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: widget.styles.embedMeta,
    );
  }

  /// 缩略图区（媒体档专用）。
  ///
  /// 降级的落点在这里：图片字节 / 封面到了就显示，都没有就显示一枚大图标。
  /// **不留空框**——空框会被读成"加载失败"。
  Widget _thumbnail(BuildContext context, FileKind kind) {
    final Uint8List? cover = _imageBytes ?? _media?.coverBytes;
    final Widget fallback = _bigIcon(context);
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        if (cover != null && cover.isNotEmpty)
          Image.memory(
            cover,
            fit: BoxFit.cover,
            // 图解不出来（截断 / 格式不认识）就当没有：退到大图标，不画错误框
            errorBuilder: (BuildContext ctx, Object error, StackTrace? stack) =>
                fallback,
          )
        else
          fallback,
        if (kind == FileKind.video) _playBadge(),
      ],
    );
  }

  Widget _bigIcon(BuildContext context) {
    final FileTreeVisual visual = fileTreeVisualFor(widget.path);
    return Container(
      color: widget.styles.embedThumbBackground,
      alignment: Alignment.center,
      child: Icon(
        visual.icon,
        size: 22,
        color: fileTreeIconColor(Theme.of(context).colorScheme),
      ),
    );
  }

  /// 视频的播放角标：**只是提示**（不内嵌播放，用户 2026-12-07 拍板）。
  Widget _playBadge() {
    return Center(
      child: Container(
        width: 26,
        height: 26,
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.55),
          shape: BoxShape.circle,
        ),
        child: const Icon(
          Icons.play_arrow_rounded,
          size: 18,
          color: Colors.white,
        ),
      ),
    );
  }

  /// 卡标题：方括号文字优先（`[报告](docs/a.md)` 这种显式标题），否则文件名。
  String get _title {
    final String label = widget.label.trim();
    if (label.isNotEmpty) return label;
    final String name = _fileNameOf(widget.path);
    return name.isEmpty ? widget.path : name;
  }

  static String _fileNameOf(String path) {
    final String normalized = path.replaceAll('\\', '/');
    final int slash = normalized.lastIndexOf('/');
    return slash < 0 ? normalized : normalized.substring(slash + 1);
  }
}
