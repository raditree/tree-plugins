package main

import (
	"encoding/json"
	"strings"
	"sync"
	"unicode/utf8"
)

// 命令名（插件 → sidecar）。
const (
	cmdPing          = "ping"
	cmdStatus        = "status"
	cmdConnect       = "connect"
	cmdDisconnect    = "disconnect"
	cmdSend          = "send"
	cmdUpdate        = "update"
	cmdSendCard      = "send_card"
	cmdUpdateCard    = "update_card"
	cmdRegisterStart = "register_start"
	cmdRegisterStop  = "register_stop"
	cmdShutdown      = "shutdown"
)

// 单条飞书文本消息的安全上限（飞书硬限制 150 KB；留 10 KB 余量）。
const maxTextBytes = 140 * 1024

// maxCardBytes 是卡片 JSON 的安全上限（飞书卡片消息上限 30 KB）。
const maxCardBytes = 28 * 1024

// request 是一行上行 JSON。字段刻意扁平：插件侧写起来简单，未知字段忽略。
type request struct {
	ID        string         `json:"id"`
	Cmd       string         `json:"cmd"`
	AppID     string         `json:"app_id"`
	AppSecret string         `json:"app_secret"`
	ChatID    string         `json:"chat_id"`
	MessageID string         `json:"message_id"`
	Text      string         `json:"text"`
	Card      bool           `json:"card"`
	CardJSON  map[string]any `json:"card_json"`
}

// ackOK / ackError 是回执帧。
func ackOK(id string, data any) map[string]any {
	frame := map[string]any{"type": "ack", "ok": true}
	if id != "" {
		frame["id"] = id
	}
	if data != nil {
		frame["data"] = data
	}
	return frame
}

func ackError(id, code, message string) map[string]any {
	return map[string]any{
		"type":  "ack",
		"ok":    false,
		"id":    id,
		"code":  code,
		"error": redact(message),
	}
}

// redact 把可能出现在错误文案里的凭据抹掉（飞书的报错偶尔会回显请求片段）。
func redact(text string) string {
	sensitiveMu.RLock()
	pairs := append([]sensitivePair(nil), sensitivePairs...)
	sensitiveMu.RUnlock()
	out := text
	for _, pair := range pairs {
		if pair.value == "" {
			continue
		}
		out = strings.ReplaceAll(out, pair.value, "***")
	}
	return out
}

// sensitivePair 由 bot 在拿到凭据时登记，redact 只做字面替换（不做正则，
// 避免把正常文本误伤成可读性更差的东西）。
type sensitivePair struct {
	name  string
	value string
}

var (
	sensitiveMu    sync.RWMutex
	sensitivePairs []sensitivePair
)

func registerSensitive(name, value string) {
	if value == "" {
		return
	}
	sensitiveMu.Lock()
	defer sensitiveMu.Unlock()
	for i := range sensitivePairs {
		if sensitivePairs[i].name == name {
			sensitivePairs[i].value = value
			return
		}
	}
	sensitivePairs = append(sensitivePairs, sensitivePair{name: name, value: value})
}

// clampText 按**字节**截断但保证不切断 UTF-8 字符（长回复的兜底；正常分片由
// 插件侧做，这里只防把飞书接口打爆）。
func clampText(text string, limit int) (string, bool) {
	if limit <= 0 || len(text) <= limit {
		return text, false
	}
	cut := limit
	for cut > 0 && !utf8.RuneStart(text[cut]) {
		cut--
	}
	return text[:cut], true
}

// textContent 生成飞书文本消息的 content 字符串（`{"text":"..."}`）。
//
// 必须用 json.Marshal：消息里的换行 / 引号 / emoji 都由它负责转义。
func textContent(text string) (string, error) {
	body, err := json.Marshal(map[string]string{"text": text})
	if err != nil {
		return "", err
	}
	return string(body), nil
}

// cardContent 生成互动卡片的 content 字符串。
//
// 为什么占位消息必须用卡片：飞书的「更新消息」接口（PATCH /im/v1/messages/:id）
// **只接受卡片消息**，对纯文本会回 230001 `This message is NOT a card.`。
// 保活与最终答复都靠「原地改同一条」，所以这条链路从创建起就是卡片。
func cardContent(text string) (string, error) {
	doc := map[string]any{
		"config": map[string]any{"wide_screen_mode": true},
		"elements": []map[string]any{
			{
				"tag": "div",
				"text": map[string]any{
					"tag":     "plain_text",
					"content": text,
				},
			},
		},
	}
	body, err := json.Marshal(doc)
	if err != nil {
		return "", err
	}
	return string(body), nil
}
