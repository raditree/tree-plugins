# local_executor（本机执行器，L-24）

> 状态：**0.5.0**。插件**自建执行站** `plugin.local_executor.execute.local`，
> 命令 `local.file.*` / `local.exec.command`（与 `ssh_executor` 的 `ssh.*` 逐字对称）；
> 核心只登记路由，**不碰文件、不起进程、不认租约**。

## 它做什么

上线后向核心申报自建执行站，命令表 10 条：

| 命令 | 作用 |
| --- | --- |
| `local.lease.register` | 登记本机工作空间（`{dir, local_lease_id?}`）→ `{lease_id, root}` |
| `local.file.read` | 读文本/二进制（**两种模式都回 `size` 字节数**；二进制另回 base64；`raw/offset/length` 分块） |
| `local.file.write` | 写文本（自动建父目录） |
| `local.file.list` | 列目录（可限深度/条数，另回 `details`） |
| `local.file.grep` | 正则/字面搜索 |
| `local.file.delete` | 删文件或目录（目录需 recursive） |
| `local.file.mkdir` | 建目录 |
| `local.file.writeBytes` | 写二进制（base64，支持 `append`） |
| `local.file.rename` | 改名（目标存在即拒） |
| `local.exec.command` | 在租约根目录执行命令（含后台 hook） |

调用方（tree.agent）**先发 `local.lease.register` 登记 `{dir}`**，之后每条命令带
`local_lease_id`。**`root` 只来自插件自己的租约表**：arguments 里塞进来的
`root` / `workspace_root` 一律忽略（自检里有一条钉子专门注入假 `root` 证明它不生效）。

`file.read` 的文本模式**必带回文件字节数 `size`**（与 `ssh_executor` 同口径）：非 UTF-8 的
内容只回 `base64`、`content` 为空，调用方必须靠 `size` 才分得清「空文件」与「二进制」——
少了这一格，上层就会把一张 11 KB 的 PNG 报成「（空文件）」（2026-11-21 的真实事故）。

命令名带 `local.` 前缀是**必须的**：核心 `station/command` 按命令名**全局**查执行站，
`ssh_executor` 用同后缀的 `ssh.*`，无前缀的同名会被核心拒绝。

## 终端会话（L-26：REST 管会话 + 广播站推输出）

Ctrl+J 的集成终端不是"一次性命令"：它要双向字节流、能改尺寸、能收 Ctrl+C。本插件在
`terminal_sessions.dart` 里持有 PTY 句柄（后端在 `lib/src/pty/`：Windows 走 ConPTY，POSIX 借系统
`script`，见各文件头部取舍），会话生命周期由 REST 管，输出经**自建广播站**推给 UI：

| 动作 | 路由 / topic |
| --- | --- |
| 建会话 | `POST /api/terminal/local/sessions`（query 可带 `team_id` / `workspace_dir`；body 可带 `session_id` / `shell` / `columns` / `rows`） |
| 输入 / 取消 / 改尺寸 | `POST .../{sessionId}/input` / `/cancel` / `/resize` |
| 关闭 | `DELETE .../{sessionId}` |
| 输出推送 | 广播站 `plugin.local_executor.broadcast.terminal`，topic `terminal.<session_id>.output` / `.exit` |

**不变量（2026-12-03 加）：每一帧广播的 `scope` 都必须带 `team_id`。**
核心的投递闸门（`StationIsolation.checkMessageScope`）要求消息信封能自证归属，只带 `mode_key`
的帧会被**整帧拒投**——站点只涨 `skipped_scope`、`board_seq` 不动，订阅者一帧都收不到，界面表现为
"终端能打开、标题有、屏幕永远空白、敲键无反应"。插件不持有 agent/team 数据，`team_id` 只能由调用方给
（优先级：委派信封顶层 `team_id` → `scope.team_id` → 请求体）；**建会话时没有 `team_id` 会打一条告警**，
投递被拒时也会按"同因去重"记一条并指出正解，不允许静默（这条是 2026-12-03 真机事故的直接原因）。

**不变量（ConPTY 关闭顺序）**：`close()` 必须**先关输出读句柄、再收读取 isolate**。读 isolate 阻塞在
原生 `ReadFile` 上，只有句柄被关掉它才会返回；顺序反了（先 `Isolate.kill(immediate)`、后关句柄）会让
Dart VM 对一个跑在阻塞 FFI 上的 isolate **无限重试**（`Attempt:N waiting for isolate _ptyReadLoop to
check in` 刷屏），插件主 isolate 被拖死 ⇒ 心跳丢失 ⇒ UI 建会话收到 **504**（2026-12-04 现场：卡了一夜，
日志刷了 6.9 万行）。收 isolate 用 `Isolate.beforeNextEvent`，且关句柄后最多等 500ms。

## 安全边界

- `dir` 必须是已存在的绝对目录；`path` 必须是相对路径，规范化后不得越界；
- 终端命令在 `root` 下执行；错误/越界以可读中文回给调用方；
- **租约归属 fail-closed**：租约记住登记方（`meta.source_plugin_id`），别的插件拿同一个
  `local_lease_id` 来问 ⇒ `lease_denied`，不去猜、不静默回退；租约表里没有 ⇒
  `lease_unknown` 码（调用方据此重登记并只重试一次）。

## 不变量（2026-12-06 加）

- **失败回包必须原样递出 `ExecutorError.code`**（执行站契约 §4.3 环 2）：调用方（`tree.agent` / `files`）
  只按 `code` 分支，`lease_unknown` 是"丢弃缓存租约、重登记、只重试一次"的唯一凭据。回包把码写成
  `unknown` 时对象层测试照样全绿，而重登记永不发生 ⇒ 执行器换代后全机工具链挂死、只能重启上层插件
  （known-issues #66 的真根因）。自检里有一条**走 station 回包**的用例钉住它。
- **`closeSink` 必须先等两路输出 `onDone` 再 flush**：`IOSink.flush()` 期间 sink 处于 bound，迟到的 chunk
  走 `sink.add` 会抛 `Bad state: StreamSink is bound to a stream`；该异常在订阅回调里，`closeSink` 的
  try/catch 抓不到 ⇒ 未捕获 ⇒ 整个插件进程退出（现场 4 次，known-issues #71）。为此日志写入统一走
  `appendLog`（内部 try/catch，只留一行痕，绝外抛）；等待上限 10s，等不到就跳过 flush 直接 close。
- **入口的未捕获异步异常不再打死进程**：`main` 套 `runZonedGuarded`，只记一行带栈诊断并继续服务——
  本插件是所有 agent 工具链的唯一出口，一个边角竞态不该让并行跑测试/构建的所有 agent 同时失去工具。

## 限制

- **PTY 只有 ConPTY（Windows）与系统 `script`（POSIX）两条后端**：ConPTY 不是逐字节透传（它自己维护屏幕缓冲、
  把输出重新编码成 VT 序列）；POSIX 的 `script` 分支**改不了尺寸**（拿不到 pty 主设备 fd，只记日志不抛）。
  拿不到后端时抛可读错误，**不静默降级**成无 TTY 的一次性执行。
- 后台 hook 已支持（start/status/cancel + 日志）；同步命令超过 timeout_seconds 会软超时转后台（不杀进程）。
- SSH 远端执行 / 远端 PTY 不在本插件（归 ssh_executor 的 `ssh.*` 与它的终端会话表）。

## 自检

```
cd plugins/local_executor
dart run local_executor_plugin.dart --selftest
```
