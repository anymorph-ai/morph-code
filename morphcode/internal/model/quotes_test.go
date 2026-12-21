package model

import (
	"fmt"
	"strings"
	"testing"
	"unicode/utf8"
)

// A request's quotes keep LF line breaks and trimmed text, drop blank passages, and stay within MaxQuotes of
// MaxQuoteRunes characters each, cut on a character boundary with an ellipsis.
func TestSanitizeQuotesTrimsDropsAndCaps(t *testing.T) {
	got := SanitizeQuotes([]QuoteInput{
		{Text: "  \r\n first line\r\nsecond line\r\n\r\n", SourceMessageID: " cmsg-1 ", SourceKind: " answer ", SourceSegmentID: 2, SourceUTF16Start: 10, SourceUTF16Length: 12},
		{Text: " \n\t "},
		{Text: "old mac\rline", SourceBlockID: " blk-note-1 ", SourceSegmentID: -1, SourceUTF16Start: -5, SourceUTF16Length: 0},
	})
	want := []QuoteInput{
		{Text: "first line\nsecond line", SourceMessageID: "cmsg-1", SourceKind: "answer", SourceSegmentID: 2, SourceUTF16Start: 10, SourceUTF16Length: 12},
		{Text: "old mac\nline", SourceBlockID: "blk-note-1"},
	}
	if len(got) != len(want) {
		t.Fatalf("want %d quotes, got %+v", len(want), got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("quote %d: want %+v, got %+v", i, want[i], got[i])
		}
	}
	if SanitizeQuotes([]QuoteInput{{Text: "  "}}) != nil || SanitizeQuotes(nil) != nil {
		t.Fatal("no passage left must be nil, so the request leaves quotes out")
	}

	many := make([]QuoteInput, MaxQuotes+5)
	for i := range many {
		many[i] = QuoteInput{Text: fmt.Sprintf("passage %d", i)}
	}
	if capped := SanitizeQuotes(many); len(capped) != MaxQuotes || capped[MaxQuotes-1].Text != fmt.Sprintf("passage %d", MaxQuotes-1) {
		t.Fatalf("expected the first %d passages, got %d", MaxQuotes, len(capped))
	}

	long := strings.Repeat("가", MaxQuoteRunes+10)
	cut := SanitizeQuotes([]QuoteInput{{Text: long}})
	if len(cut) != 1 || !utf8.ValidString(cut[0].Text) || !strings.HasSuffix(cut[0].Text, "…") ||
		utf8.RuneCountInString(cut[0].Text) != MaxQuoteRunes+1 || cut[0].Text != strings.Repeat("가", MaxQuoteRunes)+"…" {
		t.Fatalf("a long passage must be cut to %d characters and an ellipsis, got %d runes", MaxQuoteRunes, utf8.RuneCountInString(cut[0].Text))
	}
	if again := SanitizeQuotes(cut); len(again) != 1 || again[0] != cut[0] {
		t.Fatal("sanitizing kept quotes again must change nothing")
	}
	exact := strings.Repeat("a", MaxQuoteRunes)
	if kept := SanitizeQuotes([]QuoteInput{{Text: exact}}); kept[0].Text != exact {
		t.Fatal("a passage at the limit stays whole")
	}
}

func TestPromptInputWithOnlyQuotesIsNotEmpty(t *testing.T) {
	if !(PromptInput{Prompt: " "}).Empty() {
		t.Fatal("a blank request is empty")
	}
	if !(PromptInput{Quotes: []QuoteInput{{Text: " \n "}}}).Empty() {
		t.Fatal("a request whose quotes are all blank is empty")
	}
	if (PromptInput{Quotes: []QuoteInput{{Text: " "}, {Text: "the passage"}}}).Empty() {
		t.Fatal("a request with a quoted passage is not empty")
	}
}
