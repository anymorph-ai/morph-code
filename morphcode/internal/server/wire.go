package server

import (
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// wireThread strips server-internal dead wire fields from a Thread before HTTP/SSE serialization
// while keeping all client-decoded metadata (MemoryTokens, LinkedPRs, LinkedIssues, Usage, etc.)
// and the underlying SQLite/store record untouched.
func wireThread(th model.Thread) model.Thread {
	th.MemorySnapshot = ""
	th.PRGuide = nil
	th.PausedTurn = nil
	th.PendingTitleRefine = false
	th.ProviderSessions = nil
	th.ProviderSessionAccountID = ""
	return th
}

func wireThreads(threads []model.Thread) []model.Thread {
	out := make([]model.Thread, len(threads))
	for i, th := range threads {
		out[i] = wireThread(th)
	}
	return out
}

func wireThreadPtr(th *model.Thread) *model.Thread {
	if th == nil {
		return nil
	}
	cp := wireThread(*th)
	return &cp
}

// wireMessage strips server-internal Compaction.Summary prose before HTTP/SSE serialization
// while preserving Trigger, Native, PreTokens, PostTokens, and never mutating cached store records.
func wireMessage(m model.Message) model.Message {
	if m.Compaction != nil && m.Compaction.Summary != "" {
		cp := *m.Compaction
		cp.Summary = ""
		m.Compaction = &cp
	}
	if len(m.Blocks) > 0 {
		copied := false
		for i := range m.Blocks {
			if m.Blocks[i].Compaction != nil && m.Blocks[i].Compaction.Summary != "" {
				if !copied {
					m.Blocks = append([]model.TurnBlock(nil), m.Blocks...)
					copied = true
				}
				cp := *m.Blocks[i].Compaction
				cp.Summary = ""
				m.Blocks[i].Compaction = &cp
			}
		}
	}
	return m
}

func wireMessages(msgs []model.Message) []model.Message {
	out := make([]model.Message, len(msgs))
	for i, m := range msgs {
		out[i] = wireMessage(m)
	}
	return out
}

func wireMessagePtr(m *model.Message) *model.Message {
	if m == nil {
		return nil
	}
	cp := wireMessage(*m)
	return &cp
}

func wireStreamEvent(ev model.StreamEvent) model.StreamEvent {
	if ev.Thread != nil {
		ev.Thread = wireThreadPtr(ev.Thread)
	}
	if ev.Message != nil {
		ev.Message = wireMessagePtr(ev.Message)
	}
	if ev.UserMessage != nil {
		ev.UserMessage = wireMessagePtr(ev.UserMessage)
	}
	return ev
}

const sseCoalesceWindow = 35 * time.Millisecond

// sseCoalescer batches high-frequency streaming events per SSE subscriber over a short window
// (35ms): consecutive delta/thinking chunks for the same Block.ID concatenate via strings.Builder,
// and running terminal/tool_call progress updates for the same Block.ID coalesce latest-wins.
// Structural and control events (tool/terminal start & end, approvals, questions, done, error,
// snapshot, ready, model_switch, token_usage, message_updated, etc.) flush immediately.
type sseCoalescer struct {
	window            time.Duration
	hasPending        bool
	pending           model.StreamEvent
	pendingDeltaBuf   strings.Builder
	seenRunningBlocks map[string]struct{}
	seenSubagentLinks map[string]struct{}
}

func newSSECoalescer(window time.Duration) *sseCoalescer {
	if window <= 0 {
		window = sseCoalesceWindow
	}
	return &sseCoalescer{
		window:            window,
		seenRunningBlocks: make(map[string]struct{}),
		seenSubagentLinks: make(map[string]struct{}),
	}
}

func streamBlockID(b *model.TurnBlock) string {
	if b == nil {
		return ""
	}
	return b.ID
}

// SeedFromSnapshot records already-running tool/terminal blocks from an initial mid-turn snapshot
// so subsequent running progress updates coalesce immediately without duplicating a start frame.
func (c *sseCoalescer) SeedFromSnapshot(snap *model.StreamEvent) {
	if snap == nil || snap.Message == nil {
		return
	}
	for _, b := range snap.Message.Blocks {
		if b.ID == "" {
			continue
		}
		if (b.Kind == model.BlockTerminal || b.Kind == model.BlockToolCall) && b.Status == "running" {
			c.seenRunningBlocks[b.ID] = struct{}{}
			if b.SubagentThreadID != "" {
				c.seenSubagentLinks[b.ID] = struct{}{}
			}
		}
	}
}

func (c *sseCoalescer) clearPending() {
	c.pending = model.StreamEvent{}
	c.pendingDeltaBuf.Reset()
	c.hasPending = false
}

func (c *sseCoalescer) takePending() model.StreamEvent {
	ev := c.pending
	if ev.Type == "delta" || ev.Type == "thinking" {
		ev.Delta = c.pendingDeltaBuf.String()
		c.pendingDeltaBuf.Reset()
	}
	c.pending = model.StreamEvent{}
	c.hasPending = false
	return ev
}

// Flush returns and clears any buffered event.
func (c *sseCoalescer) Flush() (model.StreamEvent, bool) {
	if !c.hasPending {
		return model.StreamEvent{}, false
	}
	return c.takePending(), true
}

// Push feeds one event into the coalescer and returns any events that must be emitted immediately,
// along with whether a buffered event remains pending for the flush timer.
func (c *sseCoalescer) Push(ev model.StreamEvent) (emitNow []model.StreamEvent, hasPending bool) {
	switch ev.Type {
	case "delta", "thinking":
		blockID := streamBlockID(ev.Block)
		if c.hasPending && c.pending.Type == ev.Type && streamBlockID(c.pending.Block) == blockID {
			c.pendingDeltaBuf.WriteString(ev.Delta)
			if ev.Timestamp != "" {
				c.pending.Timestamp = ev.Timestamp
			}
			if c.pending.TurnID == "" && ev.TurnID != "" {
				c.pending.TurnID = ev.TurnID
			}
			return nil, true
		}
		if c.hasPending {
			emitNow = append(emitNow, c.takePending())
		}
		c.pending = ev
		c.pending.Delta = ""
		c.pendingDeltaBuf.Reset()
		c.pendingDeltaBuf.WriteString(ev.Delta)
		c.hasPending = true
		return emitNow, true

	case "terminal", "tool_call":
		if ev.Block != nil && ev.Block.ID != "" {
			id := ev.Block.ID
			if ev.Block.Status == "running" {
				_, alreadyRunning := c.seenRunningBlocks[id]
				newSubagentLink := false
				if ev.Block.SubagentThreadID != "" {
					if _, linked := c.seenSubagentLinks[id]; !linked {
						newSubagentLink = true
						c.seenSubagentLinks[id] = struct{}{}
					}
				}
				if !alreadyRunning || newSubagentLink {
					c.seenRunningBlocks[id] = struct{}{}
					if c.hasPending {
						if c.pending.Type == ev.Type && c.pending.Block != nil && c.pending.Block.ID == id && c.pending.Block.Status == "running" {
							c.clearPending()
						} else {
							emitNow = append(emitNow, c.takePending())
						}
					}
					emitNow = append(emitNow, ev)
					return emitNow, false
				}
				// Coalesce repeated running progress updates latest-wins.
				if c.hasPending && c.pending.Type == ev.Type && c.pending.Block != nil && c.pending.Block.ID == id && c.pending.Block.Status == "running" {
					c.pending = ev
					return nil, true
				}
				if c.hasPending {
					emitNow = append(emitNow, c.takePending())
				}
				c.pending = ev
				c.hasPending = true
				return emitNow, true
			}
			// End of a running terminal/tool_call block: supersede any stale buffered progress for the same block and flush immediately.
			delete(c.seenRunningBlocks, id)
			delete(c.seenSubagentLinks, id)
			if c.hasPending {
				if c.pending.Type == ev.Type && c.pending.Block != nil && c.pending.Block.ID == id && c.pending.Block.Status == "running" {
					c.clearPending()
				} else {
					emitNow = append(emitNow, c.takePending())
				}
			}
			emitNow = append(emitNow, ev)
			return emitNow, false
		}
	}

	if ev.Type == "done" || ev.Type == "error" {
		clear(c.seenRunningBlocks)
		clear(c.seenSubagentLinks)
	}
	if c.hasPending {
		emitNow = append(emitNow, c.takePending())
	}
	emitNow = append(emitNow, ev)
	return emitNow, false
}
