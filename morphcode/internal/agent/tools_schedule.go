package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// ScheduleCreateInput describes a recurring loop or one-shot wakeup timer requested by the agent.
type ScheduleCreateInput struct {
	Title        string
	Prompt       string
	RRule        string
	RunAt        string
	AfterSeconds int
	BindToThread bool
	SnoozeThread bool
	ReviewOnRun  *bool
}

// ScheduleOps connects morphcode's built-in schedule/loop tools directly to the daemon's unified scheduler.
type ScheduleOps interface {
	Create(ctx context.Context, in ScheduleCreateInput) (model.Schedule, error)
	List(ctx context.Context) ([]model.Schedule, error)
	Delete(ctx context.Context, id string) error
}

func registerScheduleTools(r *ToolRegistry) {
	r.Register(ToolDef{
		Name:        "schedule_create",
		Description: "Create a recurring background loop (like /loop or cron) or a one-shot wakeup timer backed by morphcode's persistent daemon scheduler. Runs even when the app window is closed.",
		Mutating:    true,
		Kind:        model.ToolKindExecute,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"prompt":         map[string]any{"type": "string", "description": "Instruction to execute on each scheduled run."},
				"title":          map[string]any{"type": "string", "description": "Optional short label for this loop/schedule."},
				"interval":       map[string]any{"type": "string", "description": "Friendly cadence such as '5m', '15m', '1h', '1d', '10분', or one-shot 'once:5m'. Defaults to '10m' if no rrule/run_at/after_seconds is given."},
				"after_seconds":  map[string]any{"type": "integer", "description": "One-shot timer delay in seconds (e.g. 300 to wake up once in 5 minutes)."},
				"rrule":          map[string]any{"type": "string", "description": "Optional RFC 5545 RRULE (e.g. 'FREQ=MINUTELY;INTERVAL=5', 'FREQ=DAILY;BYHOUR=9;BYMINUTE=0')."},
				"run_at":         map[string]any{"type": "string", "description": "Optional RFC3339 timestamp for a one-shot run."},
				"bind_to_thread": map[string]any{"type": "boolean", "description": "Whether runs post into the current thread (default true) or create a fresh thread per run."},
				"snooze_thread":  map[string]any{"type": "boolean", "description": "When bound to the current thread, snooze (hide) the thread until this schedule runs and wakes it into Review."},
				"review_on_run":  map[string]any{"type": "boolean", "description": "Whether runs of this schedule surface the thread in the Review queue."},
			},
			"required": []string{"prompt"},
		},
	}, execScheduleCreateTool)

	r.Register(ToolDef{
		Name:        "schedule_list",
		Description: "List active recurring loops and scheduled tasks for the current member and thread, including next run timestamps.",
		ReadOnly:    true,
		Kind:        model.ToolKindRead,
		Parameters: map[string]any{
			"type":       "object",
			"properties": map[string]any{},
		},
	}, execScheduleListTool)

	r.Register(ToolDef{
		Name:        "schedule_delete",
		Description: "Delete/stop a scheduled task or recurring loop by ID, or pass id='current_thread' to stop all active loops bound to the current thread.",
		Mutating:    true,
		Kind:        model.ToolKindExecute,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"id": map[string]any{"type": "string", "description": "Schedule ID from schedule_list, or 'current_thread' to stop all loops on this thread."},
			},
			"required": []string{"id"},
		},
	}, execScheduleDeleteTool)
}

func execScheduleCreateTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	if env.ScheduleOps == nil {
		return toolErr("scheduler is not available in this runtime")
	}
	var args struct {
		Prompt       string `json:"prompt"`
		Title        string `json:"title"`
		Interval     string `json:"interval"`
		AfterSeconds int    `json:"after_seconds"`
		RRule        string `json:"rrule"`
		RunAt        string `json:"run_at"`
		BindToThread *bool  `json:"bind_to_thread"`
		SnoozeThread bool   `json:"snooze_thread"`
		ReviewOnRun  *bool  `json:"review_on_run"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	prompt := strings.TrimSpace(args.Prompt)
	if prompt == "" {
		return toolErr("prompt is required")
	}
	bind := true
	if args.BindToThread != nil {
		bind = *args.BindToThread
	}

	in := ScheduleCreateInput{
		Title:        strings.TrimSpace(args.Title),
		Prompt:       prompt,
		RRule:        strings.TrimSpace(args.RRule),
		RunAt:        strings.TrimSpace(args.RunAt),
		AfterSeconds: args.AfterSeconds,
		BindToThread: bind,
		SnoozeThread: args.SnoozeThread,
		ReviewOnRun:  args.ReviewOnRun,
	}

	if in.RRule == "" && in.RunAt == "" && in.AfterSeconds <= 0 {
		interval := strings.TrimSpace(args.Interval)
		if interval == "" {
			interval = "10m"
		}
		rrule, afterSec, err := parseFriendlyScheduleInterval(interval)
		if err != nil {
			return toolErr("%v", err)
		}
		in.RRule = rrule
		in.AfterSeconds = afterSec
	}

	created, err := env.ScheduleOps.Create(ctx, in)
	if err != nil {
		return toolErr("create schedule: %v", err)
	}
	cadence := created.RRule
	if created.OneShot {
		cadence = "one-shot at " + created.RunAt
	}
	return toolOK(fmt.Sprintf("Scheduled %s (%s)\nCadence: %s\nNext run: %s\nBound to thread: %v",
		created.ID, created.Title, cadence, created.NextRunAt, created.ThreadID != ""))
}

func execScheduleListTool(ctx context.Context, env ToolEnv, _ json.RawMessage) ToolOutput {
	if env.ScheduleOps == nil {
		return toolErr("scheduler is not available in this runtime")
	}
	items, err := env.ScheduleOps.List(ctx)
	if err != nil {
		return toolErr("list schedules: %v", err)
	}
	if len(items) == 0 {
		return toolOK("No scheduled tasks or active loops.")
	}
	var b strings.Builder
	for _, sc := range items {
		state := "enabled"
		if !sc.Enabled {
			state = "paused"
		}
		cadence := sc.RRule
		if sc.OneShot {
			cadence = "one-shot (" + sc.RunAt + ")"
		}
		here := ""
		if env.ThreadID != "" && sc.ThreadID == env.ThreadID {
			here = " [this thread]"
		}
		fmt.Fprintf(&b, "- %s [%s]%s %s | cadence=%s | next=%s\n",
			sc.ID, state, here, sc.Title, cadence, sc.NextRunAt)
	}
	return toolOK(b.String())
}

func execScheduleDeleteTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	if env.ScheduleOps == nil {
		return toolErr("scheduler is not available in this runtime")
	}
	var args struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	id := strings.TrimSpace(args.ID)
	if id == "" {
		return toolErr("id is required")
	}
	if strings.EqualFold(id, "current_thread") || strings.EqualFold(id, "this_thread") {
		items, err := env.ScheduleOps.List(ctx)
		if err != nil {
			return toolErr("list schedules: %v", err)
		}
		removed := 0
		for _, sc := range items {
			if sc.ThreadID != "" && sc.ThreadID == env.ThreadID {
				if delErr := env.ScheduleOps.Delete(ctx, sc.ID); delErr == nil {
					removed++
				}
			}
		}
		return toolOK(fmt.Sprintf("Stopped and removed %d loop(s) bound to this thread.", removed))
	}
	if err := env.ScheduleOps.Delete(ctx, id); err != nil {
		return toolErr("delete schedule %s: %v", id, err)
	}
	return toolOK(fmt.Sprintf("Deleted schedule %s.", id))
}

// ParseFriendlyInterval converts '5m', '2h', '1d', '10분', 'once:5m', 'every 15m' into an RRULE or one-shot seconds.
func ParseFriendlyInterval(raw string) (rrule string, afterSeconds int, err error) {
	return parseFriendlyScheduleInterval(raw)
}

// parseFriendlyScheduleInterval converts '5m', '2h', '1d', '10분', 'daily:08:30', 'weekdays:09:00', 'once:5m', or 'every 15m' into an RRULE or one-shot seconds.
func parseFriendlyScheduleInterval(raw string) (rrule string, afterSeconds int, err error) {
	trimmed := strings.TrimSpace(raw)
	if strings.HasPrefix(strings.ToUpper(trimmed), "FREQ=") {
		return strings.ToUpper(trimmed), 0, nil
	}
	s := strings.ToLower(trimmed)
	for _, spec := range []struct {
		prefix string
		base   string
	}{
		{"daily:", "FREQ=DAILY"},
		{"weekdays:", "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR"},
	} {
		if strings.HasPrefix(s, spec.prefix) {
			hm := strings.TrimSpace(strings.TrimPrefix(s, spec.prefix))
			parts := strings.Split(hm, ":")
			if len(parts) != 2 {
				return "", 0, fmt.Errorf("invalid time in interval %q (use HH:MM)", raw)
			}
			h, errH := strconv.Atoi(parts[0])
			m, errM := strconv.Atoi(parts[1])
			if errH != nil || errM != nil || h < 0 || h > 23 || m < 0 || m > 59 {
				return "", 0, fmt.Errorf("invalid time in interval %q (use HH:MM)", raw)
			}
			return fmt.Sprintf("%s;BYHOUR=%d;BYMINUTE=%d", spec.base, h, m), 0, nil
		}
	}

	oneShot := false
	for _, prefix := range []string{"once:", "in ", "after "} {
		if strings.HasPrefix(s, prefix) {
			oneShot = true
			s = strings.TrimSpace(strings.TrimPrefix(s, prefix))
			break
		}
	}
	s = strings.TrimSpace(strings.TrimPrefix(s, "every "))

	// Try Go duration format first for one-shot timers (e.g. "90s", "5m", "1h30m").
	if oneShot {
		if d, dErr := time.ParseDuration(s); dErr == nil && d >= 10*time.Second {
			return "", int(d.Seconds()), nil
		}
	}

	type unitSpec struct {
		suffix  string
		freq    string
		seconds int
		maxVal  int
	}
	units := []unitSpec{
		{"mins", "MINUTELY", 60, 1440},
		{"min", "MINUTELY", 60, 1440},
		{"m", "MINUTELY", 60, 1440},
		{"분", "MINUTELY", 60, 1440},
		{"hrs", "HOURLY", 3600, 168},
		{"hr", "HOURLY", 3600, 168},
		{"h", "HOURLY", 3600, 168},
		{"시간", "HOURLY", 3600, 168},
		{"days", "DAILY", 86400, 365},
		{"day", "DAILY", 86400, 365},
		{"d", "DAILY", 86400, 365},
		{"일", "DAILY", 86400, 365},
	}
	for _, u := range units {
		if strings.HasSuffix(s, u.suffix) {
			numStr := strings.TrimSpace(strings.TrimSuffix(s, u.suffix))
			n, convErr := strconv.Atoi(numStr)
			if convErr != nil || n < 1 || n > u.maxVal {
				return "", 0, fmt.Errorf("invalid interval %q", raw)
			}
			if oneShot {
				return "", n * u.seconds, nil
			}
			if n == 1 && u.freq != "MINUTELY" {
				return "FREQ=" + u.freq, 0, nil
			}
			return fmt.Sprintf("FREQ=%s;INTERVAL=%d", u.freq, n), 0, nil
		}
	}
	return "", 0, fmt.Errorf("unrecognized interval %q (try e.g. '5m', '1h', '1d', or 'once:10m')", raw)
}
