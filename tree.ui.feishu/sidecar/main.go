// tree/feishu-sidecar —— 飞书长连接 sidecar。
//
// 与 Flutter 插件用 **stdio 上的 JSON 行协议**通信：
//   - 下行（sidecar → 插件）：每行一个 JSON 对象，`type` 区分 `ready` / `ack` /
//     `status` / `message` / `register_qr` / `register_done` / `log`；
//   - 上行（插件 → sidecar）：每行一个请求对象，带 `id`（回执时原样带回）与
//     `cmd`。
//
// 为什么不用 HTTP 回环：stdio 没有端口、没有鉴权面，核心崩溃时子进程随 Job
// Object 一起结束；协议行格式也让"只跑一次自检"很容易（喂几行 stdin 即可）。
//
// 安全约束（实现层面）：
//   - App Secret 只在本次进程内存里，不回写、不打印；日志统一走 [redact]；
//   - stdout 只跑协议行：SDK / 标准库的日志在 main 里被重定向到 stderr。
package main

import (
	"bufio"
	"encoding/json"
	"os"
	"sync"
)

/// 与 `pubspec.yaml` / `plugin.json` 同源；升级时两处一起改。
const sidecarVersion = "0.2.0"

func main() {
	realOut := os.Stdout
	// SDK 与标准库默认往 stdout 打日志；这里把 stdout 换到 stderr，协议行独占
	// 真 stdout，避免一行日志把 IPC 解析打崩。
	os.Stdout = os.Stderr

	writer := bufio.NewWriter(realOut)
	var writeMu sync.Mutex
	emit := func(frame map[string]any) {
		payload, err := json.Marshal(frame)
		if err != nil {
			return
		}
		writeMu.Lock()
		defer writeMu.Unlock()
		_, _ = writer.Write(payload)
		_ = writer.WriteByte('\n')
		_ = writer.Flush()
	}

	bot := newBot(emit)
	defer bot.Close()
	emit(map[string]any{"type": "ready", "version": sidecarVersion})

	scanner := bufio.NewScanner(os.Stdin)
	// 单行上限 1 MiB：正常请求（含长消息）远小于它；超过说明调用方写错了。
	scanner.Buffer(make([]byte, 0, 64*1024), 1<<20)
	for scanner.Scan() {
		line := scanner.Bytes()
		if len(line) == 0 {
			continue
		}
		var req request
		if err := json.Unmarshal(line, &req); err != nil {
			emit(ackError("", "invalid_json", err.Error()))
			continue
		}
		if req.Cmd == cmdShutdown {
			emit(ackOK(req.ID, nil))
			return
		}
		bot.handle(req)
	}
	if err := scanner.Err(); err != nil {
		emit(map[string]any{"type": "log", "level": "error", "message": redact("stdin 读取失败：" + err.Error())})
	}
}
