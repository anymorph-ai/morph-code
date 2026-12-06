// Package schedule reads the recurrence rules of Morph Code's scheduled tasks and finds when they run next. It accepts
// the part of RFC 5545 RRULE that the Morph app writes and agents are told to use: FREQ of MINUTELY, HOURLY, DAILY,
// WEEKLY or MONTHLY, with INTERVAL, BYDAY, BYHOUR, BYMINUTE and BYMONTHDAY. Times are wall-clock times in the task's
// time zone, and INTERVAL counts from the task's start, the way RRULE counts from DTSTART.
package schedule

import (
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"
	// Hosts without a zoneinfo database still know the tasks' time zones.
	_ "time/tzdata"
)

// MinMinuteInterval allows 1-minute loops (e.g. `/loop 1m ...`) while preventing sub-minute spam.
const MinMinuteInterval = 1

// MinOneShotAfterSeconds is the shortest relative delay allowed for a one-shot timer.
const MinOneShotAfterSeconds = 10

// ParseOneShot validates a one-shot schedule fire time given either an RFC3339 runAt timestamp or
// afterSeconds >= 10 relative to now, returning the UTC fire time.
func ParseOneShot(runAt string, afterSeconds int, now time.Time) (time.Time, error) {
	trimmed := strings.TrimSpace(runAt)
	if trimmed != "" && afterSeconds > 0 {
		return time.Time{}, errors.New("specify either runAt or afterSeconds, not both")
	}
	if afterSeconds != 0 {
		if afterSeconds < MinOneShotAfterSeconds {
			return time.Time{}, fmt.Errorf("afterSeconds must be at least %d", MinOneShotAfterSeconds)
		}
		return now.UTC().Add(time.Duration(afterSeconds) * time.Second), nil
	}
	if trimmed == "" {
		return time.Time{}, errors.New("runAt or afterSeconds is required for one-shot schedule")
	}
	t, err := time.Parse(time.RFC3339, trimmed)
	if err != nil {
		return time.Time{}, fmt.Errorf("invalid runAt timestamp %q (expected RFC3339): %w", trimmed, err)
	}
	return t.UTC(), nil
}

type Frequency string

const (
	Minutely Frequency = "MINUTELY"
	Hourly   Frequency = "HOURLY"
	Daily    Frequency = "DAILY"
	Weekly   Frequency = "WEEKLY"
	Monthly  Frequency = "MONTHLY"
)

// maxInterval caps INTERVAL per frequency at about a year, so a rule always runs within the search window of Next.
var maxInterval = map[Frequency]int{Minutely: 1440, Hourly: 168, Daily: 365, Weekly: 52, Monthly: 12}

// Rule is a parsed recurrence rule. Empty lists mean the default: 09:00 for daily, weekly and monthly rules, minute
// 0 for hourly ones, Monday for weekly ones and the 1st for monthly ones.
type Rule struct {
	Freq      Frequency
	Interval  int
	Weekdays  []time.Weekday
	Hours     []int
	Minutes   []int
	MonthDays []int
}

type weekdayCode struct {
	code string
	day  time.Weekday
}

var weekdayCodes = []weekdayCode{
	{"MO", time.Monday}, {"TU", time.Tuesday}, {"WE", time.Wednesday}, {"TH", time.Thursday},
	{"FR", time.Friday}, {"SA", time.Saturday}, {"SU", time.Sunday},
}

// Parse reads a rule such as "FREQ=WEEKLY;BYDAY=MO,WE;BYHOUR=9;BYMINUTE=30". A leading "RRULE:" is allowed.
func Parse(text string) (Rule, error) {
	body := strings.TrimPrefix(strings.TrimSpace(text), "RRULE:")
	if body == "" {
		return Rule{}, errors.New("rrule is empty")
	}
	rule := Rule{Interval: 1}
	seen := map[string]bool{}
	for _, part := range strings.Split(body, ";") {
		key, value, ok := strings.Cut(part, "=")
		key = strings.ToUpper(strings.TrimSpace(key))
		value = strings.ToUpper(strings.TrimSpace(value))
		if !ok || key == "" || value == "" {
			return Rule{}, fmt.Errorf("rrule part %q needs KEY=VALUE", part)
		}
		if seen[key] {
			return Rule{}, fmt.Errorf("rrule repeats %s", key)
		}
		seen[key] = true
		var err error
		switch key {
		case "FREQ":
			rule.Freq = Frequency(value)
			if _, known := maxInterval[rule.Freq]; !known {
				return Rule{}, fmt.Errorf("FREQ=%s is not supported; use MINUTELY, HOURLY, DAILY, WEEKLY or MONTHLY", value)
			}
		case "INTERVAL":
			rule.Interval, err = strconv.Atoi(value)
			if err != nil || rule.Interval < 1 {
				return Rule{}, fmt.Errorf("INTERVAL=%s must be a positive number", value)
			}
		case "BYDAY":
			rule.Weekdays, err = parseWeekdays(value)
		case "BYHOUR":
			rule.Hours, err = parseNumbers("BYHOUR", value, 0, 23)
		case "BYMINUTE":
			rule.Minutes, err = parseNumbers("BYMINUTE", value, 0, 59)
		case "BYMONTHDAY":
			rule.MonthDays, err = parseNumbers("BYMONTHDAY", value, 1, 31)
		default:
			return Rule{}, fmt.Errorf("%s is not supported; use FREQ, INTERVAL, BYDAY, BYHOUR, BYMINUTE and BYMONTHDAY", key)
		}
		if err != nil {
			return Rule{}, err
		}
	}
	if rule.Freq == "" {
		return Rule{}, errors.New("FREQ is required")
	}
	if limit := maxInterval[rule.Freq]; rule.Interval > limit {
		return Rule{}, fmt.Errorf("INTERVAL for FREQ=%s is at most %d", rule.Freq, limit)
	}
	if rule.Freq == Minutely && rule.Interval < MinMinuteInterval {
		return Rule{}, fmt.Errorf("FREQ=MINUTELY needs INTERVAL of at least %d", MinMinuteInterval)
	}
	if len(rule.MonthDays) > 0 && rule.Freq != Monthly {
		return Rule{}, errors.New("BYMONTHDAY needs FREQ=MONTHLY")
	}
	if len(rule.Weekdays) > 0 && rule.Freq == Monthly {
		return Rule{}, errors.New("BYDAY with FREQ=MONTHLY is not supported; use BYMONTHDAY")
	}
	return rule, nil
}

func parseWeekdays(value string) ([]time.Weekday, error) {
	var days []time.Weekday
	for _, code := range strings.Split(value, ",") {
		index := slices.IndexFunc(weekdayCodes, func(w weekdayCode) bool { return w.code == strings.TrimSpace(code) })
		if index < 0 {
			return nil, fmt.Errorf("BYDAY=%s: %q is not one of MO, TU, WE, TH, FR, SA, SU", value, code)
		}
		if !slices.Contains(days, weekdayCodes[index].day) {
			days = append(days, weekdayCodes[index].day)
		}
	}
	return days, nil
}

func parseNumbers(key, value string, lowest, highest int) ([]int, error) {
	var numbers []int
	for _, item := range strings.Split(value, ",") {
		n, err := strconv.Atoi(strings.TrimSpace(item))
		if err != nil || n < lowest || n > highest {
			return nil, fmt.Errorf("%s=%s: each value must be %d to %d", key, value, lowest, highest)
		}
		if !slices.Contains(numbers, n) {
			numbers = append(numbers, n)
		}
	}
	slices.Sort(numbers)
	return numbers, nil
}

// String writes the rule in a canonical form, without INTERVAL=1.
func (r Rule) String() string {
	parts := []string{"FREQ=" + string(r.Freq)}
	if r.Interval > 1 {
		parts = append(parts, "INTERVAL="+strconv.Itoa(r.Interval))
	}
	if len(r.Weekdays) > 0 {
		var codes []string
		for _, w := range weekdayCodes {
			if slices.Contains(r.Weekdays, w.day) {
				codes = append(codes, w.code)
			}
		}
		parts = append(parts, "BYDAY="+strings.Join(codes, ","))
	}
	for _, list := range []struct {
		key     string
		numbers []int
	}{{"BYMONTHDAY", r.MonthDays}, {"BYHOUR", r.Hours}, {"BYMINUTE", r.Minutes}} {
		if len(list.numbers) == 0 {
			continue
		}
		texts := make([]string, len(list.numbers))
		for i, n := range list.numbers {
			texts[i] = strconv.Itoa(n)
		}
		parts = append(parts, list.key+"="+strings.Join(texts, ","))
	}
	return strings.Join(parts, ";")
}

// searchDays bounds how far Next looks ahead: a year of the longest interval plus a leap day cycle.
const searchDays = 1500

// Next is the first run strictly after `after`, counting intervals from `anchor`, in loc. It reports false when the
// rule never runs within about four years, such as the 31st in a rule that only reaches 30-day months.
func (r Rule) Next(after, anchor time.Time, loc *time.Location) (time.Time, bool) {
	if loc == nil {
		loc = time.UTC
	}
	after = after.In(loc)
	anchor = anchor.In(loc)
	switch r.Freq {
	case Minutely, Hourly:
		return r.nextWithinDay(after, anchor, loc)
	default:
		return r.nextByDay(after, anchor, loc)
	}
}

// nextWithinDay walks minute by minute for minute and hour rules, which repeat within a day.
func (r Rule) nextWithinDay(after, anchor time.Time, loc *time.Location) (time.Time, bool) {
	minutes := r.Minutes
	if len(minutes) == 0 && r.Freq == Hourly {
		minutes = []int{0}
	}
	anchorMinute := wallMinute(anchor)
	start := time.Date(after.Year(), after.Month(), after.Day(), after.Hour(), after.Minute(), 0, 0, loc).Add(time.Minute)
	for step := 0; step < 60*24*45; step++ {
		t := start.Add(time.Duration(step) * time.Minute)
		if len(r.Weekdays) > 0 && !slices.Contains(r.Weekdays, t.Weekday()) {
			continue
		}
		if len(r.Hours) > 0 && !slices.Contains(r.Hours, t.Hour()) {
			continue
		}
		if len(minutes) > 0 && !slices.Contains(minutes, t.Minute()) {
			continue
		}
		var elapsed int
		if r.Freq == Minutely {
			elapsed = wallMinute(t) - anchorMinute
		} else {
			elapsed = wallMinute(t)/60 - anchorMinute/60
		}
		if mod(elapsed, r.Interval) == 0 {
			return t, true
		}
	}
	return time.Time{}, false
}

// nextByDay walks day by day for daily, weekly and monthly rules and tries the rule's times on each matching day.
func (r Rule) nextByDay(after, anchor time.Time, loc *time.Location) (time.Time, bool) {
	hours, minutes := r.Hours, r.Minutes
	if len(hours) == 0 {
		hours = []int{9}
	}
	if len(minutes) == 0 {
		minutes = []int{0}
	}
	weekdays := r.Weekdays
	if len(weekdays) == 0 && r.Freq == Weekly {
		weekdays = []time.Weekday{time.Monday}
	}
	monthDays := r.MonthDays
	if len(monthDays) == 0 && r.Freq == Monthly {
		monthDays = []int{1}
	}
	anchorDay := dayIndex(anchor)
	anchorMonth := anchor.Year()*12 + int(anchor.Month()) - 1
	for offset := 0; offset < searchDays; offset++ {
		day := time.Date(after.Year(), after.Month(), after.Day()+offset, 12, 0, 0, 0, loc)
		if len(weekdays) > 0 && !slices.Contains(weekdays, day.Weekday()) {
			continue
		}
		if len(monthDays) > 0 && !slices.Contains(monthDays, day.Day()) {
			continue
		}
		var elapsed int
		switch r.Freq {
		case Daily:
			elapsed = dayIndex(day) - anchorDay
		case Weekly:
			elapsed = weekIndex(dayIndex(day)) - weekIndex(anchorDay)
		default:
			elapsed = day.Year()*12 + int(day.Month()) - 1 - anchorMonth
		}
		if mod(elapsed, r.Interval) != 0 {
			continue
		}
		for _, hour := range hours {
			for _, minute := range minutes {
				t := time.Date(day.Year(), day.Month(), day.Day(), hour, minute, 0, 0, loc)
				if t.After(after) {
					return t, true
				}
			}
		}
	}
	return time.Time{}, false
}

// dayIndex counts calendar days from 1970-01-01 by the wall-clock date, so time zone offsets and daylight saving do
// not shift it.
func dayIndex(t time.Time) int {
	return int(time.Date(t.Year(), t.Month(), t.Day(), 0, 0, 0, 0, time.UTC).Unix() / 86400)
}

// weekIndex counts weeks that start on Monday. Day 0, 1970-01-01, was a Thursday.
func weekIndex(day int) int {
	return floorDiv(day+3, 7)
}

func wallMinute(t time.Time) int {
	return dayIndex(t)*1440 + t.Hour()*60 + t.Minute()
}

func mod(a, n int) int {
	return ((a % n) + n) % n
}

func floorDiv(a, n int) int {
	q := a / n
	if (a%n != 0) && ((a < 0) != (n < 0)) {
		q--
	}
	return q
}
