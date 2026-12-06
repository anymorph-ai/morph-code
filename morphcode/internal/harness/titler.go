package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"
	"unicode"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// Title limits. The default style follows the member's Codex rule of session titles within 30 characters, which
// holds for a title in Hangul. Latin letters are about half as wide, so other titles, and titles in the other styles,
// may run to 40.
const (
	maxKoreanTitleRunes = 30
	maxTitleRunes       = 40
)

// maxTitleRequestRunes is how much of a request the title model reads.
const maxTitleRequestRunes = 2000

// TitleRequest is a thread's first request, to be named.
type TitleRequest struct {
	MemberID string
	ThreadID string
	Request  string
	Style    model.TitleStyle
	Format   string
	// ServiceURL is the Morph server's origin and ServiceToken the member's plugin token it takes.
	ServiceURL   string
	ServiceToken string
}

// Titler names a thread from its first request.
type Titler interface {
	GenerateTitle(ctx context.Context, req TitleRequest) (string, error)
}

const titleBasePrompt = `You name a coding agent's work session from the member's first request.
Reply with the title only: one line, no quotes, no label, no markdown, no emoji, no closing punctuation.
Write in the language of the request. Keep code, product names, issue keys and technical terms as written.
Drop filler words, slang and requests to the assistant ("해줘", "please").
Do not answer or carry out the request.`

// titleSummaryRule is the default style, after the member's Codex rule for session titles: "[issue key] core task",
// the core task alone when the request names no issue. Its examples come in the request's script: examples in the
// other language pull the title into that language, and naming the language makes the model talk about it.
const titleSummaryRule = `Name the core task in 2 to 4 words, like a short commit subject.
Keep only the main task: leave out background, causes, symptoms and secondary asks. For several tasks, name what they share.
When the request names an issue key such as ENG-6911, put it first in brackets. Without one, write the phrase alone.
%s`

const titleSummaryKorean = `Write a formal noun phrase that ends in a noun and stays within 15 characters. Never join tasks with 및, 와 or commas.
Examples: "로그인 버그 수정", "웹훅 재시도 추가", "채팅 UI 개선", "[ENG-6911] Mac 삭제 404 수정".
For a greeting or small talk, write "인사".`

const titleSummaryEnglish = `Use Title Case. Never join tasks with "and" or commas.
Examples: "Login Bug Fix", "Webhook Retry", "Chat UI Cleanup", "[ENG-6911] Delete 404 Fix".
For a greeting or small talk, write "Greeting".`

const titleBracketRule = `Write "[tag] summary". Every title has a tag, except small talk.
- tag: the issue key in the request, such as ENG-6911, as written. Without one, the product, service or area the request is about, in one or two words, such as Morph, 결제, Repo.
- summary: a short noun phrase that states the task. Korean summaries are formal noun phrases that end in a noun, at most 18 characters. Other languages use Title Case, at most 5 words.
Examples: "[ENG-6911] 로컬 Mac 삭제 404 수정", "[결제] 웹훅 재시도 추가", "[Auth] Token Refresh Loop Fix".
For a greeting or small talk, write the summary alone: "인사", "Greeting".`

const titleCustomRule = `Follow the member's title format below. Replace each placeholder with matching content from the request and keep
the format's brackets, separators and fixed words. When the request has nothing for a placeholder, drop that
placeholder with its brackets or separator, and never write that something is missing.
Write descriptive parts as short noun phrases: formal Korean noun phrases that end in a noun, or Title Case in other
languages. Keep the title under 40 characters. For a greeting or small talk, write "인사" or "Greeting" alone.
Member's format: %s`

// titleInstructions is the title model's system prompt for a style and a request. A style that makes no title is an
// error.
func titleInstructions(style model.TitleStyle, format, request string) (string, error) {
	switch style {
	case "", model.TitleStyleSummary:
		examples := titleSummaryEnglish
		if hasHangul(request) {
			examples = titleSummaryKorean
		}
		return titleBasePrompt + "\n\n" + fmt.Sprintf(titleSummaryRule, examples), nil
	case model.TitleStyleBracket:
		return titleBasePrompt + "\n\n" + titleBracketRule, nil
	case model.TitleStyleCustom:
		format = strings.Join(strings.Fields(format), " ")
		if format == "" {
			return "", errors.New("title: custom style has no format")
		}
		return titleBasePrompt + "\n\n" + fmt.Sprintf(titleCustomRule, format), nil
	case model.TitleStyleRequest:
		return "", errors.New("title: request style keeps the request's words")
	}
	return "", fmt.Errorf("title: unknown style %q", style)
}

// hasHangul reports whether s has a Hangul letter, a syllable or a lone jamo such as "ㅎㅇ".
func hasHangul(s string) bool {
	for _, r := range s {
		if unicode.Is(unicode.Hangul, r) {
			return true
		}
	}
	return false
}

// titleLimit is the longest a title may run in a style.
func titleLimit(style model.TitleStyle, title string) int {
	if (style == "" || style == model.TitleStyleSummary) && hasHangul(title) {
		return maxKoreanTitleRunes
	}
	return maxTitleRunes
}

// MorphTitler names threads through the Morph server's title route, which asks GPT-6 Luna on Azure Foundry. Every
// provider's threads get their titles the same way, and no member account is spent on them.
type MorphTitler struct {
	Client *http.Client
}

func NewMorphTitler() *MorphTitler {
	return &MorphTitler{Client: &http.Client{Timeout: 15 * time.Second}}
}

func (m *MorphTitler) GenerateTitle(ctx context.Context, req TitleRequest) (string, error) {
	request := strings.TrimSpace(req.Request)
	if request == "" {
		return "", errors.New("title: empty request")
	}
	base := strings.TrimRight(strings.TrimSpace(req.ServiceURL), "/")
	if base == "" || strings.TrimSpace(req.ServiceToken) == "" {
		return "", errors.New("title: no Morph server to name threads")
	}
	instructions, err := titleInstructions(req.Style, req.Format, request)
	if err != nil {
		return "", err
	}
	if runes := []rune(request); len(runes) > maxTitleRequestRunes {
		request = string(runes[:maxTitleRequestRunes])
	}
	payload, err := json.Marshal(map[string]string{"instructions": instructions, "request": request})
	if err != nil {
		return "", fmt.Errorf("title: %w", err)
	}
	member := url.PathEscape(strings.ToLower(strings.TrimSpace(req.MemberID)))
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/v1/title/"+member, bytes.NewReader(payload))
	if err != nil {
		return "", fmt.Errorf("title: %w", err)
	}
	httpReq.Header.Set("Authorization", "Bearer "+strings.TrimSpace(req.ServiceToken))
	httpReq.Header.Set("Content-Type", "application/json")
	client := m.Client
	if client == nil {
		client = http.DefaultClient
	}
	res, err := client.Do(httpReq)
	if err != nil {
		return "", fmt.Errorf("title: morph server: %w", err)
	}
	defer res.Body.Close()
	var out struct {
		Title string `json:"title"`
		Error string `json:"error"`
	}
	_ = json.NewDecoder(io.LimitReader(res.Body, 64<<10)).Decode(&out)
	if res.StatusCode != http.StatusOK {
		return "", fmt.Errorf("title: morph server: HTTP %d %s", res.StatusCode, out.Error)
	}
	if err := checkTitleAnswer(out.Title, request, req.Style); err != nil {
		return "", err
	}
	return CleanTitle(out.Title, req.Style)
}

// titleMetaWords are words of the title rules. An answer that uses one the request does not is talking about the
// rules, not naming the task.
var titleMetaWords = []string{"characters", "chars", "noun phrase", "title case", "title:", "korean", "request"}

// titleSentenceBreak is a sentence end followed by more text: a title is one phrase.
var titleSentenceBreak = regexp.MustCompile(`[.!?。！？]\s+\S`)

// checkTitleAnswer refuses a model's answer that is not a title: several lines, several sentences, words of the
// title rules, or a run far past the style's limit. The thread then keeps its request's opening words.
func checkTitleAnswer(raw, request string, style model.TitleStyle) error {
	lines := 0
	line := ""
	for _, l := range strings.Split(raw, "\n") {
		if strings.TrimSpace(l) != "" {
			lines++
			line = strings.TrimSpace(l)
		}
	}
	switch {
	case lines == 0:
		return errors.New("title: answer has no title")
	case lines > 1:
		return fmt.Errorf("title: answer has %d lines: %q", lines, truncateStr(raw, 120))
	case titleSentenceBreak.MatchString(line):
		return fmt.Errorf("title: answer is sentences: %q", truncateStr(line, 120))
	case len([]rune(line)) > 2*titleLimit(style, line):
		return fmt.Errorf("title: answer runs %d characters: %q", len([]rune(line)), truncateStr(line, 120))
	}
	lowerLine, lowerRequest := strings.ToLower(line), strings.ToLower(request)
	for _, word := range titleMetaWords {
		if strings.Contains(lowerLine, word) && !strings.Contains(lowerRequest, word) {
			return fmt.Errorf("title: answer talks about the title rules: %q", truncateStr(line, 120))
		}
	}
	return nil
}

// titleLabels are the labels a model may put before a title.
var titleLabels = []string{"title:", "title :", "session title:", "제목:", "제목 :", "세션 제목:"}

// titleJoiners join two parts of a title. A title cut short must not end on one.
var titleJoiners = map[string]bool{"및": true, "and": true, "or": true, "&": true, "+": true, "/": true, "·": true, "-": true, "vs": true}

// trimTitleEnd takes closing punctuation off a title.
func trimTitleEnd(line string) string {
	return strings.TrimRightFunc(line, func(r rune) bool {
		return unicode.IsSpace(r) || strings.ContainsRune(".。!！?？,，:;…", r)
	})
}

// CleanTitle takes a model's answer down to a tab title in a style: its first line without quotes, a label, markdown
// or closing punctuation, cut at a word boundary when it runs past the style's limit.
func CleanTitle(raw string, style model.TitleStyle) (string, error) {
	line := ""
	for _, l := range strings.Split(raw, "\n") {
		if strings.TrimSpace(l) != "" {
			line = l
			break
		}
	}
	line = strings.TrimSpace(strings.TrimLeft(strings.TrimSpace(line), "#>-* "))
	lower := strings.ToLower(line)
	for _, label := range titleLabels {
		if strings.HasPrefix(lower, label) {
			line = line[len(label):]
			break
		}
	}
	line = strings.Map(func(r rune) rune {
		switch r {
		case '"', '\'', '`', '*', '“', '”', '‘', '’', '「', '」', '『', '』':
			return -1
		}
		return r
	}, line)
	line = trimTitleEnd(strings.Join(strings.Fields(line), " "))
	if line == "" {
		return "", errors.New("title: answer has no title")
	}
	if maxRunes := titleLimit(style, line); len([]rune(line)) > maxRunes {
		runes := []rune(line)
		cut := string(runes[:maxRunes+1])
		if i := strings.LastIndex(cut, " "); i > 0 {
			line = cut[:i]
		} else {
			line = string(runes[:maxRunes])
		}
		for {
			line = trimTitleEnd(line)
			i := strings.LastIndex(line, " ")
			if i <= 0 || !titleJoiners[strings.ToLower(line[i+1:])] {
				break
			}
			line = line[:i]
		}
		if line == "" {
			return "", errors.New("title: answer has no title")
		}
	}
	return line, nil
}
