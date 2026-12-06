package schedule

import (
	"strings"
	"testing"
	"time"
)

func TestNextFindsTheFirstRunAfterTheGivenTime(t *testing.T) {
	seoul, err := time.LoadLocation("Asia/Seoul")
	if err != nil {
		t.Fatal(err)
	}
	at := func(text string) time.Time {
		parsed, err := time.ParseInLocation("2006-01-02 15:04", text, seoul)
		if err != nil {
			t.Fatal(err)
		}
		return parsed
	}
	cases := []struct {
		name   string
		rule   string
		anchor string
		after  string
		want   string
	}{
		{"daily later today", "FREQ=DAILY;BYHOUR=9;BYMINUTE=0", "2026-11-01 00:00", "2026-11-29 08:00", "2026-11-29 09:00"},
		{"daily at the run time moves to tomorrow", "FREQ=DAILY;BYHOUR=9;BYMINUTE=0", "2026-11-01 00:00", "2026-11-29 09:00", "2026-11-30 09:00"},
		{"weekdays skip the weekend", "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=30", "2026-11-01 00:00", "2026-11-27 10:00", "2026-11-30 09:30"},
		{"the 31st skips a 30-day month", "FREQ=MONTHLY;BYMONTHDAY=31;BYHOUR=18;BYMINUTE=0", "2026-11-01 00:00", "2026-11-29 12:00", "2026-12-31 18:00"},
		{"every two hours counts from the start", "FREQ=HOURLY;INTERVAL=2;BYMINUTE=15", "2026-11-29 10:07", "2026-11-29 10:20", "2026-11-29 12:15"},
		{"every two hours runs in the start hour", "FREQ=HOURLY;INTERVAL=2;BYMINUTE=15", "2026-11-29 10:07", "2026-11-29 10:00", "2026-11-29 10:15"},
		{"every thirty minutes from the start minute", "FREQ=MINUTELY;INTERVAL=30", "2026-11-29 10:07", "2026-11-29 10:20", "2026-11-29 10:37"},
		{"every one minute for /loop 1m", "FREQ=MINUTELY;INTERVAL=1", "2026-11-29 10:07", "2026-11-29 10:07", "2026-11-29 10:08"},
		{"every other day", "FREQ=DAILY;INTERVAL=2;BYHOUR=7", "2026-11-29 00:00", "2026-11-29 08:00", "2026-12-01 07:00"},
		{"every other week on Wednesday", "FREQ=WEEKLY;INTERVAL=2;BYDAY=WE;BYHOUR=10", "2026-11-29 00:00", "2026-11-29 08:00", "2026-12-09 10:00"},
		{"monthly defaults to the 1st at 09:00", "FREQ=MONTHLY", "2026-11-01 00:00", "2026-11-29 08:00", "2026-12-01 09:00"},
		{"minutes only inside the working hours", "FREQ=MINUTELY;INTERVAL=30;BYHOUR=9,10,11,12,13,14,15,16,17", "2026-11-29 09:00", "2026-11-29 17:45", "2026-11-30 09:00"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			rule, err := Parse(tc.rule)
			if err != nil {
				t.Fatalf("Parse(%q): %v", tc.rule, err)
			}
			got, ok := rule.Next(at(tc.after), at(tc.anchor), seoul)
			if !ok {
				t.Fatalf("Next found no run")
			}
			if want := at(tc.want); !got.Equal(want) {
				t.Fatalf("Next = %s, want %s", got.In(seoul).Format("2006-01-02 15:04 Mon"), want.Format("2006-01-02 15:04 Mon"))
			}
		})
	}
}

func TestNextReportsARuleThatNeverRuns(t *testing.T) {
	rule, err := Parse("FREQ=MONTHLY;INTERVAL=12;BYMONTHDAY=30")
	if err != nil {
		t.Fatal(err)
	}
	anchor := time.Date(2026, time.February, 10, 0, 0, 0, 0, time.UTC)
	if got, ok := rule.Next(anchor, anchor, time.UTC); ok {
		t.Fatalf("a yearly rule on February 30 ran at %s", got)
	}
}

func TestParseRejectsWhatMorphDoesNotRun(t *testing.T) {
	for rule, fragment := range map[string]string{
		"":                         "empty",
		"FREQ=SECONDLY":            "not supported",
		"FREQ=MINUTELY;INTERVAL=0": "positive",
		"FREQ=DAILY;BYSETPOS=1":    "BYSETPOS is not supported",
		"BYHOUR=9":                 "FREQ is required",
		"FREQ=DAILY;BYHOUR=24":     "0 to 23",
		"FREQ=DAILY;BYMONTHDAY=3":  "needs FREQ=MONTHLY",
		"FREQ=MONTHLY;BYDAY=MO":    "use BYMONTHDAY",
		"FREQ=WEEKLY;BYDAY=XX":     "not one of",
		"FREQ=DAILY;FREQ=WEEKLY":   "repeats FREQ",
		"FREQ=DAILY;INTERVAL=400":  "at most 365",
		"FREQ=DAILY;INTERVAL=0":    "positive",
		"FREQ=DAILY;BYHOUR":        "KEY=VALUE",
	} {
		_, err := Parse(rule)
		if err == nil || !strings.Contains(err.Error(), fragment) {
			t.Errorf("Parse(%q) error = %v, want it to mention %q", rule, err, fragment)
		}
	}
}

func TestStringWritesTheCanonicalRule(t *testing.T) {
	rule, err := Parse("RRULE:freq=weekly;byday=fr,mo;byminute=0;byhour=9,9")
	if err != nil {
		t.Fatal(err)
	}
	if got, want := rule.String(), "FREQ=WEEKLY;BYDAY=MO,FR;BYHOUR=9;BYMINUTE=0"; got != want {
		t.Fatalf("String() = %q, want %q", got, want)
	}
}
