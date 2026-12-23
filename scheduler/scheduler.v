// scheduler.v - pure queue rules for Fluxget's scheduler.
//
// Fluxget owns the OS-level scheduling: threads, timers and actual downloads.
// This module owns only the DECISIONS a caller can apply: which category a row
// belongs to, in what order rows should run, how many may run at once, and
// whether a time window currently admits traffic.
//
// Everything here is pure. There are no sockets, no goroutines and, critically,
// no clock reads. The caller passes the second-of-day explicitly, so the same
// inputs always produce the same answer and `v test` never depends on when it
// happens to run.
module scheduler

const seconds_per_day = 86400

// Category groups downloads and supplies two rules: a base priority (higher
// runs first) and an optional per-category concurrency cap. A cap of 0 means
// "no category cap; the global/window cap applies".
pub struct Category {
pub:
	name           string
	priority       int
	max_concurrent int
}

// Candidate is one waiting row.
//
// `priority` is a bump added to the category's base priority: 0 inherits the
// category, positive jumps the queue, negative defers it. `seq` is the enqueue
// order and breaks priority ties so the order is stable and deterministic.
// `ready` excludes paused/removed rows from admission without deleting them.
pub struct Candidate {
pub:
	gid      string
	category string
	priority int
	seq      int
	ready    bool = true
}

// TimeWindow is a half-open interval of seconds-of-day [start, end). An
// `end` <= `start` means the window wraps past midnight: a night window from
// 22:00 to 06:00 is start=79200, end=21600. `start == end` is an empty window
// that matches nothing.
pub struct TimeWindow {
pub:
	start int
	end   int
}

// WindowRule binds a time window to a concurrency cap. The first matching rule
// wins, so callers list specific windows before broad ones. A cap of 0 is a
// closed gate: nothing is admitted in that window.
pub struct WindowRule {
pub:
	window         TimeWindow
	max_concurrent int
}

// Admission is the decision a caller applies: start these gids, hold the rest.
// Producing this value is the whole job of the module; Fluxget decides how to
// actually run the started rows.
pub struct Admission {
pub:
	start []string
	hold  []string
}

// second_of_day converts an epoch-second value into a second within the day.
// It is pure: the caller supplies the number, so nothing here reads a clock.
// Values before the epoch normalise into the previous day.
pub fn second_of_day(unix_seconds int) int {
	s := unix_seconds % seconds_per_day
	if s < 0 {
		return s + seconds_per_day
	}
	return s
}

// contains reports whether `second` (an epoch or second-of-day value) is inside
// w. Both bounds are inclusive at the start and exclusive at the end, and a
// wrapped window matches either side of midnight.
pub fn contains(w TimeWindow, second int) bool {
	if w.start == w.end {
		return false
	}
	s := second_of_day(second)
	if w.start < w.end {
		return s >= w.start && s < w.end
	}
	return s >= w.start || s < w.end
}

// category_priority returns the base priority of a named category, or 0 for a
// row with no category (or an unknown one).
pub fn category_priority(name string, categories []Category) int {
	for cat in categories {
		if cat.name == name {
			return cat.priority
		}
	}
	return 0
}

// effective_priority is the category's base priority plus the candidate's bump.
pub fn effective_priority(c Candidate, categories []Category) int {
	return category_priority(c.category, categories) + c.priority
}

// find_category looks a category up by name. The caller unwraps the result.
pub fn find_category(name string, categories []Category) ?Category {
	for cat in categories {
		if cat.name == name {
			return cat
		}
	}
	return none
}

fn nonneg(v int) int {
	if v < 0 {
		return 0
	}
	return v
}

fn min_nonneg(a int, b int) int {
	if a < b {
		return a
	}
	return b
}

// cap_for_second returns the concurrency ceiling in force at `second`: the
// matching window rule's cap, clamped by default_cap. No match means
// default_cap. A rule with cap 0 closes the gate for its window.
pub fn cap_for_second(rules []WindowRule, second int, default_cap int) int {
	cap := nonneg(default_cap)
	for rule in rules {
		if contains(rule.window, second) {
			return min_nonneg(cap, nonneg(rule.max_concurrent))
		}
	}
	return cap
}

// category_cap clamps a category's own cap by the global/window cap. A category
// with no cap of its own inherits the global one.
pub fn category_cap(cat Category, global_cap int) int {
	if cat.max_concurrent <= 0 {
		return global_cap
	}
	return min_nonneg(global_cap, cat.max_concurrent)
}

struct Keyed {
	cand Candidate
	prio int
}

// before orders by descending effective priority, then by ascending enqueue
// seq. Including seq in the comparator makes the sort deterministic even when
// the implementation is not stable.
fn before(a &Keyed, b &Keyed) int {
	if a.prio != b.prio {
		return b.prio - a.prio
	}
	return a.cand.seq - b.cand.seq
}

// order_by_priority returns a new slice in run order. It never mutates its
// input: the caller keeps its own queue order for later ticks.
pub fn order_by_priority(candidates []Candidate, categories []Category) []Candidate {
	mut keyed := []Keyed{len: candidates.len}
	for i, c in candidates {
		keyed[i] = Keyed{ cand: c, prio: effective_priority(c, categories) }
	}
	keyed.sort_with_compare(before)
	mut out := []Candidate{len: candidates.len}
	for i, k in keyed {
		out[i] = k.cand
	}
	return out
}

fn limit_for(name string, categories []Category, global_cap int) int {
	for cat in categories {
		if cat.name == name {
			return category_cap(cat, global_cap)
		}
	}
	return global_cap
}

// admit applies all four rules at once for one tick and returns a decision.
// Rows are considered in priority order; a row is started only while both the
// global/window cap and its category cap have room. Not-ready rows are held.
// The caller runs the returned gids; nothing is started here.
pub fn admit(candidates []Candidate, categories []Category, rules []WindowRule, second int, default_cap int) Admission {
	ordered := order_by_priority(candidates, categories)
	cap := cap_for_second(rules, second, default_cap)
	mut per_category := map[string]int{}
	mut start := []string{}
	mut hold := []string{}
	for c in ordered {
		limit := limit_for(c.category, categories, cap)
		used := per_category[c.category]
		if c.ready && start.len < cap && used < limit {
			start << c.gid
			per_category[c.category] = used + 1
		} else {
			hold << c.gid
		}
	}
	return Admission{ start: start, hold: hold }
}
