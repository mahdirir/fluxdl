module plan

// The plan's one property, asserted in every test: the segments cover the file
// exactly once, with no gap and no overlap.

fn assert_covers_exactly(segs []Segment, length i64) {
	sum := total_len(segs)
	assert sum == length, 'planned ${sum} bytes for a ${length}-byte file'
	for i, s in segs {
		assert s.len() > 0, 'segment ${i} is empty'
		// Overlap check against the previous segment: the end of one must be
		// strictly before the start of the next.
		if i > 0 {
			assert s.first > segs[i - 1].last, 'segment ${i} starts at ${s.first}, before the previous one ends at ${segs[i - 1].last}'
		}
	}
}

fn test_one_connection_covers_the_whole_file() {
	segs := plan(1000, 1, 0)
	assert segs.len == 1, '${segs.len}'
	assert segs[0].first == 0 && segs[0].last == 999, '${segs[0]}'
	assert segs[0].range_header() == 'bytes=0-999', segs[0].range_header()
}

fn test_a_short_file_is_not_split() {
	// 1 MiB is smaller than aria2's own 20 MiB minimum segment, so a five-connection
	// ask still yields one segment. Splitting it gives five pieces that each cost a
	// round trip and finish no sooner.
	segs := plan(1048576, 5, 20971520)
	assert segs.len == 1, '${segs.len}'
	assert_covers_exactly(segs, 1048576)
}

fn test_even_split_gives_the_remainder_to_the_first_segment() {
	// 10 bytes over 4 connections: 4,3,3,3 would put the odd byte at the start with
	// a naive `first + i*base`; the rule here is base for everyone plus the
	// remainder on segment zero, so 4,2,2,2.
	segs := plan(10, 4, 0)
	assert segs.len == 4, '${segs.len}'
	assert segs[0].first == 0 && segs[0].last == 3, 'segment 0 = ${segs[0]}'
	assert segs[1].first == 4 && segs[1].last == 5, 'segment 1 = ${segs[1]}'
	assert segs[2].first == 6 && segs[2].last == 7, 'segment 2 = ${segs[2]}'
	assert segs[3].first == 8 && segs[3].last == 9, 'segment 3 = ${segs[3]}'
	assert_covers_exactly(segs, 10)
}

fn test_a_plan_never_reaches_past_the_end() {
	// 7 bytes over 3 connections: base 2, remainder 1, so 3,2,2.
	segs := plan(7, 3, 0)
	assert_covers_exactly(segs, 7)
	for s in segs {
		assert s.last < 7, 'a segment reaches past byte 7: ${s}'
		assert s.first >= 0 && s.first <= 6, 'a segment starts past the end: ${s}'
	}
}

fn test_more_connections_than_bytes_collapses_to_one() {
	// 3 bytes with 8 connections: base 0, so there is no even split to make. Eight
	// connections would mean five empty segments, which the plan refuses to emit.
	segs := plan(3, 8, 0)
	assert segs.len == 1, '${segs.len}'
	assert segs[0].len() == 3, '${segs[0]}'
	assert_covers_exactly(segs, 3)
}

fn test_zero_length_is_an_empty_plan() {
	assert plan(0, 8, 0).len == 0, 'a zero-byte file has nothing to fetch'
	assert plan(-5, 8, 0).len == 0, 'a negative length is a caller error, not a panic'
}

fn test_a_caller_that_does_not_know_gets_one_connection() {
	segs := plan(1000, 0, 0)
	assert segs.len == 1, '${segs.len}'
	assert segs[0].len() == 1000, '${segs[0]}'
}

fn test_a_resume_skips_the_prefix_already_on_disk() {
	segs := resume_plan(1000, 4, 0, 400)
	// 600 bytes remain, split into four even 150s and every range shifted by the
	// 400 already on disk. The first byte requested is 400, not 0 - that is the
	// whole point of a resume, and it is the assertion that would catch a plan
	// which simply ignored the prefix.
	assert segs.len == 4, '${segs.len}'
	assert segs[0].first == 400, '${segs[0]}'
	assert segs[0].last == 549, '${segs[0]}'
	assert segs[3].last == 999, 'the last byte is still the last byte of the file: ${segs[3]}'
	assert_covers_exactly(segs, 600)
}

fn test_a_resume_that_is_already_done_fetches_nothing() {
	assert resume_plan(1000, 4, 0, 1000).len == 0, 'nothing left to fetch'
}

fn test_a_resume_that_overshot_fetches_nothing_rather_than_a_bogus_range() {
	// A stale control file says 1500 bytes are done on a 1000-byte file. Asking
	// for bytes=1500-999 is a request for a range that cannot exist, and a caller
	// that trusts it will report the download finished at 150% of its length.
	assert resume_plan(1000, 4, 0, 1500).len == 0, 'an overshoot must not plan a request'
}

fn test_a_resume_from_zero_is_a_full_plan() {
	segs := resume_plan(1000, 4, 0, 0)
	assert segs[0].first == 0, '${segs[0]}'
	assert_covers_exactly(segs, 1000)
}

fn test_range_headers_are_inclusive_and_correct() {
	s := Segment{
		index: 2
		first: 100
		last:  199
	}
	assert s.range_header() == 'bytes=100-199', s.range_header()
	assert s.len() == 100, 'a 100-byte segment should be 100 bytes, got ${s.len()}'
}

fn test_covers_is_inclusive_at_both_ends() {
	s := Segment{
		index: 0
		first: 100
		last:  199
	}
	assert s.covers(100), 'the first byte is inside'
	assert s.covers(199), 'the last byte is inside'
	assert !s.covers(99), 'the byte before is outside'
	assert !s.covers(200), 'the byte after is outside'
}

fn test_a_broken_segment_reports_zero_length_rather_than_a_negative_one() {
	// A segment built backwards is a caller bug; surfacing it as 0 makes the
	// coverage assertion fail loudly instead of quietly planning a negative range.
	s := Segment{
		index: 0
		first: 50
		last:  10
	}
	assert s.len() == 0, 'a broken segment must not plan a negative range, got ${s.len()}'
}

fn test_pieces_cover_the_file_exactly_once() {
	parts := pieces(1000, 2, 0, 0, 4)
	assert parts.len == 8, 'two ranges times four pieces: ${parts.len}'
	assert_covers_exactly(parts, 1000)
	for i, part in parts {
		assert part.index == i, 'a piece must own a unique result slot: ${part}'
	}
}

fn test_pieces_of_a_small_file_stay_one_range() {
	assert pieces(100, 8, 200, 0, 4).len == 1, 'a sub-minimum file must not be split finer'
	assert pieces(100, 8, 0, 0, 1).len == 8, 'one piece per range is the plain plan'
}

fn test_pieces_resume_from_the_offset() {
	parts := pieces(1000, 2, 0, 400, 4)
	assert parts[0].first == 400, 'the first piece starts where the resume does: ${parts[0]}'
	assert parts[parts.len - 1].last == 999, 'the last byte is still covered: ${parts[parts.len - 1]}'
	assert_covers_exactly(parts, 600)
}

fn test_connection_count_honours_split_and_the_per_server_cap() {
	assert connection_count(1000, 8, 4, 0) == 4, 'a four-connection server cap wins over split=8'
	assert connection_count(1000, 0, 0, 0) == 4, 'a caller that knows nothing gets four connections'
}

fn test_connection_count_collapses_when_minimum_segments_would_be_too_small() {
	assert connection_count(1000, 8, 0, 500) == 1, 'two 500-byte pieces is the most this file can take'
	assert connection_count(3, 8, 0, 0) == 1, 'empty segments are not connections'
}

fn test_rebalance_splits_the_largest_live_segment() {
	segs := [
		Segment{ index: 0, first: 0, last: 199 }
		Segment{ index: 1, first: 200, last: 299 }
		Segment{ index: 2, first: 300, last: 399 },
	]
	mut done := [false, false, true]
	next := rebalance(segs, done, 4, 0)
	assert next.len == 3, 'one finished, one new: still three live segments: ${next.len}'
	assert next[0].first == 0 && next[0].last == 99, 'the first half of the split: ${next[0]}'
	assert next[1].first == 100 && next[1].last == 199, 'the second half of the split: ${next[1]}'
	assert next[2].first == 200 && next[2].last == 299, 'the untouched segment: ${next[2]}'
	assert next[1].index == 2, 'the finished slot is free to reuse: ${next[1]}'
	assert_covers_exactly(next, 400 - 100)
}

fn test_rebalance_never_exceeds_the_connection_cap() {
	segs := [
		Segment{ index: 0, first: 0, last: 999 }
		Segment{ index: 1, first: 1000, last: 1999 },
	]
	mut done := [false, false]
	assert rebalance(segs, done, 2, 0).len == 2, 'at the cap there is no free slot to fill'
}

fn test_rebalance_keeps_both_halves_above_the_minimum_size() {
	segs := [Segment{ index: 0, first: 0, last: 999 }]
	mut done := [false]
	assert rebalance(segs, done, 4, 600).len == 1, 'a 1000-byte range cannot make two 600-byte ranges'
	assert rebalance(segs, done, 4, 500).len == 2, 'exactly two minimum ranges is a valid split'
}

fn test_rebalance_drops_a_finished_segment_without_leaving_a_gap() {
	segs := [
		Segment{ index: 0, first: 0, last: 99 }
		Segment{ index: 1, first: 100, last: 199 },
	]
	mut done := [true, false]
	next := rebalance(segs, done, 1, 0)
	assert next.len == 1, 'the finished range is gone: ${next.len}'
	assert next[0].first == 100 && next[0].last == 199, 'the live range is unchanged: ${next[0]}'
}
