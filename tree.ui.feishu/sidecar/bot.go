package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	lark "github.com/larksuite/oapi-sdk-go/v3"
	larkcore "github.com/larksuite/oapi-sdk-go/v3/core"
	"github.com/larksuite/oapi-sdk-go/v3/event/dispatcher"
	"github.com/larksuite/oapi-sdk-go/v3/event/dispatcher/callback"
	larkim "github.com/larksuite/oapi-sdk-go/v3/service/im/v1"
	larkws "github.com/larksuite/oapi-sdk-go/v3/ws"

	"github.com/larksuite/oapi-sdk-go/v3/scene/registration"
)

// bot 持有凭据、长连接与"当前状态"。所有对外可见的状态变化都会 emit 一帧
// `status`，插件侧据此渲染连接页。
type bot struct {
	mu   sync.Mutex
	emit func(map[string]any)

	appID     string
	appSecret string
	client    *lark.Client

	state  string // idle / connecting / online / error
	detail string

	wsCancel context.CancelFunc
	regStop  context.CancelFunc

	seenMu    sync.Mutex
	seen      map[string]struct{}
	seenOrder []string
}

func newBot(emit func(map[string]any)) *bot {
	return &bot{
		emit: emit,
		seen: make(map[string]struct{}),
	}
}

func (b *bot) handle(req request) {
	switch req.Cmd {
	case cmdPing:
		b.emit(ackOK(req.ID, map[string]any{"version": sidecarVersion}))
	case cmdStatus:
		b.mu.Lock()
		state, detail, appID := b.state, b.detail, b.appID
		b.mu.Unlock()
		out := map[string]any{"state": stateOrIdle(state), "detail": detail}
		// 卡片帧补丁是否在编译期生效（见 sidecar/sdkpatch/）：没生效的二进制
		// 根本编译不出来，能跑到这里就是 true；回给插件侧只为观测/排障。
		out["card_frames"] = larkws.TreeCardFramePatch
		if appID != "" {
			out["app_id"] = appID
		}
		b.emit(ackOK(req.ID, out))
	case cmdConnect:
		err := b.connect(req.AppID, req.AppSecret)
		if err != nil {
			b.emit(ackError(req.ID, "connect_failed", err.Error()))
			return
		}
		b.emit(ackOK(req.ID, nil))
	case cmdDisconnect:
		b.disconnect()
		b.emit(ackOK(req.ID, nil))
	case cmdSend:
		id, err := b.sendText(req.ChatID, req.Text, req.Card)
		b.reply(req.ID, map[string]any{"message_id": id}, err, "send_failed")
	case cmdUpdate:
		err := b.updateText(req.MessageID, req.Text)
		b.reply(req.ID, nil, err, "update_failed")
	case cmdSendCard:
		id, err := b.sendCard(req.ChatID, req.CardJSON)
		b.reply(req.ID, map[string]any{"message_id": id}, err, "send_failed")
	case cmdUpdateCard:
		err := b.updateCard(req.MessageID, req.CardJSON)
		b.reply(req.ID, nil, err, "update_failed")
	case cmdRegisterStart:
		b.startRegistration()
		b.emit(ackOK(req.ID, nil))
	case cmdRegisterStop:
		b.stopRegistration()
		b.emit(ackOK(req.ID, nil))
	default:
		b.emit(ackError(req.ID, "unknown_command", "未知命令："+req.Cmd))
	}
}

// reply 统一"成功回数据 / 失败回可读原因"。
func (b *bot) reply(id string, data map[string]any, err error, code string) {
	if err != nil {
		b.emit(ackError(id, code, err.Error()))
		return
	}
	b.emit(ackOK(id, data))
}

func stateOrIdle(state string) string {
	if state == "" {
		return "idle"
	}
	return state
}

func (b *bot) setState(state, detail string) {
	b.mu.Lock()
	b.state = state
	b.detail = detail
	b.mu.Unlock()
	frame := map[string]any{"type": "status", "state": state}
	if detail != "" {
		frame["detail"] = redact(detail)
	}
	b.emit(frame)
}

func (b *bot) Close() {
	b.disconnect()
	b.stopRegistration()
}

// connect 校验凭据并拉起长连接。同凭据重复调用是幂等的。
func (b *bot) connect(appID, appSecret string) error {
	appID = strings.TrimSpace(appID)
	appSecret = strings.TrimSpace(appSecret)
	if appID == "" || appSecret == "" {
		return errors.New("App ID / App Secret 不能为空")
	}
	b.mu.Lock()
	if b.state == "online" && b.appID == appID && b.appSecret == appSecret {
		b.mu.Unlock()
		return nil
	}
	b.mu.Unlock()

	b.disconnect()
	b.setState("connecting", "")
	registerSensitive("app_secret", appSecret)

	client := lark.NewClient(appID, appSecret, lark.WithLogLevel(larkcore.LogLevelError))
	// 凭据校验：拿一次群列表（最小分页）。失败说明 App ID/Secret 不对或应用
	// 没有开通任何即时通讯权限，两种都该让用户看到明确提示。
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	resp, err := client.Im.V1.Chat.List(ctx, larkim.NewListChatReqBuilder().PageSize(1).Build())
	if err != nil {
		b.setState("error", "凭据校验失败："+err.Error())
		return fmt.Errorf("凭据校验失败：%w", err)
	}
	if !resp.Success() {
		b.setState("error", fmt.Sprintf("凭据校验失败：%s（code=%d）", resp.Msg, resp.Code))
		return fmt.Errorf("凭据校验失败：%s（code=%d）", resp.Msg, resp.Code)
	}

	handler := dispatcher.NewEventDispatcher("", "").
		OnP2MessageReceiveV1(func(_ context.Context, event *larkim.P2MessageReceiveV1) error {
			b.onMessage(event)
			return nil
		}).
		// 卡片按钮 / 表单提交（`card.action.trigger`）。
		//
		// 走长连接才收得到：开发者后台「事件与回调 → 回调配置」的订阅方式必须是
		// 「使用长连接接收回调」，并在「已订阅的回调」里加了卡片回传交互。旧版
		// `card.action.trigger_v1` 不支持长连接，这里不接。
		OnP2CardActionTrigger(func(_ context.Context, event *callback.CardActionTriggerEvent) (*callback.CardActionTriggerResponse, error) {
			return b.onCardAction(event), nil
		})

	wsCtx, wsCancel := context.WithCancel(context.Background())
	wsClient := larkws.NewClient(appID, appSecret,
		larkws.WithEventHandler(handler),
		// Info：让「卡片回调帧到达」这类关键链路在插件日志里留痕（Debug 会打出
		// 每条事件的完整 payload，太重；Error 又什么都看不到）。
		larkws.WithLogLevel(larkcore.LogLevelInfo),
	)

	b.mu.Lock()
	b.appID = appID
	b.appSecret = appSecret
	b.client = client
	b.wsCancel = wsCancel
	b.mu.Unlock()

	b.setState("online", "")
	go func() {
		err := wsClient.Start(wsCtx)
		if wsCtx.Err() != nil {
			return // 主动断开，不算错误
		}
		if err != nil {
			b.setState("error", "长连接中断："+err.Error())
			return
		}
		b.setState("error", "长连接已退出")
	}()
	return nil
}

func (b *bot) disconnect() {
	b.mu.Lock()
	cancel := b.wsCancel
	b.wsCancel = nil
	b.client = nil
	wasActive := b.state != "idle"
	b.state = "idle"
	b.detail = ""
	b.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if wasActive {
		b.emit(map[string]any{"type": "status", "state": "idle"})
	}
}

// current 取当前可用的客户端（未连接返回可读错误）。
func (b *bot) current() (*lark.Client, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.client == nil {
		return nil, errors.New("飞书尚未连接（请先在连接页保存并连接）")
	}
	return b.client, nil
}

// sendText 发一条消息，返回 message_id。card=true 用互动卡片（后续才能原地更新）。
func (b *bot) sendText(chatID, text string, card bool) (string, error) {
	if strings.TrimSpace(chatID) == "" {
		return "", errors.New("chat_id 不能为空")
	}
	body, truncated := clampText(text, maxTextBytes)
	if strings.TrimSpace(body) == "" {
		return "", errors.New("消息内容不能为空")
	}
	msgType := "text"
	content, err := textContent(body)
	if card {
		msgType = "interactive"
		content, err = cardContent(body)
	}
	if err != nil {
		return "", err
	}
	id, err := b.sendRaw(chatID, msgType, content)
	if err != nil {
		return "", err
	}
	if truncated {
		b.emit(map[string]any{
			"type":    "log",
			"level":   "warn",
			"message": "单条消息超过 140 KB，已截断（调用方应自行分片）",
		})
	}
	return id, nil
}

// sendCard 发一张**任意结构**的互动卡片（插件侧拼好的 JSON 2.0 卡片）。
//
// 与 sendText(card=true) 的区别：那条只把一段文本塞进最简卡片（保活 / 最终答复
// 用，形状固定），这条要原样发出带表单、下拉、按钮的卡片，所以 content 就是
// 插件给的卡片 JSON 本身。
func (b *bot) sendCard(chatID string, card map[string]any) (string, error) {
	if strings.TrimSpace(chatID) == "" {
		return "", errors.New("chat_id 不能为空")
	}
	content, err := marshalCard(card)
	if err != nil {
		return "", err
	}
	return b.sendRaw(chatID, "interactive", content)
}

// updateCard 原地把一条卡片消息换成新卡片（卡片按钮点完后的结果反馈）。
func (b *bot) updateCard(messageID string, card map[string]any) error {
	content, err := marshalCard(card)
	if err != nil {
		return err
	}
	return b.patchContent(messageID, content)
}

// marshalCard 序列化卡片 JSON，并挡掉空卡片与超大卡片（飞书上限 30 KB）。
func marshalCard(card map[string]any) (string, error) {
	if len(card) == 0 {
		return "", errors.New("卡片内容不能为空")
	}
	raw, err := json.Marshal(card)
	if err != nil {
		return "", fmt.Errorf("卡片序列化失败：%w", err)
	}
	if len(raw) > maxCardBytes {
		return "", fmt.Errorf("卡片超过 %d KB，飞书会拒收", maxCardBytes/1024)
	}
	return string(raw), nil
}

// sendRaw 发一条已拼好 content 的消息。
func (b *bot) sendRaw(chatID, msgType, content string) (string, error) {
	client, err := b.current()
	if err != nil {
		return "", err
	}
	req := larkim.NewCreateMessageReqBuilder().
		ReceiveIdType("chat_id").
		Body(larkim.NewCreateMessageReqBodyBuilder().
			ReceiveId(chatID).
			MsgType(msgType).
			Content(content).
			Build()).
		Build()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	resp, err := client.Im.V1.Message.Create(ctx, req)
	if err != nil {
		return "", fmt.Errorf("发送失败：%w", err)
	}
	if !resp.Success() {
		return "", fmt.Errorf("发送失败：%s（code=%d）", resp.Msg, resp.Code)
	}
	if resp.Data != nil && resp.Data.MessageId != nil {
		return *resp.Data.MessageId, nil
	}
	return "", nil
}

// updateText 原地更新一条已发出的**卡片**消息（保活与最终答复都走它）。
//
// 飞书 PATCH 只支持卡片：对文本消息会报 230001 `This message is NOT a card`，
// 所以占位/保活消息一律用 `send(card=true)` 创建。
func (b *bot) updateText(messageID, text string) error {
	if strings.TrimSpace(messageID) == "" {
		return errors.New("message_id 不能为空")
	}
	body, _ := clampText(text, maxTextBytes)
	if strings.TrimSpace(body) == "" {
		return errors.New("消息内容不能为空")
	}
	content, err := cardContent(body)
	if err != nil {
		return err
	}
	return b.patchContent(messageID, content)
}

// patchContent 用 PATCH 接口替换一条卡片消息的 content。
func (b *bot) patchContent(messageID, content string) error {
	client, err := b.current()
	if err != nil {
		return err
	}
	if strings.TrimSpace(messageID) == "" {
		return errors.New("message_id 不能为空")
	}
	req := larkim.NewPatchMessageReqBuilder().
		MessageId(messageID).
		Body(larkim.NewPatchMessageReqBodyBuilder().
			Content(content).
			Build()).
		Build()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	resp, err := client.Im.V1.Message.Patch(ctx, req)
	if err != nil {
		return fmt.Errorf("更新消息失败：%w", err)
	}
	if !resp.Success() {
		return fmt.Errorf("更新消息失败：%s（code=%d）", resp.Msg, resp.Code)
	}
	return nil
}

// onCardAction 把卡片交互回调归一化成插件侧的扁平帧，并**立即**回一个 toast。
//
// 为什么立即回：飞书要求 3 秒内响应回调，超时用户端会直接报错（200341）。业务
// 处理（切 agent、查会话、建会话）在插件侧是异步的——真正更新卡片由插件调
// `update_card` 完成，不走回调响应体，因此这里只做出「收到了」的即时反馈。
//
// 帧字段与消息帧保持同一套命名（chat_id / message_id / open_id），插件侧的鉴权
// 与白名单逻辑可以逐字复用；`value` / `form_value` 原样透传，解析交给插件。
func (b *bot) onCardAction(event *callback.CardActionTriggerEvent) *callback.CardActionTriggerResponse {
	toast := &callback.Toast{Type: "info", Content: "已收到，正在处理…"}
	if event == nil || event.Event == nil {
		return &callback.CardActionTriggerResponse{Toast: toast}
	}
	body := event.Event
	frame := map[string]any{"type": "card_action"}
	if body.Context != nil {
		frame["chat_id"] = body.Context.OpenChatID
		frame["message_id"] = body.Context.OpenMessageID
	}
	if body.Host != "" {
		frame["host"] = body.Host
	}
	if body.Operator != nil {
		frame["open_id"] = body.Operator.OpenID
	}
	if body.Action != nil {
		frame["value"] = body.Action.Value
		if len(body.Action.FormValue) > 0 {
			frame["form_value"] = body.Action.FormValue
		}
		if body.Action.Name != "" {
			frame["name"] = body.Action.Name
		}
		if body.Action.Tag != "" {
			frame["tag"] = body.Action.Tag
		}
		if body.Action.Option != "" {
			frame["option"] = body.Action.Option
		}
		if body.Action.InputValue != "" {
			frame["input_value"] = body.Action.InputValue
		}
	}
	b.emit(frame)
	return &callback.CardActionTriggerResponse{Toast: toast}
}

// onMessage 把事件归一化成插件侧好用的扁平帧，并做幂等去重（飞书会重推）。
func (b *bot) onMessage(event *larkim.P2MessageReceiveV1) {
	if event == nil || event.Event == nil || event.Event.Message == nil {
		return
	}
	msg := event.Event.Message
	messageID := stringValue(msg.MessageId)
	if messageID == "" || b.markSeen(messageID) {
		return
	}
	msgType := stringValue(msg.MessageType)
	if msgType != "text" {
		b.emit(map[string]any{
			"type":    "log",
			"level":   "info",
			"message": "忽略非文本消息：" + msgType,
		})
		return
	}
	text := textOf(stringValue(msg.Content))
	openID := ""
	if event.Event.Sender != nil && event.Event.Sender.SenderId != nil {
		openID = stringValue(event.Event.Sender.SenderId.OpenId)
	}
	frame := map[string]any{
		"type":       "message",
		"chat_id":    stringValue(msg.ChatId),
		"chat_type":  stringValue(msg.ChatType),
		"message_id": messageID,
		"msg_type":   msgType,
		"text":       text,
		"open_id":    openID,
		"mentioned":  len(msg.Mentions) > 0,
		"create_at":  stringValue(msg.CreateTime),
	}
	b.emit(frame)
}

// startRegistration 起一个扫码建应用流程；进度全部走 `register_*` 帧。
func (b *bot) startRegistration() {
	b.stopRegistration()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Minute)
	b.mu.Lock()
	b.regStop = cancel
	b.mu.Unlock()

	go func() {
		defer cancel()
		result, err := registration.RegisterApp(ctx, &registration.Options{
			OnQRCode: func(info *registration.QRCodeInfo) {
				if info == nil {
					return
				}
				b.emit(map[string]any{
					"type":      "register_qr",
					"url":       info.URL,
					"expire_in": info.ExpireIn,
				})
			},
			OnStatusChange: func(info *registration.StatusChangeInfo) {
				if info == nil {
					return
				}
				b.emit(map[string]any{
					"type":    "register_status",
					"status":  info.Status,
					"interval": info.Interval,
				})
			},
		})
		if err != nil {
			code, message := "register_failed", err.Error()
			var regErr *registration.RegisterAppError
			if errors.As(err, &regErr) {
				code = regErr.Code
				message = regErr.Description
			}
			if ctx.Err() != nil {
				code, message = "expired_token", "扫码注册已取消或超时（10 分钟）"
			}
			b.emit(map[string]any{
				"type":    "register_error",
				"code":    code,
				"message": redact(message),
			})
			return
		}
		registerSensitive("app_secret", result.ClientSecret)
		openID := ""
		if result.UserInfo != nil {
			openID = result.UserInfo.OpenID
		}
		b.emit(map[string]any{
			"type":        "register_done",
			"client_id":   result.ClientID,
			"client_secret": result.ClientSecret,
			"open_id":     openID,
		})
	}()
}

func (b *bot) stopRegistration() {
	b.mu.Lock()
	cancel := b.regStop
	b.regStop = nil
	b.mu.Unlock()
	if cancel != nil {
		cancel()
	}
}

// markSeen 记下 message_id；返回 true 表示"已见过"。
//
// 保留最近 512 个即可：飞书重推窗口远小于这个量级。
func (b *bot) markSeen(id string) bool {
	b.seenMu.Lock()
	defer b.seenMu.Unlock()
	if _, ok := b.seen[id]; ok {
		return true
	}
	b.seen[id] = struct{}{}
	b.seenOrder = append(b.seenOrder, id)
	if len(b.seenOrder) > 512 {
		oldest := b.seenOrder[0]
		b.seenOrder = b.seenOrder[1:]
		delete(b.seen, oldest)
	}
	return false
}

func stringValue(value *string) string {
	if value == nil {
		return ""
	}
	return *value
}

// textOf 从飞书文本消息的 content 里取 text；解析失败回空串（不抛错）。
func textOf(content string) string {
	var payload struct {
		Text string `json:"text"`
	}
	if err := json.Unmarshal([]byte(content), &payload); err != nil {
		return ""
	}
	return payload.Text
}
