package main

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestClampTextKeepsRunesWhole(t *testing.T) {
	cases := []struct {
		name      string
		text      string
		limit     int
		wantCut   bool
		wantRunes int
	}{
		{"short", "hello", 10, false, 5},
		{"exact", "hello", 5, false, 5},
		{"ascii", "hello world", 6, true, 6},
		// "中文" = 6 字节；限 4 字节时只能留 3 字节（一个字），不能切出半个字。
		{"cjk-boundary", "中文", 4, true, 1},
		{"emoji-boundary", "😀😀", 5, true, 1},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, cut := clampText(tc.text, tc.limit)
			if cut != tc.wantCut {
				t.Fatalf("cut = %v, want %v", cut, tc.wantCut)
			}
			if n := len([]rune(got)); n != tc.wantRunes {
				t.Fatalf("runes = %d, want %d (text=%q)", n, tc.wantRunes, got)
			}
			if !json.Valid([]byte(`"` + strings.ReplaceAll(got, `"`, `\"`) + `"`)) {
				t.Fatalf("截断结果不是合法 UTF-8：%q", got)
			}
		})
	}
}

func TestTextContentEscapes(t *testing.T) {
	content, err := textContent("第一行\n第二行 \"引号\"")
	if err != nil {
		t.Fatalf("textContent 失败：%v", err)
	}
	var decoded map[string]string
	if err := json.Unmarshal([]byte(content), &decoded); err != nil {
		t.Fatalf("content 不是合法 JSON：%v", err)
	}
	if decoded["text"] != "第一行\n第二行 \"引号\"" {
		t.Fatalf("text 往返不一致：%q", decoded["text"])
	}
}

func TestCardContentKeepsTextVerbatim(t *testing.T) {
	raw, err := cardContent("已工作 3 min\n第二行 <tag>")
	if err != nil {
		t.Fatalf("cardContent: %v", err)
	}
	var doc struct {
		Elements []struct {
			Text struct {
				Tag     string `json:"tag"`
				Content string `json:"content"`
			} `json:"text"`
		} `json:"elements"`
	}
	if err := json.Unmarshal([]byte(raw), &doc); err != nil {
		t.Fatalf("卡片不是合法 JSON：%v", err)
	}
	if len(doc.Elements) != 1 {
		t.Fatalf("期望 1 个元素，实际 %d", len(doc.Elements))
	}
	if doc.Elements[0].Text.Tag != "plain_text" {
		t.Fatalf("期望 plain_text，实际 %q", doc.Elements[0].Text.Tag)
	}
	if doc.Elements[0].Text.Content != "已工作 3 min\n第二行 <tag>" {
		t.Fatalf("文本被改动：%q", doc.Elements[0].Text.Content)
	}
}

func TestRedactHidesSecrets(t *testing.T) {
	registerSensitive("app_secret_test", "super-secret-value")
	got := redact("请求失败：app_secret=super-secret-value")
	if strings.Contains(got, "super-secret-value") {
		t.Fatalf("凭据没有被抹掉：%q", got)
	}
}

func TestMarkSeenDedupWindow(t *testing.T) {
	b := newBot(func(map[string]any) {})
	if b.markSeen("m1") {
		t.Fatal("首次出现不应判为重复")
	}
	if !b.markSeen("m1") {
		t.Fatal("重复出现应判为重复")
	}
	for i := 0; i < 600; i++ {
		b.markSeen(string(rune('a' + i%26)) + "-" + string(rune('0'+i%10)) + "-" + string(rune('A'+i%26)) + "-" + string(rune('0'+i%10)) + "-" + string(rune('a'+i%26)) + "-" + string(rune('0'+i%10)))
	}
	if len(b.seen) > 512 {
		t.Fatalf("去重窗口超出上限：%d", len(b.seen))
	}
}
