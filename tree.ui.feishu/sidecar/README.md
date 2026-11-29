# feishu-sidecar（Go）

飞书长连接 sidecar：接收 `im.message.receive_v1` 与卡片回调 `card.action.trigger`，
发文本 / 卡片消息，扫码建应用。与 Flutter 插件用 **stdio 上的 JSON 行协议**通信
（帧形状见 `main.go` 头注释）。

## 必须用插件脚本构建

```powershell
# 在插件根目录（plugins/tree.ui.feishu）
$env:TREE_GO='D:\app\go\bin\go.exe'   # 可选：go 不在 PATH 时
dart run tool/build_sidecar.dart      # 会调 go mod vendor + 打补丁 + go build
```

**不要直接 `go build`**：本目录依赖一份「打了补丁的官方 SDK」，见下一节。没走补丁
的构建会**编译失败**（`undefined: larkws.TreeCardFramePatch`），这是故意的——静默
产出一个「卡片点不动」的二进制比构建失败难查得多。

## SDK 补丁（卡片回调）

- 现象：卡片能发出去，**点按钮毫无反应**，服务端收不到回调；飞书客户端报
  `200340`（未配置回调地址）或 `200341`（超时）之类。
- 根因：飞书把卡片回传交互回调作为 **`type=card`** 的下行帧推送，而官方 Go SDK
  （`oapi-sdk-go/v3`，实测 v3.13.0 与 v3.14.0）的 ws 客户端只放行 `type=event`，
  card 帧在 `ws/client_message.go` 里被直接 `return` 丢掉。
- 处理：`sdkpatch/client_message.go.txt` 是那一份文件的补丁副本（只改「放行 card
  帧」+ 导出一个哨兵常量），构建脚本每次先 `go mod vendor`，再把补丁覆盖到
  `vendor/github.com/larksuite/oapi-sdk-go/v3/ws/client_message.go`，然后
  `go build -mod=vendor`。

分工：

| 位置 | 作用 |
| --- | --- |
| `sdkpatch/client_message.go.txt` | 唯一入库的补丁副本（`.txt` 后缀避免被 `go build ./...` 当成同包源码） |
| `sidecar/vendor/` | 每次构建重新生成（已在 `.gitignore`），不要手改 |
| `bot.go` 的 `larkws.TreeCardFramePatch` | 编译期哨兵：补丁没生效就编不过 |

**升级 `oapi-sdk-go` 时**：先看新版 `ws/client_message.go` 是否已放行 `MessageTypeCard`;
若官方修了，删掉 `sdkpatch/` 与构建脚本里的补丁步骤即可；若没修，用新版本的同名
文件重新对一遍补丁（哨兵常量也要保留）。

`go test` 同样需要先生成 vendor（跑一次构建脚本即可）。

## 安全边界

- App Secret 只在本进程内存里，不回写、不打印；日志统一走 `redact`；
- `stdout` 只跑协议行（SDK / 标准库日志被重定向到 stderr）；
- 卡片体积上限 28 KB、文本 140 KB（飞书硬限制 30 KB / 150 KB，留余量）。
