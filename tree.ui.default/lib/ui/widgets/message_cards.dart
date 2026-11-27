part of 'message_list.dart';

/// 临时员工标记条（一行式消息流里「这一段是谁在说」）。
///
/// 为什么需要它：临时员工没有自己的会话，它的话与工具调用都写进**会话主人**的消息流
/// （`agent_id` 仍是主人，前端过滤口径不变），不打标就会看起来像主 agent 在说话。
/// 只在同一个临时员工的**那一段开头**画一次（见调用处的 `showSubagentTag`）。
class _SubagentTagBar extends StatelessWidget {
  const _SubagentTagBar({required this.name, required this.level});

  final String name;
  final int level;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String label = name.trim().isEmpty ? '未命名' : name.trim();
    return Padding(
      padding: const EdgeInsets.only(bottom: 4, left: 2),
      child: Row(
        children: <Widget>[
          Icon(Icons.person_outline, size: 12, color: cs.onSurfaceVariant),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              '临时员工「$label」 · 层级 $level',
              key: const ValueKey<String>('subagent-tag-bar'),
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

/// 一整轮 assistant 回复顶部的身份条（品牌标 + agent 名 + 时间）。
///
/// 挂在**这一轮的第一格**上，而不是每条正文气泡各带一份；品牌标沿用
/// [WelcomeMark] 的主题色渐变（不引入资源、随主题换色），名字为空时退回 TREE。
class _AgentTurnHeader extends StatelessWidget {
  const _AgentTurnHeader({required this.name, required this.timestamp});

  /// agent 显示名（空 = 品牌名 TREE）
  final String name;

  /// 这一轮起始消息的时间
  final DateTime timestamp;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String shown = name.trim().isEmpty ? 'TREE' : name.trim();
    return Row(
      children: <Widget>[
        Container(
          width: 20,
          height: 20,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.xs),
            gradient: LinearGradient(
              colors: WelcomeMark.gradientOf(cs),
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: const Text(
            'T',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w800,
              color: Colors.white,
              height: 1,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            shown,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: cs.onSurface,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          _formatMessageTime(timestamp),
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }
}

/// 消息时间戳文案：MM-dd HH:mm（跨年补年份）。
String _formatMessageTime(DateTime t) {
  final String mm = t.month.toString().padLeft(2, '0');
  final String dd = t.day.toString().padLeft(2, '0');
  final String hour = t.hour.toString().padLeft(2, '0');
  final String minute = t.minute.toString().padLeft(2, '0');
  final String date = t.year == DateTime.now().year
      ? '$mm-$dd'
      : '${t.year}-$mm-$dd';
  return '$date $hour:$minute';
}

/// 单条消息气泡
///
/// 用户消息：右对齐，中性底 + 1px 中性边框 + 大圆角，文字用 onSurface。
/// agent 消息：左对齐、铺满可用宽度，现代卡片（1px 中性描边 + 大圆角），
/// 顶部身份条给「品牌标 + agent 名 + 时间」，正文用 onSurface。
/// 流式消息在内容末尾追加闪烁光标（"|" 与空格每 500ms 交替）。
/// 附件以小卡片形式展示在内容上方，含文件图标、文件名与大小。
///
/// **流式平滑揭示**（用户 2026-10-15 报告：生成方一慢，界面更新帧率就跟着掉）：
/// 增量帧到达的节奏 = 模型吐字的节奏，直接「来一帧画一次」会把显示帧率钉死在
/// 到达帧率上。气泡内把「揭示进度」交给一只按需运行的 Ticker：账上有积压才
/// 逐帧追赶（积压越多放得越快，指数收敛），追平即停表——没新字时绝不常驻
/// 占帧。光标闪烁仍用 500ms Timer（不排帧、不阻塞 pumpAndSettle）。封口
/// （msg_end）后全量交还 markdown 渲染，两个计时器都停掉。
class _MessageBubble extends StatefulWidget {
  final ChatMessage message;

  const _MessageBubble({required this.message});

  @override
  State<_MessageBubble> createState() => _MessageBubbleState();
}

class _MessageBubbleState extends State<_MessageBubble>
    with SingleTickerProviderStateMixin {
  /// 光标闪烁定时器（只在流式期间计数；不用 Ticker：常驻时钟会把帧一直排着，
  /// 测试里 pumpAndSettle 永不收敛，真机上白耗电）
  Timer? _blinkTimer;

  /// 揭示时钟：**只在账上有积压时活着**，追平即停表（见 _syncReveal/_onTick）
  Ticker? _ticker;

  /// 上一次 tick 的时钟读数（Duration.zero = 还没打第一拍，只记基准不出字）
  Duration _lastElapsed = Duration.zero;

  /// 已揭示的字符数（double 累加、取整渲染——慢速 trickle 时单帧不足一个字也能记账）
  double _revealed = 0;

  /// 当前是否显示光标（"|" 与空格交替）
  bool _showCursor = true;

  /// 上一帧读到的是否还在流式。**不能拿 oldWidget.message 比较**：
  /// ChatMessage 是原地可变的，新旧 widget 持有同一个对象，msg_end 封口后
  /// 两边的 isStreaming 读出来都是 false，"停表"分支永远不命中（旧实现里
  /// 闪烁 Timer 就是这么停不下来、每 500ms 空转重建已收尾气泡的）。
  bool _wasStreaming = false;

  /// 鼠标是否悬停在气泡上（用于显示「复制」键）
  bool _hoverCopy = false;

  /// 刚复制过：卡片底部那颗键就地变成「已复制」，[Duration] 到点自动复位。
  ///
  /// 不走 SnackBar：整屏浮一条提示既盖住正文、又和"复制"这个动作不在同一个
  /// 视野里（现代做法是**动作键自己反馈**）。
  bool _copied = false;

  /// 「已复制」的复位计时器（dispose 必须取消，否则测试里会留一个挂着的 Timer）
  Timer? _copiedTimer;

  /// 气泡圆角
  static const double _radius = AppRadius.md;

  /// 用户气泡的圆角：右下角收一档（指着发送者，聊天里最常见的收角方式），
  /// 其余三面沿用容器档。
  static const BorderRadius _userBubbleRadius = BorderRadius.only(
    topLeft: Radius.circular(_radius),
    topRight: Radius.circular(_radius),
    bottomLeft: Radius.circular(_radius),
    bottomRight: Radius.circular(AppRadius.xs),
  );

  /// 卡片底部动作行的高度：**恒定占位**（悬停进出、流式封口都不改这一格的高度），
  /// 见 [_buildActionRow]。
  static const double _actionRowHeight = 26;

  /// 「已复制」保持在键上的时长
  static const Duration _copiedHold = Duration(milliseconds: 1400);

  /// 揭示保底速度（字/秒）：增量再少，正文也至少以这个速率逐帧生长
  static const double _minRevealSpeed = 12;

  /// 积压追赶系数：速度 = 保底 + 积压 × 系数 ⇒ 积压按 ~0.17s 时间常数指数收敛，
  /// 一次性到达的大段增量会在几帧内消化完，不会形成永久滞后
  static const double _revealCatchup = 6;

  @override
  void initState() {
    super.initState();
    _wasStreaming = widget.message.isStreaming;
    widget.message.contentVersion.addListener(_onContentChanged);
    if (widget.message.isStreaming) {
      // 中途挂上（切走再切回 / 滚出视口再滚回来）：已到达的正文全量显示，
      // 只对之后的增量做平滑追赶——不把整段话重打一遍打字机
      _revealed = widget.message.content.length.toDouble();
      _startBlinking();
      _syncReveal();
    }
  }

  /// 流式增量落地（R7）：面板不再整屏重建，本卡片自己监听自己重画。
  void _onContentChanged() {
    if (!mounted || !widget.message.isStreaming) return;
    // 账上有新积压就把揭示时钟叫醒，并刷一次（首帧光标 / 空行→有字的形态切换）
    _syncReveal();
    setState(() {});
  }

  @override
  void didUpdateWidget(covariant _MessageBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.message, oldWidget.message)) {
      // 落库替换（replacePersisted）换了对象：监听跟着换过去
      oldWidget.message.contentVersion.removeListener(_onContentChanged);
      widget.message.contentVersion.addListener(_onContentChanged);
    }
    final bool nowStreaming = widget.message.isStreaming;
    if (nowStreaming == _wasStreaming) {
      if (nowStreaming) {
        if (!identical(widget.message, oldWidget.message)) {
          // 复用 State 换跟另一段流式正文：旧内容直接给全
          _revealed = widget.message.content.length.toDouble();
        }
        // 父级每截增量都会重建到这里：账上有新积压就把揭示时钟叫醒
        _syncReveal();
      }
      return;
    }
    _wasStreaming = nowStreaming;
    if (nowStreaming) {
      _revealed = widget.message.content.length.toDouble();
      _startBlinking();
      _syncReveal();
    } else {
      // 封口：停掉两个计时器，全量正文交还 markdown 渲染（本帧就是父级
      // setState 触发的重建，停表后不再有任何常驻帧）
      _stopBlinking();
      _stopReveal();
    }
  }

  /// 启动光标闪烁（每 500ms 切换一次）
  void _startBlinking() {
    _stopBlinking();
    _blinkTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (mounted) {
        setState(() {
          _showCursor = !_showCursor;
        });
      }
    });
  }

  /// 停止光标闪烁
  void _stopBlinking() {
    _blinkTimer?.cancel();
    _blinkTimer = null;
  }

  /// 按需启动揭示时钟：账上有积压才活着，追平/无积压绝不占帧（幂等）
  void _syncReveal() {
    if (_ticker != null) {
      if (_revealed >= widget.message.content.length) _stopReveal();
      return;
    }
    if (_revealed < widget.message.content.length) {
      // 基准直接取当前帧时间戳：时钟是-build 期间被增量帧叫醒的，下一拍
      // 就能正常推进，不浪费一拍“只记基准”的空帧
      final Duration frame = SchedulerBinding.instance.currentFrameTimeStamp;
      _lastElapsed = frame;
      _ticker = createTicker(_onTick)..start();
    }
  }

  /// 停止揭示时钟
  void _stopReveal() {
    _ticker?.dispose();
    _ticker = null;
  }

  /// 有积压时每帧一拍：向正文实际长度逐帧追赶，追平即停表；只在真变了才重画
  void _onTick(Duration elapsed) {
    final Duration last = _lastElapsed;
    _lastElapsed = elapsed;
    if (last == Duration.zero) return; // 第一拍只建立基准
    final double dt = (elapsed - last).inMicroseconds / 1e6;
    if (dt <= 0) return;
    final int total = widget.message.content.length;
    final int before = _revealed.toInt();
    if (_revealed >= total) {
      _stopReveal();
      return;
    }
    // 积压越多放得越快：保底匀速 + 指数收敛，一次性的大段增量几帧内消化完
    final double backlog = total - _revealed;
    _revealed = math.min(
      total.toDouble(),
      _revealed + (_minRevealSpeed + backlog * _revealCatchup) * dt,
    );
    final bool done = _revealed >= total;
    if (done) _stopReveal();
    if (done || _revealed.toInt() != before) setState(() {});
  }

  /// 揭示进度 → 正文截断点：落在代理对中间时回退一格，避免表情被切出乱码
  int _revealCut(String text) {
    final int cut = _revealed.toInt();
    if (cut <= 0) return 0;
    if (cut >= text.length) return text.length;
    final int cu = text.codeUnitAt(cut - 1);
    return (cu >= 0xD800 && cu <= 0xDBFF) ? cut - 1 : cut;
  }

  @override
  void dispose() {
    widget.message.contentVersion.removeListener(_onContentChanged);
    _stopBlinking();
    _stopReveal();
    _copiedTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ChatMessage message = widget.message;
    final bool isUser = message.isUser;
    final ThemeData theme = Theme.of(context);
    // 用户消息保留一档**轻量底色**（R-D2：与 agent 区分），但不再有描边与投影；
    // agent 消息是纯文本——没有卡片底、没有边框、没有内边距，一整轮任务读下来
    // 像一条时间线（用户 2026-11-26 拍板取消内容卡片，见 `docs/message-render-plan.md`）。
    final Color userBubbleColor = theme.brightness == Brightness.dark
        ? AppTheme.userBubbleDark
        : AppTheme.userBubbleLight;
    final Widget content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (message.attachments != null &&
            message.attachments!.isNotEmpty) ...<Widget>[
          _buildAttachments(),
          const SizedBox(height: 6),
        ],
        _buildContent(message, isUser),
        if (isUser) ...<Widget>[
          const SizedBox(height: 4),
          _buildTime(message),
        ],
        // 复制键落在正文**下方**的动作行里（不再浮在右上角压字）
        if (!isUser) _buildActionRow(message),
      ],
    );

    if (!isUser) {
      // agent 消息：铺满可用宽度，鼠标悬停只为"复制"键（动作行恒定占位）
      return MouseRegion(
        onEnter: (_) => _setHover(true),
        onExit: (_) => _setHover(false),
        child: content,
      );
    }

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // 气泡最大宽度：只留一小段内边距，不再按 70% 压缩。
        // 中栏被拖窄时（最小 360px）70% 只剩下 ~250px，右侧会空出一大块；
        // 留 7% 既能撑满可用宽度，又让左右的对齐关系看得出来。
        return Align(
          alignment: Alignment.centerRight,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.93),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: userBubbleColor,
                borderRadius: _userBubbleRadius,
              ),
              child: content,
            ),
          ),
        );
      },
    );
  }

  /// 构建消息内容（流式时追加闪烁光标）
  Widget _buildContent(ChatMessage message, bool isUser) {
    final Color textColor = Theme.of(context).colorScheme.onSurface;
    final String text = message.content;
    // 流式：只画「已揭示」的那一截，没揭示到的部分在账上等着逐帧放出来
    final String shown = message.isStreaming
        ? text.substring(0, _revealCut(text))
        : text;
    // 流式但尚无内容（或首字还没轮到揭示）：仅显示闪烁光标
    if (message.isStreaming && shown.isEmpty) {
      return Text(
        _showCursor ? '|' : ' ',
        style: TextStyle(
          color: textColor,
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
      );
    }
    // **流式期间不排 markdown**：增量帧每帧都来，解析+重排版会被钉在到达帧率上
    // （计划 §4.4：尾块增量留给封口后的定稿渲染）。这里只做逐字揭示的纯文本。
    if (message.isStreaming) {
      return RichText(
        text: TextSpan(
          children: <InlineSpan>[
            TextSpan(
              text: shown,
              style: TextStyle(color: textColor, fontSize: 14, height: 1.4),
            ),
            TextSpan(
              text: _showCursor ? '|' : ' ',
              style: TextStyle(
                color: textColor,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      );
    }
    // 定稿正文：自研 Markdown（用户消息同样过一遍——粘贴进来的列表 / 代码也排得开）。
    // 选区分层：`MarkdownText` 自己包一层 [SelectionArea] ⇒ **一条消息是一个连续
    // 选区**，段落 / 标题 / 代码块一次拖到底都能选中（不再每块一个 SelectableText）。
    return MarkdownText(
      data: text,
      fontSize: 14,
      // 正文口径沿用消息流既有基线（w500 / 1.55）：它已被「滚动不跳」的
      // 极端用例按像素钉住，改字高会动到窗口化懒加载的补偿基线。
      height: isUser ? 1.45 : 1.55,
      weight: isUser ? null : FontWeight.w500,
      color: textColor,
    );
  }

  /// 悬停态：只在真的变了才 setState（鼠标进出很密，整条气泡跟着重建不划算）
  void _setHover(bool value) {
    if (_hoverCopy == value) return;
    setState(() {
      _hoverCopy = value;
    });
  }

  /// 动作行（只有 agent 消息有）
  ///
  /// 为什么**恒定占位、只在悬停时填入**：复制键原来浮在正文右上角
  /// （`Positioned(top: -8, right: -8)`），一出现就压住第一行字，还是块不透明的
  /// 小铁片——那是这张卡片最"老"的一处（用户 2026-11-21 的截图「这个看上去好老啊」）。
  /// 挪到正文下方既不挡字，也不改高度：行高恒定，悬停进出、流式封口（这一格
  /// 从"流式中"变"已封口"）都不会让气泡跳动。
  Widget _buildActionRow(ChatMessage message) {
    // 流式输出中不显示复制（内容还在变）
    final bool show = _hoverCopy && !message.isStreaming;
    return SizedBox(
      height: _actionRowHeight,
      child: Align(
        alignment: Alignment.centerRight,
        child: show
            ? TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 0, end: 1),
                duration: const Duration(milliseconds: 140),
                curve: Curves.easeOut,
                builder: (BuildContext context, double t, Widget? child) {
                  return Opacity(
                    opacity: t,
                    child: Transform.scale(
                      // 从 94% 长到 100%：比纯淡入更像"浮出来"
                      scale: 0.94 + 0.06 * t,
                      alignment: Alignment.centerRight,
                      child: child,
                    ),
                  );
                },
                child: _buildCopyChip(),
              )
            : const SizedBox.shrink(),
      ),
    );
  }

  /// 「复制」键：胶囊 + 半透明底（浅色下一层雾、深色下一层亮），点完就地翻成
  /// 「已复制」并染主题色——不弹 SnackBar
  Widget _buildCopyChip() {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final bool copied = _copied;
    final Color foreground = copied ? cs.primary : cs.onSurfaceVariant;
    final Color background = copied
        ? cs.primary.withValues(alpha: 0.16)
        : cs.onSurface.withValues(
            alpha: theme.brightness == Brightness.dark ? 0.10 : 0.06,
          );
    return AnimatedContainer(
      duration: const Duration(milliseconds: 140),
      curve: Curves.easeOut,
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(AppRadius.pill),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(AppRadius.pill),
          onTap: _copyFullText,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  copied ? Icons.check_rounded : Icons.content_copy_rounded,
                  size: 13,
                  color: foreground,
                ),
                const SizedBox(width: 5),
                Text(
                  copied ? '已复制' : '复制',
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.15,
                    fontWeight: FontWeight.w600,
                    color: foreground,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 复制消息全文（原始 markdown 内容），并把「复制」键就地翻成「已复制」
  Future<void> _copyFullText() async {
    await Clipboard.setData(ClipboardData(text: widget.message.content));
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() {
      _copied = true;
    });
    _copiedTimer = Timer(_copiedHold, () {
      if (!mounted) return;
      setState(() {
        _copied = false;
      });
    });
  }

  /// 构建时间戳（小号次要文字，含日期：MM-dd HH:mm，跨年补年份）
  Widget _buildTime(ChatMessage message) {
    final DateTime t = message.timestamp;
    final String mm = t.month.toString().padLeft(2, '0');
    final String dd = t.day.toString().padLeft(2, '0');
    final String hour = t.hour.toString().padLeft(2, '0');
    final String minute = t.minute.toString().padLeft(2, '0');
    final String date = t.year == DateTime.now().year
        ? '$mm-$dd'
        : '${t.year}-$mm-$dd';
    final Color color = Theme.of(context).colorScheme.onSurfaceVariant;
    return Text(
      '$date $hour:$minute',
      style: TextStyle(fontSize: 11, color: color),
    );
  }

  /// 构建附件卡片列表
  Widget _buildAttachments() {
    final List<Attachment> attachments = widget.message.attachments!;
    final cs = Theme.of(context).colorScheme;
    // 气泡已中性化（用户 2026-11-08）：附件卡跟随气泡文字色，用中性描边/底色，
    // 不再用 onPrimary 的半透明绿。
    final Color textColor = cs.onSurface;
    final Color subColor = cs.onSurfaceVariant;
    final Color borderColor = Theme.of(context).dividerColor;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: attachments.map((Attachment a) {
        final Widget card = Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: BorderRadius.circular(AppRadius.sm),
            border: Border.all(color: borderColor),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.insert_drive_file, size: 16, color: subColor),
              const SizedBox(width: 6),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      a.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: textColor,
                      ),
                    ),
                    Text(
                      _formatSize(a.size),
                      style: TextStyle(fontSize: 10, color: subColor),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
        // 附件在**工作空间**里的相对路径（发送时上传得到，核心把它写进提示词）。
        // 只是提示，不占版面；旧数据没有该字段时不显示。
        if (a.path.isEmpty) return card;
        return Tooltip(message: '工作空间路径：${a.path}', child: card);
      }).toList(),
    );
  }

  /// 格式化文件大小
  String _formatSize(int bytes) {
    if (bytes <= 0) return '';
    const List<String> units = <String>['B', 'KB', 'MB', 'GB'];
    double size = bytes.toDouble();
    int unitIdx = 0;
    while (size >= 1024 && unitIdx < units.length - 1) {
      size /= 1024;
      unitIdx++;
    }
    return '${size.toStringAsFixed(size >= 10 ? 0 : 1)} ${units[unitIdx]}';
  }
}

/// 内联提问卡片（AskUserQuestion 的非阻塞展示）
///
/// 替代全屏遮罩对话框：提问以卡片形式插入消息流，答题者仍可滚动查看
/// 模型最近输出与右侧信息后再做决策。
///
/// **多问题**（用户 2026-10-04）：一次提问可以有 N 道题。
/// - **单问**保持原行为：点选项 = 立即作答；输入后回车 / 点发送 = 作答。
/// - **多问**：每题各自点选选项或自由输入，底部「提交全部回答」**一次性**回传
///   全部答案（未作答的题按空串回传，核心/界面显示为「未作答」），按钮旁标注
///   还有几题未答。
class _AskQuestionCard extends StatefulWidget {
  final ChatMessage message;
  final void Function(String messageId, List<String> answers)? onAnswer;

  const _AskQuestionCard({required this.message, this.onAnswer});

  @override
  State<_AskQuestionCard> createState() => _AskQuestionCardState();
}

class _AskQuestionCardState extends State<_AskQuestionCard> {
  /// 每题一个输入框（键 = 题号，从 0 起）。
  final Map<int, TextEditingController> _controllers =
      <int, TextEditingController>{};

  /// 每题点选的选项（键 = 题号）；自由输入**优先于**点选。
  final Map<int, String> _picked = <int, String>{};

  int get _count => widget.message.questions.length;

  TextEditingController _controllerAt(int index) =>
      _controllers.putIfAbsent(index, TextEditingController.new);

  @override
  void dispose() {
    for (final TextEditingController controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  /// 逐题收集答案：自由输入优先，其次点选的选项，都没有 = 空串（未作答）。
  List<String> _collectAnswers() {
    final List<String> answers = <String>[];
    for (int i = 0; i < _count; i++) {
      final String typed = _controllerAt(i).text.trim();
      answers.add(typed.isNotEmpty ? typed : (_picked[i] ?? ''));
    }
    return answers;
  }

  bool get _enabled => !widget.message.answered && widget.onAnswer != null;

  /// 单问：点选项立刻作答（与"只支持单问题"时期逐字一致）。
  void _answerSingle(String answer) {
    if (!_enabled || answer.isEmpty) return;
    widget.onAnswer!(widget.message.id, <String>[answer]);
  }

  /// 单问：自由输入发送。
  void _submitSingle(int index) {
    if (!_enabled) return;
    final String text = _controllerAt(index).text.trim();
    if (text.isEmpty) return;
    widget.onAnswer!(widget.message.id, <String>[text]);
  }

  /// 多问：一次交齐（未作答项传空串）。
  void _submitAll() {
    if (!_enabled) return;
    widget.onAnswer!(widget.message.id, _collectAnswers());
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ChatMessage message = widget.message;
    final bool multi = message.hasMultipleQuestions;
    final bool enabled = _enabled;
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(AppRadius.md),
          border: Border.all(color: cs.primary, width: 1),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.help_outline, size: 16, color: cs.primary),
                const SizedBox(width: 6),
                Text(
                  message.answered
                      ? '已提交你的选择'
                      : multi
                      ? 'Agent 需要你的输入（共 ${message.questions.length} 题）'
                      : 'Agent 需要你的输入',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.primary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            for (int i = 0; i < message.questions.length; i++)
              _buildQuestion(context, i, multi),
            if (message.answered &&
                message.answers.any((String a) => a.trim().isNotEmpty))
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    for (
                      int i = 0;
                      i < message.questions.length;
                      i++
                    )
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          multi
                              ? '第 ${i + 1} 题：${_answerAt(message, i)}'
                              : '已回答：${_answerAt(message, i)}',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            if (multi && !message.answered) ...<Widget>[
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  FilledButton(
                    onPressed: enabled ? _submitAll : null,
                    child: const Text('提交全部回答'),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    _unansweredCount() == 0
                        ? '已全部作答'
                        : '还有 ${_unansweredCount()} 题未作答',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 一道题：题面 + 选项（单问点选即作答，多问点选为选中）+ 自由输入。
  ///
  /// 已作答的卡片不再显示输入框（答案在卡片底部逐题列出）。
  Widget _buildQuestion(BuildContext context, int index, bool multi) {
    final cs = Theme.of(context).colorScheme;
    final ChatMessage message = widget.message;
    final AskQuestionItem item = message.questions[index];
    final bool enabled = _enabled;
    return Padding(
      padding: EdgeInsets.only(top: index == 0 ? 0 : 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            multi ? '${index + 1}. ${item.question}' : item.question,
            style: TextStyle(fontSize: 14, color: cs.onSurface, height: 1.4),
          ),
          if (item.options.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            for (final String option in item.options)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: SizedBox(
                  width: double.infinity,
                  child: OutlinedButton(
                    onPressed: !enabled
                        ? null
                        : () {
                            if (!multi) {
                              // 单问：点选项立刻作答（老行为）
                              _answerSingle(option);
                              return;
                            }
                            setState(() {
                              if (_picked[index] == option) {
                                _picked.remove(index);
                              } else {
                                _picked[index] = option;
                              }
                            });
                          },
                    style: OutlinedButton.styleFrom(
                      alignment: Alignment.centerLeft,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                    child: Row(
                      children: <Widget>[
                        Icon(
                          _isPicked(message, index, option, multi)
                              ? Icons.check_circle_outline
                              : Icons.radio_button_unchecked,
                          size: 16,
                          color: cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            option,
                            style: TextStyle(fontSize: 13, color: cs.onSurface),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
          if (!message.answered) ...<Widget>[
            const SizedBox(height: 8),
            TextField(
              controller: _controllerAt(index),
              enabled: enabled,
              maxLines: 2,
              minLines: 1,
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) =>
                  multi ? _submitAll() : _submitSingle(index),
              decoration: InputDecoration(
                hintText: multi
                    ? '或直接输入第 ${index + 1} 题的答案…'
                    : '或直接输入回答…',
                isDense: true,
                border: const OutlineInputBorder(),
                suffixIcon: multi
                    ? null
                    : IconButton(
                        onPressed: enabled ? () => _submitSingle(index) : null,
                        icon: const Icon(Icons.send, size: 18),
                        tooltip: '发送',
                      ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 某个选项是否处于"选中/命中"状态（多问看当前点选，单问看已作答的答案）。
  bool _isPicked(
    ChatMessage message,
    int index,
    String option,
    bool multi,
  ) {
    if (!multi) {
      return message.answered && _answerAt(message, index) == option;
    }
    return _picked[index] == option;
  }

  String _answerAt(ChatMessage message, int index) {
    if (index >= message.answers.length) return '（未作答）';
    final String text = message.answers[index].trim();
    return text.isEmpty ? '（未作答）' : text;
  }

  /// 多问还有几题没答（底部提交按钮旁的提示）。
  int _unansweredCount() =>
      _collectAnswers().where((String a) => a.isEmpty).length;
}
