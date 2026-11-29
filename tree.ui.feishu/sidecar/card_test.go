package main

import (
	"testing"

	"github.com/larksuite/oapi-sdk-go/v3/event/dispatcher/callback"
)

// 卡片回调必须归一化成插件侧认识的扁平帧（与消息帧同一套 chat/message/open_id 命名），
// 并且**同步回 toast**：飞书要求 3 秒内响应，业务处理在插件侧异步做。
func TestCardActionFrameAndToast(t *testing.T) {
	var frames []map[string]any
	b := newBot(func(frame map[string]any) { frames = append(frames, frame) })

	resp := b.onCardAction(&callback.CardActionTriggerEvent{
		Event: &callback.CardActionTriggerRequest{
			Operator: &callback.Operator{OpenID: "ou_owner"},
			Context: &callback.Context{
				OpenChatID:    "oc_1",
				OpenMessageID: "om_1",
			},
			Action: &callback.CallBackAction{
				Value:     map[string]interface{}{"action": "session.pick"},
				FormValue: map[string]interface{}{"session_pick": "ses_9"},
				Name:      "btn_session_submit",
				Tag:       "button",
			},
		},
	})
	if resp == nil || resp.Toast == nil || resp.Toast.Content == "" {
		t.Fatalf("必须同步回一个 toast（否则飞书会判超时）：%+v", resp)
	}
	if len(frames) != 1 {
		t.Fatalf("要 emit 一帧 card_action，实际 %d 帧", len(frames))
	}
	frame := frames[0]
	if frame["type"] != "card_action" {
		t.Fatalf("type = %v，要 card_action", frame["type"])
	}
	if frame["chat_id"] != "oc_1" || frame["message_id"] != "om_1" {
		t.Fatalf("chat/message 没带出来：%+v", frame)
	}
	if frame["open_id"] != "ou_owner" {
		t.Fatalf("open_id 没带出来（鉴权要用）：%+v", frame)
	}
	value, ok := frame["value"].(map[string]interface{})
	if !ok || value["action"] != "session.pick" {
		t.Fatalf("value 要原样透传：%+v", frame["value"])
	}
	form, ok := frame["form_value"].(map[string]interface{})
	if !ok || form["session_pick"] != "ses_9" {
		t.Fatalf("form_value 要原样透传：%+v", frame["form_value"])
	}
	if frame["name"] != "btn_session_submit" {
		t.Fatalf("name 没带出来：%+v", frame["name"])
	}
}

// 空指针（异常回调）不能 panic，也要回 toast。
func TestCardActionToleratesEmptyEvent(t *testing.T) {
	b := newBot(func(map[string]any) {})
	resp := b.onCardAction(&callback.CardActionTriggerEvent{})
	if resp == nil || resp.Toast == nil {
		t.Fatalf("空事件也要回 toast：%+v", resp)
	}
}

// 卡片体必须有内容、且受 28 KB 上限约束（飞书卡片上限 30 KB）。
func TestMarshalCardGuards(t *testing.T) {
	if _, err := marshalCard(map[string]any{}); err == nil {
		t.Fatal("空卡片要报错")
	}
	card := map[string]any{"schema": "2.0"}
	if raw, err := marshalCard(card); err != nil || raw != `{"schema":"2.0"}` {
		t.Fatalf("正常卡片要原样序列化：%q %v", raw, err)
	}
	huge := map[string]any{"schema": "2.0", "body": make([]byte, maxCardBytes)}
	if _, err := marshalCard(huge); err == nil {
		t.Fatal("超过上限的卡片要拦下来，不能打给飞书")
	}
}
