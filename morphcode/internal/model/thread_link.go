package model

import (
	"regexp"
	"strings"
)

// threadLinkPrefix starts the deep link of a Morph Code thread, as Copy Thread Link puts it on the clipboard.
const threadLinkPrefix = "morph://code/thread/"

// threadLinkPattern finds a thread's deep link in text: morph://code/thread/<id>, or morph-dev:// from a Debug
// build of the Mac app. The scheme must start a word, so another scheme ending in "morph" does not match.
var threadLinkPattern = regexp.MustCompile(`(?i)(?:^|[^a-z0-9+.-])morph(?:-dev)?://code/thread/([a-z0-9._~-]+)`)

// ThreadLink is the deep link of the thread with id.
func ThreadLink(id string) string {
	return threadLinkPrefix + id
}

// ThreadLinkIDs returns the ids of the threads text links to, each once, in the order they first appear. A full
// stop that ends a sentence after a link is not part of its id.
func ThreadLinkIDs(text string) []string {
	if !strings.Contains(strings.ToLower(text), "://code/thread/") {
		return nil
	}
	var ids []string
	seen := map[string]bool{}
	for _, m := range threadLinkPattern.FindAllStringSubmatch(text, -1) {
		id := strings.TrimRight(m[1], ".")
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		ids = append(ids, id)
	}
	return ids
}

// ThreadIDFromLinkOrID returns the thread id s names: the id of the first thread link in s, or s itself when it is
// one word. It returns "" when s names no thread.
func ThreadIDFromLinkOrID(s string) string {
	if ids := ThreadLinkIDs(s); len(ids) > 0 {
		return ids[0]
	}
	s = strings.TrimSpace(s)
	if s == "" || strings.ContainsAny(s, " \t\r\n/") {
		return ""
	}
	return s
}
