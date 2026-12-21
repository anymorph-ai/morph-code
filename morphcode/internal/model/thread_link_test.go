package model

import (
	"slices"
	"testing"
)

// A request names another thread by the link Copy Thread Link puts on the clipboard.
func TestThreadLinkIDs(t *testing.T) {
	cases := []struct {
		name string
		text string
		want []string
	}{
		{"none", "fix the bug in morph://code/new and https://example.com/code/thread/cth-1", nil},
		{"one", "morph://code/thread/cth-1797062789404866000-76 지금 이거 처리 하고 있긴 한데", []string{"cth-1797062789404866000-76"}},
		{"dev scheme and case", "see MORPH-DEV://Code/Thread/cth-9", []string{"cth-9"}},
		{"sentence punctuation stays out", "(morph://code/thread/cth-1), then morph://code/thread/cth-2.", []string{"cth-1", "cth-2"}},
		{"repeats collapse in order", "morph://code/thread/b morph://code/thread/a morph://code/thread/b", []string{"b", "a"}},
		{"query and fragment stay out", "morph://code/thread/cth-3?x=1#top", []string{"cth-3"}},
		{"markdown link", "[that run](morph://code/thread/cth-4)", []string{"cth-4"}},
		{"other scheme with the same tail", "notmorph://code/thread/cth-5 xmorph://code/thread/cth-6", nil},
		{"empty id", "morph://code/thread/ and morph://code/thread/.", nil},
	}
	for _, tc := range cases {
		if got := ThreadLinkIDs(tc.text); !slices.Equal(got, tc.want) {
			t.Errorf("%s: ThreadLinkIDs(%q) = %v, want %v", tc.name, tc.text, got, tc.want)
		}
	}
}

// A tool takes a thread by its id or by its link.
func TestThreadIDFromLinkOrID(t *testing.T) {
	cases := map[string]string{
		"cth-1":                                "cth-1",
		"  cth-1\n":                            "cth-1",
		"morph://code/thread/cth-2":            "cth-2",
		" <morph-dev://code/thread/cth-3> ":    "cth-3",
		"open morph://code/thread/cth-4 first": "cth-4",
		"":                                     "",
		"morph://code/thread/":                 "",
		"two words":                            "",
	}
	for in, want := range cases {
		if got := ThreadIDFromLinkOrID(in); got != want {
			t.Errorf("ThreadIDFromLinkOrID(%q) = %q, want %q", in, got, want)
		}
	}
	if got := ThreadLink("cth-1"); got != "morph://code/thread/cth-1" {
		t.Errorf("ThreadLink = %q", got)
	}
}
