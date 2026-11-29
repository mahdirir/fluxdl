module plan

fn test_every_selector_visits_every_piece_exactly_once() {
	for selector in ['default', 'inorder', 'random', 'geom'] {
		order := stream_order(20, selector, 7)
		assert order.len == 20, '${selector}: ${order.len}'
		mut seen := []bool{len: 20}
		for i in order {
			assert i >= 0 && i < 20, '${selector} produced ${i}'
			assert !seen[i], '${selector} visited ${i} twice'
			seen[i] = true
		}
	}
}

fn test_geom_selector_previews_the_start_then_the_middle() {
	order := stream_order(8, 'geom', 0)
	assert order[0] == 0, 'the first piece is the start of the file: ${order[0]}'
	assert order[1] == 4, 'then the middle, not piece one: ${order[1]}'
	assert order[2] == 2 && order[3] == 6, 'then the quarters: ${order}'
}

fn test_random_selector_is_reproducible_from_its_seed() {
	assert stream_order(30, 'random', 42) == stream_order(30, 'random', 42), 'same seed, same preview order'
	assert stream_order(30, 'random', 42) != stream_order(30, 'random', 43), 'a different seed must differ'
}

fn test_server_stats_round_trip_and_skip_bad_rows() {
	stats := [
		ServerStat{ uri: 'https://b/f', successes: 9, failures: 1, bytes: 500, rtt_ns: 20 }
		ServerStat{ uri: 'https://a/f', successes: 3, failures: 0, bytes: 100, rtt_ns: 10 },
	]
	raw := encode_server_stats(stats)
	assert raw.starts_with('https://a/f\t3\t0\t100\t10\n'), raw
	mut raw_bad := raw + 'garbage\tline\n'
	assert decode_server_stats(raw_bad).len == 2, 'a corrupt row costs one row, not the table'
}

fn test_feedback_selector_prefers_a_reliable_mirror() {
	mut stats := map[string]ServerStat{}
	stats['https://bad/f'] = ServerStat{ uri: 'https://bad/f', successes: 1, failures: 9 }
	stats['https://good/f'] = ServerStat{ uri: 'https://good/f', successes: 10, failures: 0 }
	uris := ['https://bad/f', 'https://good/f']
	mut used := map[string]bool{}
	assert choose_uri(uris, stats, 'feedback', used) == 'https://good/f', 'the good mirror goes first'
	used['https://good/f'] = true
	assert choose_uri(uris, stats, 'feedback', used) == 'https://bad/f', 'the failed mirror is still a fallback'
	used['https://bad/f'] = true
	assert choose_uri(uris, stats, 'feedback', used) == '', 'no unused mirror remains'
}

fn test_adaptive_selector_prefers_the_lowest_latency() {
	mut stats := map[string]ServerStat{}
	stats['https://slow/f'] = ServerStat{ uri: 'https://slow/f', rtt_ns: 900 }
	stats['https://fast/f'] = ServerStat{ uri: 'https://fast/f', rtt_ns: 10 }
	mut used := map[string]bool{}
	assert choose_uri(['https://slow/f', 'https://fast/f'], stats, 'adaptive', used) == 'https://fast/f', 'lowest rtt wins'
}
