package harness

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// A model's answer becomes a tab title only after its wrapping is taken off: quotes, labels, markdown, a closing
// period and any line after the first.
func TestCleanTitleKeepsOnlyTheTitle(t *testing.T) {
	for _, tc := range []struct{ raw, want string }{
		{"세션 제목 자동 생성 개선", "세션 제목 자동 생성 개선"},
		{"\"로그인 버그 수정\"", "로그인 버그 수정"},
		{"Title: Login Bug Fix.", "Login Bug Fix"},
		{"제목: 배포 파이프라인 점검", "배포 파이프라인 점검"},
		{"## **Repo Status Review**\n\nThis title covers the request.", "Repo Status Review"},
		{"  `ENG-6911` 삭제 404 수정 。", "ENG-6911 삭제 404 수정"},
		{"\n\n  인사  \n", "인사"},
		{"Session title: iOS TestFlight Upload Failure", "iOS TestFlight Upload Failure"},
	} {
		got, err := CleanTitle(tc.raw, model.TitleStyleSummary)
		if err != nil || got != tc.want {
			t.Errorf("CleanTitle(%q) = %q, %v; want %q", tc.raw, got, err, tc.want)
		}
	}
}

// A Korean title past the 30 characters of the member's Codex rule is cut at a word boundary, never mid-word.
func TestCleanTitleShortensALongTitle(t *testing.T) {
	got, err := CleanTitle("모프 코드 세션 생성 시 첫 요청을 기반으로 한 형식적인 제목 자동 생성 기능 개선 작업", model.TitleStyleSummary)
	if err != nil {
		t.Fatal(err)
	}
	if n := len([]rune(got)); n > maxKoreanTitleRunes {
		t.Errorf("title %q has %d runes, want at most %d", got, n, maxKoreanTitleRunes)
	}
	if got != "모프 코드 세션 생성 시 첫 요청을 기반으로 한" {
		t.Errorf("title %q was not cut at a word boundary", got)
	}
}

// A cut title does not end on a word or mark that joins it to the part that was cut off.
func TestCleanTitleDropsAJoinerLeftByTheCut(t *testing.T) {
	for _, tc := range []struct{ raw, want string }{
		{"Morph 채팅 중복 메시지 표시 문제 수정 및 스트리밍 아이콘 정리", "Morph 채팅 중복 메시지 표시 문제 수정"},
		{"Token refresh loop in the login flow and authentication cleanup", "Token refresh loop in the login flow"},
		{"[ENG-7085] Morph Chat 인용문 접힘, 사이드바 잘림 수정", "[ENG-7085] Morph Chat 인용문 접힘"},
	} {
		got, err := CleanTitle(tc.raw, model.TitleStyleSummary)
		if err != nil || got != tc.want {
			t.Errorf("CleanTitle(%q) = %q, %v; want %q", tc.raw, got, err, tc.want)
		}
	}
}

// A default-style title in Hangul keeps to the 30 characters of the member's Codex rule. Latin letters are narrower,
// so a title without Hangul, and one in another style, keep room up to 40.
func TestTitleLimitFollowsTheStyleAndScript(t *testing.T) {
	for _, tc := range []struct {
		style model.TitleStyle
		title string
		want  int
	}{
		{"", "로그인 버그 수정", 30},
		{model.TitleStyleSummary, "[ENG-6911] Mac 삭제 404 수정", 30},
		{model.TitleStyleBracket, "[ENG-7111] 모바일 컴퓨터 아이콘 이중 박스 제거", 40},
		{model.TitleStyleSummary, "Sidebar Slowdown With 200 Threads", 40},
		{model.TitleStyleCustom, "[ENG-6911] Mac 삭제 404 수정", 40},
	} {
		if got := titleLimit(tc.style, tc.title); got != tc.want {
			t.Errorf("titleLimit(%q, %q) = %d, want %d", tc.style, tc.title, got, tc.want)
		}
	}
	if got, err := CleanTitle("Sidebar Slowdown With 200 Threads", model.TitleStyleSummary); err != nil || got != "Sidebar Slowdown With 200 Threads" {
		t.Errorf("an English title of 33 characters became %q, %v", got, err)
	}
}

// An answer with no title in it fails instead of naming the tab with nothing.
func TestCleanTitleRejectsAnEmptyAnswer(t *testing.T) {
	for _, raw := range []string{"", "  \n ", "\"\"", "Title:"} {
		if got, err := CleanTitle(raw, model.TitleStyleSummary); err == nil {
			t.Errorf("CleanTitle(%q) = %q, want an error", raw, got)
		}
	}
}

// Each title style adds its own rule to the title model's instructions; a custom style carries the member's format.
func TestTitleInstructionsFollowTheStyle(t *testing.T) {
	for _, tc := range []struct {
		style  model.TitleStyle
		format string
		want   string
	}{
		{model.TitleStyleSummary, "", "put it first in brackets"},
		{"", "", "put it first in brackets"},
		{model.TitleStyleBracket, "", "[ENG-6911] 로컬 Mac 삭제 404 수정"},
		{model.TitleStyleCustom, "[팀키 번호] 핵심 설명", "[팀키 번호] 핵심 설명"},
	} {
		got, err := titleInstructions(tc.style, tc.format, "ENG-6911 로컬 Mac 삭제하면 404 뜨는거 고쳐줘")
		if err != nil || !strings.Contains(got, tc.want) {
			t.Errorf("style %q: instructions %q, %v; want them to contain %q", tc.style, got, err, tc.want)
		}
	}
}

// The default style shows examples in the request's script only: a Korean request gets Korean examples, any other
// request English ones, so the title does not drift into the examples' language.
func TestSummaryExamplesFollowTheRequestScript(t *testing.T) {
	for _, tc := range []struct {
		request, want, unwanted string
	}{
		{"ENG-6911 로컬 Mac 삭제하면 404 뜨는거 고쳐줘", "[ENG-6911] Mac 삭제 404 수정", "Login Bug Fix"},
		{"ㅎㅇ", "인사", "Greeting"},
		{"Can you check why the iOS build fails on upload?", "[ENG-6911] Delete 404 Fix", "로그인 버그 수정"},
	} {
		got, err := titleInstructions(model.TitleStyleSummary, "", tc.request)
		if err != nil || !strings.Contains(got, tc.want) || strings.Contains(got, tc.unwanted) {
			t.Errorf("request %q: instructions %q, %v; want %q and not %q", tc.request, got, err, tc.want, tc.unwanted)
		}
	}
}

// A style that keeps the request's words, a custom style with no format and an unknown style make no title.
func TestTitleInstructionsRejectStylesWithoutATitle(t *testing.T) {
	for _, tc := range []struct {
		style  model.TitleStyle
		format string
	}{
		{model.TitleStyleRequest, ""},
		{model.TitleStyleCustom, "  "},
		{"emoji", ""},
	} {
		if got, err := titleInstructions(tc.style, tc.format, "로그인 버그 고쳐줘"); err == nil {
			t.Errorf("style %q format %q: instructions %q, want an error", tc.style, tc.format, got)
		}
	}
}

// titleServer stands in for the Morph server's title route: it records each call and answers with answer, or fails
// with status when it is not 200.
func titleServer(t *testing.T, status int, answer string) (*httptest.Server, chan *http.Request, chan map[string]string) {
	t.Helper()
	calls := make(chan *http.Request, 4)
	bodies := make(chan map[string]string, 4)
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]string
		_ = json.NewDecoder(r.Body).Decode(&body)
		calls <- r
		bodies <- body
		w.Header().Set("Content-Type", "application/json")
		if status != http.StatusOK {
			w.WriteHeader(status)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "title_model_http_500"})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]string{"title": answer, "model": "gpt-6-luna"})
	}))
	t.Cleanup(ts.Close)
	return ts, calls, bodies
}

func TestMorphTitlerAsksTheMorphServer(t *testing.T) {
	ts, calls, bodies := titleServer(t, http.StatusOK, "레포 분석\n")
	title, err := NewMorphTitler().GenerateTitle(context.Background(), TitleRequest{
		MemberID:     "Aaron",
		ThreadID:     "cth-1",
		Request:      "  레포 분석 해봐  ",
		ServiceURL:   ts.URL + "/",
		ServiceToken: "mp1.aaron.cth-1.9.sig",
	})
	if err != nil || title != "레포 분석" {
		t.Fatalf("GenerateTitle = %q, %v; want 레포 분석", title, err)
	}
	r, body := <-calls, <-bodies
	if r.Method != http.MethodPost || r.URL.Path != "/v1/title/aaron" {
		t.Fatalf("called %s %s, want POST /v1/title/aaron", r.Method, r.URL.Path)
	}
	if got := r.Header.Get("Authorization"); got != "Bearer mp1.aaron.cth-1.9.sig" {
		t.Fatalf("Authorization %q, want the member token", got)
	}
	want, _ := titleInstructions(model.TitleStyleSummary, "", "레포 분석 해봐")
	if body["instructions"] != want || body["request"] != "레포 분석 해봐" {
		t.Fatalf("body %+v, want the summary rules and the trimmed request", body)
	}
}

func TestMorphTitlerSendsAtMostTheRequestHead(t *testing.T) {
	ts, _, bodies := titleServer(t, http.StatusOK, "긴 요청 정리")
	long := strings.Repeat("가", maxTitleRequestRunes+50)
	if _, err := NewMorphTitler().GenerateTitle(context.Background(), TitleRequest{
		MemberID: "aaron", Request: long, ServiceURL: ts.URL, ServiceToken: "t",
	}); err != nil {
		t.Fatal(err)
	}
	if got := len([]rune((<-bodies)["request"])); got != maxTitleRequestRunes {
		t.Fatalf("sent %d runes, want %d", got, maxTitleRequestRunes)
	}
}

// Answers that talk about the title instead of being one are refused, so the thread keeps its request's words.
func TestMorphTitlerRefusesAnswersThatAreNotATitle(t *testing.T) {
	for _, answer := range []string{
		"레포 분석 요청 (Korean, \"analyze the repo\" request). Title: core task is repo analysis, 2-4 words, formal noun phrase ending in noun, within 15 characters.\n\n\"레포 분석\" is 6 characters. Fine.",
		"레포 분석 (Korean, under 15 chars, noun phrase)",
		"레포 분석 세션 제목이네요. 요청은 \"레포 분석\"이고 한국어로 짧게 씁니다.\n\n레포 분석",
		"세션 제목 생성 규칙상 제목만 드릴 수 있어요. 이 요청은 제목 짓기 작업으로 다루겠습니다.",
		"Webhook Retry Test Fix\nWebhook Retry",
		strings.Repeat("아주 긴 제목 ", 12),
	} {
		ts, _, _ := titleServer(t, http.StatusOK, answer)
		title, err := NewMorphTitler().GenerateTitle(context.Background(), TitleRequest{
			MemberID: "aaron", Request: "레포 분석 해봐", ServiceURL: ts.URL, ServiceToken: "t",
		})
		if err == nil {
			t.Errorf("answer %q became title %q, want an error", answer, title)
		}
	}
}

// Words a request uses itself may appear in its title.
func TestMorphTitlerKeepsTheRequestsOwnWords(t *testing.T) {
	ts, _, _ := titleServer(t, http.StatusOK, "Title Case Rule Fix (v1.2)")
	title, err := NewMorphTitler().GenerateTitle(context.Background(), TitleRequest{
		MemberID: "aaron", Request: "Fix the title case rule in v1.2", ServiceURL: ts.URL, ServiceToken: "t",
	})
	if err != nil || title != "Title Case Rule Fix (v1.2)" {
		t.Fatalf("GenerateTitle = %q, %v; want the answer kept", title, err)
	}
}

func TestMorphTitlerFailsWithoutTheMorphServer(t *testing.T) {
	if _, err := NewMorphTitler().GenerateTitle(context.Background(), TitleRequest{MemberID: "aaron", Request: "x"}); err == nil {
		t.Fatal("GenerateTitle without a Morph server succeeded")
	}
	ts, _, _ := titleServer(t, http.StatusBadGateway, "")
	_, err := NewMorphTitler().GenerateTitle(context.Background(), TitleRequest{
		MemberID: "aaron", Request: "x", ServiceURL: ts.URL, ServiceToken: "t",
	})
	if err == nil || !strings.Contains(err.Error(), "title_model_http_500") || !strings.Contains(err.Error(), "502") {
		t.Fatalf("error %v, want the server's status and reason", err)
	}
}
