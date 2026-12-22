package i18n

import (
	"context"
	"net/http"
	"testing"
)

func TestParseAcceptLanguage(t *testing.T) {
	cases := []struct {
		header  string
		want    Lang
		matched bool
	}{
		{"", DefaultLang, false},
		{"en", LangEN, true},
		{"en-US,en;q=0.9", LangEN, true},
		{"ko-KR,ko;q=0.9,en;q=0.5", LangKO, true},
		{"ja-JP,en;q=0.8,ko;q=0.9", LangKO, true},
		{"ja-JP,en;q=0.9,ko;q=0.4", LangEN, true},
		{"fr-FR,de;q=0.8", DefaultLang, false},
		{"en;q=0,ko;q=0.5", LangKO, true},
	}
	for _, tc := range cases {
		got, ok := ParseAcceptLanguage(tc.header, DefaultLang)
		if got != tc.want || ok != tc.matched {
			t.Errorf("ParseAcceptLanguage(%q) = (%q, %v), want (%q, %v)", tc.header, got, ok, tc.want, tc.matched)
		}
	}
}

func TestContextAndSelection(t *testing.T) {
	if got := T(context.Background(), "한국어", "English"); got != "한국어" {
		t.Fatalf("default T() = %q, want 한국어", got)
	}
	enCtx := WithLang(context.Background(), LangEN)
	if got := T(enCtx, "한국어", "English"); got != "English" {
		t.Fatalf("en T() = %q, want English", got)
	}
	if got := Tf(enCtx, "파일 %d개", "%d files", 3); got != "3 files" {
		t.Fatalf("en Tf() = %q, want 3 files", got)
	}
	req, _ := http.NewRequest(http.MethodGet, "/", nil)
	req.Header.Set("Accept-Language", "en-US,en;q=0.9")
	if lang, ok := FromRequest(req, LangKO); !ok || lang != LangEN {
		t.Fatalf("FromRequest = (%q, %v), want (en, true)", lang, ok)
	}
}
