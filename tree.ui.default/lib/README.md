# lib（Flutter 前端）

三栏桌面界面 + 与本地核心的传输层。**不持有业务逻辑**：所有状态取自核心的 REST/WS。

## 结构

| 位置 | 内容 |
| --- | --- |
| [main.dart](main.dart) | 启动序列：从环境附着核心 → `ApiService.setToken` → 建 WS（UI 不再拉起核心） |
| [io/core_attachment.dart](io/core_attachment.dart) | 只读 `TREE_CORE_URL` / `TREE_CORE_TOKEN` 等环境变量附着核心；缺失或握手失败时给**带修复指引**的错误页；绝不 spawn 第二个核心 |
| [io/tray_service.dart](io/tray_service.dart) | 托盘图标与菜单（恢复窗口 / 退出）、**关闭按钮的默认行为（隐藏到托盘）**与它的设置；[ui/widgets/close_to_tray_dialog.dart](ui/widgets/close_to_tray_dialog.dart) 是首次关闭时的一次性说明 |
| [io/single_instance.dart](io/single_instance.dart) | **同数据根单实例锁**：回环端口 + 带锁键的握手；被拒绝的那个实例只负责把已有窗口叫到前面（`AlreadyRunningApp` 在 [main.dart](main.dart)） |
| [io/api_service.dart](io/api_service.dart) | 全部 REST 端点的封装（唯一出网口） |
| [io/websocket_service.dart](io/websocket_service.dart) | WS 连接与重连、**10s 心跳**、帧分发 |
| [io/local_executor_service.dart](io/local_executor_service.dart) · [io/ssh_executor_service.dart](io/ssh_executor_service.dart) | per-team 执行模式配置（local/ssh 的读写与注册）；命令本身由核心执行 |
| [ui/pages/main_page.dart](ui/pages/main_page.dart) | 三栏骨架、**左栏常驻「会话」+ 按需挤出的「Agent 列表」列**（见不变量 36）、插件槽位作用域 |
| [ui/widgets/message_panel.dart](ui/widgets/message_panel.dart) | 中栏消息流：分段渲染、工具/思考**一行式**（完整内容见右栏「详情」窗）、提问卡片（**一次可问多道题**：逐题作答后一次交齐）、断线重播去重、按 agent+会话过滤；**会话状态的真源**（底下经 [session_list_bridge.dart](ui/services/session_list_bridge.dart) 发布给左栏会话列表、经 [context_reading_store.dart](ui/services/context_reading_store.dart) 发布上下文读数给右栏「LLM 调用」窗）；标题栏只有「+」新建会话（会话选择 / 临时员工入口按用户 2026-12-06 摘掉） |
| [ui/widgets/session_list_panel.dart](ui/widgets/session_list_panel.dart) | 左栏常驻「会话」面板：**两级树**（置顶 / 未置顶 × 今天 / 一周内 / 一月内 / 更早）+ 列表第一行的「创建会话」+ 标题 / 最后活跃时间 / 重命名 / 删除；**自己不存状态**，数据与操作全经 [session_list_bridge.dart](ui/services/session_list_bridge.dart) 与中栏往返（见不变量 36） |
| [ui/widgets/teammates_window_page.dart](ui/widgets/teammates_window_page.dart) | 团队成员拓扑与成员工作进度窗口 |
| [ui/scroll_damping_service.dart](ui/scroll_damping_service.dart) | 消息列表滚轮阻尼（设置页「滚动阻尼」；只缩放 `pointerScroll`，不动拖拽/滑条/程序跳转） |
| [ui/rail_style_service.dart](ui/rail_style_service.dart) | 时间线结构线的两个线宽（设置页「外观 → 时间线连接线」的**连接轨 / 分级线两个滑杆**；见不变量 39） |
| [ui/widgets/](ui/widgets/) | **右栏窗口宿主（[right_panel_host.dart](ui/widgets/right_panel_host.dart)，见不变量 28）** / 文件面板（**VS Code 型资源管理器** [file_tree.dart](ui/widgets/file_tree.dart) + 类型图标纯函数 [file_tree_icon.dart](ui/widgets/file_tree_icon.dart)）/ 查看器（源码高亮 + 编辑保存 + 分屏，见 [split_panes.dart](ui/widgets/split_panes.dart)）/ **集成终端（[terminal_panel.dart](ui/widgets/terminal_panel.dart)，Ctrl+J）**/ 消息输入框（[message_input.dart](ui/widgets/message_input.dart) + [attachment_preview.dart](ui/widgets/attachment_preview.dart) + 无边框输入样式 [input_style.dart](ui/widgets/input_style.dart)）/ 右栏详情（[detail_panel.dart](ui/widgets/detail_panel.dart)）、PDF 预览、Spec、待办、提问、插件（面板 + **插件/站点详情页** [plugin_detail_page.dart](ui/widgets/plugin_detail_page.dart)，见不变量 27）、MCP、**agent 配置（四 tab：模型 / 工具 / 记忆 / 提示词，[agent_config_panel.dart](ui/widgets/agent_config_panel.dart)）**、设置页 |
| [ui/services/](ui/services/) | 重播守卫、下载中心、会话重命名、插件 UI 槽位注册、主题、**会话列表数据桥（[session_list_bridge.dart](ui/services/session_list_bridge.dart)：中栏发布、左栏只读）**、**会话树分组纯函数（[session_tree.dart](ui/services/session_tree.dart)：置顶/未置顶 × 今天/一周内/一月内/更早）**、**上下文读数桥（[context_reading_store.dart](ui/services/context_reading_store.dart)：中栏发布、右栏「LLM 调用」窗只读）**、**共享编辑缓冲（[editor_buffer.dart](ui/services/editor_buffer.dart)）**、**代码高亮（[code_highlight.dart](ui/services/code_highlight.dart)）**、**行号槽布局（[code_gutter_layout.dart](ui/services/code_gutter_layout.dart)：逐视觉行给号，软换行的续行留空）**、**编辑器偏好（[editor_settings.dart](ui/services/editor_settings.dart)）**、详情选中（[detail_selection.dart](ui/services/detail_selection.dart)）、**团队级模式与目录合成（[team_scope_view.dart](ui/services/team_scope_view.dart)）**、**工作空间相对路径纯函数与条目名校验（[workspace_paths.dart](ui/services/workspace_paths.dart)）**、**文件种类唯一判定（[file_kind.dart](ui/services/file_kind.dart)：插座①，见不变量 40）**、**树定位通道（[file_tree_reveal.dart](ui/services/file_tree_reveal.dart)：插座⑥，见不变量 16⑫）**、**本机路径与系统动作（[workspace_reveal.dart](ui/services/workspace_reveal.dart)：插座②）** |

## 不变量（assertions）

1. **前端不直接读盘 / 不跑命令**（除系统文件对话框与"在资源管理器中显示"）：文件、Git、终端、模型信息一律经核心
   REST/WS；核心不可达时显示错误页而不是白屏。
2. **帧过滤**：中栏只接收当前 agent + 当前会话的帧；成员窗口只接收该成员 + 该会话的帧——否则并行会话会串台。
3. **重播去重**：断线重连后的重播帧必须按消息 id + 流式序号判掉，不得重复渲染。
4. **协议常量从 `io/protocol_contract.dart` 取，不写字面量**：本插件零依赖（不 import
   核心包），契约由 UI 自持；一致性靠核心面对外冻结（`/api/meta.ui_contract`）+
   桌面仓的黑盒一致性套件。
5. 密钥只读不显（模型面板走字段白名单）；日志不打印 token。
6. 左栏列出**全部 agent（顶层 + 团队成员）**（[ui/pages/main_page.dart](ui/pages/main_page.dart) 的
   `_railAgents` + `railAgentsOf`）：成员也是独立 agent 文件（`team_id` 指向 TOP），点开就是它自己的
   会话，与顶层 agent 同一条通路。顺序 = 顶层在前（保持接口顺序）＋ 成员紧跟各自的 TOP，
   `team_id` 指向的 TOP 不在列表里时兜底列在末尾——**绝不因为"找不到根"丢掉一个 agent**。
   **成员其余口径不变**：工具根 / 系统提示词 / 文件面板仍解析到 leader 的工作目录与 SSH（`teamWorkspaceFor`），
   插件作用域仍按 `teamScopeId` 回指团队，团队拓扑与成员进度仍看 teammates 窗口（不再是唯一入口）。
7. **关闭按钮默认不是退出**：`window_manager.setPreventClose(true)` 拦下 WM_CLOSE，改成隐藏窗口到系统托盘
   （核心与在跑的任务继续）；真正的退出只有两条明确路径——托盘菜单「退出 Tree」与设置页的退出按钮，
   两条都走 `TrayService.quit()`（先 `CoreProcessLauncher.stop()` 让核心优雅退出，再销毁窗口；实测关窗到
   核心 exit=0 约 0.6s）。**首次关闭先弹一次说明框**（[close_to_tray_dialog.dart](ui/widgets/close_to_tray_dialog.dart)，
   勾着「记住我的选择」时把这次选择写进设置：选退出 ⇒ `close_to_tray=false`，选后台 ⇒ 不再问）。
   两条安全底线：**托盘装不上就绝不隐藏**（`TrayService.decideClose` 退回 quit，否则用户会被关在门外）、
   **核心启动失败的错误页不拦关闭**（那里没有窗口监听者，拦下就关不掉了）。
8. **同一数据根只允许一个实例**（[single_instance.dart](io/single_instance.dart)）：UI 在**拉起核心之前**先抢一把
   回环端口锁——锁键 = 数据根（`TREE_HOME`，未设即 `default`；`TREE_INSTANCE_KEY` 可显式覆盖），
   哈希到 45800..45899。第二个实例握手通过后**立刻退出**，并请已有实例把窗口叫到前面
   （`onActivate` ⇒ `TrayService.showWindow`），绝不拉起第二个核心——两个核心共用一个数据根会互相覆盖会话。
   安全底线：端口被**别的程序**占用（握手无应答 / 回的内容不对）时**照常启动**，不能因为撞了个端口
   就把用户挡在门外。

9. **删除 agent 的两道闸门要在 UI 里变成可操作交互**（[io/api_service.dart](io/api_service.dart) 的
   `AgentDeleteBlocked` + [ui/pages/main_page.dart](ui/pages/main_page.dart)）：核心对「有下级成员」回 409 +
   `cascade_required`，UI 摊开下级清单请用户确认，再带 `?cascade=1` 重试（删掉组长会让组员变孤儿，不该一次点击就发生）；
   对「正在运行」回 409 + `running`，UI 提示「先停止并等它空闲」（`stop` 抢不动正在执行的工具，核心不替用户等待）。
   `deleteAgent` **必须解析响应体**：旧实现只看状态码，用户只会看到「删除失败（HTTP 409）」，不知道为什么、该怎么办。
   删**成员**时**不清插件作用域**——只有删团队 TOP（`teamId` 为空）才回落，否则该队的站点/槽位会被滤成「站点（0）」。

10. **输入框是卡片式，附件在发送前就能预览**（[ui/widgets/message_input.dart](ui/widgets/message_input.dart)、
    [ui/widgets/attachment_preview.dart](ui/widgets/attachment_preview.dart)）：附件预览在上、文本域在中、
    底部一行左边「+」（添加文件 / 展开输入框）、右边**只有**圆形发送键；「展开」只把文本域**原位变高**
    （0.4×窗口高，夹在 140–360），Esc 收起，**不动草稿与附件**（展开/收起不换 TextField，焦点与光标不丢）。
    附件一律可预览：图片给缩略图、其它给「图标 + 名称 + 大小」卡片，点开读**本机**文件（发送前附件还没上传，
    所以 FileViewer 那套工作空间路径的查看器在这里用不了）。判定口径两条：是不是图片看扩展名，
    **是不是文本一律看字节**（前 4 KB 出现 NUL 就当二进制，扩展名骗人的文件不会被渲染成乱码）。
    读不到就直说——「文件不存在 / 已被移动」「大小未知」，不显示 0 B、不静默、不红屏。
    文本域**自己不画边框**（边框归外层卡片，聚焦时卡片描边转主色）：装饰必须覆盖
    `enabledBorder` / `focusedBorder` 等五个 border 字段，**只写 `border: InputBorder.none`
    压不住全局 `inputDecorationTheme`**（解析顺序 focusedBorder → enabledBorder → border），
    表现就是「输入框里还有一个方框」（用户 2026-10-03 的截图）。统一常量见
    [ui/widgets/input_style.dart](ui/widgets/input_style.dart)，代码编辑器同一条口径。

11. **消息流是一行式：模型消息高亮、工具与思考各占一行，完整内容去右栏「详情」窗**
    （[ui/widgets/tool_call_card.dart](ui/widgets/tool_call_card.dart)、[ui/widgets/thinking_card.dart](ui/widgets/thinking_card.dart)、
    [ui/widgets/detail_panel.dart](ui/widgets/detail_panel.dart)、[ui/services/detail_selection.dart](ui/services/detail_selection.dart)）：
    模型消息是**纯文本**（RENDER M1，用户 2026-11-26 拍板取消内容卡片：无卡片底 / 描边 / 投影，
    正文走自研 Markdown 引擎 [ui/text/markdown/](ui/text/markdown/)，见不变量 34；铺满可用宽度），
    顶部身份条（品牌标 / agent 名 / 时间）挂在**整轮回复的起始格**上、一轮只顶一次，正文不再用左侧竖条；
     **没有「复制」按钮、也没有动作行**（RENDER M1.1，用户 2026-11-27 验收：
     "为什么还有复制按钮"）：复制一律走选区（`SelectionArea` + Ctrl+C），代码块与系统提示块的
     复制键也一并撤除——每条消息因此再矮 26px（旧实现那条恒定占位的动作行整条删除）；
    用户消息是**轻量底色气泡**（中性底 `#2D2D2D` / 浅色 `#EEEEEE` + 圆角 16，右下角收一档到 6：
    聊天气泡的收角，文字走正文色；**不再配 1px 描边**）；绿色只留在交互态（工具/思考行悬停与选中、发送按钮、聚焦环、
    文字选区，见下文「主题中性化」）；
    **选择是一整棵树**（用户 2026-11-21：「同一个 markdown 渲染块被割裂开了」）：
    中栏消息 / 思考详情走自研 `MarkdownText`（每个块都是 `Text` / `Text.rich`，块数固定、跨行框选
    靠外层一个 `SelectionArea`），[markdown_view.dart](ui/widgets/markdown_view.dart)（文件预览，M1 仍在用）
    也不再开 markdown 包自带的 `selectable: true`
    （那是「每块一个 `SelectableText`」，跨块拖选在块边界就断、复制只拿到半截），
    改成 `selectable: false` + 外层一个 `SelectionArea`——段落 / 标题 / 引用 / 表格 / 代码块
    同属一个选区，一次拖到哪选到哪，Ctrl+C 也是整段；代码块因此用 `Text.rich` 而不是自建
    `SelectableText`（自建会在选择树里另立一块）。链接点击不受影响（有真点击用例钉住）。
    工具调用 =「中文标签 + 关键参数（等宽）」+ 行尾增量（编辑 / 写入按行数给 `+N -M`）、转圈或 `>`；
    **动作类工具说完成时**（`已读取` / `已编辑` / `已写入` / `命令已执行` / `已搜索`，跑着时 `读取中`…
    口径见 `toolActionLabel`），其余工具保留分类名（`MCP` / `团队` / `临时员工` 是名词短语，加"已"读不通）；
    工具行**永远一行**：`命令已执行  <自述>` / `已编辑  <文件>  +6 -1`（用户 2026-12-06 定稿）；
    其中**文件类工具（`read` / `write` / `edit`）的行正文只给文件名**（用户 2026-12-06：
    「文件只留文件名，不带完整路径」「前面加一个文件标识」）：`[类型图标] harness.js  +44 -0`
    ——类型图标复用右栏文件树的纯函数 [fileTreeVisualFor](ui/widgets/file_tree_icon.dart)
    （单色、跟主题走、靠形状区分），完整路径只留在详情页（**行内不挂 `Tooltip`**：几十行工具
    每行一个 overlay 级提示会把语义树撑爆，`visual_row_test` 抛 `traversalParentIdentifier
    must be unique` 那次就是这么炸的）；
    增量**紧跟在文件名后面**（不许被 `Expanded` 顶到行尾，用户：「+x -x 不要隔太远」），
    而且**落库**：`tree.agent` 的 `ConversationDb.buildDisplayRecord` 给每条显示行算好 `diff`
    （与 [tool_row_facts.dart](ui/services/tool_row_facts.dart) 的 `toolDiffStat` 逐字同口径），
    `displayRowToJson` 透出，`ChatMessage.diff` 接住，老库由 `backfillPreviews` 回填——
    用户 2026-12-06：「发现现在 「+x -x」要点开看一次详情才会被缓存」，根因就是增量只在全量
    消息里算得出来、切会话即丢；进程内 `ToolDiffStatCache` 只作最后的兜底；
    文件类工具的点击路由（用户 2026-12-06）：`read` / `write` **整行点了直接在右栏「文件」页
    打开那个文件**（`read` 定位到 `start_line` 并**框选那一行**）；`edit` **点文件名**才打开文件
    ——它把 `new_text` 当锚点交给右栏（[FileOpenRequest.needle](ui/services/file_open_request.dart)），
    查看器加载完内容后自己 indexOf 出那一行并框选；点 `edit` 行内其它地方仍进「详情」（diff 才是
    它的价值），详情页顶上另有一个「打开 <文件名>」按钮去文件页定位（行号 = 带上下文 diff 的
    `startLine`，同样框选）；
    打开失败（认不出路径 / 右栏没有工作区作用域）就退回详情页或如实提示，不装作点了就好；
    **行与行之间的留白由竖向连接线穿过**——
    ```
    (I) 思考  ›
     │
    [>] 命令已执行  Re-run the flaky message machine test alone
     │
    (I) 思考  ›
    ```
    [TimelineSpine](ui/widgets/timeline_row.dart) 在每个时间线行的下方留白里画一条 1.5px 竖线
    （行首图标的中线，跳过图标本体那一段；`up` / `down` 由上下邻居是不是时间线行决定，链条两端不画线头）。
    线宽与取色各只有一份真源：`RowStyle.spineWidth`（**1.5**，连接轨）与 `RowStyle.indentWidth`
    （**1**，展开组员的分级线 `TimelineIndent`；用户 2026-12-06：「分级线太粗了，两个改成分开设置」，
    两根线在「设置 → 外观 → 时间线连接线」里各有一个滑杆），取色只有 `timelineRailColor`
    （`onSurfaceVariant`@0.55）一份——用户 2026-12-06 两次看图：「连接轨色太浅了」→
    「分级线和连接轨太细太暗了」，根因是 `outline`(#3C3C3C) 与窗口底(#1E1E1E) 只差一档灰，
    再叠透明度就等于没画；分级线加粗用 `padding` 反扣，内容左缘仍是 21px，正文折行口径不变。
    这条线是**连接、不是层级缩进**（用户：「用竖线连接以防间隔太过生硬」）：两端的行是同级兄弟，
    横向位置完全不变；正因为留白被线串起来，`gapTool` / `gapThinking` 才可以给到 10 而不显得"硬切开"。
    增量 `+N -M` 仍按加行绿 `0xFF3FB950` / 删行红 `0xFFE05252` 分段着色（与详情页 diff 同一套）；
    **工具行 / 思考行 / 折叠控制条共用 [TimelineRow](ui/widgets/timeline_row.dart)**（RENDER M1.1）：
    常态无底色、无描边、无圆角、**无横向内边距**；悬停与选中**只换文字颜色、不铺任何底色**
    （`builder` 纯文本模式 + [RowInk](ui/widgets/timeline_row.dart)：常态次级灰 → 悬停正文墨色 →
    选中换成**文本高亮色**——用户 2026-12-06：「点击工具查看详情后文本变绿不是很好看」，
    所以高亮态不再借 `colorScheme.primary`，而是「设置 → 编辑器」里的**两项**独立设置
    （[EditorSettings](ui/services/editor_settings.dart)，都与主题色解耦、都可自定义）：
    「文本高亮」`textHighlightColor`（出厂**白**）画行内文字，悬停时行尾的 `>` 也用它；
    「文件名高亮」`fileNameColor`（出厂 `#6FB8F1`）画工具行里的文件名、详情页「打开 <文件名>」按钮，
    以及 **markdown 渲染里的链接 / 工作区路径**（对话页的 `MdStyles.link` 与右栏「文件」预览的
    `a` 样式都取它——用户：「markdown 渲染的路径发现还是走的绿色那条路」）；
    行首那颗彩色工具图标是「这一步在干什么」的唯一标识，三种档位下都保留、只是常态压到 75% 透明度），
    行高恒定——`Material + InkWell` 的卡片壳与整行薄涂都已撤除（用户 2026-12-05：「工具由卡片改成纯文本，
    但要保留各工具前的标识」）；行节拍由 `RowStyle.rowPadV`（上下各 4）+ `gapTool` / `gapThinking`（各 10）
    决定，**不许在 `message_list` 里另写厂字面量**（标尺 `RowMetrics` 读的是同一份常量，漂了就是滚动补偿误差）；
    **临时员工**（`subagent`）的消息与工具行在**这一段开头**画一条标记「临时员工「名」 · 层级 N」
    （[ui/models/message.dart](ui/models/message.dart) 的 `subagentId` / `subagentName` / `subagentParentId` /
    `subagentLevel`，[ui/widgets/message_list.dart](ui/widgets/message_list.dart) 的 `_SubagentTagBar`）：临时员工
    没有自己的会话，它的话与工具调用都写进**会话主人**的消息流（`agent_id` 仍是主人，帧过滤口径不变），
    不打标就会看起来像主 agent 在说话；同一个临时员工的连续消息 / 工具**只在第一行顶一次**标签（避免每条都占一行），
    换人或换回主 agent 再出现时重新标；`subagent` 工具卡片本身就是普通工具卡片（中文标签「临时员工」，
    行正文给 `task`，复用与后台在行里带出来）——**不认工具名的特例渲染**这条口径不变。
    增量**只从这次调用的参数算**：`edit` 取 `old_text` / `new_text`、`write` 取 `content`——**核心 schema 的键名**
    （不是 `path` / `old_string` / `new_string`；对错了就是恒 `+0 -0`）；编辑工具的**结果**只有「已替换 N 处」这类话、
    **不带 diff**，所以不许去解析结果文本；参数不全 / 不是编辑写入类工具 ⇒ 行尾**不给数字**（`+0 -0` 是假信息，宁缺勿假）；
    行数与核心的 `LineSplitter` 同口径（末尾换行不额外算一行）。
    思考一行 =「思考 · 首行摘要」。**中栏不再就地展开**——一轮里工具动辄几十条，卡片会把时间线切散，
        一行之后整轮动作像一份清单。悬停有呼应（图标提亮 + 文字转正文墨色，**不铺底色**），点击 → 右栏**自动打开「详情」窗**摊开完整参数与结果；
    **巨型思考的渲染成本必须与总长解耦**（用户 2026-10-15：「气泡不会很长，主要是思考内容会很长」）：
    摘要只扫**头部窗口 512 字**（短文本与全文实现逐字一致）；详情页**全量在场、分块增量渲染**
    （[thinking_card.dart](ui/widgets/thinking_card.dart) 的 `ThinkingDetail`）——每 ~6000 字"定居"成缓存
    widget 实例（同实例 ⇒ Flutter 短路，零重解析/重排版），流式期间**每帧只重画尾块**；定居切块
    **围栏感知**（代码块不被拦腰切，开围栏时尾块带合成围栏保证每块自洽可解析）；
    **不得只渲染尾部**（用户当场否决尾部窗口：「那我不能看生成历史吗？」）——流式时全量历史必须可回滚阅读；
    **再点同一条 = 取消选中**（详情页回空态）——工具行与思考行共用 `DetailSelection.toggle()` 这一条口径，
    省得把鼠标移到详情页去点「关闭详情」（用户 2026-10-04）；
    详情页里 `write` / `edit` 另给一段**变更**，并且**按源码渲染**（同一门语言表、同一份配色：`write` 的内容走
    `buildCodeTextSpan`；`edit` 的每一行走 `codeColorRuns` 整段词法结果再按行切片——块注释 / 多行字符串跨行不断色，
    见 [code_highlight_lines.dart](ui/services/code_highlight_lines.dart)；用户 2026-10-04：「为什么没按源码渲染」）：
    最好带少量几行上下文方便用户阅读」）：`write` 摊开写进去的**内容**（超 2000 行 / 128 KB 才截断并如实标注），
    `edit` 给**带上下文的变更块**——`-` 旧行 / `+` 新行 / 无前缀是上下文，上下文是读一次**磁盘当前内容**、
    按这次调用的 `new_text` 定位后上下各取 3 行（[tool_change_view.dart](ui/services/tool_change_view.dart)，纯函数；
    落在行中间的替换按**整行**标出来）；定位不到（文件之后又被改过）或读不到就**如实说明**并退回「查找 / 替换」
    参数视图——绝不把两段原文伪装成 diff；**翻历史**（文件之后又被改过，读出来的当前内容里定位不到）**也不什么都不给**：
    退回"只用调用参数"的 `-` 旧 / `+` 新变更块（没有上下文、如实标注「上下文不可得」）——那份上下文当时没被存下来，
    不假装有；
    右栏收着时自动展开。选中项走 [DetailSelection](ui/services/detail_selection.dart)（全局 ChangeNotifier，存消息**快照**，
    帧后按 id 刷新——跑着的工具 / 思考内容是原地变更的，必须跟着长），切 agent / 整表重拉时清空。

12. **源码模式按语言着色，且只能编辑纯文本**（[ui/services/code_highlight.dart](ui/services/code_highlight.dart)、
    [ui/widgets/file_viewer.dart](ui/widgets/file_viewer.dart)、[io/api_service.dart](io/api_service.dart) 的 `saveFileContent`）：
    着色不引第三方包，一张规则表 + 单遍扫描（关键字 / 类型 / 字符串 / 注释 / 数字 / 注解 / 函数名），
    **只在 ≤ 128 KB 时着色**（超过退回单色，保证输入不卡），记号按「文本 + 配色」缓存——按键才重算一次；
    代码视图左侧有**行号槽**（[ui/services/code_gutter_layout.dart](ui/services/code_gutter_layout.dart)），且**软换行感知**：
    一条逻辑行折成多个视觉行时只给首行编号（续行不画数字），行号与正文用**同一套度量**——同一 TextStyle、
    同一 textScaler、同一内容宽度（= 窗格宽 − 槽宽 − 正文 contentPadding 左右 − 光标留白），否则折行点不同、
    从折行处开始数字就整体错位；可编辑（TextField）与只读（SelectableText.rich）两条分支都有，并且跟着正文
    **同一条滚动控制器**平移（不挂第二个 Scrollable），正文顶部的 contentPadding 也算进偏移；行号布局**按需增量测量、不是一次量完整篇**
    （[ui/services/code_gutter_layout.dart](ui/services/code_gutter_layout.dart) 的 `CodeGutterMeasurer`：只量到看得见的那一段，
    往下滚才继续量；`CodeGutterLayout.compute` 仍是一次量完的入口，留给测试与"就是要全篇"的调用方）——这是**长文件的懒加载**：
    打开 2000 行的文件只付第一屏的代价，不再把 2000 次 `TextPainter.layout` 压在同一帧里（用户 2026-10-19：「2000 行的文件加载
    就要卡几秒了」）；可编辑时**每敲一个键**（文本变了）也只重量可见段，打字不再发涩（旧实现每键都全篇重算）。
    数字不参与命中与选择（点它不动光标、选中正文不带行号）；
    图片 / PDF / Office 与 Markdown / SVG **预览**这些模式没有行号槽。
    是否文本**看字节**（前 4 KB 有 NUL 就当二进制，扩展名骗人的文件不会被渲染成乱码）。只读闸门（缺一不可）：
    图片 / PDF / Office（复杂格式）、**被截断的大文件**（写回去等于把文件截短）、含 NUL 的二进制、外部显式传入的
    `readOnly`。**同文件双开不在这条闸门里**——那两个窗格共享同一份缓冲（不变量 13）。
    保存**一律走核心** `PUT /api/files/{id}/content`（本机与 SSH 同一套，前端不直接写盘），带 `if_size` 做外部改动检测：
    磁盘现值不符 → 409 → UI 给「覆盖保存（force）/ 放弃我的改动并刷新 / 取消」。自动保存只做**失焦与离开**
    （切走、关窗格、换文件、关查看器；可在设置里关掉改成纯手动 Ctrl+S），**没有定时器**——定时写入会打断正在输入的思路。

13. **分屏（VS Code 型）只做二分，同一个文件的两个窗格共享一份缓冲**（[ui/widgets/split_panes.dart](ui/widgets/split_panes.dart)
    +`file_panel` + [ui/services/editor_buffer.dart](ui/services/editor_buffer.dart)）：左右 / 上下可切、
    分隔可拖（夹在 0.2–0.8，同方向最小 120px）、每格独立打开文件与保存、可用空间太窄降级成单窗格。
    **同一个文件**在两个窗格里打开时两侧共用**同一个** `EditorBuffer`（一个 `CodeEditingController` + 一份
    `dirty` / `saving` / `loadedSize`，VS Code 的 TextDocument 口径）：两边都能编辑、一边打字另一边立刻可见，
    谁保存都只写一次盘——**没有**"两份缓冲互相覆盖"这回事，所以旧的"非活动窗格强制只读"口径**已被推翻**；
    双开只留一条"两侧共享同一份缓冲，就地编辑即同步"的提示，不再拦编辑。
    控制器归缓冲所有：**两个窗格都关掉之后**才释放（先关掉的那个不能把另一个正在用的控制器 dispose 掉）；
    [FileViewer](ui/widgets/file_viewer.dart) 的 `buffer` 参数可空，没外部传时自己 new 一份并自己释放
    （既有调用方与测试零改动）。换文件 / 关窗格前先 `confirmLeave()`：开着失焦保存就静默写回，关着就问
    「保存 / 不保存 / 取消」——问的是**共享**的那份脏标记，同一份文档的两个窗格只问一次。

14. **Ctrl+J 把输入框那块换成集成终端（真 PTY）**（[ui/widgets/terminal_panel.dart](ui/widgets/terminal_panel.dart)、
    [ui/services/vt_screen.dart](ui/services/vt_screen.dart)、[io/websocket_service.dart](io/websocket_service.dart) 的 `terminalFrames`）：
    打开时**主动展开**（按面板高 40%，夹 160–420）并把焦点交给终端，再按一次回到输入框（草稿靠草稿缓存原样回来）；
    快捷键**与焦点无关**：绑在 MainPage 顶层的 `CallbackShortcuts`（`main-global-shortcuts`）上，经全局
    [TerminalToggleRequest](ui/services/terminal_toggle_request.dart) 广播——焦点在文件树 / 代码编辑器 / 详情页 / 终端自身时
    照样唤起（挂在输入框上的局部快捷键只在输入框有焦点时收得到）；**没有任何主焦点时**冒泡到顶层这一路也成立。
    终端**没有输入行**，按键走**两条路**（这是引擎契约，改之前先看 [docs/known-issues.md](../docs/known-issues.md) #12）：
    **控制键**（回车 `\r`、退格 `0x7f`、方向键 `ESC[A..D`、Ctrl+字母 `0x01..0x1A`）经 `Focus.onKeyEvent` 译成终端字节；
    **可打印字符一律判 `ignored`、交给平台的文本输入**（[ui/services/terminal_ime_input.dart](ui/services/terminal_ime_input.dart)
    的 `TerminalTextInputClient`——只有它收得到中文 / 日文这类要"组字"的输入法）——引擎在键事件被判 `handled`
    时**就不再派发文字**，两条路因此天然互斥、不会重复输入。这条连接**必须带本视图的 `viewId`**
    （`View.of(context).viewId`，与 `EditableText` 同口径）：缺了平台侧 `setClient` 直接报错、文字被静默丢掉
    ⇒ **中英文一个字都打不出来**（真机踩过）。Ctrl+J 例外（留给切换）。
    **输入法通道的两条硬口径**（用户 2026-10-03：「中文输入下模拟终端出 bug」；同一天又回归了一次
    ——「模拟终端又出问题」，见 [docs/known-issues.md](../docs/known-issues.md) #20）：
    ① **只补差额**——平台送来的永远是 `TextInputModel` 的**整段文本**（`SendStateUpdate`），提交那一刻不发状态、
    随后 `ComposeEndHook` 发的是"整段文本 + composing 无效"，所以必须自己记住"已经交给 PTY 的前缀"、
    只补新定下来的那一截；组字尾巴（`composing` 覆盖的那段）一个字都不发，尾巴被引擎连在提交结果前
    一起送回来时也要剥掉；
    ② **绝不回推 `setEditingState`**（唯一一次是 `attach` 时把模型清空）：回推会走引擎
    `TextInputModel::SetText(text)` 的**默认参数**路径（`composing_range = TextRange(0)`，折叠 ⇒
    `composing_ = false`），而紧接着的 `SetComposingRange` 开头就是 `if (!composing_) return false;`，
    救不回来；组字态一没，`AddText`（只有 `composing_` 为真才"删掉组字文本再插入"）就从
    **"替换组字区"退化成"追加"** ⇒ 拼音越堆越多，被"只补差额"当成新定字转发给 PTY，shell 里就是一串
    拼音（真机截图 `E:\…>nninini…。hani。…`，且没有换行）。**这条线不要再碰**：
    `test/terminal_ime_input_test.dart` 有一条用例专门钉住"组字期间 `TextInput.setEditingState` 出现 0 次"。
    同一链路还要报一次**光标那一格在哪**
    （`setEditableSizeAndTransform` + `setMarkedTextRect`，Windows 用它们摆 IME 窗口）：不报的话候选窗会用
    **上一个可编辑控件**（被 Ctrl+J 顶掉的 composer）的陈旧矩形。
    **选中 / 复制粘贴**（用户 2026-10-03：「没法选中文字，没法复制粘贴」）：左键拖拽在格子上取选区
    （[ui/services/terminal_selection.dart](ui/services/terminal_selection.dart) 是纯逻辑；坐标用**绝对行号** = 历史 + 屏幕拼成
    一条线，所以输出把内容顶上去、用户往上翻历史，选区都还锚在同一段文字上；**resize 会重排行 ⇒ 那里清选区**）；
    `Ctrl+Shift+C` / `Ctrl+Insert` / **有选中时的 `Ctrl+C`**（没选中时 `Ctrl+C` 照旧发 `0x03` = SIGINT）复制，
    `Ctrl+V` / `Shift+Insert` / 右键菜单（没选中时"复制"置灰并说明）粘贴；复制按行取文本、**裁掉行尾空格**、
    多行用 `\n` 连接（末尾不补换行，粘贴时 `\n` 会被换回 `\r`）；应用开了括号粘贴（`?2004`）时按 xterm 口径包
    `ESC[200~ … ESC[201~`；**粘贴不过 `#TSend` 拦截层**（那层只拦手打的一行）。
    核心开**真伪终端**，输出是**原始字节**（base64 过 WS），前端用自制的 VT 解析器还原成屏幕
    （光标定位 / SGR / 备用屏都在内），再 `CustomPaint` 画格子。两个后端**都是真 PTY**：
    本机 agent 走平台伪终端（Windows ConPTY / POSIX `script`）；远端（SSH）agent 走 SSH 会话通道 +
    `pty-req`（dartssh2），并**复用那条已建好的 SSH 连接**（不为终端再连一次），远端的
    `terminal_ready.cwd` 是空串——远端工作目录由 `SshWorkspaceIO` 自己解决，界面显示「工作区」。
    判据是**有效 SSH**（成员跟随团队 TOP 的 SSH，见不变量 15）；没接线时回可读错误，**绝不**
    悄悄在本机给远端 agent 起一个终端。关面板 / 换 agent / 断连都会把 shell 收掉。
    **右下角那个圆键是两态的**（用户 2026-10-04）：agent **正在生成且输入框为空**时它是
    **停止键**（实心圆 + 白色圆角方块，[ui/widgets/stop_button.dart](ui/widgets/stop_button.dart)），
    一开始打字就换回发送键。生成中按发送**不立刻发**（用户 2026-11-21「做等待发送槽」）：
    消息先进输入框上方的**等待发送槽**（显示「等待发送 · 预览 · ~token」，可「取出修改」或
    取消），等这一轮跑完（可插入时机）再由面板真正发出去；成员面板的输入行同一个两态键口径
    （在那里顺手暂停 teammates）。
    （会话历史的**窗口化加载**——滑到哪加载哪、限制缓存长度、滑块按全局下标算、"回到底部"直接重载——
    见不变量 19。）
    **回滚缓冲**：主屏整屏滚动时被顶出去的行进历史（上限 2000 行；备用屏与滚动区域内部的滚动不进——
    xterm 口径），鼠标滚轮往上翻、**滚到底自动恢复跟随**，翻上去时工具条上出现「已回滚 N 行」胶囊（点它回到最新）；
    新输出不会把正在回看的视野拽走（视图钉在同一段内容上，靠 `historyPushed` 计数）。`ED3`（`CSI 3 J`）与 RIS 清空历史。
    **清屏**（工具条那颗按钮与 `Ctrl+L`，用户 2026-10-03：「清屏键无效」）＝**本地立刻清**（往 [VtScreen](ui/services/vt_screen.dart)
    喂标准序列 `ESC[2J` + `ESC[3J` + `ESC[H`：清屏 + 清历史 + 游标归位，并复位回滚视图）
    **＋ 仍然把 `Ctrl+L`(`0x0c`) 送给 shell**：只发 `0x0c` 是"交给 shell 办"，而 shell 未必有这个绑定——
    本机默认 shell 是 `cmd.exe`（没有 `Ctrl+L`）⇒ 按下去什么都不发生。反过来 bash / PSReadLine 拿到 `0x0c`
    会自己重画提示符，两者叠加不冲突（先空屏、各自再画）。
    **`#TSend`：在终端里直接给当前会话发消息**（[ui/services/terminal_send_command.dart](ui/services/terminal_send_command.dart)）——
    `#TSend "一段话"`、`#TSend @<文件路径>`，也能混写（`#TSend "看这个" @C:\x\a.md`；路径带空格写 `@"C:\a b.md"`）；
    它走 composer 的**同一个发送口**（附件上传 / 上屏 / WS 帧完全一致），因此终端里发的和手打的等价。
    实现是**按键层拦截**：以 `#` 开头且仍是 `#TSend` 前缀的那一行只在本地缓存、一个字节都不给 shell，一旦不是它
    （如 `#Tx`）就把缓存**原样补发**——对 shell 与用户而言等于从来没拦过（退格吃本地缓存、方向键 / Ctrl+C / Tab 前
    先补发缓存）；`#TSend` 单独一行会提示"后面要跟内容"，而不是静默吞掉用户那一行。
    终端的边界（VT 解析器没实现的部分、远端分支**没有真机 sshd 验证过**）见
    [docs/known-issues.md](../docs/known-issues.md) #12。
    终端还会把操作系统那句"用户没法照做"的话翻成指引（用户 2026-10-03：「别忘了模拟终端啊」，
    后来「补上」）：**两种措辞都认**——① 系统措辞 `不受信任的装入点` / `untrusted mount point` /
    `无法遍历该路径`；② **CMake 措辞** `add_subdirectory given source … which is not an existing
    directory` **且**同时出现 `.plugin_symlinks`（单看它是通用措辞，任何缺目录都这么报，故判据是
    "两半同时命中"，见 `TerminalNoticeScene.allOf`）。命中的那一帧弹一次可读指引，给的是**改正后的
    下一步**（"退出 Tree、从开始菜单重开一次；或先在系统终端里跑这条命令"，机制见
    [docs/known-issues.md](../docs/known-issues.md) #16）——**不再是**"先去管理员终端 pub get"
    （真因查清后那已不是最优解）。跨帧稳健（留**字节尾巴**，关键字被切断、甚至切在 UTF-8 多字节字符
    中间也认得出；CMake 那两半相隔约 60 字节，同在一个窗口内）、**每会话只提示一次**、重开终端重置
    （[ui/services/terminal_output_notice.dart](ui/services/terminal_output_notice.dart)）。
    本地终端与本地工具命令的**环境**由核心按"登录口径"重建（见 [tree_local_exec 不变量 14](../packages/tree_local_exec/README.md)）：
    Tree 的终端不该继承 core 被谁拉起时的那一份。

15. **运行模式与工作目录是团队级的：成员默认继承团队 TOP**（[ui/services/team_scope_view.dart](ui/services/team_scope_view.dart)，
    [test/team_scope_view_test.dart](../test/team_scope_view_test.dart) 强制；核心口径见
    team/README.md 不变量 2/3/13，**用户断言 2026-10-03**）：
    中栏左上角的模式开关与目录**按团队 TOP 合成**，不再是"只看成员自己那份配置"——
    ① **模式**：成员自己**显式**配了 SSH 就以自己为准（与核心 `teamSshConfigFor` 同优先级），否则跟随 TOP；
    ② **工作目录**：**只有 TOP 那份算数**（成员自己那份是核心写的镜像），显示 TOP 的目录；TOP 未配置时退回
    成员自己那份镜像——核心会把 TOP 的默认目录也镜像进来，成员页因此**永远显示一个真实目录**，
    而不是让用户去"重新选择工作目录"；
    ③ **选目录写入团队 TOP**（照成员 id 写等于改一个没人读的字段），并提示"团队成员共用这一个目录"；
    ④ 团队 TOP 配了 SSH 时成员**切不回本地**：核心没有"成员覆盖成 local"这个概念，界面**如实拒绝**并说明
    去哪改，不假装切成功。

16. **右栏文件面板是 VS Code 型资源管理器：彩色类型图标、没有"大小 / 修改时间"两列、缩进引导线、
    整行悬停与选中，并且能新建 / 重命名 / 删除**（[ui/widgets/file_tree.dart](ui/widgets/file_tree.dart)、
    [ui/widgets/file_tree_icon.dart](ui/widgets/file_tree_icon.dart)、[ui/widgets/file_panel.dart](ui/widgets/file_panel.dart)、
    [ui/services/workspace_paths.dart](ui/services/workspace_paths.dart)、[ui/models/git_status.dart](ui/models/git_status.dart)，
    用户 2026-10-03：「现在太简陋了，对标 VS Code」）：
    ① **口径变化（不是漏改）**：旧的"单层列表 + 面包屑进入子目录 + 当前目录"换成**惰性加载的嵌套树**——目录就地展开 / 折叠
    （展开时才拉那一层），面包屑取消，头部显示「根目录 + 同步作用域」，而**同步作用域改由选中项推导**（选中目录 = 它自己，
    选中文件 = 它所在目录），[FileSyncButton](ui/widgets/file_sync_button.dart) 的 `currentPath` 语义不变；
    **展开状态跨刷新保持**（工具写文件 / 上传 / 切执行模式重拉之后不塌）；
    ② **行只有名字 + 类型图标**（行高 22、字号 13、行内左右 padding 6）：大小与修改时间两列**下到悬停 tooltip**
    （`3.7 KB · 2026-10-02 11:31`；目录给 `N 项 · 时间`，没加载过子项时只给时间、不编数字），超长名走
    `TextOverflow.ellipsis`，tooltip 第一行永远是全名；
    ③ **类型图标是中性单色的**（[fileTreeVisualFor](ui/widgets/file_tree_icon.dart) 给形状 + 类型名，
    颜色由 `fileTreeIconColor(scheme)` = `colorScheme.onSurfaceVariant` 给）：目录收起 / 展开都是**描边文件夹**
    （展开只转左侧箭头，图标形状不变），`.dart` / `.md` / `.py` / `.sh` / `.json` / `.yaml` / 图片 / PDF / 压缩包 /
    纯文本 / 未知类型各有**不同形状**的图标。**这一步推翻了旧口径「写死色板、不跟主题色」**（用户 2026-10-04 看图：
    「文件为什么是这种橙色，改成图二的样式」）：写死的高饱和色板在深色主题下就是那一坨橙黄，而资源管理器真正要用
    颜色表达的是「这条文件改没改」（git 状态，见⑥）——所以**颜色只留给 git 状态**。**各家族的图标形状必须两两不同**
    （颜色已统一，认类型只能靠形状）。源码家族取自 [code_highlight](ui/services/code_highlight.dart) 的 `languageForPath`
    （高亮认得的语言，图标也认得，不再抄第二张扩展名表）。**扩展名表本身不在本文件**：2026-12-13 起收口到
    [FileKind](ui/services/file_kind.dart)（不变量 40），树图标只把种类投影成"画哪个形状 + 叫什么名字"；
    ④ **箭头只在目录上**（`AnimatedRotation` 0 → 0.25 圈 = 顺时针 90°），文件行留**等宽空槽**（同级文件与目录名字必须对齐）；
    每层画 1px 缩进引导线（低透明度 `outlineVariant`，落在父级箭头槽中心）；
    ⑤ **整行悬停浅底 / 选中更重的底 + 左侧 2px 主色条**；↑/↓ 在树里移动选中（→/← 展开折叠或跳父级、Enter 打开、F2 改名、
    Delete 删除），行高固定所以选中项能精算着滚进可见区；头部那颗「全部折叠」**没有展开项时置灰**
    （tooltip 改说「没有展开的目录（都收着呢）」，右键菜单里同样置灰），真收了就**滚回顶部**——
    "没有可收的东西"时点了没反应最容易被当成 bug（用户 2026-10-04 反馈）；
    ⑥ **git 状态着色**：`GET /api/files/{id}/git-status` 拉**一次**缓存在面板状态（不塞进每一行的重建路径），整行名字染色 +
    行尾字母 M/U/A/D/R/I（VS Code gitDecoration 口径，"被忽略"更淡），**目录聚合子项状态**
    （删除 > 修改 > 未跟踪 > 新增 > 重命名 > 忽略）；`is_repo=false` / 插件还没申报这个端点（404）/ 断网**一律静默不着色**
    （状态色是锦上添花，不能把它变成错误页）；新建 / 改名 / 删除后失效重拉；
    这条链路 2026-10-25 曾按用户决定随三条 git 路由一起下线，2026-12-05 按用户决定**只接回状态着色这一条**
    （Git 历史 / 分支两个端点是另一个窗口的事，仍未恢复）；
    ⑦ **新建 / 重命名 / 删除**：新建文件走既有 `PUT .../content`（空内容）、新建文件夹 `POST .../mkdir`、
    改名 `POST .../rename`、删除 `DELETE ...?path=[&recursive=1]`（[io/api_service.dart](io/api_service.dart) 的
    `getFilesWithMeta` / `getGitStatus` / `createDirectory` / `renamePath` / `deletePath`；路径常量取自协议包的
    `ApiPaths`，不写字面量，见不变量 4）。名字校验（空 / 路径分隔符 / 非法字符 / Windows 保留名 / 同名，见
    [validateEntryName](ui/services/workspace_paths.dart)）在**前端先挡一道**——核心的写文本端点**没有"仅新建"语义**，
    重名会被它静默覆盖，所以创建前还要**重新列一次目录**复查；行内改名（回车确认 / Esc 或失焦取消），重名给**行内**红字；
    删除前确认（目录**显式**递归：确认框里写明"里面的内容会一起删除"），**工作空间根永远不许删**（前端与核心各拦一道）。
    超大目录被核心截断时给一行「仅显示前 N 项」（`getFilesWithMeta` 保留 `truncated`，旧的 `getFiles` 会丢它）；
    ⑧ **目录在左、查看器在右，目录可一键收起（2026-10-04 三改：上下分栏已被推翻）**：打开文件后**不再**用覆盖层
    盖住目录——那会让"打开文件后新建 / 改名 / 删除根本点不到"，接线（`onPathRenamed` / `onPathDeleted`）也永远点不到。
    布局经 [split_panes.dart](ui/widgets/split_panes.dart)：**左栏** = 文件树，**右栏** = 查看器（1–2 个窗格），
    中间可拖；比例默认 **0.3** 并**记在面板状态**里（关掉再开还是刚才的比例）。
    **Git 历史 / Todo 不再是本窗的子 Tab**（用户 2026-10-19：「移除文件浏览窗口内的 git 与 todo」）——
    各归一个独立窗口（见不变量 28），文件窗只干"看文件"这一件事。
    **为什么从上下改成左右**（连着上次的理由一起推翻）：上下分栏把查看器**压扁**——代码是按行看的，高度比宽度更吃紧；
    而面板宽度是用户能拖的（右栏上限随窗口宽度变化）。**没打开文件时目录独占**（不留空分栏）。
    **收起 / 显示**：顶栏上的箭头键切换意愿（`_treeWanted`），收起后查看器占满整格。**意愿与"这一刻能不能
    显示"分开**——面板太窄时按下面的降级口径只显示查看器，但*不*清掉意愿，拖宽之后目录自己回来，不用再点一次。
    **降级口径**：可用**宽度** < 400px（`_treeSplitDegradeBelow`，每侧最小 200px）时只显示查看器，并在顶栏上
    **如实写出原因**（`tree-too-narrow-hint`：「面板太窄 · 目录已收起（拖宽右栏恢复）」）——不让用户对着一个看起来
    没反应的按钮猜。窄栏位的自保：目录头部（`根目录` + 同步作用域）的标题走 `Flexible` + 省略号；**查看器不再有
    自己的头部**——文件名 / 路径 / 语言标签 / 保存 / 预览源码 / 复制 / 下载 / 刷新那一条随多文件 tab 退场
    （用户 2026-10-19：「文件浏览页有一个标签了，旧的就可以去掉了（相应功能右键标签）」），文件级动作改走
    tab 右键菜单（见⑩），自然没有溢出。
    开 / 关查看器时文件树用 `GlobalKey`（`_fileTabsKey`）
    **搬**进 / 搬出分栏而不是重建：展开状态、选中项、已加载的目录都不丢。树里的改名 / 删除对已打开文件的联动经
    `FileTree.onPathRenamed` / `onPathDeleted` → FilePanel 更新窗格路径（缓冲实例不动）或关掉窗格并提示。
    ⑨ **根错误块上的「重连」按钮 = 显式重建远端（SSH）链路**：只在**根目录加载失败**那一支
    （`_rootError != null && !_listings.containsKey('')`）挂一颗 `Key('file-tree-reconnect')`（文案「重连」），
    点击走 [io/api_service.dart](io/api_service.dart) 的 `reconnectAgentSsh` → `POST /api/agents/{agentId}/ssh/reconnect`
    （无 body；agentId 取 **`teamId`** 这个真 id，**不是** `workspaceId` 的 `ws_<agentId>`——同口径先例见
    `FilePanel._resetWorkspace`）。这是 SSH 心跳**判失活之后**的手动恢复入口：**判活判据不变**（判死仍只认
    "连续 N 拍心跳丢失"），重连是判死之后的一次动作、不引入静态时长上限。成功 → 就地 `_reloadAll()`
    （展开状态不塌）+ 提示「已重连」；失败 → 只显一句可读原因（核心错误体的 `detail`，走 `AppToast`，见不变量 38），**不清空既有内容**；
    请求在途时按钮置灰并显示「重连中…」（防连点）。
    ⑩ **多文件同时存在（用户 2026-10-19：「支持多文件同时存在（目前仅支持单文件+二分屏）」）**：打开的文件排成一条
    tab 条（`file-tab-<path>` 选项卡 + `file-tab-close-<path>` 关闭键），点树 / 点 tab 都能切；**一个文档一份
    [EditorBuffer]**（`_buffers[path]`）——切 tab 不丢改动、改一个 tab 的名字或删掉它时其余 tab 跟着迁移或关闭，
    **没有 tab 再引用才释放**（`_releaseBuffer`）；已开着的文件再点只切过去，不叠第二个同名 tab。
    **分屏（`_split`）仍是"当前文件再开一个视图"**：两侧取**同一个缓冲实例**、就地编辑即同步（不是各一份，
    也不是"两个不同文件"）。
    **tab 是文件级动作的入口**（用户 2026-10-19：「文件浏览页有一个标签了，旧的就可以去掉了（相应功能右键标签）」）：
    [FileViewer](ui/widgets/file_viewer.dart) 的旧头部（返回 / 文件名 / 路径 / 语言标签 / 保存 / 预览源码 / 复制 /
    下载 / 刷新）整体退场，这些动作收进 **tab 右键菜单**（[file_panel.dart](ui/widgets/file_panel.dart) 的
    `_showTabMenu`）——**四组条目由用户 2026-12-07 拍板定稿**（口径见
    [docs/tmarkdown/C-file-explorer.md §1.1](../../../docs/tmarkdown/C-file-explorer.md)）：
    ① 编辑（保存 —— **有改动才出现**、切到源码/预览）② 内容（复制内容、**复制路径 = 绝对**、
    **复制相对路径 = 相对**，VS Code 同款）③ 磁盘（**在文件资源管理器中显示** = 打开文件夹并选中、
    重新加载）④ 其它（下载、关闭）；**算不出绝对路径时置灰并说明原因，不整条隐藏**。
    预览/源码切换、复制、重新加载、保存落在**活动窗格
    挂载着的查看器 state** 上（[FileViewerState](ui/widgets/file_viewer.dart) 的公开只读口 `isDirty` /
    `canTogglePreview` / `canCopyContent` / `canReload` 与动作 `togglePreview` / `copyContent` / `reloadFromDisk` /
    `saveIfDirty`），**下载与关闭对任何 tab 都可用**；未保存的改动在 tab 上**亮小圆点**（`ListenableBuilder`
    听共享缓冲的 dirty），保存后熄灭——旧头部的状态行没了，未保存态就挂在这颗点上，保存失败**一律走 `AppToast`**
    （静默自动保存失败也要可见；提示体系见不变量 38）。查看器内容区（Markdown / SVG 预览、只读正文、编辑正文）都包**常驻滚动条**
    （`Scrollbar(thumbVisibility: true)`；桌面端滚动条不自动常驻——用户 2026-10-19：「还有这个为什么又没给滑动条」）。
    ⑪ **tab 只属于查看器（IDE 口径），目录树头部独立**（用户 2026-11-10：「IDE 的 tab 一般不会放到目录那行上」）：
    顶部不再横贯整块的 tab / 工具条。文件打开时：窗口 chip 行 34px；左格 = `根目录` 头 26px + 目录树；
    右格 = tab 条 28px + 查看器。tab 条里只放文件 tab + 视图动作（收起目录 / 分屏 / 切方向 / 关窗格 / 关查看器）；
    工作空间动作（重置系统提示词 / Spec、[FileSyncButton](ui/widgets/file_sync_button.dart)）挂到目录树头部右侧。
    tab 视觉仍是**扁平矩形**（用户 2026-10-19 的"不是圆角胶囊"口径不变）：活动 tab 顶部一条 **2px 主色细条** +
    用正文底色与下方内容连成一片、非活动 tab 融进表面、相邻 tab 之间一条竖直分隔线（`file-tab-<path>` /
    `file-tab-close-<path>` 两个 key 不变）。**tab 多到装不下时底部常显滑块**（`file-tab-scrollbar`），
    滚轮落在 tab 条上横向翻；打开 / 切到远处的 tab 会自动滚入视野（用户 2026-11-10：「文件一多 tab 就进去了，还没有滑块」）。
    ⑫ **打开文件时树自动展开并选中它（插座⑥ [FileTreeReveal](ui/services/file_tree_reveal.dart)）**：
    树的展开状态 / 已加载目录 / 选中项 / 滚动位置全是私有态，而"打开一个文件"发生在离它很远的几处
    （中栏 Markdown 里点的路径经 [FileOpenRequest](ui/services/file_open_request.dart)、tab 右键的「在树中定位」），
    所以这些调用方只**广播"要看哪个文件的树"**（`request(workspaceId, path)`），由树自己落地三件事：
    逐级展开父目录（每级 `await _loadDir`，**失败就停在那一级**并 toast 可读原因）、选中它、按 `itemExtent`
    精算着滚进视口。三条硬口径：① `workspaceId` 不匹配**静默忽略**（别把别人的树搞乱）；
    ② **不重复 `_loadDir`**（已展开已加载的层不再拉一遍，`test/file_tree_reveal_test.dart` 用假核心的请求计数钉住）；
    ③ 树**比请求后挂载**时首帧后补认一次（右栏从没开过文件窗就是这个顺序），否则第一次会哑火。
    与 [FileOpenRequest](ui/services/file_open_request.dart) 的一点差别：**同一文件再次请求也自增 revision**
    （树可能已经滚走了），不做"同路径去重"。**不自动把树叫回来**——面板太窄时树本来就显示不出来
    （`_treeSplitDegradeBelow`），悄悄把树拉出来会挤掉查看器。
    **左键点 tab 也算一次定位请求**（用户 2026-12-13：「左键单击一次文件 tab 时目录树重新移到对应文件处
    ——用户可能在看别的路径时移开了」）：这一发在 `_activateFile` 的"已是活动文件就提前返回"**之前**，
    因为最容易踩的正是"点当前那个 tab 想回到它所在位置"——放在后面那次点击就成了"点了没反应"。

17. **首次使用有八步新手引导，处处可跳过**（[ui/services/onboarding_steps.dart](ui/services/onboarding_steps.dart)、
    [ui/services/onboarding_state.dart](ui/services/onboarding_state.dart)、
    [ui/widgets/onboarding_guide.dart](ui/widgets/onboarding_guide.dart)、
    [ui/services/onboarding_requests.dart](ui/services/onboarding_requests.dart)，**用户断言 2026-10-04**）：
    顺序**就是用户定的顺序**（不要顺手重排）：模型配置（设置页）→ 创建 agent → 配置 agent
    （模型 / 工具 / 记忆 / 提示词）→
    配置工作目录 → 启用插件 → 文件浏览 → Ctrl+J → demo 输入（「创建一名成员，负责插件开发」）。
    ① **浮层是非模态的**（盖在中栏上方一小块）：每一步的「带我过去」都要打开**真实界面**——设置页的
    「自定义模型」一节、建 agent 对话框、右栏「agent 配置」/「文件」窗（窗口宿主，见不变量 28）、插件管理面板、集成终端、
    工作目录选择器；模态对话框会把那些界面挡在外面，用户只能对着引导发愣；
    ② **只做导航、不替用户决定**：除最后一步外「带我过去」只是把人带到地方；最后一步把 demo 那句话
    **填进输入框**（光标就位、**不自动发送**，用户看清了自己按发送）；
    ③ **处处可跳过**：「下一步（跳过这步）」= 不做这一步直接走，「跳过引导」= 整段收工，两者都记进
    [OnboardingState](ui/services/onboarding_state.dart)（SharedPreferences `tree.onboarding.v1`，**UI 级偏好**，
    不占核心配置）⇒ 之后不再自动弹；设置页的「新手引导」卡片可以**重新显示**（清记录再从头弹一次），
    否则用户只能删配置才能再看一遍、也没法验证；
    ④ 跨面板的动作走**全局广播**（`ComposerPrefillRequest` / `WorkspacePickRequest`，与
    [TerminalToggleRequest](ui/services/terminal_toggle_request.dart) 同一范式）：引导在 MainPage 里、
    要落地的动作在消息面板里（只有它知道当前 agent / 会话、手里有那份工作目录配置），所以只广播
    「要做这件事」；右栏窗口用「窗口 id + 请求序号」表达（用户自己关掉窗后再点一次「带我过去」也要生效，
    不能被「值没变」吞掉）；
    ⑤ 偏好读不到（平台不支持 / 测试环境）时**静默不弹**，绝不因为引导把启动搞出未捕获异常。

18. **临时员工的产出不混杂进主消息流，去它自己的视角看**（[ui/services/subagent_transcript.dart](ui/services/subagent_transcript.dart)、
    [ui/widgets/subagent_view_switcher.dart](ui/widgets/subagent_view_switcher.dart)、[ui/widgets/subagent_process_list.dart](ui/widgets/subagent_process_list.dart)，
    **用户断言 2026-10-04**）：
    ① **主消息流的数据面就不含临时员工的行**（**2026-11-29 起**，`docs/subagent-out-of-main-feed-plan.md`）：
    面板所有取页都带 `view=main`（服务端按 `subagent_id == ''` 过滤，`total` / `offset` / `has_more`
    与 `at` / `from` / `before` 都在该行集上算），实时帧（`message` / `msg_start` / `msg_chunk` /
    `msg_end` / `tool_start` / `tool_end` / `ask_user_question_resolved`）按 `subagent_id` / 消息 id
    **直达** [SubagentTranscript](ui/services/subagent_transcript.dart)（`ingest` / `byId` / `touch`），
    `MessageList.visible` 在主栏退役。为什么必须在**数据面**：客户端丢行会让窗口留洞，而
    `MessageFeed` 的不变量是"连续全局下标"（滑块分母、`from=` 重锚、`at=` 定位全读它）；顺带每页
    少传约 1/5 的行。旧形态（`visible` = `!isSubagentMessage` + 零高度槽位）已删除——那些"看不见
    但仍在流里"的行会把折叠组一根根切断（现场一屏十几根 `运行命令×1`），见不变量 19 ⑪；
    `visibleStreamMessages` 仍是无服务端过滤的消费方（teammates 窗口 / 视角切换）的纯函数落点；
    ② 两处能看它的过程，且**共用同一份渲染**（[SubagentProcessList]）：**调用它的那次 `subagent` 工具调用的详情页**
    （就地看，里面的工具行还能再点进去看那条工具的详情），以及**中栏就地切换的「临时员工视角」**；
    ③ **进它的视角不新开窗口**（**用户断言 2026-10-04**）：借父 agent 那个窗口，只把**对话数据**
    换成它的（[ui/services/conversation_view.dart](ui/services/conversation_view.dart) 的 `viewMessages` / `viewContext` 是
    这条口径的唯一落点，面板只做接线）：消息区换成它的完整过程（顶部一行身份条：由「X」召来 · 第 N 层 · sub_… + 它自己的
    上下文读数 + 它自己的「工作中/空闲」），标题栏写「临时员工「名字」」；**输入框照常可用**
    （用户 2026-10-04：「允许用户停止 subagent 的工作、向其发消息」）——发出去的消息收件人是**它**
    （前端那条乐观气泡也打它的标记，否则会跑到主消息流里），核心走 `sendToSubagent`；
    它在跑时右下角那颗键是**只停它**的停止键；**用户停止/插话中止的那一轮不向发起者注入结束提示**
    （原因由用户自己说，用户往往马上又发一条让它接着干），而**出错导致的中止必须注入**；
    切 session / 换 agent / 整表重拉一律回到主会话，过程分栏里不存在的 id 也回主会话（`_effectiveViewId`）；
    ④ **切换的 UI 只有一处**：输入框右下、发送键左侧（[ui/widgets/subagent_view_switcher.dart](ui/widgets/subagent_view_switcher.dart)，
    与会话切换同族的胶囊 + 下拉，列出「主会话」与每一个临时员工）。标题栏那颗 badge 入口
    （与 teammates 平级的那颗）**已按用户 2026-12-06 摘掉**——同一个切换器在输入框右下就有，
    顶部不留两次；**进入视角后锁定会话切换**（对话页标题栏那颗「+」新建键与左栏「创建会话」行
    都会拒绝并说明原因：那个过程属于当前会话，切走这一屏就没意义了）；
    ⑤ **语义对齐——它与「发出这次调用的那个 agent」同级**（用户更正：**不是**与 teammates 同级），
    措辞一律「由「X」召来 · 第 N 层」，**不复用团队的「层级」一词**；父级名字从过程消息的
    `subagent_parent_id` 认（认不出就写「（未知调用方）」——**不编名字**）；
    ⑥ **它的上下文长度不计入主 agent 的读数**：中栏的「上下文」实时帧**不认**带 `subagent_id` 的（`_recordUsage` 直接返回），
    历史恢复用量也跳过带标记的消息；这个数字只在它自己的视图里显示（「它的上下文：1200 / 64000 tokens（不并进主 agent
    的统计）」）——临时员工是**另一个 LLM 上下文**，混进来会把主 agent 的读数带偏。主 agent 自己的
    上下文读数自 2026-12-06 起显示在右栏「LLM 调用」窗（见不变量 20 ⑥）。

19. **中栏消息流是"反向 ListView + 向上分页"的连续窗口**（用户 2026-11-22 拍板路线 2：反向列表 +
    向上分页 + 锚点保持；[ui/services/message_feed.dart](ui/services/message_feed.dart)、
    [ui/widgets/message_list.dart](ui/widgets/message_list.dart)、
    [ui/widgets/message_scrollbar.dart](ui/widgets/message_scrollbar.dart)）：
    ① 列表 `reverse: true` —— **局部下标 0 = 最新一条**，向旧递增；已渲染内容恒为一段**连续**的全局
    下标区间（不打洞、不画占位槽），全局下标**存在每一行上**（`FeedRow.globalIndex`）：滑块的"位置 /
    长度"、定位、裁剪全读它，不再由"槽位下标 × 占位高度"估算；
    ② 更旧的页接在**末尾**（`before=<窗口最旧一条的 id>` 单链，`appendOlder`）：追加后已布局子项的
    `scrollOffset` 一个像素都不变 ⇒ **零补偿**（旧模型的 `padAboveStamp` / 布局期 `correctPixels` /
    实测高度差那一层全部退役）；页与本地接不上（下标漂移）⇒ 退成"整窗重载末尾一段"自愈，绝不硬拼
    两段接不上的内容；补页失败只留哨兵，下次滑动再试；
    ③ **首屏 200 条**（`kInitialDisplayRows`：几千条的会话从 0 顺序布局会直接 AppHang，现场 7,578 条
    打开即挂死）；一页 **51 条**（`kMessageWindowRadius`：页大小 / 视口外多留 / 末尾常驻**三个口径
    同一个数**；用户 2026-10-04「中间页懒加载 +-200 条有点卡，改 +-50 条」——51 这个怪数是刻意的，
    50 在仓库里到处都是，51 才能被一次 `grep` 认出来）；
    ④ **只裁旧侧**（`trimOlder` + 面板 `_trimFeed`）：`keepGlobal = 视口最旧可见 - 51`，**展开中的
    折叠组整段钉住**（取组的 `from`，裁进去会把展开态切掉、整组塌回一行）；裁掉的都在视口上方 ⇒
    零位移、不重排可见行；窗口上限 `kMessageFeedMaxRows` = 2000 是容量口径，实际每次按"视口 + 51"裁；
    ⑤ **阅读模式冻结 + 缓冲**（D1）：列表 `pixels > 0`（用户离开尾部）时，实时新消息进尾巴缓冲不下发
    渲染；流式增量对"视口下方"的行也**不立刻长高**（反向布局里它们一变高就把上方内容整体推走）——
    积压到那一段进入视口或回到尾部时一次性合并；「回到底部」按钮带**"N 条新消息"角标**（`bufferedCount`）；
    ⑥ 右侧滑块**按全局下标算几何**：列表每帧上报
    [MessageWindowCoordinate](ui/services/message_feed.dart)（`first` = 最旧可见、`last` = 最新可见，
    **升序**上报；`rendered` = 真正画在屏幕上的行数，折叠组整段只画一行却占几十个下标）；长度 = 可见
    条数 / 全局条数、有抓得住的下限；坐标由**滚动通知**与布局两侧驱动，因为**滚动不重建父组件**
    （用户 2026-10-03「页面上滚，拇指不动」）；拇指直接监听坐标（`ValueListenableBuilder`）——滚动只
    重绘拇指、不重建列表；
    拖它 = 跳到该全局下标：窗口内直接滚，窗口外用 `from=<下标>` 取目标页、重锚后按 id 定位（`at=<id>`
    口径）；**按位置反解下标必须是绘制几何的严格逆**
    （[messageScrollbarIndexAt](ui/widgets/message_scrollbar.dart)）、**拖拽期间几何输入与拇指位置都
    钉住**（指针为准、松手再对齐真实坐标）——少了任一条，拇指都会被自己报出去的下标甩到指针前面；
    落点用实测反馈校正 ≤3 次（[MessageSeekCorrection](ui/services/message_feed.dart)，用户一动就放弃，
    绝不与用户抢）；滑块能指到的最靠后下标是 `total - 看得见的条数`；**必须显式关掉原生那条**
    （`ScrollConfiguration(...copyWith(scrollbars: false))`，
    [ui/widgets/message_list.dart](ui/widgets/message_list.dart)）——桌面 ScrollBehavior 会给每个竖向
    Scrollable 自动包一条原生 `Scrollbar`，不关就与自绘那条叠在同一条窄带里：一条稳、一条跳
    （用户 2026-10-03「主对话框的滑块乱跳」）；
    ⑦ **折叠组展开 / 收起是单点锚点，且钉住向下展开**（D4，用户 2026-11-25：「应钉住向下展开，
    上方零位移」；收敛 2026-11-22 的 D3「被点行顶边固定」）：控制条挂在组的**组尾**（时间上最旧那一格
    ——反向列表里它就是整组屏上最上面一行），组员摊在它**下面**；点击那一刻记下"控制条更旧侧那一行"
    （下标 `tail + 1`）的 `childScrollOffset` 作基准，布局期按实测增量把 `pixels` 挪同样多 ⇒ 控制条
    顶边纹丝不动、上方内容零位移、组员向下长。**全局只有这一处补偿**——向上补页、跟随、流式增长在
    反向列表里天然不位移。**2026-12-06 起**"组员"在 unit 模式里是**一扇固定高度的窗口**（一整行，
    高度 = 内容高夹到设置值，见不变量 37），所以展开只改**一行的有无**，组里多少条组员都不再影响
    外层的高度账；收起后窗口整扇消失，锚点事务一个字没改；
    ⑧ **「回到底部」**：有缓冲 ⇒ 合并缓冲 + 跳最新端；窗口不在尾部（被裁过 / 被 `at=` 重锚过）⇒
    重载末尾一段（`resetTail`，落点确定）；`total` 只随新消息与服务端 `total` 增长，裁剪与补页都不改
    滑块分母（滑块不乱跳的根基）；
    ⑨ 跟随模式仍是"粘底"：贴住就一直跟着长高走，用户一上滚立刻停手；
    ⑩ **内容不足一屏时不贴底**（用户 2026-11-25：「第一个消息应该在顶部，向下增量」）：反向列表默认
    把内容顶在页底（会话里只有一两条消息时那一条会蹲在最下面），`_updateBottomFill` 在列表**外面**
    补一段空白 = 外框高 −（实测内容高 + 内边距）⇒ 第一条消息钉在顶部、往后一条条向下长；补出来的
    列表自然不可滚，内容长过一屏后补 0。滚动模型一个字没改（`pixels == 0` 仍是跟随、分页仍是反向、
    锚点仍是上一条），只缩了视口；
    ⑪ **被过滤掉的行（`visible` 谓词）对折叠组是透明的**（**2026-11-29**，`_runSpanAt` /
    `_skipHiddenOlder|Newer`）：算 run 跨度时**跳过隐藏行继续扩段**、计数只数可见行，控制条锚在
    最旧的**可见**成员上（隐藏行渲染零高度，所以"整组连条都不显示"不会发生）。反例即旧实现：把
    隐藏行当边界 ⇒ 主 agent 的工具/思考行被交错切断，117 行窗口切出 34 根 `×1` 折叠条（隐藏行
    透明后是 4 根）。主栏现在已经没有隐藏行（不变量 18①），这条是给任何未来过滤留的硬口径。
    ⑫ **实时尾段并入紧邻的服务端 run 单元，不另开一根折叠条**（**2026-12-15**，
    `_buildVisualRows` 的 `liveInto` / `absorbed`，`RunSummary.liveTail`；`test/visual_row_test.dart`
    的用例「实时尾段并入紧邻的服务端 run 单元：一根折叠条」钉住）：服务端快照之后由实时帧到达的
    连续工具/思考行仍是一条条 message 单元，它们在服务端 run 单元**更新侧**紧邻时并进**那一个**
    组（同一根控制条、同一扇组员窗口、计数相加），而不是并排两根。现场症状：中栏并排出现
    「运行命令×24 · 思考×12」与「运行命令×4 · 思考×2」，切一次会话（重拉 `/units`，服务端把整段
    重合成一个 run）才消失。三条口径：
    - **并入的成员挂在 [RunSummary.liveTail]，不进 `members`**：`members` 那套分页状态
      （`membersLoaded` / `membersHasMore` / `members.length` 当 `runs/{runId}` 的 `offset`）
      只描述服务端那一截；全组读 `allMembers` / `allToolCount` / `allThinkingCount` /
      `allToolCountsByName` / `totalMessageCount`；
    - **被并的实时行不再单独出视觉行**（`absorbed` 跳过），但它们各自的全局下标不能丢：
      控制条 / 窗口两行带 `globalSpanEnd = globalIndex + liveTail.length`，
      滑块 `last` 与展开区间 `MessageRange` 的右端都读 `lastGlobalIndex`（否则滑块少算一截、
      裁剪会把组切掉）；
    - **边界仍然只认「可折叠行」**：中间隔着文本/提问/在跑的工具就不是同一组（`_groupableAt`
      为假即断）；隐藏行对组透明与 ⑪ 同口径。定位到被并入的成员时先展开那一组
      （`_runIdHoldingLiveTarget`）。

20. **「用量」与「核心日志」两块读数都直接读本机文件，路径只能来自握手**（
    [ui/services/usage_log_files.dart](ui/services/usage_log_files.dart)、
    [ui/services/core_log_files.dart](ui/services/core_log_files.dart)、
    [ui/widgets/llm_calls_panel.dart](ui/widgets/llm_calls_panel.dart)、
    [ui/widgets/core_log_card.dart](ui/widgets/core_log_card.dart)）：
    ① 数据根只有一个来源 —— 附着环境里的 `TREE_DATA_ROOT` / 握手可选字段 `data_root`（[io/core_attachment.dart](io/core_attachment.dart)）；
    拿不到就说"没有入口"（老核心 / 附着模式 / 核心未起），**绝不猜** `%APPDATA%\Tree` 之类的替代路径；
    ② 目录名按核心口径拼（`data/<agent_id>/<session_id>/…`）并做**路径穿越校验**（只允许 `[A-Za-z0-9_.-]`，
    拒绝 `.` / `..` / 空串），非法 id 只是"这一条读不了"，不是崩溃；
    ③ **只读尾部**（日志 200 行 ≤512 KiB、账本 600 行 ≤256 KiB）、坏行跳过并计数、任何 IO 异常都转成
    一句可读原因（"读不到"与"还没调用过"必须分得开）——这两块都是旁路读数，**永不抛、永不红**；
    ④ **账本会在"没有对话帧"的时刻增长**：压缩那两路（内置 `compact`、插件中转经执行站 `llm.call`）
    只写 `usage.jsonl`、不发对话帧 ⇒ 右栏「LLM 调用」窗不靠对话帧，而是由中栏在收到用量帧 /
    `llm_hidden` 系统提示帧 / 离开 `compacting` 状态时经 `WorkspaceArea.usage` 通知重读尾部
    （用户 2026-11-23 把这块从对话顶部移到右栏；压缩那笔也必须计入）；
    ⑤ **右栏窗的三条口径**（用户 2026-11-23：「信息还可以完全展开（超 20 分页），加折线统计图，
    不同数据来源 / 不同模型不要混杂」；
    [test/llm_calls_panel_test.dart](../test/llm_calls_panel_test.dart)：
    摘要一行、点开铺满时间 / 来源 / 模型 / 输入 / 缓存命中 / 输出 / 总计 / 耗时 / 数值来源；
    列表**每页 20 条**、从最近一页开始的页码翻页；折线的分组键恒为 `(source, model)`，
    同一模型的不同来源、同一来源的不同模型各画一条线，图例逐组列出（[ui/services/usage_stats.dart](ui/services/usage_stats.dart)）；
    来源 / 模型筛选同时作用于图与表 —— 图上是全部、表上是筛选后是禁止的；
    ⑥ **上下文读数不再占中栏一条横条**（用户 2026-12-06：「将对话页的上下文数据显示移到右侧的
    LLM 调用页」）：读数仍由中栏算（只有它有实时 usage 帧 + 详情 / 账本的兜底），经
    [context_reading_store.dart](ui/services/context_reading_store.dart) 按 `(agent, 会话)` 发布，
    右栏「LLM 调用」窗在汇总条上方画「上下文」一行（有上限才有进度条与分母）；右栏自己还留一条
    账本兜底（最近一次 `turn` 的输入长度，只有分子）。切会话 / 切 agent 不许丢读数：历史显示行不带
    `usage`（核心 `displayRowToJson` 恒为 null），所以 `_restoreUsageFromDetail` 按最后一条主 agent
    文本消息即查详情补读数（详情也没有时退回账本里最近一次非估算的 `turn` 输入长度），
    读数缓存按 `agent::session` 分键、跨切换保留（`_usageByAgent`）。

21. **临时员工的入口列表取自落盘名册，不随消息窗口抖动**（用户 2026-10-03：「进入某个临时成员的
    选项经常会无端变化」；[test/subagent_transcript_test.dart](../test/subagent_transcript_test.dart)）：
    入口（[ui/widgets/subagent_view_switcher.dart](ui/widgets/subagent_view_switcher.dart)）**不再**从
    「当前已加载的消息窗口」里数：`SubagentTranscript` 多了一层**落盘名册**
    （[ui/models/subagent_roster.dart](ui/models/subagent_roster.dart) ← `GET /api/agents/{agentId}/subagents`，
    数据源是 `data/<agentId>/<sessionId>/subagents.json`），名册条目**恒在**且排在消息流观察到的前面；
    名字与「谁召来的」也**名册优先**（消息还没加载 / 已被淘汰时仍然正确）。中栏窗口化只热视口附近
    （不变量 19）**不再影响入口**。名册拉取失败**不清空**（保留上一次 + 留一行日志），退回消息流那一份。
    **「不跨会话保留」照旧**：切 agent / 换会话 `SubagentTranscript.clear()` 把名册层与消息层**一起**清掉。
    - **过程数据同样不许依赖窗口**（用户 2026-10-11：「subagent 的工作数据不落盘，导致非常不稳定」——
      断言：跨会话不保留照旧，但工作数据落盘、方便后期复查）：进入某个临时员工的视角时，面板按 id
      拉一次它的**全部落盘工作数据**（对话与工具调用，`GET /api/agents/{agentId}/subagents/{subagentId}/transcript`
      ⇒ 读父会话 `messages.jsonl` 里带 `subagent_id` 标记的那一段），经
      [ui/services/subagent_transcript.dart](ui/services/subagent_transcript.dart) 的 `mergeTranscript`
      **合并**进分栏——同一 id **保留窗口里的活对象**（流式原地长，不许被复查副本顶掉）、新 id **按时间序插回**、
      只收本员工的、幂等。复查**按会话记账**（`_replayedSubagentIds`，整表作废即清），拉取失败**不清空**已有分栏
      （与名册同一降级口径）。
22. **运行态与停止只作用在「当前视角的那个人」上**（用户 2026-10-03：「临时成员的运行情况不应影响主 agent
    运行情况……只有切到对应视角后才改停止按钮，且仅停止对应临时成员」；本文件不变量 18、
    [test/subagent_view_test.dart](../test/subagent_view_test.dart)）：输入框主按钮的 busy / 停止键，主视角只看
    `agent_status` 里 **`own_running == true`**（= 主 agent 自己的轮次）；子级帧（带 `subagent_id`）**只**
    更新「那个临时员工自己在跑」那一份，绝不把主视角变成停止键（旧核心没有 `own_running` 时按 status 判，
    与接线前逐字一致）。切到某个临时员工视角后，busy / 停止键只看**它自己**，点停止只发**它**的 id
    （核心对 `sub_…` 关掉团队级联 ⇒ 只停它自己，父 / 兄弟 / 其他成员不受影响）。
    **下拉条目还要看得见"它此刻在不在跑"**（用户 2026-10-03：「临时成员下拉里要看得见"是否在工作中"」）：
    以**只读**参数 `workingIds`（就是面板那份 `_workingSubagents`）传进
    [ui/widgets/subagent_view_switcher.dart](ui/widgets/subagent_view_switcher.dart)，在跑的条目多一个
    **克制**的指示（小圆点 + 「工作中」，跟随主题色），空闲态**不加**任何东西；**主会话那条永不显示**
    （它不是临时员工）。状态**不塞回** `SubagentTranscript`——那是"过程 / 入口"的分栏，与"谁在跑"是两件事。

23. **右栏「正在执行的 tool」每行标注来源（agent · 会话）且点得动：点整行切中栏到那里**
    （[ui/widgets/tool_runs_panel.dart](ui/widgets/tool_runs_panel.dart) 的 `ToolRunNavigateCallback`、
    [ui/pages/main_page.dart](ui/pages/main_page.dart) 的 `_handleNavigateToToolRun`，与「问题回复」页的
    `QuestionNavigateCallback` 同一范式；`test/tool_runs_panel_test.dart` 钉住）：
    - 来源直接取快照里的 `agent_id` / `session_id`（核心已经给了）；**名字是加分项**——agent 名来自
      `GET /api/agents`、会话标题来自 `GET /api/agents/{id}/sessions`，**拉不到就回退显示 id**
      （`session_default` 显示成「默认会话」），**绝不编一个名字出来**；名字接口挂了**不影响**列表与「关闭」。
      请求量有界：agent 列表一次、会话列表按**快照里出现过的 agent** 各一次并缓存。
    - 定位语义是**只切上下文、不滚动到某条消息**（与「问题回复」定位的区别）：`MainPage` 切
      `_selectedAgent` / `_currentSessionId`、递增 `navigateTrigger` 并清空 `navigateMessageId`；
      中栏 `MessagePanel` 因此走"只切会话"那条路（`_switchToRequestedSession`，目标会话不在本地列表时
      **不猜**：记成"该 agent 上次浏览的会话"并重拉列表，由服务端列表决定选中谁）。
    - **未接定位回调或该行没有 agent id ⇒ 整行不可点**（`onTap == null`，不假装能跳）；
      目标 agent 已不存在 ⇒ 可读提示并**不动**当前上下文。
24. **提问卡片支持一次问多道题：单问保持老行为，多问逐题作答后一次交齐**
    （用户要求 2026-10-04：「ask_user_question 工具仅支持单个问题（改为支持多问题）」；
    [ui/widgets/message_list.dart](ui/widgets/message_list.dart) 的 `_AskQuestionCard`、
    [ui/widgets/question_panel.dart](ui/widgets/question_panel.dart)、
    [ui/models/message.dart](ui/models/message.dart) 的 `ChatMessage.questions`/`answers`，
    `test/ask_question_card_test.dart` 钉住）：
    - **形状**：一条提问 = 一张卡片，`questions` ≥ 1（老核心只给 `question`/`options` ⇒ 前端按它们
      合成一项）；作答回调 `onAskAnswer(id, List<String> answers)` 与 WS `user_answer` 的 `answers` 一一对应；
    - **单问不回归**：点选项**立刻**作答、输入框回车/发送作答（与改动前逐字一致）；
    - **多问**：每题各自"选项点选（可再点取消）/ 自由输入"（自由输入优先于点选），底部
      「提交全部回答」一次回传，按钮旁如实标注「还有 N 题未作答」；**未答完也允许提交**，
      未作答项传空串（核心显示为「未作答」），**不许替用户编答案**；
    - **已作答**：卡片底部逐题列出答案（未答的写「（未作答）」），不再显示输入框；右栏「问题回复」窗
      同样逐题渲染与作答（`ApiService.answerQuestion(qid, answers)`）。

25. **三栏骨架的宽度规则：中栏可折叠，让出的宽度归展开着的侧栏**（[ui/pages/main_page.dart](ui/pages/main_page.dart)、
    [ui/widgets/message_panel.dart](ui/widgets/message_panel.dart) 的 `onCollapse`，
    **用户断言 2026-10-04**：「中间页支持折叠（右侧面板文件浏览时还是不够用）」，
    `test/main_page_center_collapse_test.dart` 钉住）：
    - **宽度只有下限，上限由"中栏保底"定**：左 200 / 右 240，两栏**合计** ≤ 可用宽度 − 固定占用
      （活动栏 48 + 可见的分隔条 6×n）− 中栏保底；中栏保底 **展开时 360**（它的标题栏 + 输入框区本身就要这么宽，
      按更窄的宽度布局当场 `RenderFlex overflow`）、**折叠时 40**——所以折叠中栏后侧栏能一路拖到接近整窗宽，
      展开中栏后再用同一份预算**等比收敛**回来；
    - **折叠 = 收成 40px 窄条，内容仍按"折叠前的宽度"挂载**（`ClipRect` 裁剪 + `IgnorePointer` +
      `TickerMode(false)`）：会话、消息滚动位置、输入框草稿都还在。按 40px 重排会把消息流挤成一列、
      把滚动位置夹回去，所以中栏的"折叠前宽度"是反算出来的（它是弹性列，没有固定宽度），且**永不低于 360**；
    - **让出的宽度交给展开着的侧栏**：右栏优先（折叠中栏的动机就是"右栏读文件要地方"），右栏也收着就给左栏，
      两侧都收着则那块空间留空。承接侧按**父级给的真实宽度**布局（`_buildSidebar(fill:)`），而不是按它自己的宽度状态；
    - **承接侧的分隔条同时收起**：那一侧的宽度此刻由窗口决定，拖它不会有任何位移（留着一颗拖不动的分隔条只会误导）；
      拖另一颗也不会偷偷改掉它的宽度状态（否则展开中栏后它会莫名变窄）；
    - **三栏面板常驻、不卸载**：每栏外面那层 `Flexible` 是**常驻**的，只是 `flex` 在 0/1 之间变——
      按状态换控件类型（`SizedBox` ↔ `Flexible`）会让整棵子树重建，滚动位置与当前页签全丢。

26. **中栏空态：只在"确实加载完且真的没有消息"时出现，标识是主题色的 TREE 字标**
    （[ui/widgets/welcome_mark.dart](ui/widgets/welcome_mark.dart)、
    [ui/widgets/message_list.dart](ui/widgets/message_list.dart)，
    `test/welcome_mark_test.dart` 与 `test/message_panel_agent_switch_test.dart` 钉住，
    **用户要求 2026-10-04**：「中间页的 hello 标识有点 out-of-date 且与本应用主题色不合」）：
    - **不许闪**：切 agent / 首载 / 切会话期间窗口本来就是空的，但这不是"没有消息"——那时渲染**静态骨架**，
      空态只在历史真正落地（或明确失败）之后出现；有插件卡片时也不显示欢迎页；
    - **标识是纯样式的主题色字标**（`TextStyle` + `ShaderMask` + `Container`，**不加资源、不动 pubspec**）：
      `TREE` 大写、宽字距、w800、**主色渐变**（深色 亮绿→渐变深绿；浅色 深绿→中绿），下面一条
      **HUD 三段线**（中段更粗更亮、两侧短段带缺口，呼应应用图标那圈断口弧），再一行「你好，欢迎使用」；
    - **不许回到底层 emoji**：`👋` 是平台彩色字体（Windows 上是黄色），染不上主题色，
      在绿 + 近黑的品牌配色里是外来色。

27. **插件与站点卡片都能点进详情页；两个页面共用一份版式，写在同一个文件里**
    （[ui/widgets/plugin_detail_page.dart](ui/widgets/plugin_detail_page.dart) 的 `PluginDetailPage` +
    `StationDetailPage`，[test/plugin_detail_page_test.dart](../test/plugin_detail_page_test.dart) 钉住，
    **用户要求 2026-10-14**：「每个插件卡片点击后进入详情页查看插件介绍」「每个站点卡片点击后进入详情页查看
    站点介绍与配置站点」）：
    - **插件页全程只读**：介绍（读 `plugins.yaml` 的 `description`，**不取** `initialize` 里的说明——启动失败的
      插件最需要介绍，而它恰恰没握手过）/ 基本信息 / 内置运行时（未就绪就把核心给的原因摊开，不显示"能跑"）/
      运行态 / 提供的工具 / 它建的与它订阅的站点。改配置仍然只走卡片上的「编辑」弹窗（那里有字段校验与拉起进程的
      安全二次确认），**两处都能写就会分叉**；
    - **站点页是唯一的写面**，三格：可订阅插件数量、已订阅插件的**禁用开关**、`config` 里的自定义项（增 / 删 / 改）。
      进页面**必定重新 GET 一次真值**（卡片那份来自 WS 节流的快照，写操作要落在当前值上）；写成功后直接用核心回的
      **改后详情**刷新，不再发第二次 GET（少一次往返，也不会"界面比核心新"）。内置站只给「可订阅插件数量」这一格
      可写，介绍与自定义配置**只读**并写明原因（口径在核心的点位表里）；
    - **禁用 ≠ 退订要在界面上看出来**：被禁用的订阅者**仍留在列表里**（标「已禁用」），发出去的是
      `{"disabled": true}` 而不是退订请求；
    - **缺东西就说什么缺，不猜**：介绍为空就给「这个插件没有写介绍。点卡片上的「编辑」，在「介绍」里补一段」，
      详情读不出来给红条 + 重试按钮，而不是渲染一张空白详情页；`_Kv` 的空值一律显示「—」；
    - **可测性**：卡片与写操作控件都带 Key（`plugin-detail-custom-<id>` / `plugin-detail-builtin-<id>` /
      `station-detail-<stationId>` / `station-detail-sub-<订阅键位>` / `station-detail-config-<键>`），测试不靠文案
      找 widget；详情页是 push 进路由的，**旧面板仍挂在下面** ⇒ 断言必须 `find.descendant(of: find.byType(...))`
      限定范围（同一个站点 id 在「它建的」与「它订阅的」两栏各出现一次，不限定就命中多个）。
    协议侧：路径模板全在 `ApiPaths`，订阅键位里的 `|` 与 id 里的空格一律 `Uri.encodeComponent`
    （[test/plugin_admin_api_test.dart](../test/plugin_admin_api_test.dart) 钉这一条）；核心口径见
    [server/README.md](../packages/tree_core/lib/src/server/README.md) 不变量 17 与
    [plugin/README.md](../packages/tree_core/lib/src/plugin/README.md) 不变量 20/21/22。

28. **右栏是「窗口宿主」：设置 / 文件 / 详情 / MCP 配置 / 模型信息 / 问题回复 / 正在执行的 tool /
    插件面板槽位都是"按需打开的窗口"**（用户 2026-10-18 定稿：「右侧面板不要做那种固定的栏，改为窗口式，
    像 VS Studio 一样，把设置、文件查看、详情、etc 统一化，按需打开」）（
    [ui/widgets/right_panel_host.dart](ui/widgets/right_panel_host.dart)、[ui/pages/main_page.dart](ui/pages/main_page.dart)）：
    - **右栏长期存在**：一个窗口都没开也还在（空态里一颗「打开窗口」按钮），所以**没选中 agent 时**插件卡片
      点进的详情也有地方显示（旧形态下未选 agent 右栏是空白占位，详情无处落——用户反馈的痛点）；
    - **「+」是页内路由页**（不是 `Navigator.push` 全屏）：可用窗口**5 列 × 4 行**网格排列，超过 20 个分页；
      点一项打开并聚焦，chip 上可关闭；**「+」跟在最后一个 chip 之后**（在这条横向滚动行内，标签多时随视图
      一起滚），不钉在最右端——它就是"再加一个窗口"，位置该在窗口序列末端（用户 2026-10-19：「窗口的「+」
      固定在右侧不够人性」）；折叠键（chevron）仍钉在最右；
    - **窗口种类由主页面算好传入**（`List<RightPanelEntry>`）：9 个内置（文件 / MCP 配置 / **agent 配置** / 问题回复 /
      正在执行的 tool / 详情 / 设置 / **Git 历史** / **Todo**）。片 E 起不再有插件声明的
      `panel` 槽位：窗口与浮层都由 UI 插件自己负责，主机**不认识**任何具体窗口；
    - **「agent 配置」页是四 tab 的配置宿主**（`modelInfo` 这个窗口 id 保留，兼容引导与测试定位）：
      模型配置 / 工具配置 / 记忆管理 / 系统提示词
      （[ui/widgets/agent_config_panel.dart](ui/widgets/agent_config_panel.dart)）。
      四个子面板用 `IndexedStack` 常挂、**各自只保存自己负责的字段**（模型段 PATCH 模型与参数覆盖、
      工具段只 PATCH `tool_policy`、记忆段 PATCH `memory-config`、提示词段只 PATCH `agent.system_prompt`），
      避免跨 tab 把对方加载时的旧值覆盖回去；记忆配置的全部阈值 / 权重 / 预算 / TOP N 都在记忆 tab 可改
      （无硬编码常量），模型选择（embedding / 提取 LLM）只在模型 tab 写同一份 `config.json`；
      系统提示词 tab 的下半是**只读快照查看器**（段来源 / 字符数 / dirty 提示，不支持直接编辑字节）；
    - **「文件」窗**在未选 agent 时显示「请先在左侧选择或创建一个 Agent」（其余窗口照常可用）；
      「文件」窗支持**多文件同时存在**（tab 条，见不变量 16 ⑩）；其 markdown 预览用**真渲染器**
      （`flutter_markdown_plus` 的 `MarkdownBody`，与中栏消息同源）：代码块 / 表格 / 引用等内置块正常渲染
      （用户 2026-10-19：「内置代码块、表格等无法正常渲染」）；
    - **「Git 历史」/「Todo」是独立窗口**（用户 2026-10-19：从文件窗移出，各归一窗），未选 agent 时同样给空态提示；
    - **窗口 chip 行挤不下时常显横向滑动条**（`right-panel-chip-scrollbar`，鼠标滚轮竖直滚动**映射成横向翻页**）：
      被挡住的 chip 与关闭键能拨出来；**chip 字重跟随界面字重设置**（从 `DefaultTextStyle` 派生，不再写死
      w400/w600）（用户 2026-10-19：「窗口标签栏被挡住了，需增加滑动条。而且窗口文字粗细似乎不受设置影响」）；
    - **窗口尺寸过窄时右栏自动折叠**（可用宽度**跨越 1120px 阈值**那一下动作）：变窄 ⇒ 右栏自动收起；变宽 ⇒ 只有
      当它是**被自动收的**才自动展开，**用户自己收的不抢着开**——省得手动点折叠键（用户 2026-10-19：
      「窗口尺寸过小时自动折叠」）；
    - **「详情」窗**标了 `autoOpenOnSelection`：中栏选中工具 / 思考行、插件卡片 `DetailSelection.inject`
      时**自动打开并聚焦**；
    - **设置**收进右栏「设置」窗（[SettingsPage](ui/pages/settings_page.dart) 的 `embedded` 模式，不再
      `Navigator.push` 全屏）；「重新显示新手引导」改走 `onReplayRequested` 回调（窗口没有路由返回值可等）；
    - 已打开的窗用 `IndexedStack` **常挂**：切窗不重建，文件树的展开态 / 查看器缓冲都不丢；
    - `WorkspaceRefreshService.takeAreas()` 是"取走即清空"：**只由主页面一个监听者**消费，再按区域透给
      「文件」窗（files）、「Git 历史」窗（git）、「Todo」窗（todo）与「正在执行的 tool」窗（两个监听者会互相抢）。

29. **主题中性化：背景 / 表面 / 层次 / 边框 / 正文一律中性，绿色只留在标志性位置**（用户 2026-11-08：
    「背景改为普通 IDE 的黑色、深灰色或者白色，只有一些标志性的地方以及一些特殊文字用绿色」）
    （[ui/app_theme.dart](ui/app_theme.dart)、[ui/theme_service.dart](ui/theme_service.dart)）：
    - 深色 = `#1E1E1E` 底 + `#252526` 面 + `#2D2D2D` 抬升 + `#333333` 边框 / `#3C3C3C` 描边 + `#E6E6E6`
      正文 / `#9E9E9E` 次要文字；浅色 = `#F3F3F3` 底 + 白面 + `#E4E4E4` 抬升 + `#E0E0E0` 边框；
    - **分割线 / 描边 / 卡片边 / 输入框常态边不再由主题色派生**（那是"满屏绿"的根源）：只有
      `primary` / `primaryContainer`、输入框**聚焦环**、选中态与主按钮仍随主题色；`ThemeService.derive*`
      保留（欢迎字标与既有派生断言仍用）；
    - 组件一律走 `Theme.of(context)` 取值，所以中性化只改两个 `ThemeData`（`AppTheme.light/dark`）；
      核心未就绪的错误页 / 单实例提示页也复用 `AppTheme.dark`，不再各抄一份；
    - 终端 16 色里的 0 / 7 / 8 号（黑 / 白 / 亮黑）改中性，ANSI 语义色（红 / 绿 / 黄 / 蓝 …）保留。
    - **文字选区**属"选中"类，跟主题色走，但**半透明薄涂**（浅色 = 深主色 20% / 深色 = 主题色 30%）：
      原来深色写死的不透明 `#4DD0E1` 会把整段正文压成剪影（用户 2026-11-21：「这个看上去好老啊」），
      薄涂既看得见选中范围、又不吃正文；手柄仍是实色（要拖得住）。终端选区复用同一个 token。

30. **设置页是 IDE 式「左目录 + 右内容」，按自身可用宽三档响应式**（用户 2026-11-08：「目前 UI 的插件设置页是
    一整页的条目排开，应该改成左侧目录栏，右侧才是具体选项」）（[ui/pages/settings_page.dart](ui/pages/settings_page.dart)）：
    - 7 个分类（外观 / 编辑器 / 模型 / 运行与链路 / 插件 / 窗口与托盘 / 关于），默认「外观」；
      目录项 Key = `settings-nav-<id>`，chip 形态 = `settings-nav-chip-<id>`；
    - 断点按**设置页自身宽度**：≥620 文字目录（176）/ 420~619 图标栏（44，Tooltip 显示名称）/
      <420 顶部横向 chip 行——右栏默认 340、最小 240，所以默认落在图标栏档，内容宽度不劣化；
    - 内容区每个分类一个 `ListView`（Key = `settings-content-scroll-<id>`），用 `IndexedStack` 常挂：
      切分类**不丢滚动位置**，也不丢「主题色」卡里未提交的自定义色号草稿；
    - 新手引导的 `focusModels` 直接选中「模型」分类（不再靠 `Scrollable.ensureVisible` 滚动锚点）；
    - 新增设置项时**必须**归进某个分类（`_categories` 的 `sections`），不允许再加"堆在最下面"的分区。

31. **右栏窗口可声明期望宽度：只放宽、不缩窄，用户缩过就彻底让位**（用户 2026-11-08：「右栏窗口允许打开时
    根据具体的内容调整窗口的大小（如拉大右栏）。但保证用户主动缩小后仍可用」）
    （[ui/widgets/right_panel_host.dart](ui/widgets/right_panel_host.dart)、[ui/pages/main_page.dart](ui/pages/main_page.dart)）：
    - `RightPanelEntry.preferredWidth`（null = 不请求）；宿主只在**用户主动打开 / 聚焦**时回调
      `onWindowActivated`，初始化按 `openByDefault` 挂载**不请求**（避免一启动就把右栏拉宽）；
    - 主页面收到回调后**帧后**执行（外部 openRequest 走宿主 `didUpdateWidget`，同步改状态会报
      "setState() called during build"），用既有 `_dragCouple` 夹取预算（中栏保底 360、左栏最低 200），
      目标宽与当前宽**取大**——已经更宽就不动；
    - **用户拖过右栏分隔条**（`_beginSideDrag(false)` → `_rightWidthUserOverride`）后，本会话内忽略所有
      `preferredWidth`；中栏折叠（右栏承接空间）时也不参与；
    - 期望宽度表：设置 720 / 文件 560 / agent 配置 600 / MCP 520 / 详情与 toolRuns 460 / questions 与 todo 400。

32. **模型池按 kind 分三类，消费方只列 chat**（MP-3 / MP-4，[ui/services/model_pool.dart](ui/services/model_pool.dart)、
    [ui/pages/settings_page.dart](ui/pages/settings_page.dart)、[ui/widgets/create_agent_dialog.dart](ui/widgets/create_agent_dialog.dart)、
    [ui/widgets/model_info_panel.dart](ui/widgets/model_info_panel.dart)、[ui/widgets/teammates_window_page.dart](ui/widgets/teammates_window_page.dart)）：
    - `kind ∈ {chat, embedding, decision}`，旧数据缺省视为 `chat`；`protocol` 由 `kind` 推导
      （chat/embedding → `openai`，decision → `jev`），编辑器只读展示；
    - 设置页模型编辑器**新增时可选 kind，编辑时禁用**（后端 MP-2 规定 kind/protocol 不可改）；
      新增请求必带 `kind` + `protocol`，编辑不带；embedding 必填 `dimensions > 0`，
      decision 必填 `confidence_threshold ∈ (0,1)`；`base_url` / `api_key` 编辑留空 = 保留原值，密钥永不回显；
    - 模型列表显示 kind 徽标，embedding 追加「· N 维」、decision 追加「· 阈值 X」；
    - 创建 Agent / 右栏「agent 配置 → 模型配置」/ 团队成员模型分配**只列 chat**；没有 chat 模型时提示
      「没有可用的对话模型，请先在设置页新增 chat 模型」。前端过滤只是体验层，
      后端绑定校验仍须拒绝非 chat（MP-2）。

33. **圆角统一走 `AppRadius` 五档尺子（2 / 6 / 8 / 16 / 999）**（用户 2026-11-10：「更多圆角化」，
    [ui/app_radius.dart](ui/app_radius.dart)、[ui/app_theme.dart](ui/app_theme.dart)）：
    `xxs` 2 只给栏级表面收边（侧栏列 / 条 / 终端底 / 文件 tab 条、分隔线），`xs` 6 给微件（关闭键 / 小徽标 / 行 hover），
    `sm` 8 给控件（输入框 / 三翼按钮 / 菜单 / 工具行 / 代码块 / 面板 chip），`md` 16 给容器（卡片 / 对话框 / picker / 附件 / 气泡 / composer），
    `pill` 999 给胶囊（状态徽标 / pill / 进度条 / 滚动条）。文件 tab **项**仍是扁平矩形（不变量 16 ⑪），
    `FilledButton` / `Chip` / `Switch` 保持自带胶囊；改档只改 [ui/app_radius.dart](ui/app_radius.dart) 的 5 个常量。
    主题层（Card / Dialog / Input / 按钮 / 菜单 / SnackBar（已退役，仅兜底）/ Tooltip / Checkbox / Scrollbar / Chip）只在 `AppTheme` 配一次，
    组件层不得再出现 `BorderRadius.circular(<数字>)`。

34. **Markdown 分两套：中栏消息 / 思考详情走自研引擎，文件预览暂时仍走 `MarkdownView`**
    （RENDER M1，用户 2026-11-26 拍板"自研 Markdown + 取消卡片"；
    [ui/text/markdown/](ui/text/markdown/) 的 `ast` / `block_parser` / `inline_parser` / `styles` / `render`）：
    - **为什么自研**：markdown 包是"每块一个 `SelectableText`"（跨块框选断掉），也让"行内公式塞小字"
      这类排版无从下手；自研之后每个块都是 `Text` / `Text.rich`，一条消息一个 `SelectionArea`；
    - **红线**：`build` 里不许全文解析（解析结果按**原文**记忆化，`parseMarkdownMemo` 上限 48 条，
      `dart:core` 的 `Map` 保插入序做 FIFO 淘汰）；不许新增 `SelectableText`；不许引第三方渲染依赖；
      代码块 / 表格的横向滚动用 `SingleChildScrollView + Scrollbar`；同一段文本每帧解析出的块数 / 行数必须一致
      （滚动探针与补白依赖它）；
    - **首批语法**：围栏代码块（等宽 + 浅底 + 语言标签，**无复制键、无描边**——复制交还给选区）、
      行内代码、引用、`#`~`######` 标题、无序 / 有序列表（一层嵌套）、`---` 分隔线、段落，
      以及 `**strong**` / `*em*` / `~~del~~` / `[文本](href)`（M1 只给弱色、不接点击）/ `![alt](src)`（只留 alt）；
      表格与可点链接是 M4；`$…$` 公式是 M3（**M1 刻意不解析**：先吃掉 `$` 会把 `$HOME` / `$1` 吞掉）；
    - **文件预览**在 M1 仍用 `flutter_markdown_plus`（那边还要路径点击与表格），M4 切过来之后才删依赖；
    - 正文口径不变：消息 14 / 1.55 / w500，思考详情 13 / 1.6（紧凑块间距）；**流式期间不排 markdown**
      （逐字揭示的纯文本，封口后才定稿渲染），巨型思考仍按 6000 字定居分块；
    - **内部计算标尺 [metrics.dart](ui/text/markdown/metrics.dart)（RENDER M1.1）**：自研渲染的真正价值
      ——旧链路只能"渲染完再量高度"，补白与锚点因此只能帧后猜（见
      [docs/scroll-jitter-fix-plan.md](../../docs/scroll-jitter-fix-plan.md) §3-S3）。
      `MdMetrics.of(text)` 给**与宽度/主题无关**的结构指纹（块数 + 每块类型/硬行数/字符数，
      同一段文本恒等 ⇒ 可直接当行高缓存的键）；`measureHeight(width, styles)` 用 `TextPainter`
      **预排**（只算不画）算出该宽度下的高度并按 `(指纹, 宽度, 样式键)` 缓存。间距常量（块间距 /
      标题间距 / 引用内边距 / 代码块内边距 / 列表缩进）与渲染**同源**（都在 `MdStyles` 里），
      实测一致性 ≤ 0.5px。**消费点**：S3（补白布局期一次算定，已落地，TC-SC-02 转绿）、S7（行高缓存 + 增量渲染）。
    - **全套行高标尺 [ui/metrics/row_metrics.dart](ui/metrics/row_metrics.dart)（RENDER M2）**：
      `RowStyle` 是**唯一一份**行排版常量（工具行 / 思考行 / 折叠条 / 系统提示 / 提问块的字号、行高、
      内边距、行间留白），widget 与标尺都引用它；`RowMetrics` 按行类型给高度
      （`text`/`user`/`tool`/`thinking`/`notice`/`ask`/`collapseRun`）与行间留白（`gapOf`，
      `message_list` 的 `Padding(bottom:)` 同源）。一致性用例
      [test/message_metrics_test.dart](../test/message_metrics_test.dart)：工具/思考/折叠条/系统提示（收起+展开）/提问块（展开+收起+已作答）/agent 正文，**标尺 vs 实测 ≤1px**（非文本控件的高度全部钉成 RowStyle 常量，渲染服从标尺）。
      同一文件里的 `RowExpandStore` 是"可折叠行展开态"的唯一真源（组件与标尺共用）。

    **工作区路径可点开**（2026-11-21，[ui/services/file_open_request.dart](ui/services/file_open_request.dart)）：
    路径识别走 `MarkdownView` 的 markdown 内联语法（**不改原文**，`MarkdownBody.data` 仍是用户输入）：
    行内代码里的路径与正文裸路径（至少两段、末段带扩展名；URL / 目录不算）生成 `tree-file:` 链接，
    相对链接按当前 Markdown 文件所在目录解析；点击 → `FileOpenRequest`（全局请求）→ MainPage 展开右栏
    「文件」窗 → FilePanel 按 `workspaceId` 认领并在 tab 条打开（同一请求只认领一次；作用域不匹配则忽略）。

35. **任务栏身份统一：进程启动早期按 `TREE_APP_USER_MODEL_ID` 设置 AUMID**（2026-11-21，
    [io/app_user_model.dart](io/app_user_model.dart)、[main.dart](main.dart)）：
    Windows 下在 `runApp` 之前调用 `SetCurrentProcessExplicitAppUserModelID`（核心注入
    `TREE_APP_USER_MODEL_ID`，缺省兜底 `Tree.Desktop`）；多窗口（`w1` / `w2`…）因此归到
    **同一个任务栏按钮**，不再各自成组。非 Windows / 老核心 / FFI 失败一律空操作，绝不挡住界面启动；
    常量值必须与核心的 `kAppUserModelId` 一致（运行时以环境变量为准）。

36. **左栏常驻的是「会话」，Agent 列表是**按需挤出的选择器**（用户 2026-11-22：
    「大多数情况下，用户根本不用这个列表（用户更倾向于创建会话），希望改成点击 agent
    列表后在左侧弹 agent 列表，现在 agent 列表的位置放会话，支持创建等操作各类，
    选择后折叠该页」；三条形态口径同轮追问确认：挤位式 / 活动栏两颗键 / 选完收起）
    （[ui/pages/main_page.dart](ui/pages/main_page.dart)、[ui/widgets/session_list_panel.dart](ui/widgets/session_list_panel.dart)、
    [ui/services/session_list_bridge.dart](ui/services/session_list_bridge.dart)，
    `test/main_page_session_rail_test.dart` 与 `test/session_list_panel_test.dart` 钉住）：
    - **活动栏第一颗键是「会话」**（`_leftPanel == 0` 这一格现在画会话列表），第二颗才是
      「Agent 列表」——它不再是面板，而是**挤位列的开关**（再点收回）；插件 / 下载 / 产线依次后移；
    - **Agent 列是挤位式的**：`SizedBox(key: 'main-agent-column')` **常驻**在活动栏与会话列表之间
      （宽度 0 = 收着），展开时会话列表被**往右挤**而不是被浮层盖住；它的宽度只由"窗口养不养得起"
      决定（期望 240、下限 160，最小窗口 1024 + 右栏展开时 `48+160+200+240+360+12 = 1020 ≤ 1024`
      仍不溢出），**先让路的是它自己**，绝不把中栏 360 的底线挤破；宽度 0 时不挂载内容
      （否则两个面板各有一句「点击空白处折叠左栏」，手势与断言都会撞车）；
    - **选完就收**：选中 agent（或新建成功）/ 点标题栏箭头 / 点列表下方空白处都收起这一列，
      并把左栏切回会话面板 —— 它只是选择器，选完就该让位给会话；收起这一列**不等于**收起左栏；
    - **会话面板不持有会话状态**：数据与操作全部经 [SessionListBridge](ui/services/session_list_bridge.dart)
      与中栏往返（中栏在 build 里排帧后发布快照，覆盖切 agent / 加载 / 新建 / 删除 / WS 的
      `session_created`、`session_renamed` 全部路径；快照没变不发通知；`release(owner)` 只认自己
      那一份发布权，旧实例清不掉新实例的数据）。会话列表项**只有标题 + 最后活跃时间**
      （用户选的是"简洁"这一档），右键 / 长按给重命名 / 删除（默认会话不给）；
    - **列表是两级树**（用户 2026-12-06：「做树状列表，不再扁平铺开，按类型（pinned/未置顶）、
      时间（今天/一周内/一月内/更早）做两级」；分组口径是纯函数
      [session_tree.dart](ui/services/session_tree.dart)，`test/session_tree_test.dart` 钉边界）：
      一级 = **类型**（`置顶` / `未置顶`，没有置顶会话时**不出现**空标题），二级 = **时间桶**
      （`今天` / `一周内` / `一月内` / `更早`，按**本地日历日**判今天、`updatedAt = 0` 的老数据落
      「更早」、时间戳在未来也算今天）。**置顶组不再分桶**（用户亲手挑的一小撮，语义是"我说了算"），
      桶内**保持中栏发布的活跃倒序**（分组函数只分组、不重排）。组标题可点折叠（键
      `session-group-*` / `session-bucket-*`，默认全展开，折叠状态只活在内存里）；
    - **「创建会话」占列表第一行**（`session-create`，用户 2026-12-06）：它与对话框顶部那颗「+」
      **是两个入口**（用户明确要求都留）——这里是"我在看列表、想再开一个"的顺手位置，那颗是
      对话页的操作键；动作仍转交中栏（[SessionListBridge.createSession]），不另立一套。
      没选 agent / 中栏没挂载时置灰，锁定态点它只提示原因；
    - **锁定态与对话页同口径**：正在看临时员工的过程时（中栏经 bridge 发布的那份锁）点会话或
      「创建会话」行都**只提示原因、不执行**——那个过程属于当前会话，切走这一屏就没有意义了；
      左栏列表 / 左栏「创建会话」/ 对话页「+」是同一类动作的三个入口，不许一个拦一个不拦；
    - **列表靠底色分隔，不画横线**（用户 2026-12-06：「改成无分割线，移上去做接应」→「还是背景高亮」→
      「不做文本高亮了吧（有背景即可）」）：行与行之间**没有 `Divider`**，当前会话铺一档更亮的淡主色底
      （`primaryContainer` @0.40）、悬停一档更淡（@0.18），**文字不变色也不加粗**——"我在哪一行 /
      鼠标在哪一行"只由这两档底色表达；行高固定（内容最小 26 + 上下各 5）所以 pin 键出没时只有标题
      右移、行不抖；底色铺在行内 `Container` 上而 `InkWell.hoverColor` 置透明（两层 alpha 叠加会脏）；
    - **行左侧是 pin 键**（顶替原来的"会话标识"图标）：未置顶只在悬停时插入空心 `push_pin_outlined`
      （标题随之右移），已置顶常驻实心 `push_pin`；点一下即置顶 / 取消置顶（右键 / 长按菜单里的同一
      动作仍在）。置顶按 agent 分键（`SessionPinStore`），置顶项整体进最前面的「置顶」组；
    - **空态都要能折叠左栏**：没选 agent（给「打开 Agent 列表」直达键）、没有会话、会话列表
      加载失败（如实写原因，不显示「暂无会话」）三种空态里点任意空白处都触发折叠，与有列表时
      同一套手势语言。

37. **消息列表的五条小口径（用户 2026-11-22 一次点名，[ui/widgets/message_list.dart](ui/widgets/message_list.dart)、
    [ui/widgets/thinking_card.dart](ui/widgets/thinking_card.dart)、[ui/widgets/tool_call_card.dart](ui/widgets/tool_call_card.dart)、
    [ui/scroll_damping_service.dart](ui/scroll_damping_service.dart)）**：
    - **思考摘要进显示数据**：thinking 正文仍属详细数据（`content` 置空），但写入侧把**首行去 markdown
      后截断 40 字**存进 `preview`；切 agent 重载历史后卡片显示这一行（`thinkingSummary` 同口径 40 字），
      不再只有「点击查看详情」；
    - **至多同时展开两个折叠组**（`kMaxExpandedRuns = 2`）：点开第三个时收最早展开的那组；展开组区间
      改成列表上报，面板淘汰时逐个整段钉住；
    - **折叠行是纯文本口径**（RENDER M1，用户 2026-11-26）：
      `运行命令×12 · 编辑×8 · 读取×3 · 思考×13 >`——工具类别沿用 `toolLabel` 的中文短名、按条数降序
      保留前 4 类（其余并成 `等×k`），**思考不参与类别归并**、固定以 `思考×n` 追加在末尾（R-D5）；
      行尾 `>` = 可展开、`V` = 已展开；展开后组员挂一条时间线竖线（`│ read docs/x.md >`，视觉缩进，
      不是 markdown 引用），工具 / 思考行自己的行尾也是 `>`（点开进右栏详情，不再用图标箭头）；
    - **可折叠行的形态**（RENDER M2）：系统提示 = `系统提示 · 状态 V` + 子块（命令 / 日志尾部 /
      task_id，等宽浅底、无复制键）；提问块 = `请回答 n 个问题 V` + `│ 1. 题面 V` + `│ │ ○/● 选项`
      + `│ │ 输入：`（未作答默认展开，提交后自动收起成一行；选项是纯文本行不再是按钮卡片）；
      展开态放在 `RowExpandStore`（[ui/metrics/row_metrics.dart](ui/metrics/row_metrics.dart)）
      这份进程内单例里——**标尺也要读它**才能算准行高，组件各自再包一层 `ListenableBuilder`；
    - **展开 = 一块固定高度的滑动窗口，没有「展开更多」**（**用户 2026-12-06**：「现在这个是用展开
      更多，用起来不舒服，改成展开折叠的固定窗口大小 + 窗口内滚动，不用这个展开更多的按钮了」
      「固定高度，高度可在设置页外观中配置」「不用套一层边界/壳」，
      `test/run_window_test.dart` / `test/settings_run_window_test.dart` 钉住）：
      展开一组后控制条下面多**一扇窗口**（`_RunMemberWindow`），组员在窗口里自己滚（内层
      `reverse: true` ⇒ 打开就停在最新那一端），不再逐条摊进外层列表、不再有骨架 / 分段线 /
      「展开更多（20/22）」；**不套壳**——没有卡片、描边、底色，只有一层 `ClipRect` 把滚出去的行
      切掉；**高度 = 内容高夹到设置值**（`RunWindowService`，出厂 **400px**、区间 200–800 步进 20，
      「外观 → 工具组展开窗口」一根滑杆即时生效），几行的小组缩到内容高、长组停在设置值。组员仍按
      **200 条/页**异步到货：滚到最旧端那行「上滑加载更早的组员」才要下一页（构建到才要），
      失败那行可点重试。窗口的滚动通知**到窗口边界为止**，不算"用户上滚了正文"；
      **滚轮撞边界 = 弹性空滚一截再放行外层**（`_RunMemberWindowState._onPointerSignal`，
      用户 2026-12-06 定稿：「滚动到底时往下滚空的滚一部分（弹性地滚），滚完用户就知道到底了，
      弹性复原后再滚就外层滚」，`test/run_window_scroll_isolation_test.dart` 钉住）：滚轮是
      `PointerSignalEvent`，沿命中路径分发给路径上每个 Scrollable，谁能滚谁先向
      `PointerSignalResolver` 报名（first wins）；窗口在自己 Scrollable 的**父层**挂了个 `Listener`，
      注册顺序正好卡在"窗口自己"之后、"外层中栏列表"之前，配一个三段 phase 状态机：
      **phase 0**（窗口能滚）不插手（窗口照常滚、外层拿不到）；**撞边界第一发 phase 0→1**，抢注
      handler，经自定义 `_RunWindowPosition.bounceBy` 用 `forcePixels` 把窗口推一截越界
      （≤72px，`BouncingScrollPhysics` 允许越界）+ `goBallistic(0)` 弹簧回弹——用户看见"空滚一截
      又弹回"＝到底了，期间外层不动；收到窗口自己的 `ScrollEndNotification` 且 !outOfRange ⇒
      **phase 2**，此后再滚我们不注册（外层这才接走 delta）；往回滚（窗口又能滚）重置回 phase 0。
      `ScrollNotification` 仍由窗口边界的 `NotificationListener` 拦住，两件事互不干扰；
    - **最底下那组在工作期默认展开**（`_isRunExpanded`，替代已删除的 `kWorkingTailExempt` 豁免：
      用户 2026-12-06「最底下的默认展开，移除底部工具调用的折叠豁免」）：底部几张工具卡不再单独
      摊在流里（照常折进组），改由"最新一组默认展开"把它们显示出来；**只在工作期间**（与原豁免
      同一个口径，收工后按「有就折叠」收回去），用户亲手收掉这组后**不再自己弹回来**
      （`_tailCollapsedRunIds` 压住推导）；实时组的单元 id 取**组尾**消息 id，组在头部生长时 id
      不变，展开态 / 窗口滚动位置 / "用户收掉了这组"都跟着这一组走；
    - **滚动阻尼可调**：设置页「外观 → 滚动阻尼」写 `ui_scroll_damping`（默认 0.8），只对消息列表的
      滚轮/触控板生效（`_BottomAnchorScrollPosition.pointerScroll` 乘系数）；文件树 / 终端 / 滑条拖拽不受影响。
    - **read / write 的路径键是 `path`**（edit 是 `file_path`）：UI 的 `toolLineValue` 与 tree.agent 的
      `toolLinePreview` 两边都认，写入侧与旧历史回填（[conversation_db.dart](../../tree.agent/lib/src/store/conversation_db.dart)）
      同一口径——读取/写入卡片至少显示文件名。

38. **轻提示统一走 `AppToast`（右下角浮层），全站禁用 `SnackBar`**（用户 2026-12-04：「这个 snackbar
    用起来让人不舒服」，[ui/widgets/app_toast.dart](ui/widgets/app_toast.dart)）：
    - **为什么弃用**：`SnackBar` 是 `Scaffold` 底部的全宽横幅，桌面窗口里正好压在触发它的内容上
      （集成终端最后一行就是光标行）；且 `ScaffoldMessenger` 是**队列**语义——连续三次操作会排队
      播三条、每条各占几秒。
    - **载体**：`OverlayEntry` 挂在 root overlay 右下角（每窗口各一份堆叠），宽 ≤ 360、最多 3 条、
      新的贴角；同一条消息（同 `dedupeKey`，缺省「档位 + 文案」）再来只把「×N」加一 + 重置计时，
      **不排队、不刷屏**。
    - **时长与交互**：info / success 1.6s、warning 3.2s、error 4.5s；**鼠标悬停暂停倒计时**、离开续走；
      右上角 × 可立刻关；卡片只吃自己那一小块矩形，绝不拦工作区点击。
    - **档位**：优先显式 `AppToast.success / warning / error`（强调色只落在图标上：成功 `primary`、
      失败 `error`、警告琥珀）；既有薄封装（`_showSnackBar(String)` / `_toast(String)`）用
      `AppToast.auto` 按关键词分档（先判错误再判成功，避免「保存失败」被算成成功）。
    - **例外——集成终端**：反馈走屏幕区**右上角的就地胶囊**（[terminal_panel.dart](ui/widgets/terminal_panel.dart)
      的 `_notify`：确认类 1.4s / 失败告警 3.2s，`IgnorePointer` 不吃事件）。理由同上：任何贴窗口底部
      的横条都会盖住终端的光标行。
    - **零命中**：`lib/` 下 `showSnackBar` / `SnackBar(` 必须为 0（`AppTheme` 保留的 `snackBarTheme`
      只是兜底口径，见不变量 33）。

39. **时间线的两根结构线各有一档线宽，真源在设置页，且粗细只动线不动字**（用户 2026-12-06：
    「分级线和连接轨太细太暗了」→「所有连接轨和分级线用同一个宽度常数，常数放设置的外观」→
    「分级线太粗了，两个改成分开设置」，[ui/rail_style_service.dart](ui/rail_style_service.dart)、
    [ui/widgets/timeline_row.dart](ui/widgets/timeline_row.dart)、
    [ui/metrics/row_metrics.dart](ui/metrics/row_metrics.dart)，
    `test/timeline_rail_test.dart` 与 `test/settings_rail_width_test.dart` 钉住）：
    - **两个值两个键**：连接轨（`TimelineSpine`，相邻时间线行之间那条竖线）读 `spineWidth`，存
      `ui_rail_width`（**沿用拆分前的旧键**，老用户存下的宽度直接成为连接轨宽度、设置不丢），出厂
      **1.5**（1 逻辑像素在缩放过的 Windows 屏上会被抗锯齿打薄成"半透明一根"）；分级线
      （`TimelineIndent`，展开组员 / 系统提示子块 / 提问块的左侧竖线）读 `indentWidth`，存
      `ui_rail_indent_width`，出厂 **1.0**（它离正文更近、又是一整块区域的左边框，同宽会显得更粗）。
      两个值都夹在 1~3、归到 0.5 步进，`load()` 各读各的键（老版本只有连接轨那个键 ⇒ 分级线取出厂值），
      **改一根不动另一根**；
    - **设置页给两个滑杆**：「外观 → 时间线连接线」（内标题「连接轨与分级线」）里一行一根线——
      图标 + 名字 + 滑杆 + `Npx` 读数，区间 / 步进 / 读数口径完全一致；预览用的就是中栏真组件
      （`TimelineSpine` / `TimelineIndent`），拖任一滑杆当场变粗变细，不用回消息流翻；
    - **粗细只动线、不动字**：`TimelineIndent.contentLeft = contentOffset - lineLeft - indentWidth`
      由 padding 反扣（`contentOffset` 恒 21），所以线加粗 / 变细时内容左缘一动不动、正文折行点不变；
      连接轨按行首图标中线画、`drawLine` 以线中心向两侧展开，加粗后不会整体偏右半格。

40. **文件种类只有一个家：`FileKind`（插座①），扩展名表全站一份**
    （[ui/services/file_kind.dart](ui/services/file_kind.dart)、
    [ui/widgets/file_viewer.dart](ui/widgets/file_viewer.dart)、[ui/widgets/file_tree_icon.dart](ui/widgets/file_tree_icon.dart)，
    `test/file_kind_test.dart` 钉住）：
    ① **收口前后的账**：查看器曾有私有 `enum _FileType` + 5 张 `const List` 扩展名表 + 一个 `_fileType` getter，
    树图标有 3 张 `Set`，files 插件还有自己一份——**三份表已经漂了**（`.mdx` 树里算 Markdown、查看器里算未知文本；
    `.svg` 树里是图片图标、查看器里是可预览可编辑的 SVG）。现在 `FileKind` / `fileKindOf(path)` 是唯一判定，
    查看器与树图标都只做**投影**（种类 → 渲染分支 / 图标 + 名字）。插件侧保留自己的表（跨仓不共享代码），
    靠契约测试钉住同口径；
    ② **判定顺序**：目录 → 位图 → SVG → 其它图片 → PDF → Office → 压缩包 → Markdown → 纯文本 → 音视频 →
    源码（`languageForPath` 认得的语言，**不抄第二张源码表**）→ `unknown`。扩展名小写、只看最后一段、
    Windows 反斜杠也认；无扩展名与 `.` 开头的隐藏文件一律 `unknown`（**不猜**）；
    ③ **降级契约**：解析不出就是 `unknown`，调用方走"当文本看"的既有分支——**不返回 null 让调用方崩**，
    也不画"看着能点却没反应"的东西；
    ④ **能力谓词的口径跟着行为走**：`canEdit` 为假的恰好是 image / pdf / office 三类（与不变量 12 的四道闸门里的
    类型那两道逐条对齐）；`imageOther` / `archive` / `audio` / `video` 今天**不再**按文本兜底
    （P3 给它们接上了「二进制文件不支持查看」卡，见不变量 42），所以 `canEdit` 的取值随之翻成 false——**这是一次
    行为变更**（它们以前会被渲染成一屏乱码文本），测试与本条同步改了；
    ⑤ **`.mdx` 的统一是一次行为变更**（旧：树认 Markdown / 查看器认未知文本；新：两处都认 Markdown，
    查看器里因此多出"预览 / 源码"切换），已记进 CHANGELOG。

41. **编辑器命令共用一个键位表与一个派发点，菜单与快捷键读同一份可用性**
    （[ui/services/editor_commands.dart](ui/services/editor_commands.dart)、
    [ui/widgets/find_bar.dart](ui/widgets/find_bar.dart)、
    [ui/widgets/file_viewer.dart](ui/widgets/file_viewer.dart)、
    [ui/widgets/file_panel.dart](ui/widgets/file_panel.dart)，
    `test/editor_commands_test.dart` / `test/find_bar_test.dart` /
    `test/file_editor_commands_test.dart` 钉住）：
    ① **键位表唯一真源**是 `kEditorShortcuts`（`Ctrl/Cmd + S/F/H/O/W`，各两条；
    `Ctrl+P` 打印 **v1 不做、键位不占**）；菜单项写 `EditorCommand.x.hint`，于是
    "菜单写着 Ctrl+F、实际绑 Ctrl+G"这类漂移不可能发生（有测试直接比对表与文案）；
    ② **一个派发点**：`FilePanel` 的 `CallbackShortcuts` 统一挂这张表，查看器与面板各自
    `register` 自己能做的命令（查看器：save / find / replace；面板：revealInExplorer / closeTab）。
    **不许**在 6 个动作各自的 widget 上各挂一份快捷键；
    ③ **`dispatch` 只给可用的那一份**（不广播）：分屏时两个窗格都注册了命令，广播会把两个 tab
    一起关掉；`available` 是**实时闭包**，菜单置灰与键位响应由同一个判据给出；
    ④ **查找 / 替换条是纯受控控件**：匹配与替换都归查看器（只有它持有共享缓冲的控制器；
    在条子里再拿一份文本就成两处真源，双开时互相覆盖）；
    ⑤ 三条**接线踩过的坑**（写下来免得再绕）：**控件类型必须恒定**——关着时用
    `FindBar(visible: false)` 而不是 `SizedBox()`，否则每次输入 `setState` 都会重建 State、
    焦点与已输入词全丢；**Enter 走 `onSubmitted`**，`TextField` 要
    `maxLines: 1 + textInputAction`；**跳转不抢焦点**（`_gotoMatch` 只设选区），
    抢到编辑器后下一次 Enter 就到不了查找框。

42. **二进制文件不许当文本渲染：给一张「二进制文件不支持查看」卡**
    （用户 2026-12-07 拍板 D1；[ui/widgets/file_viewer.dart](ui/widgets/file_viewer.dart)
    的 `_buildBinaryView` / `_buildUnsupportedView`）：
    ① **判定两路**：种类层面由 [FileKind.isBinaryKind](ui/services/file_kind.dart)
    （图片 / 图片其它 / PDF / Office / 压缩包 / 音视频）说，落到"未知类型"的看内容
    （前 4 KB 有 NUL ⇒ 二进制）——前端**不**为将来的分块浏览重扫字节；
    ② 卡片正文写「二进制文件不支持查看」+ 三颗动作（下载 / 在资源管理器中显示 /
    用默认程序打开），后两颗走插座② 并在算不出本机路径时**置灰 + 把原因写在卡上**；
    ③ 树里**不隐藏**二进制文件（树陈述"这里有什么"，能不能看是查看器的事）。

43. **大文件自动懒加载：每块 100 行、边加载边渲染，保存前补齐**
    （用户 2026-12-13 拍板：「按需加载与编辑不矛盾，不用显示按需加载，自动懒加载，
    每块 100 行，边加载边渲染。反正 AST 语法扫描不是瓶颈，懒渲染没问题」；
    [ui/services/chunked_text_source.dart](ui/services/chunked_text_source.dart)、
    [ui/widgets/file_viewer.dart](ui/widgets/file_viewer.dart)，
    `test/chunked_text_source_test.dart` / `test/file_viewer_chunked_test.dart` /
    `test/text_render_perf_test.dart` 钉住）：
    ① **阈值与分块只在一处判**：`ChunkedTextSource.shouldChunk`（64 KiB）/ `kChunkLines`
    （100 行，首屏与后续同值）。小文件走 `WholeTextSource`（P4 之前的老路，零行为变化）；
    ② **可编辑，且没有任何"按需加载"提示**：大文件照样给 `TextField`、照样能改能存；
    界面上**没有**提示条、没有「加载全文并编辑」按钮——进度是内部的事；
    ③ **首块上屏后预取一块，滚动继续补**：每块都由**确定的**事件触发（加载完成 /
    用户滚动）。**不能**用 `while` 一口气拉到底，也不能用"每帧一块"的帧驱动——
    前者在"改控制器 → 触发重建 → 又进来"的自反馈下不放手，后者在没有帧在画时
    （测试假时钟 / 窗口最小化）整条链永不推进；两种都实测把 `flutter test` 挂到超时。
    滚动在离底部还剩一屏时补（`kChunkPrefetchViewports`）；
    ④ **保存前补齐剩余块**（**数据安全，不是 UI 闸门**）：懒加载时控制器里只有前缀，
    直接写回会**把文件截短**。`_completeTextForSave` 按行号把尾巴**一次**取完，拼在
    **用户已编辑的文本**后面再写盘；取不回来就报错**不写**（宁可失败也不写坏文件）；
    ⑤ **阈值 64 KiB 是量出来的**：`test/text_render_perf_test.dart` 实测**一次性布局
    全文**首帧就要只读 549ms / 可编辑 691ms（本机 · 软件渲染，真机还要叠行号槽逐行
    量宽与光栅化），而**词法只 25ms**——"打开卡住"就是"把全文塞进一帧里布局"。
    门禁同时断言"全文布局确实很贵"：哪天 Flutter 优化到几十毫秒，用例会红，
    提醒重新评估阈值，而不是让门禁悄悄失效。

44. **内嵌文件卡只有一个控件、档位是纯函数、字节还原必须精确**（P5；
    用户 2026-12-07：「`[]()` 渲染成矩形卡…音频给时长、图片给缩略图、视频给封面」
    /「用户消息中带的文件持久化显示（用自研内嵌文件）」；
    [ui/text/markdown/embed_card.dart](ui/text/markdown/embed_card.dart)、
    [ui/services/media_probe.dart](ui/services/media_probe.dart)、
    [ui/services/file_meta_cache.dart](ui/services/file_meta_cache.dart)、
    `test/markdown_embed_test.dart` / `test/media_probe_test.dart` /
    `test/attachment_persist_test.dart` 钉住）：

    ① **一个控件承担四种来源**：`[](路径)`（文件卡）、`![](路径)`（内嵌预览）、
    对话页附件卡（元数据投影成卡）、未来的内嵌卡。**不许**为附件卡另画一张——
    用户已经把两者当成同一件事。

    ② **哪些写法出卡是纯函数判的**（[embed_path.dart](ui/text/markdown/embed_path.dart) 的
    `embeddablePathOf`）：`[](p)` 看**方括号留空**、`![](p)` 看前缀；外部 URL / 锚点 /
    以 `/` 结尾的目录**一律不出卡**（回到 P5 之前的形态）。判据里**不许**掺工作区状态——
    解析结果要按原文记忆化（`parseMarkdownMemo`），掺了就缓存错。

    ③ **档位是 `FileKind` 的纯函数，不是"元信息到没到"**：紧凑 2 行（未知种类）/
    标准 3 行 / 媒体 4 行（`![]()` 且图片·视频·音频）。**卡的高度不许随异步信息变化**——
    中栏是反向列表 + 补白模型，一行变高会把视界顶走（不变量 43⑤ 的同一条理由）。

    ④ **渲染与标尺共用同一个拆分函数**：段落里有卡就走 `splitEmbedRuns`（文字段 / 卡交替），
    间距只有 `MdStyles.embedGap` 一处；`MdMetrics` 的 `_flowHeight` 按**同一个函数**累加。
    卡**不进 `WidgetSpan`**（它比一行高，塞进去会让行高、基线、跨行框选一起错）。
    **结构指纹必须带上档位**（`_embedKeyOf`）：只记字符数时 `[](docs/a.md)` 与
    `[](docs/README)` 指纹同为 `p0.` ⇒ 高度缓存碰撞、第二条拿到第一条的高度
    （实测 43.4 vs 65.1，正是 `test/markdown_embed_test.dart` 抓出来的）。

    ⑤ **媒体探测零依赖、只读头部有限字节，字节还原必须逐字节精确**：
    `content` 端点对非图片扩展名回的是**文本**（`utf8.decode` 成功就文本、失败退
    `latin1.decode`），所以 `mediaBytesOf` 按 `encoding` 分流：`base64` 直接解，
    否则 `latin1.encode`（**逐字节精确的逆运算**）；含 >0xFF 的字符会抛 ⇒ 明确放弃
    （那是文本文件，不是二进制容器）。**字节序别混用**：RIFF/WAV 是小端，
    mp4 / FLAC 是大端（踩过一次）。

    ⑥ **三级降级，每一级都不许"看着能点却没反应"**：路径解析不出 ⇒ 一行文本；
    元信息拿不到 ⇒ 只显示文件名（**不显示假大小**）；媒体信息拿不到 ⇒ 大图标
    （时长缺失就是不显示，不是 `00:00`）。附件没有 `path` 时卡片照样显示文件名，
    但**不挂点击**。

    ⑦ **对话页附件卡不为自己发请求**：附件的大小 / 名字消息里就有，走 `knownMeta`
    注入；`attachments` 为 `null` 或 `[]` 时安静地不出卡（老数据形态）。

    ⑧ **媒体附件必须出缩略图**（**这一条是补上的，吃过一次亏**）：附件卡第一版把
    `image` 写死成 `false`，于是图片附件永远只显示一枚图标——而分册 E §1 的 C1
    明确要求「图片缩略图」（用户 2026-12-13 复测：「没显示缩略图」）。
    现在**"想看图"与"值得看图"是同一条判据** [wantsThumbnail]（图片 / SVG / 视频 /
    音频为真），附件卡按它传 `image:`；档位则由 [embedTierOf] 同源决定。
    两者**曾经被拆成两处判断**，一拆就漂——这正是本仓不变量 40（"三套扩展名表"）
    的同型错误：**同一件事只许有一个判据函数**。
    种类判定的顺序也钉住：先 `fileKindOf(path)`，认不出再看 MIME（`image/png` 这类），
    因为真实上传产物可能没有扩展名。
    `test/attachment_thumbnail_test.dart` 钉住（8 条：图片出 `Image` / 视频出封面 +
    角标 / 非媒体不出图 / MIME 兜底 / 取图失败退化成大图标 / 无 path 不挂点击）。

45. **「右侧」= 左栏的右侧（中栏 + 右栏）；个性化只放宽不缩窄，且启动那一刻不算闲时**
    （用户 2026-12-13：「设置页增加「个性化」tab，首批包含五个开关」；
    [ui/personalization_service.dart](ui/personalization_service.dart)、
    [io/autostart_service.dart](io/autostart_service.dart)、
    [ui/pages/settings_page.dart](ui/pages/settings_page.dart) 的 `_buildAutoLayoutCard` /
    `_buildStartupCard`、[ui/pages/main_page.dart](ui/pages/main_page.dart) 的
    `_applyFocusDrivenWidening` / `_observeRightSide`、
    `test/personalization_service_test.dart` / `test/settings_personalize_test.dart` /
    `test/main_page_personalize_test.dart` 钉住）：

    ① **术语只有一个口径**：「右侧」= 左栏的右侧，也就是**中栏 + 右栏**（用户原话
    「右侧是指左栏右侧（即包含中栏）」）。所以「文件查看自动拉大」作用在**右栏**
    （0.60 倍窗宽）、「中栏自动拉大」作用在**中栏**（0.66 倍窗宽），而「闲时折叠左栏」
    的触发面是这两者**任一被撑宽**。

    ② **只放宽、不缩窄，用户一拖就彻底让位**：拉大后保持，直到用户亲手拖分隔条
    （`_endSideDrag` 置 `_personalizationWidenSuppressed`）；已比目标宽时一个字都不动。
    理由：来回缩会把界面抖成动画，而用户刚拉好的宽度被自动改回原样等于这条设置跟他抢控制权。

    ③ **触发面必须是"用户动作"，不能只看焦点**：中栏的消息面板**启动就 autofocus**，
    于是 `FocusNode.hasFocus` 从第一帧起恒为真——用户之后点中栏不会产生焦点变化事件，
    自动拉大就永远不生效（首版实测踩到）。所以判据是**焦点在栏内 ∨ 栏内指针按下**，
    并**吞掉启动期的第一次焦点落位**（「刚开始不算闲时」，用户 2026-12-13）。

    ④ **中栏拉大只从左栏借**：借到左栏下限（200）就停手，不压右栏、不压中栏保底。
    达不到 0.66 就停在预算允许的最大值——**如实达不到**，不做"先压破再回弹"。

    ⑤ **闲时折叠左栏有三条否决条件**：`_centerCollapsed || _rightCollapsed` 时不折
    （那时左栏是唯一展开的侧栏，收掉整页只剩窄条）；启动首帧不折（无基线）；开关关掉不折。
    触发观测放在**每帧布局**（`_observeRightSide`，右侧宽度变宽 > 4px 且窗口宽度未变），
    所以三个来源——自动拉大 / 手动拖 / 折叠后展开——一视同仁，不会漏。

    ⑥ **开机自启动的真源是注册表，不是偏好**：`AutostartService` 读写
    `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` 的 `Tree` 值，目标是同目录的
    **引导壳 `Tree.exe`**（不是 `tree_ui.exe`——UI 是被核心拉起的插件，单跑起不来）。
    设置页开关每次进来都 `reg query` 一次；写失败**不改偏好**、并把可读原因显示在副标题里
    （禁止"显示成功但其实没写成"）。非发行版布局（找不到引导壳）如实说不可用。
    冷启动按意愿对齐一次（`main.dart` 的 `_syncAutostart`），一致时不做任何写入。

    ⑦ **两个比值夹在 0.30~0.90 并归两位小数**，输入框认 `0.6` / `.6` / `60%`，
    非法输入**回填当前值、不落盘**；只在**提交**（回车 / 失焦）时解析——实时提交会把
    `0.` 这种中间态夹成 0.30 并打断光标。

    ⑧ **「启动默认折叠右栏」只管冷启动**：`UiStateRegistry.hasPending` 为真（热重启有快照）
    时不覆盖用户当时的折叠态；折起来记在 `_rightAutoCollapsed` 上，窗口变宽时它自己会回来。


46. **块渲染只有一个入口、一张表；折叠默认收起；懒渲染只在"每块都量得准"时开**
    （P6a / W-9 + W-10 + T4；用户 2026-12-12：「先分期，然后量好每期的改动文件规模」、
    2026-12-14：「折叠改成默认收纳（全部默认收起，点了才展开）」；
    [ui/text/markdown/registry.dart](ui/text/markdown/registry.dart)、
    [ui/text/markdown/block_build.dart](ui/text/markdown/block_build.dart)、
    [ui/text/markdown/lazy.dart](ui/text/markdown/lazy.dart)、
    [ui/metrics/expand_store.dart](ui/metrics/expand_store.dart)、
    `test/markdown_fold_test.dart` / `test/markdown_lazy_test.dart` /
    `test/markdown_registry_test.dart` 钉住）：

    ① **加一种块 = 加一个文件 + 注册一行**：每种块的"画"（`build`）与"量"（`measure`）
    写在**同一个** renderer 里（`block_*.dart`），由 `registerBuiltinMdRenderers` 各登记一行。
    改之前 `render.dart` 是一个 8 分支 `switch`、`metrics.dart` 里另有一份**同样分支**
    的 switch，两边靠"人记得同步"维持；一漂就是"标尺说 90、实测 84"，界面上表现成滚动条抖动。

    ② **围栏的优先级高于按类型查表**：同一个 `MdCodeBlock` 里，```` ```html ```` /
    ```` ```mermaid ```` 由 `MdFenceSpecializer` 按 info 接管，**代码块 renderer 是它的降级形态**。
    顺序写反会让 mermaid 永远被当普通代码块画出来（`test/markdown_registry_test.dart` 直接红）。

    ③ **兜底永不空白**：查不到 renderer 时画**纯文本**（`mdBlockPlain`）。这条路径只该在
    "AST 多了一种块却忘了注册"时走到，但它必须存在——分册 E 的降级契约要求任何时候都有可见内容。

    ④ **折叠语法 `<|TreeFoldStart|> 标题 … <|/TreeFoldEnd|>`**：标题取标记后的**同行文本**
    （空则显示「展开详情」）；标记必须行首（前导空白允许）、**大小写敏感**；
    内容可含任意块且可嵌套（`MdFold.depth` 递增，只缩进前三层）。
    **默认收起**（用户 2026-12-14 拍板，推翻分册 E 的 D12「默认展开」）：折叠的意义就是
    "先别摊开"。标题右侧永远显示「N 块」——收起时这是用户唯一的判断线索。

    ⑤ **不吞内容**：尾标记同行的残留文字**原样保留**成后面的段落；未配对 / 顺序错误时
    标记**原样当文字显示** + 紧跟一行灰字「折标记未配对」。嵌套靠数层数配对
    （遇到内层 End 不算本层结束），第一版没数层数导致整个嵌套塌成一层。

    ⑥ **展开态与标尺共用一份 store**（`RowExpandStore`，从 `row_metrics.dart` 提取到
    `expand_store.dart` 成为叶子文件——否则 `markdown/metrics.dart` 反向 import
    `row_metrics.dart` 就是环）。key = `md-fold:<标题>:<块数>:<层>`，**不带正文**：
    正文一变就换键的话，流式追加时用户点开的折叠块会自己收回去。
    高度缓存的键里**必须带展开态**，否则收起后命中展开时算的高度（补白偏大、被顶出视口）。

    ⑦ **标尺与渲染同源，头行高度是"定值"**：折叠头行的行高由 `MdStyles` 派生并让渲染
    用 `SizedBox` 服从它。反过来（标尺去猜 `Text` 实际占多高）会差 1~2.5px，
    两个折叠块叠加就把"标尺 vs 实测"顶到 2.3px（`test/markdown_fold_test.dart` 抓到）。
    展开时的 `foldBodyTop` 与 `foldBodyIndent` 也必须一起进算式与可用宽度。

    ⑧ **懒渲染是"选一个实现"，不是加 if**：`MdLayoutMode` 三档（`auto` / `column` /
    `windowed`），`MdBlockLayoutView` 按 `MdBlockWindow.compute`（**纯函数**，可单测）
    只建"可见窗口 + 上下各一个视口"的块，窗口外用**预排高度**占位。
    `auto` 三条**全部**满足才窗口化：顶层块数 ≥ 60 / **每一块都量得准** /
    在带视口的 `Scrollable` 里。**宁可不懒，不许跳**——量不准的块（流程图 / HTML /
    媒体卡）用占位高度会在进入窗口时位移，用户看到"滚动时跳一下"。

    ⑨ **视口尺寸是布局产物，首帧拿不到**：`hasViewportDimension` 在首帧 `build` 时为 false，
    那时只能铺全部；布局完成后**没有任何东西会触发重建** ⇒ 必须自己补一帧
    （`_scheduleViewportCheck` 的 post-frame 回调）。漏了这一脚就"永远停在铺全部"
    （实测 built=200/200，窗口化看似生效其实从未生效）。

    ⑩ **不动消息流的账**：只替换 Markdown **内部**的铺块方式；`MessageFeed` / 补页 / 锚点 /
    行高账一字未改（它们的输入仍是 `MdMetrics.measureHeight`，口径不变）。


## 测试

```bash
flutter analyze lib test     # 必须零告警
flutter test                 # 仓库根的 test/：组件 + 假核心 HTTP/WS 测试
```

钉子用例：`test/message_replay_guard_test.dart`、`test/session_rename_test.dart`、`test/plugin_panel_admin_test.dart`、
`test/plugin_detail_page_test.dart`（插件/站点详情页：只读页摊开介绍与工具、内置卡片没落盘条目也要讲清运行时原因、
卡片上的开关不误跳详情页、站点页必定重新 GET、禁用发 `disabled=true` 而不是退订、改配置不把 int 写成 "8"、
内置站只改上限）、`test/plugin_admin_api_test.dart`（真起假核心：新增插件带 `description`、站点三端点的路径转义与 body 形状）、
`test/main_page_sidebar_width_test.dart`（三栏宽度：只有下限、合计预算、拖一侧对侧让位）、
`test/main_page_session_rail_test.dart`（左栏改造：Agent 列默认收着、点活动栏挤出且会话列表被往右挤、
选完 agent 自动收起、最小窗口下先收窄自己不溢出、会话列表「创建会话」行直接建会话）、
`test/session_list_panel_test.dart`（会话面板：标题 + 相对时间、点项转交中栏、没选 agent 置灰新建、
「创建会话」是列表第一行、**两级树**（置顶在最前且不分桶 / 未置顶按今天·一周内·一月内·更早分桶）、
组标题可折叠（一级收全部、二级只收一桶）、
三种空态都能点空白处折叠、加载失败如实说、bridge 的内容去重与 owner 身份校验、**行间没有 Divider**、
悬停只铺一档淡底并在左侧插入 pin 键且标题随之右移、移开收回、当前会话只靠更亮一档底色（文字不变色不加粗）、
已置顶常驻实心 pin 且点一下即取消置顶）、
`test/session_tree_test.dart`（会话树口径：今天按日历日、一周 / 一月边界、`updatedAt=0` 落「更早」、
未来时间戳算今天、置顶组不分桶、桶内顺序不重排、空组不出现）、
`test/timeline_rail_test.dart`（时间线结构线：连接轨 / 分级线出厂 1.5 与 1.0、夹取与 0.5 步进**互不干扰**、
两个键各自存盘、老版本只存一个宽度时它归连接轨而分级线取出厂值、渲染时各读自己的宽度、分级线加粗不挪内容、
两种主题下结构线对比度 ≥ 2 且仍比正文淡）、
`test/settings_rail_width_test.dart`（设置页「时间线连接线」：一节里两个滑杆、拖连接轨只改连接轨、
拖分级线只改分级线，两行读数各跟各的值）、
`test/scroll_damping_service_test.dart`（滚动阻尼：默认 0.8、越界夹紧、写盘键名稳定）、
`test/run_window_test.dart`（展开组的滑动窗口：长组停在设置高度、小组缩到内容高、没有「展开更多」与分段线、
改设置值窗口高度当场跟着变、组员未到货时按条数先估一块、工作期只有最底下那组默认展开、用户收掉后不自动弹回）、
`test/run_window_scroll_isolation_test.dart`（窗口内滚轮：没到边界只滚窗口、**撞边界先弹性空滚一截
（pixels 越过边界）再弹回、期间外层不动、复原后再滚才放行外层**，顶 / 底两端各验一次）、
`test/settings_run_window_test.dart`（设置页「工具组展开窗口」：出厂 400px、拖滑杆改高度并落盘到
`ui_run_window_height`、区间外的存量值读回来夹到 200~800）、
`test/personalization_service_test.dart`（个性化偏好：五个开关出厂全开、两个比值 0.60 / 0.66 夹在
0.30~0.90 并归两位小数、五个开关各自落盘、输入解析认 `0.6` / `.6` / `60%` 且非法返回 null、
「表过态没有」的判据）、
`test/settings_personalize_test.dart`（设置页「个性化」：分类在末尾且不动既有索引、五个开关都在且默认全开、
开机自启动的开关反映**注册表真实状态**、点开就落 `reg add` 且值带引号、缺引导壳时如实说不可用、
比值输入框回车落盘 / 越界夹回 0.90 / 非法输入回填不落盘、切分类往返不丢）、
`test/main_page_personalize_test.dart`（布局自动化：启动默认折右栏（热重启有快照不覆盖）、
焦点进中栏拉大到 0.66 倍窗宽且只从左栏借、只放宽不缩窄、文件开着 + 点在右栏才拉大到 0.60、
闲时折左栏（启动那一刻不算闲时 / 中栏或右栏已折叠时不折 / 开关关掉不折））、
`test/message_collapse_test.dart`（折叠：至多两个同时展开、工作期最底下那组默认展开（原「底部 5 张豁免」
已删除）、用户收掉后不自动弹回、收工收起、展开区间上报与组首换人）、
`test/main_page_window_width_test.dart`（右栏按窗口内容自适应：开设置放宽到 720、窄窗口只到预算允许的最大值、
用户拖窄后不再被放宽且设置页降级 chip 导航、中栏折叠时不改宽度）、
`test/settings_nav_test.dart`（设置页左目录：默认「外观」、点目录切分类、三档响应式（176 / 44 / chip）、
切分类不丢自定义色号草稿、`focusModels` 落在「模型」）、
`test/model_pool_test.dart`（模型池 kind：缺省视为 chat、kind→protocol、条件字段组、`chatModelsOf` 过滤；
三种 kind 的提交体（embedding 带 dimensions、decision 带 confidence_threshold）、编辑不下发 kind/protocol；
维度与阈值校验；编辑器条件字段显示与编辑时 kind 禁用）、
`test/theme_neutral_test.dart`（主题中性化：背景 / 表面 / 层次 / 边框 / 正文三通道相等、分割线不再由主题色派生、
主色与聚焦环仍随主题色）、
`test/main_page_center_collapse_test.dart`（中栏折叠：让位给侧栏、State 与滚动位置不丢、三栏都收着也不溢出；
窗口缩窄跨越阈值右栏自动折叠 / 恢复够宽自动展开、用户自己收的不被自动打开）、
`test/welcome_mark_test.dart`（空态字标：TREE 大写宽字距 w800、主色渐变、HUD 三段线、接进真实中栏空态、加载中不出现）、
`test/message_list_scroll_test.dart`、`test/message_feed_coordinate_test.dart`
（反向窗口坐标 / 落点 / 反馈校正 / 滑块几何四条纯函数）、`test/message_scrollbar_test.dart`、`test/tray_service_test.dart`（关闭决策与设置默认值）、
`test/close_to_tray_dialog_test.dart`（首次关闭说明框的返回值）、`test/single_instance_test.dart`（锁键/端口纯函数、
第二个实例被识别并唤起窗口、外人占端口不拦人）、`test/agent_delete_flow_test.dart`（删除闸门的 UI 接线：结构化 409、
级联重试、只删 TOP 才回落插件作用域）、`test/message_input_test.dart`（输入框：多文件粘贴、草稿按 team+session、
「+」菜单展开原位变高与 Esc 收起、图片缩略图 vs 文件卡、点开预览）、`test/attachment_preview_test.dart`
（附件预览：扩展名分类与大小文案、三档读取（文本 / 二进制 / 图片 / 缺失 / 目录 / 截断）、预览对话框）、
`test/tool_row_detail_test.dart`（一行式：中文标签 + 关键参数、行尾增量、悬停提亮、点击 → 详情页完整参数与结果、空态与关闭、
派生文本纯函数、右栏窗口接线源钉）、`test/message_stream_style_test.dart`（模型消息无卡片装饰、
用户消息是轻量底色气泡（中性底、**不描边**、不用主色）、正文 w500 / 1.55、
思考条摘要**不是斜体**，与工具调用条一致）、
`test/message_render_test.dart`（RENDER：agent 消息无卡片底/描边/投影、
工具行与思考行走同一个纯文本行（无 `Material` / `InkWell` 卡片壳）、**hover 也不出复制键**、
折叠行文案 `类别×n · … · 思考×n` + 行尾 `>`/`V`、展开组员的时间线竖线、代码块无复制键）、
`test/markdown_parse_test.dart`（块 / 行内 / 记忆化 + 200KB 解析耗时基线）、
`test/markdown_metrics_test.dart`（结构指纹与宽度无关、同文本恒等、**预排高度 vs 实测 ≤ 0.5px**、缓存命中）、
`test/right_panel_host_test.dart`（右栏窗口宿主：默认按 `openByDefault` 开窗、空态时右栏仍长期存在、
「+」路由页 5 列排布且超过 20 个分页、点格子开窗 / chip 关窗、注入详情自动打开「详情」窗、已开窗口切走后仍常挂、
窗口标签过多时 chip 行常显滑动条（滚轮可横向翻）、chip 字重跟随界面字重设置、
打开 / 聚焦窗口会通知父级而初始化不通知）、
`test/code_highlight_test.dart`（语言识别、各语言词法、注释与字符串的优先级、未闭合块注释、记号不重叠、控制器着色 +
大文件退回单色 + 输入法组字交回平台）、`test/code_gutter_layout_test.dart`（行号槽布局：逐视觉行给号、折行的续行留空、宽度越窄折行越多、尾随换行与空文本各占一个号、纵向位置单调递增且末行底边 = totalHeight、宽度非法不抛）、`test/file_editor_test.dart`（真起假核心 HttpServer：改一下就进未保存态、Ctrl+S 发出
完整内容与 `if_size`、保存失败给可见原因、409 冲突 → 覆盖保存带 force=1、截断/二进制/图片/外部 readOnly 四种只读闸门、
**同文件双窗格共享一份缓冲**（同一个控制器、一边打字另一边立刻可见、任一窗格保存后两边一起变成已保存且只发一次 PUT、
真只读的文档不建控制器、窗格 dispose 不动外部传入的缓冲、缓冲只在值真变时通知）、真面板分屏的端到端接线（同一份缓冲 +
关掉一个窗格后另一个继续可编辑）、**多文件 tab 条**（打开多个文件排成一条 tab、点 tab 切换不丢内容、关掉一个还有别的）、
失焦保存的开与关、返回时静默写回或问一次、**源码模式的行号槽**（左侧出现 1..N、加行删行跟着变、软换行时续行不编号且行号与正文逐行对齐、滚动后跟着 offset 平移且仍然对齐、只读视图同样有、图片 / Markdown 预览没有））、`test/split_panes_test.dart`（二分几何、拖动比例、夹取、太窄降级、
文件面板的分屏接线源钉：多文件 tab（`_openFiles` / `_buffers`）——分屏是**当前文件**的第二个视图、
同文件双开复用同一个缓冲、不再锁只读、缓冲无人引用才释放）、`test/vt_screen_test.dart`（VT 解析器：换行 / `\r` 覆盖、SGR、CUP/ED/EL、备用屏进出、
跨块 UTF-8、宽字符两格、未知序列安全跳过、resize、DSR/DA 应答、随机含 ESC 字节流不抛）、
`test/vt_scrollback_test.dart`（回滚缓冲：主屏整屏滚动才进历史、备用屏与滚动区域内部不进、上限丢最老的、
`historyPushed` 只增、`ED3` 清历史而 `ED2` 不动、resize 后历史行跟着换宽度、RIS 复位）、
`test/terminal_ime_input_test.dart`（输入法通道：定字整段交出去、组字中一个字都不交、组字前半截已定字只交前缀、删到空安全、没 attach 也不炸、
**平台重发整段只补差额**、**收缩（退格）不重发**、**引擎把"残留组字 + 提交结果"整段送回来时只发新定字**（真机拼音漏进 shell 的钉子）、
直接定原文（结果 == 组字）不误剥、追加形态只交一份、连着两轮组字不串、**原样回显不许改写平台模型**）、
`test/terminal_selection_test.dart`（终端选区纯逻辑：反向拖拽规范化、单行 / 多行 / 跨历史与当前屏、行尾空格裁掉、宽字符两半合一个字、
越界与空表夹住不抛、`columnsIn` 的首行 / 中间行 / 末行区间）、
`test/composer_primary_action_test.dart`（右下角那个键两态：生成中且空 = 停止键并回调、一开始打字换回发送键、删空转回、不在生成中始终是发送键、没接停止回调就不显示）、
`test/message_panel_pending_send_test.dart`（等待发送槽：生成中按发送**一个请求都不发**、消息进槽；agent_status 报空闲后才真正 POST 一次；
取消后空闲也不发）、
`test/message_input_test.dart` 里的「等待发送槽」组（槽内的「等待发送 · 预览 · ~token」、点 × 取消、「取出修改」把正文与附件接回输入框且不覆盖已有草稿）、
`test/terminal_send_command_test.dart`（`#TSend`：引号 / 裸文本 / `@路径` / 混写 / 带空格路径的解析，以及按键拦截的吞与补发：整行扣住、发现不是指令时原样补发、退格只吃本地缓存、其它按键前先补发、`#TSend` 单独一行 = 空指令）、
`test/terminal_panel_test.dart`（终端面板：打开就发 `terminal_open` 与尺寸并抢焦点、ready 显示 shell/cwd、
输出进缓冲、键盘译码（回车 / 方向键 / Ctrl+C）、Ctrl+J 交给外层、error 与 exit 的显示、别的会话 id 的帧被丢、
dispose 发 `terminal_close`、布局变化发 `terminal_resize`、**输入法连接必须带 `viewId`**——缺了平台不认这个 client，
中英文一个字都打不出来、**左键拖拽选中 + Ctrl+C 复制（有选区时不再发 0x03）**、Ctrl+Shift+C / Ctrl+Insert 复制、
没选中时 Ctrl+C 仍发 0x03、Ctrl+V / Shift+Insert 粘贴（`\n` → `\r`）、**开了 `?2004` 就包 `ESC[200~…ESC[201~`**、
右键菜单（没选中时"复制"置灰）、单击清选区、**光标那一格报给平台**（IME 候选窗定位））、
`test/message_feed_test.dart`（反向窗口：按 `offset` 落地且最新在前、`before=` 追加在末尾且不改已布局位置、
连续性校验失败返回 false、阅读期冻结与 `bufferedCount` 缓冲、流式增量积压合并、只裁旧侧、`resetTail` 重载末尾一段）、
`test/message_scrollbar_test.dart`（右侧滑块几何与交互：位置按**全局下标**算、长度 = 可见条数 / 全局条数并有下限、
装得下整屏就不画、拖它按落点换算成全局下标回调出去、**反解与绘制严格互逆**（抓拇指顶端/底端反解回来还是那一条）、
反解单调不减、**拖拽时拇指跟着指针走**（面板把回填下标当真值也一样，旧口径会按 `total/(total-visible)` 领跑）、
**桌面平台下中栏不许再有原生 `Scrollbar`**（否则它在自绘那条旁边乱跳）且列表照样能滚）、
`test/conversation_history_api_test.dart`（真起假核心 HttpServer：末尾一段只带 `limit`、`from=` 拉那一段、
`at=` 定位、`before=` 老口径、不带 limit 时不发 limit，且 `offset` / `total` 解析正确）、
`test/team_scope_view_test.dart`（团队级模式/目录合成：成员跟随 TOP 的模式与目录、自己的 SSH 优先、
目录只认 TOP 那份、TOP 是 SSH 时成员切不回本地）。
`test/file_tree_icon_test.dart`（文件树视觉映射纯函数：目录收起 / 展开是两个 kind 但都是描边文件夹、一张"扩展名 → 类型 + 图标"
表、各家族（图片 / 压缩包 / 纯文本 / 其它源码）、大小写与完整路径与反斜杠、无扩展名与点开头 → 未知类型不猜、
**类型图标一律是主题中性色**（不再有类型色板）、以及 git 状态配色与"被忽略更淡"）、
`test/file_kind_test.dart`（插座① **文件种类唯一判定**：每个 kind ≥3 个扩展名样本、无扩展名 / 大写 / `.` 开头 /
Windows 反斜杠 / 完整路径 / 空路径这些边角、`fileExtensionOf` 的口径、**能力谓词与查看器今天的只读闸门逐条对齐**
（`canEdit=false` 恰好是 image / pdf / office）、`isBinaryKind` 不含 svg 与 unknown、每种 kind 的中文名两两不同、
与 `code_highlight` 的语言表同口径（高亮认得的扩展名种类也认成源码））、
`test/file_tree_reveal_test.dart`（插座⑥ **树定位通道**：request 自增 / 空 workspaceId 与空路径忽略 / 反斜杠归一 /
claim 幂等；真起假核心 HttpServer 的树消费：`a/b/c.txt` 后两级展开 + 选中 + **父目录各只拉一次**、同一路径再请求
不重复发请求、workspaceId 不匹配静默忽略、树比请求后挂载时首帧补认、某一级打不开就停在那一级且不假装选中、
根下文件不需要展开、长列表里目标行整行落在视口内）、
`test/workspace_paths_test.dart`（工作空间相对路径纯函数：归一化 / 拼接 / 父目录 / 祖孙判据的前缀陷阱 / 改名整段重映射；
名字校验的空·点·分隔符·保留字符·控制字符·结尾点空格·过长·Windows 保留名·同名（不分大小写、重命名跳过自己、没变化）、
行内改名默认选中名字本体）、
`test/workspace_git_status_test.dart`（git 状态：状态码解析（含 porcelain 的 `??` / `!`，**未知码不着色**）、
字母 / 中文 / 聚合优先级严格递减、响应宽容解析（不是仓库 / 缺 is_repo / entries 非 List / 未知状态与缺 path 丢掉 / truncated）、
目录聚合（前缀陷阱 `src2` 不算在 `src` 名下、优先级取最需要注意的、目录自身条目、根聚合全部），
以及**文件树接线**（真起假核心 HttpServer：一次重拉只问一次 `git-status` 且带 `team_id`、文件按状态染色 + 行尾字母、
目录聚合字母、`is_repo=false` 与端点 404 都静默不着色、刷新触发器变化就再问一次））、
`test/file_tree_explorer_test.dart`（真起假核心 HttpServer：行高 22 与字号 13 与省略号、**不再渲染大小 / 时间列**
（只在悬停 tooltip 里，含全名与 `N 项`）、箭头只在目录上且展开转 90°、同级文件与目录名字对齐、缩进引导线随层级
（1 层 1 条、2 层 2 条）且是 1px、整行悬停浅底、选中更重的底 + 2px 主色条、键盘 ↑/↓ 移动选中与 → 展开、
点目录就地展开（惰性拉那一层）再点折叠、**展开状态跨刷新保持**、空目录 / 目录加载失败 / 根加载失败 / 截断 / 首帧加载中各档提示、
右键菜单项齐备（含既有"下载"回调）、空白处右键只给通用动作、两条复制口径分开（相对路径 vs 绝对路径写的不是同一个值）、
在文件资源管理器中显示算不出绝对路径时**置灰且点它不产生任何动作**、
新建文件（PUT 空内容 / 重名不覆盖 / 对话框非法名不关框）、新建文件夹（核心 409 原样显示）、
行内改名（回车确认 / 重名行内红字不提交 / Esc 取消）、删除（目录确认框警告递归且带 recursive=1 / 文件不警告 / 取消什么都不做 /
工作空间根不发请求））、
`test/file_tree_viewer_sync_test.dart`（树 ↔ 查看器**同屏**的端到端接线，全部真点击：没打开文件时树独占 /
打开文件出现左右分栏且树与查看器都在 / 「关闭查看器」回到树独占、**打开多个文件各自成 tab**：点树只切当前文件、
不顶掉别的（分屏是**当前文件**的第二个视图，两格都看它）、打开文件后**在树里右键重命名它** → 窗格 / tab 路径一起改
并按新路径重拉 + 树里换成新名字、
打开文件后**在树里删除它** → 窗格自动关掉 + 给提示 + 回到树独占、打开 / 关闭查看器不丢树的展开状态（子树被搬而不是重建）、
拖分隔条改变比例且关掉再开仍是该比例、面板太矮（可用高度 < 200）降级成只显示查看器且一键回到树）。
`test/markdown_view_test.dart`（统一 Markdown：代码块语言条 + 复制键 + 按语言着色、标题 / 表格 / 引用都能画、
路径链接化**不改原文**、行内代码与正文裸路径点击 → `FileOpenRequest`、外部 URL 不抢行为、相对链接按基准目录解析）、
`test/file_open_request_test.dart`（路径归一：无作用域拒绝、反斜杠 / 行号 / 外层包裹剥离、`.` `..` 折叠与越界、
工作区内绝对路径（大小写不敏感）转相对、根外拒绝、目录与空路径拒绝、同一条请求只被认领一次）、
`test/file_tree_reconnect_test.dart`（根错误块上的「重连」按钮，真起假核心 HttpServer：根加载失败才出现按钮、
点它打到 `POST /api/agents/<真 agentId>/ssh/reconnect`（**路径里是 agentId 而不是 `ws_…`**）且成功后文件树就地重拉、
失败（500 + 顶层 `detail`）显示可读原因且**既有错误块不清空**）。
