import 'dart:io';

import 'package:path/path.dart' as p;

import 'io/core_attachment.dart';

/// 应用版本（与 `pubspec.yaml` 的 `version:` **必须一致**）。
///
/// 为什么写成常量而不是运行时读：Dart 运行时拿不到 pubspec（读它要引第三方包，
/// 而为了显示一行版本号引依赖不划算），Release 目录里也没有 pubspec。
/// 代价是两处会漂移，所以 `test/version_info_test.dart` 直接读 pubspec 比对——
/// 漂移会让测试红，而不是让用户看到一个假版本号。
/// 2026-11-10：pubspec 已在 S5 升到 `1.0.6+1`，常量同步（发版前审查修复漂移）。
/// 2026-11-11：产线创建配置页 + 中栏工作台（切片 2/3）⇒ 升 `1.0.8`。
/// 2026-11-21：消息卡片改现代外观（复制键落到底部动作行 + 选区半透明）⇒ 升 `1.0.16`。
/// 2026-11-21：Markdown 选择改一棵树（SelectionArea）⇒ 升 `1.0.17`。
/// 2026-11-22：中栏滚动模型重写（反向列表 + 向上分页 + 锚点保持）⇒ 升 `1.0.18`。
/// 2026-11-23：用量统计切会话/agent 不再消失；LLM 调用记录移入右栏（分页 + 折线图）⇒ 升 `1.0.19`。
/// 2026-11-26：RENDER M1——取消内容卡片、中栏改纯文本 + 自研 Markdown 引擎 ⇒ 升 `1.0.20`。
/// 2026-11-27：RENDER M1.1 验收修订——纯文本行统一（撤卡片壳）、「复制」键全撤、内部计算标尺 ⇒ 升 `1.0.21`。
/// 2026-11-27：RENDER M2——提问块 / 系统提示的折叠形态 + 全套行高标尺 ⇒ 升 `1.0.22`。
/// 2026-11-28：SCROLL S5——跟随语义 token 化（删 `bottomJump` / `_programmaticJump` /
/// `_userDetached` 三个跨帧布尔，`following` 改成位置推导量；定位到已可见的行不再
/// 移动视口）⇒ 升 `1.0.30`。
/// 2026-11-28：SCROLL S6——新行下标紧贴窗口最新端、补页失败改"缺口占位 + 退避重试"
/// （不再整窗重载）、补页判据换像素、`exhausted` 由 `has_more` 决定、滑块反解补
/// `visibleCount` ⇒ 升 `1.0.31`。
/// 2026-11-28：SCROLL S2/S4 收尾——换字号/改宽度走锚点事务（视口中心那一行零位移）、
/// TC-SC-06/07/09 判据修正后全绿，`kScrollKnownRed` **清空** ⇒ 升 `1.0.32`。
/// 2026-11-28：SCROLL S7 第一刀——折叠豁免改按消息 id 记 + 屏幕上已有的不降级
/// （工具帧抖动根因，新门禁 TC-SC-18）、`_runAt` 加结构缓存 ⇒ 升 `1.0.33`。
/// 2026-11-28：SCROLL S7 第二刀——**高度账本失效**（缓存键漏展开态/字号、
/// 展开一行不触发重排 ⇒ `maxScrollExtent` 停在旧值，"滚到某处就差一点点上不去"；
/// 新门禁 TC-SC-19）⇒ 升 `1.0.34`。
/// 2026-11-28：修复 known-issues #57——揭示时钟在**帧外**读 `currentFrameTimeStamp`，
/// release 包里每条流式增量都抛 Null check ⇒ 升 `1.0.35`。
/// 2026-11-29：SUB-FEED-OUT——主消息流改**数据面**过滤（`view=main`，临时员工的行不进
/// 窗口），实时帧直达 `SubagentTranscript`，`MessageList.visible` 在主栏退役；折叠组
/// 对隐藏行透明 ⇒ 升 `1.0.36`。
/// 2026-12-06：AppToast 轻提示（SnackBar 退役）+ 自绘标题栏与窄窗自适应 +
/// RENDER M5 工具行纯文本化 ⇒ 升 `1.0.37`。
/// 2026-12-06：REL-1.0.23 发版——工具行文件类只留文件名 + 增量落库、展开组固定高度
/// 滑动窗口、滚轮撞窗口边界"卡一发"、对话页顶部收敛 / 左栏两级树 ⇒ 升 `1.0.38`。
/// 2026-12-13：P1 右键菜单换代（行高 48→28、进场 300ms→90ms、13 处收口）+ tab 菜单
/// 四组重排（新增「在文件资源管理器中显示」/「复制路径」/「复制相对路径」）+ 选区右键
/// 统一 ⇒ 升 `1.0.39`。
/// 2026-12-13：P2 文件树跟随 + 分类收口——打开文件时树自动展开并选中（插座⑥
/// `FileTreeReveal`）、三张扩展名表合一（插座① `FileKind`）⇒ 升 `1.0.40`。
/// 2026-12-13：P3 二进制与快捷键——「二进制文件不支持查看」卡（插座①）+ 查找/替换条
/// 与 `Ctrl+F/H/O/W`（插座⑦ `EditorCommands`，键位表唯一真源）⇒ 升 `1.0.41`。
/// 2026-12-13：P4 大文件不卡——按需分段读 + 编辑闸门（插座 `TextSource`），
/// 顺带修「文本选区右键工具条覆盖全屏」⇒ 升 `1.0.42`。
/// 2026-12-13：**打开 112 KB 文本要 10s+ 且 UI 卡住**（用户实测）——实测根因是
/// "全文一次性布局"（词法只 25ms），把分块阈值 512→64 KiB、首屏 400→120 行 ⇒ 升 `1.0.43`。
/// 2026-12-13：大文件改成**自动懒加载**（每块 100 行、可编辑、无提示条、保存前补齐）⇒ 升 `1.0.44`。
/// 2026-12-13：修查看器两个实测问题——**多一个滚动条拇指**（TextField 自带那条之外又包了一层）、
/// **拇指按已加载算且后台不继续拉**（改成后台连续加载到底 + 追加时钉住视界）⇒ 升 `1.0.45`。
/// 2026-12-13：**后台加载其实没真让出事件循环**（微任务不让出 ⇒ 整条链挤在一个 tick，
/// UI 一帧没画、加上每块全文重排 ⇒ 整个界面卡死）——改真实定时器让出 + 攒批刷新 ⇒ 升 `1.0.46`。
/// 2026-12-13：**「打开那一刻」卡** —— 为拿 size 先读整份文件；改为用树里已有的 size
/// （或 4 KB 探测）判断，打开只发一次 100 行分段请求 ⇒ 升 `1.0.47`。
/// 2026-12-13：行号测量支持**尾部追加复用**（懒加载每加一块不再重切全文重头量，O(n²)→O(追加量)）
/// ⇒ 升 `1.0.48`。
/// 2026-12-13：加**真机耗时埋点**（`FilePerfTrace`，只在 assert 下输出）定位"打开前 10s"⇒ 升 `1.0.49`。
/// 2026-12-13：懒加载期间**暂停着色**（每批全文词法+全文 span 是"随机卡住"的根因）⇒ 升 `1.0.50`。
/// 2026-12-13：**请求粒度与渲染粒度分开**（渲染仍 100 行/块，请求 1000 行/次，
/// 2720 行的文件从 28 次往返降到 3 次）⇒ 升 `1.0.51`。
/// 2026-12-13：按用户要求「可以慢，但不许冻住整个 UI」——**取消攒大批**（每块刷一次）、
/// 每块之间让出**一整帧**（`Timer(0)` + `endOfFrame`）⇒ 升 `1.0.52`。
/// 2026-12-13：**内嵌文件卡**（P5）：`[](路径)` / `![](路径)` 出卡、三档高度、
/// 媒体时长与封面、对话页附件卡共用同一个控件 ⇒ 升 `1.0.53`。
/// 2026-12-13：**附件卡按种类出缩略图**（图片 / 视频 / 音频）：第一版把 `image:` 写死成
/// false，图片附件永远只画一枚图标（用户复测「没显示缩略图」）⇒ 升 `1.0.56`。
/// 2026-12-13：设置页新增 **「个性化」分类**（五个开关：文件查看自动拉大右栏 /
/// 中栏自动拉大 / 闲时自动折叠左栏 / 开机自启动 / 启动默认折叠右栏，
/// 两个比值可调）⇒ 升 `1.0.57`。
/// 2026-12-14：TMarkDown **P6a**——块渲染拆表收尾（`render.dart` 的 8 分支 switch
/// 搬成独立 renderer + 注册表）、**块级懒渲染**、**折叠块**（`<|TreeFoldStart|>` …，
/// 默认收起）⇒ 升 `1.0.58`。
const String kAppVersion = '1.0.58';

/// 应用构建号（pubspec `version:` 的 `+` 后半段，同一处测试钉住）。
///
/// 1.0.3 那一版是**不带构建号**发的（构建号 `'0'`）；之后修了"断连期间的 hook 口径"、
/// "判死口径 / 透传链 / 重建后拾回挂账任务"等问题，当时按要求**留在 1.0.3 线上加构建号、
/// 不升 1.0.4** ⇒ 那一路走到 `'4'`。本版（阶段一至五：插件热重启 + 仓库机制 + A 级点位批）
/// 是新能力面 ⇒ 升 `1.0.4`。
///
/// `1.0.4+3` 之后是插件化收口这一版：新能力面 ⇒ 升 `1.0.5`；`1.0.5` 没有裸版发布，
/// 构建号从 `+1` 起（沿用 `1.0.2` / `1.0.3` 的先例）。界面按
/// `'$kAppVersion+$kAppBuildNumber'` 拼，因此显示成 `1.0.6+1`（刻意不做"末位为 0 就省略"的特判：
/// 那就成了第二套显示规则，一改就漂）。
/// 2026-11-10：pubspec 已在 S5 升到 `1.0.6+1`，常量同步（发版前审查修复漂移）。
const String kAppBuildNumber = '1';

/// 客户端与核心之间的**接口契约版本**（见各 REST 注释里的「契约 vX.Y」）。
///
/// 它与 [kAppVersion] 是两件事：契约版本只在接口形状变化时动，应用版本每次发版都动。
const String kClientContractVersion = '1.3';

/// 一行里的一对"标签 / 值"（版本卡与复制块共用，保证两处内容一致）。
typedef InfoRow = ({String label, String value});

/// **版本与运行态信息**（设置页「版本信息」的数据源）。
///
/// 只从 [CoreAttachment] 读**已经在内存里**的附着信息——
/// 不新开 REST 端点、不落盘、不探活：这些值在 UI 被核心拉起时就已经拿到了，
/// 显示它是纯读取（顺手解决"我到底连的是哪个核心"这个真机上极难自证的问题）。
class VersionInfo {
  const VersionInfo({
    required this.coreVersion,
    required this.corePid,
    required this.corePort,
    required this.attached,
    required this.coreExecutablePath,
    required this.buildWarning,
  });

  /// 从附着信息取当前运行态。
  factory VersionInfo.fromAttachment([CoreAttachment? attachment]) {
    final CoreAttachment a = attachment ?? CoreAttachment.instance;
    final int port = Uri.tryParse(a.wsBaseUrl)?.port ?? 0;
    return VersionInfo(
      // UI 插件形态下核心由 loader 拉起：核心版本不随附着下发（与旧附着模式一致）。
      coreVersion: a.isAttached ? 'attached' : '',
      corePid: 0,
      corePort: port,
      attached: a.isAttached,
      coreExecutablePath: '',
      buildWarning: null,
    );
  }

  /// 核心版本（握手 `version` 字段；未握手为空串）。
  final String coreVersion;

  /// 核心进程 pid（附着模式 = 外部进程的 pid）。
  final int corePid;

  /// 核心监听端口（127.0.0.1 上的随机空闲端口）。
  final int corePort;

  /// 是否**附着**到一个已在运行的核心（而不是这次由应用拉起）。
  final bool attached;

  /// 本次实际使用的核心可执行文件路径（附着模式为空串）。
  final String coreExecutablePath;

  /// 「核心产物比界面旧」的诊断（启动时算好；null = 没有这个问题）。
  ///
  /// 真机上极难自证的坑：核心是独立进程，产物可能来自更早的构建，此时界面是新
  /// 功能、核心是旧行为。把它摆在版本卡上，用户就能自己看出"为什么新功能没生效"。
  final String? buildWarning;

  /// 应用版本行（含构建号）。
  String get appVersionText => '$kAppVersion+$kAppBuildNumber';

  /// 核心版本行（未握手时给出可读原因，而不是留空）。
  String get coreVersionText => coreVersion.isEmpty ? '未知（未完成握手）' : coreVersion;

  /// 核心进程行。
  String get coreProcessText {
    if (corePid <= 0) return '未知（未完成握手）';
    final String mode = attached ? '附着' : '本应用拉起';
    return 'pid $corePid · 端口 $corePort · $mode';
  }

  /// 展示用行（版本卡按这个顺序渲染；`null` 值 = 该行不显示）。
  List<InfoRow> get rows => <InfoRow>[
    (label: '应用版本', value: appVersionText),
    (label: '核心版本', value: coreVersionText),
    (label: '核心进程', value: coreProcessText),
    (label: '接口契约', value: 'v$kClientContractVersion'),
    if (coreExecutablePath.isNotEmpty)
      (label: '核心产物', value: coreExecutablePath),
  ];

  /// 复制/反馈用的整块文本（比卡片多一份环境信息，便于贴到 issue 里）。
  String toReportText() {
    final StringBuffer buffer = StringBuffer()
      ..writeln('Tree 桌面端 $appVersionText')
      ..writeln('核心版本：$coreVersionText')
      ..writeln('核心进程：$coreProcessText')
      ..writeln('接口契约：v$kClientContractVersion')
      ..writeln('平台：${Platform.operatingSystem} ${Platform.operatingSystemVersion}');
    if (coreExecutablePath.isNotEmpty) {
      buffer.writeln('核心产物：$coreExecutablePath');
    }
    if (buildWarning != null) {
      buffer.writeln('产物告警：$buildWarning');
    }
    return buffer.toString().trimRight();
  }
}

/// 打开**插件开发指南**（发行目录 `plugins/plugin-development.md` / 仓库 `docs/plugin-development.md`）。
///
/// **核心侧同一套候选顺序**在 `packages/tree_core/lib/src/plugin/plugin_guide.dart`
/// （它按同一顺序解析原件，再播种到 agent 工作空间 `.self/docs/plugin-development.md`）——
/// 两端不共享代码，改一处要同步另一处。
///
/// 为什么打开文件而不是在应用内重写一份：插件的协议面（RPC 清单、17 个点位、
/// `ui/manifest`、`plugins.yaml` 全字段、流式回填）**已经在指南里写全了**，再造一份
/// 应用内文档就是第二份真相源，必然与代码漂移。入口的职责只是"把人送到那份文档"。
class PluginDocs {
  PluginDocs._();

  /// 系统性指南文件名（**首选**）。
  static const String guideName = 'plugin-development.md';

  /// 简版说明文件名（**只在显式指定的目录与应用目录那一档认**；
  /// 逐级向上的仓库布局不认它，理由见 [candidatePaths]）。
  static const String readmeName = 'README.md';

  /// 候选文件名（**顺序即优先级**：系统性指南优先，简版说明兜底）。
  static const List<String> docNames = <String>[guideName, readmeName];

  /// 发行目录下的插件目录名（安装包与 Release 目录都是这个名字）。
  static const String bundledDirName = 'plugins';

  /// 仓库里的文档目录（开发态；`docs/plugin-development.md` 在这里）。
  static const String repoDocDirName = 'docs';

  /// 解析插件开发指南的**候选路径**（按优先级）。
  ///
  /// 顺序即优先级，且**只列可能存在的路径**——调用方按顺序取第一个存在的：
  /// 1. [overrideDir]：调用方显式指定（测试 / 将来加设置项）——两个文件名都认；
  /// 2. **应用目录**下的 `plugins/<name>`：发行版布局（安装包与 Tree.exe 同级的
  ///    `plugins/` 里有 `tool/package_windows.dart` 从 `docs/plugin-development.md`
  ///    拷过去的那一份，见该脚本的 ②c）——两个文件名都认；
  /// 3. 从可执行文件目录**逐级向上**找仓库布局的 `docs/plugin-development.md`：
  ///    **只认指南这个专有文件名**。泛化的
  ///    `README.md` 在任意祖先目录里都可能存在（实测：Flutter SDK 自带
  ///    `flutter/docs/README.md`），认它会把用户送到一份**无关文档**上。
  ///
  /// 2026-10-17：**删掉了仓库里 `examples/plugins/` 那一档**（示例插件源码已搬进独立
  /// 插件仓，那个目录不存在了）。它不能顺手改成“向上认 `<祖先>/plugins/README.md`”：
  /// 那等于把上面那条“泛化文件名不认”的纪律重新打开——`<仓根>/build/plugins/` 同样
  /// 是一个“祖先目录里的 plugins/”，构建产物目录哪天多出一份 README 就会把人带走。
  ///
  /// `flutter run` 的产物在 `build/windows/x64/runner/Debug/`，仓库根在好几层之上；
  /// 逐级向上同时覆盖"树内任意深度启动"的情形（与核心找内置插件脚本同一思路）。
  static List<String> candidatePaths({
    String? overrideDir,
    String? executablePath,
  }) {
    final List<String> candidates = <String>[];
    void add(String dir, List<String> names) {
      for (final String name in names) {
        final String path = p.join(dir, name);
        if (!candidates.contains(path)) candidates.add(path);
      }
    }

    if (overrideDir != null && overrideDir.trim().isNotEmpty) {
      add(overrideDir.trim(), docNames);
    }
    final String exePath = executablePath ?? Platform.resolvedExecutable;
    final Directory appDir = File(exePath).parent;
    add(p.join(appDir.path, bundledDirName), docNames);
    Directory? dir = appDir;
    for (int depth = 0; depth < 8 && dir != null; depth++) {
      add(
        p.join(dir.path, p.joinAll(repoDocDirName.split('/'))),
        <String>[guideName],
      );
      dir = dir.parent;
    }
    return candidates;
  }

  /// 解析出**实际存在**的插件开发说明路径；都不存在返回 null（调用方给可读提示）。
  static String? resolvePath({
    String? overrideDir,
    String? executablePath,
  }) {
    for (final String candidate
        in candidatePaths(overrideDir: overrideDir, executablePath: executablePath)) {
      if (File(candidate).existsSync()) return candidate;
    }
    return null;
  }

  /// 用系统默认程序打开插件开发指南；成功返回 null，失败返回可读中文原因。
  ///
  /// 与「用资源管理器定位文件」（`FileReveal`）是两件事：这里要**打开内容**
  /// （指南是给人读的），所以交给系统默认关联程序——用户拿什么看 markdown
  /// 由他自己决定，应用不挑编辑器。
  static Future<String?> openReadme({
    String? overrideDir,
    String? executablePath,
  }) async {
    final String? path = resolvePath(
      overrideDir: overrideDir,
      executablePath: executablePath,
    );
    if (path == null) {
      return '未找到插件开发指南（${docNames.join(' 或 ')}）。\n'
          '查找位置：应用目录下的 $bundledDirName/、仓库的 $repoDocDirName/。\n'
          '发行版请确认安装完整（$bundledDirName 目录与主程序同级）；'
          '源码仓库请确认在仓库内运行。';
    }
    return openPath(path);
  }

  /// 用系统默认程序打开任意文件或目录（失败返回可读原因）。
  static Future<String?> openPath(String path) async {
    if (path.trim().isEmpty) return '路径为空，无法打开';
    final FileSystemEntityType type = await FileSystemEntity.type(path);
    if (type == FileSystemEntityType.notFound) {
      return '路径不存在或已被移动：$path';
    }
    try {
      if (Platform.isWindows) {
        // 走 cmd 的 `start`：Windows 没有直接"用默认程序打开"的可执行文件
        // （explorer 只负责定位/开目录）。空标题参数是必需的——`start` 会把第一个
        // 带引号的参数当成窗口标题，省掉它时打开含空格路径会失败。
        await Process.run('cmd', <String>['/c', 'start', '', path]);
      } else if (Platform.isMacOS) {
        await Process.run('open', <String>[path]);
      } else {
        await Process.run('xdg-open', <String>[path]);
      }
    } on ProcessException catch (e) {
      return '打开失败：${e.message}';
    }
    return null;
  }
}
