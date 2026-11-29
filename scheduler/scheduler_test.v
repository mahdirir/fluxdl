module scheduler

// Every value below is supplied explicitly. No test reads a clock, opens a
// socket or starts a goroutine: pure rules mean a repeatable offline suite.

fn cats() []Category {
	return [
		Category{ name: 'bulk', priority: 0, max_concurrent: 2 }
		Category{ name: 'video', priority: 10, max_concurrent: 1 }
		Category{ name: 'music', priority: 5 },
	]
}

fn c(gid string, category string, bump int, seq int) Candidate {
	return Candidate{ gid: gid, category: category, priority: bump, seq: seq, ready: true }
}

fn test_second_of_day_normalises_without_reading_a_clock() {
	assert second_of_day(0) == 0, 'midnight'
	assert second_of_day(86399) == 86399, 'last second of the day'
	assert second_of_day(86400) == 0, 'next midnight'
	assert second_of_day(90061) == 3661, 'one day plus 01:00:01'
	assert second_of_day(-1) == 86399, 'a second before the epoch is the previous day'
	assert second_of_day(-86401) == 86399, 'negative wraps the same way'
}

fn test_time_window_is_half_open_and_wraps_at_midnight() {
	day := TimeWindow{ start: 21600, end: 79200 } // 06:00-22:00
	assert contains(day, 21600), 'start is inclusive'
	assert contains(day, 79199), 'end is exclusive'
	assert !contains(day, 79200), 'the end second is out'
	assert !contains(day, 21599), 'before the start is out'

	night := TimeWindow{ start: 79200, end: 21600 } // 22:00-06:00
	assert contains(night, 79200), 'wrapped start'
	assert contains(night, 86399), 'after midnight on the first day'
	assert contains(night, 0), 'just after midnight'
	assert contains(night, 21599), 'wrapped end is exclusive'
	assert !contains(night, 21600), 'the wrapped end second is out'
	assert !contains(night, 79199), 'just before the wrapped start is out'

	empty := TimeWindow{ start: 3600, end: 3600 }
	assert !contains(empty, 3600), 'an empty window matches nothing'
	assert !contains(empty, 0), 'not even the day boundary'
}

fn test_cap_for_second_picks_the_first_matching_rule() {
	rules := [
		WindowRule{ window: TimeWindow{ start: 79200, end: 21600 }, max_concurrent: 0 }
		WindowRule{ window: TimeWindow{ start: 21600, end: 79200 }, max_concurrent: 8 }
		WindowRule{ window: TimeWindow{ start: 0, end: 86399 }, max_concurrent: 4 },
	]
	assert cap_for_second(rules, 80000, 5) == 0, 'a night gate closed with cap 0'
	assert cap_for_second(rules, 100, 5) == 0, 'wrap matches after midnight'
	assert cap_for_second(rules, 30000, 5) == 5, 'the broad rule is clamped by the default'
	assert cap_for_second(rules, 30000, 2) == 2, 'a lower default wins over the rule'
	assert cap_for_second([], 30000, 3) == 3, 'no rules means the default cap'
	assert cap_for_second(rules, 30000, -7) == 0, 'a negative default is clamped'
}

fn test_priority_combines_category_and_bump() {
	list := cats()
	assert category_priority('video', list) == 10, 'named category'
	assert category_priority('unknown', list) == 0, 'unknown category has no base'
	assert effective_priority(c('a', 'video', 0, 0), list) == 10, 'zero bump inherits'
	assert effective_priority(c('a', 'video', 3, 0), list) == 13, 'a bump is added'
	assert effective_priority(c('a', 'video', -4, 0), list) == 6, 'a negative bump defers'
	assert effective_priority(c('a', 'unknown', 2, 0), list) == 2, 'unknown category keeps the bump'

	found := find_category('music', list) or { panic('music must be found') }
	assert found.name == 'music', found.name
	assert find_category('absent', list) == none, 'an absent category is none'
}

fn test_order_by_priority_is_descending_stable_and_pure() {
	list := cats()
	input := [
		c('first', 'bulk', 0, 0)
		c('vip', 'video', 0, 1)
		c('second', 'bulk', 0, 2)
		c('boosted', 'bulk', 5, 3)
		c('late', 'music', -9, 4),
	]
	ordered := order_by_priority(input, list)
	assert ordered.len == input.len, 'no rows lost'
	assert ordered[0].gid == 'vip', 'the video base of 10 outranks a bump of 5: ${ordered}'
	assert ordered[1].gid == 'boosted', 'bulk 0 plus a bump of 5 is next: ${ordered}'
	assert ordered[2].gid == 'first', 'equal priorities keep enqueue order: ${ordered}'
	assert ordered[3].gid == 'second', 'fifo tie-break: ${ordered}'
	assert ordered[4].gid == 'late', 'negative bump goes last: ${ordered}'
	// Purity: the original slice was not reordered.
	assert input[0].gid == 'first' && input[1].gid == 'vip' && input[2].gid == 'second', 'input mutated'
}

fn test_admit_respects_global_and_category_caps() {
	list := cats()
	inputs := [
		c('v1', 'video', 0, 0)
		c('v2', 'video', 0, 1)
		c('b1', 'bulk', 0, 2)
		c('b2', 'bulk', 0, 3)
		c('b3', 'bulk', 0, 4),
	]
	decision := admit(inputs, list, [], 0, 4)
	assert decision.start.len == 3, 'video 1 + bulk 2 fit under a global cap of 4: ${decision.start}'
	assert decision.start[0] == 'v1', 'the higher-priority category goes first: ${decision.start}'
	assert decision.hold.len == 2, 'the rest wait: ${decision.hold}'
	assert 'v2' in decision.hold, 'the video cap of 1 holds the second video'
	assert 'b3' in decision.hold, 'the third bulk row waits for a slot'
}

fn test_admit_holds_not_ready_rows_without_losing_them() {
	list := cats()
	inputs := [
		Candidate{ gid: 'paused', category: 'bulk', priority: 9, seq: 0, ready: false }
		c('live', 'bulk', 0, 1),
	]
	decision := admit(inputs, list, [], 0, 5)
	assert decision.start == ['live'], 'the paused row is skipped: ${decision.start}'
	assert decision.hold == ['paused'], 'the paused row is held, not dropped: ${decision.hold}'
}

fn test_admit_time_window_gate_closes_and_reopens() {
	list := cats()
	inputs := [c('a', 'bulk', 0, 0), c('b', 'music', 0, 1)]
	rules := [
		WindowRule{ window: TimeWindow{ start: 79200, end: 21600 }, max_concurrent: 0 }
		WindowRule{ window: TimeWindow{ start: 21600, end: 79200 }, max_concurrent: 3 },
	]
	night := admit(inputs, list, rules, 80000, 4)
	assert night.start.len == 0, 'a closed gate starts nothing: ${night.start}'
	assert night.hold.len == 2, 'both rows are held: ${night.hold}'

	day := admit(inputs, list, rules, 40000, 4)
	assert day.start.len == 2, 'the day window reopens: ${day.start}'
	assert day.hold.len == 0, 'nothing held in the open window: ${day.hold}'
}

fn test_admit_is_deterministic_on_repeated_calls() {
	list := cats()
	inputs := [c('z', 'bulk', 0, 2), c('y', 'video', 0, 0), c('x', 'music', 2, 1)]
	rules := [WindowRule{ window: TimeWindow{ start: 0, end: 86399 }, max_concurrent: 2 }]
	a := admit(inputs, list, rules, 12345, 5)
	b := admit(inputs, list, rules, 12345, 5)
	assert a.start == b.start && a.hold == b.hold, 'same inputs must give the same decision'
}

fn test_admit_handles_empty_inputs() {
	empty := admit([], [], [], 0, 3)
	assert empty.start.len == 0 && empty.hold.len == 0, 'no candidates means no decision'
	assert order_by_priority([], []).len == 0, 'an empty queue stays empty'
	assert second_of_day(0) == 0, 'the clock-free baseline still works'
}

fn test_category_cap_clamps_and_inherits() {
	list := cats()
	bulk := find_category('bulk', list) or { panic('bulk must be found') }
	music := find_category('music', list) or { panic('music must be found') }
	assert category_cap(bulk, 5) == 2, 'a category cap lower than the global cap wins'
	assert category_cap(bulk, 1) == 1, 'the global cap still wins when lower'
	assert category_cap(music, 5) == 5, 'no category cap inherits the global one'
}
