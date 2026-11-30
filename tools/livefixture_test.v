module main

// These tests touch only the pure payload builders and routers. No socket is
// opened here: the live HTTP tests opt in separately with FLUXDL_LIVE_URL and
// FLUXDL_LIVE_MANIFEST against a running tools/livefixture.v.
import fluxdl.media

fn test_binary_payload_is_deterministic_and_capped() {
	a := binary_payload(4096)
	b := binary_payload(4096)
	assert a == b, 'the fixture must produce identical bytes on every run'
	assert a.len == 4096, 'asked for 4096 bytes, got ${a.len}'
	assert a.len <= 1024 * 1024, 'fixture payloads must stay under the 1 MiB live cap'
	assert file_size <= 1024 * 1024, 'file_size ${file_size} exceeds the live cap'
	assert a != binary_payload(4095), 'different sizes must produce different payloads'
}

fn test_binary_payload_uses_many_distinct_bytes() {
	// A constant fill would let a broken Range implementation pass by accident.
	p := binary_payload(512)
	mut distinct := map[u8]bool{}
	for i := 0; i < p.len; i++ {
		distinct[p[i]] = true
	}
	assert distinct.len > 100, 'only ${distinct.len} distinct bytes in the payload'
}

fn test_segment_payloads_are_deterministic_and_differ() {
	assert ts_payload(0, seg0_size) == ts_payload(0, seg0_size), 'seg0 must be stable'
	assert ts_payload(0, seg0_size) != ts_payload(64, seg0_size), 'segments must not be identical'
	assert mp4_payload(m4s_size, 2) == mp4_payload(m4s_size, 2), 'init/media must be stable'
	assert mp4_payload(m4s_size, 2) != mp4_payload(m4s_size, 3), 'numbered segments must differ'
	assert ts_payload(0, seg0_size).len == seg0_size, 'wrong seg0 size'
	assert mp4_payload(init_size, 1).len == init_size, 'wrong init size'
	assert seg0_size <= 1024 * 1024 && seg1_size <= 1024 * 1024, 'segment exceeds the live cap'
}

fn test_range_parsing_covers_the_forms_a_downloader_sends() {
	mut r := parse_range('bytes=0-0', 100) or {
		assert false, err.msg()
		return
	}
	assert r.first == 0 && r.last == 0, '0-0 got ${r.first}-${r.last}'

	r = parse_range('bytes=10-19', 100) or {
		assert false, err.msg()
		return
	}
	assert r.first == 10 && r.last == 19, '10-19 got ${r.first}-${r.last}'

	r = parse_range('bytes=50-', 100) or {
		assert false, err.msg()
		return
	}
	assert r.first == 50 && r.last == 99, '50- got ${r.first}-${r.last}'

	r = parse_range('bytes=-8', 100) or {
		assert false, err.msg()
		return
	}
	assert r.first == 92 && r.last == 99, '-8 got ${r.first}-${r.last}'

	r = parse_range('bytes=90-200', 100) or {
		assert false, err.msg()
		return
	}
	assert r.first == 90 && r.last == 99, '90-200 got ${r.first}-${r.last}'

	r = parse_range('bytes=0-1,3-4', 100) or {
		assert false, err.msg()
		return
	}
	assert r.first == 0 && r.last == 1, 'a multi-range must use its first part'
}

fn must_reject_range(spec string, total int) bool {
	parse_range(spec, total) or { return true }
	return false
}

fn test_range_parsing_rejects_bad_specs() {
	assert must_reject_range('bytes=100-', 100), 'a start at EOF must be rejected'
	assert must_reject_range('bytes=20-10', 100), 'an inverted range must be rejected'
	assert must_reject_range('bytes=abc-', 100), 'a non-numeric start must be rejected'
	assert must_reject_range('bytes=1-def', 100), 'a non-numeric end must be rejected'
	assert must_reject_range('items=0-1', 100), 'an unknown unit must be rejected'
	assert must_reject_range('bytes=', 100), 'an empty range must be rejected'
	assert must_reject_range('bytes=-0', 100), 'a zero suffix must be rejected'
}

fn test_hls_payloads_parse_and_resolve_to_the_two_segments() {
	master := media.parse_m3u8(master_playlist()) or {
		assert false, err.msg()
		return
	}
	assert master.master && master.variants.len == 1, 'the master must advertise one variant'
	chosen := media.select_variant(master.variants, media.Preferences{}) or {
		assert false, 'no variant matched'
		return
	}
	assert chosen.uri == 'media.m3u8', chosen.uri
	list := media.parse_m3u8(media_playlist()) or {
		assert false, err.msg()
		return
	}
	assert !list.master && list.segments.len == 2, 'expected two media segments'
	assert list.segments[0].uri == 'seg0.ts' && list.segments[1].uri == 'seg1.ts', '${list.segments[0].uri} ${list.segments[1].uri}'
}

fn test_dash_payload_parses_into_init_and_two_numbered_segments() {
	reps := media.parse_mpd(dash_mpd()) or {
		assert false, err.msg()
		return
	}
	assert reps.len == 1, '${reps.len} representations'
	assert reps[0].init_url == 'init.mp4', reps[0].init_url
	segs := media.dash_segments(reps[0])
	assert segs.len == 2, '${segs.len} segments'
	assert segs[0].uri == '1.m4s' && segs[1].uri == '2.m4s', '${segs[0].uri} ${segs[1].uri}'
}

fn test_fixture_has_every_route_with_a_non_empty_payload() {
	f := new_fixture()
	assert f.file.len == file_size, 'file.bin is ${f.file.len} bytes'
	for route in ['/seg0.ts', '/seg1.ts', '/master.m3u8', '/media.m3u8', '/stream.mpd', '/init.mp4',
		'/1.m4s', '/2.m4s'] {
		assert route in f.files, 'missing route ${route}'
		assert f.files[route].len > 0, 'empty payload for ${route}'
		assert f.files[route].len <= 1024 * 1024, 'payload over the live cap for ${route}'
	}
}

fn loopback_ok(addr string) bool {
	parse_loopback_addr(addr) or { return false }
	return true
}

fn test_only_explicit_loopback_addresses_bind() {
	assert loopback_ok('127.0.0.1:19192'), 'the default address must bind'
	assert loopback_ok('localhost:19192'), 'localhost is loopback'
	assert loopback_ok('[::1]:19192'), 'bracketed IPv6 loopback is allowed'
	assert !loopback_ok('0.0.0.0:19192'), 'wildcard is not loopback'
	assert !loopback_ok('192.168.1.2:19192'), 'a LAN address is not loopback'
	assert !loopback_ok('example.com:19192'), 'a DNS name must not be resolved to loopback'
	assert !loopback_ok('127.0.0.1'), 'an address needs a port'
	assert !loopback_ok('::1:19192'), 'unbracketed IPv6 with a port is ambiguous'
	assert !loopback_ok(''), 'an empty address is invalid'
}
