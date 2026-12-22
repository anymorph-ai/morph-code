package i18n

import (
	"context"
	"fmt"
	"net/http"
	"strconv"
	"strings"
)

// Lang is a supported UI/daemon language code.
type Lang string

const (
	LangKO Lang = "ko"
	LangEN Lang = "en"
)

// DefaultLang is used when a caller does not send an Accept-Language header
// and no language has been recorded for the member yet.
const DefaultLang Lang = LangKO

type contextKey struct{}

// WithLang attaches a resolved language to ctx.
func WithLang(ctx context.Context, lang Lang) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	return context.WithValue(ctx, contextKey{}, Normalize(string(lang)))
}

// FromContext returns the language stored in ctx, falling back to DefaultLang.
func FromContext(ctx context.Context) Lang {
	if ctx == nil {
		return DefaultLang
	}
	if lang, ok := ctx.Value(contextKey{}).(Lang); ok && (lang == LangKO || lang == LangEN) {
		return lang
	}
	return DefaultLang
}

// Normalize maps a language tag or code to a supported Lang.
func Normalize(raw string) Lang {
	s := strings.ToLower(strings.TrimSpace(raw))
	if s == "" {
		return DefaultLang
	}
	if s == "en" || strings.HasPrefix(s, "en-") || strings.HasPrefix(s, "en_") {
		return LangEN
	}
	if s == "ko" || strings.HasPrefix(s, "ko-") || strings.HasPrefix(s, "ko_") {
		return LangKO
	}
	return DefaultLang
}

// ParseAcceptLanguage parses an RFC 9110 Accept-Language header and returns the
// highest-priority supported language, or (fallback, false) if none matched.
func ParseAcceptLanguage(header string, fallback Lang) (Lang, bool) {
	header = strings.TrimSpace(header)
	if header == "" {
		return fallback, false
	}
	bestLang := fallback
	bestQ := -1.0
	matched := false

	for _, part := range strings.Split(header, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		tag := part
		q := 1.0
		if semi := strings.IndexByte(part, ';'); semi >= 0 {
			tag = strings.TrimSpace(part[:semi])
			for _, param := range strings.Split(part[semi+1:], ";") {
				param = strings.TrimSpace(param)
				if strings.HasPrefix(strings.ToLower(param), "q=") {
					if parsed, err := strconv.ParseFloat(strings.TrimSpace(param[2:]), 64); err == nil {
						q = parsed
					}
				}
			}
		}
		if q <= 0 {
			continue
		}
		lower := strings.ToLower(tag)
		var candidate Lang
		switch {
		case lower == "ko" || strings.HasPrefix(lower, "ko-"):
			candidate = LangKO
		case lower == "en" || strings.HasPrefix(lower, "en-"):
			candidate = LangEN
		default:
			continue
		}
		if q > bestQ {
			bestQ = q
			bestLang = candidate
			matched = true
		}
	}
	return bestLang, matched
}

// FromRequest resolves the language from an HTTP request's Accept-Language header.
func FromRequest(r *http.Request, fallback Lang) (Lang, bool) {
	if r == nil {
		return fallback, false
	}
	return ParseAcceptLanguage(r.Header.Get("Accept-Language"), fallback)
}

// Pick returns en when lang == LangEN, otherwise ko.
func Pick(lang Lang, ko, en string) string {
	if lang == LangEN {
		return en
	}
	return ko
}

// Pickf formats enFmt when lang == LangEN, otherwise koFmt.
func Pickf(lang Lang, koFmt, enFmt string, args ...any) string {
	return fmt.Sprintf(Pick(lang, koFmt, enFmt), args...)
}

// T selects ko or en according to the language in ctx.
func T(ctx context.Context, ko, en string) string {
	return Pick(FromContext(ctx), ko, en)
}

// Tf formats koFmt or enFmt according to the language in ctx.
func Tf(ctx context.Context, koFmt, enFmt string, args ...any) string {
	return Pickf(FromContext(ctx), koFmt, enFmt, args...)
}
