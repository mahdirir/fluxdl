module transfer

import fluxdl.checksum
import fluxdl.config
import fluxdl.plan
import net.http
import os
import time

// A fetcher that writes deterministic bytes at the segment's offset. It is the
// whole reason the manager can be tested without a network: every rule below
// is a rule about planning and accounting, not about TCP.
struct FakeFetcher {
pub mut:
	length     i64  = 1024
	ranges     bool = true
	fail_first bool
}

pub fn (f FakeFetcher) head(url string) !Meta {
	return Meta{
		length: f.length
		ranges: f.ranges
	}
}

pub fn (f FakeFetcher) fetch(url string, seg plan.Segment, path string) !i64 {
	if f.fail_first && seg.index == 0 {
		return error('fake: segment failed')
	}
	mut file := if os.exists(path) { os.open_file(path, 'r+b')! } else { os.create(path)! }
	file.seek(seg.first, .start)!
	mut buf := []u8{len: int(seg.len())}
	for i in 0 .. buf.len {
		buf[i] = u8((seg.first + i) % 251)
	}
	file.write(buf)!
	file.close()
	return seg.len()
}

fn scratch(name string) string {
	dir := os.join_path(os.temp_dir(), 'fluxdl-transfer-test')
	os.mkdir_all(dir) or {}
	p := os.join_path(dir, name)
	os.rm(p) or {}
	return p
}

fn test_every_byte_is_accounted_for() {
	p := scratch('full.bin')
	mut f := &FakeFetcher{}
	mut progress := &Progress{}
	n := download('https://example.test/full.bin', 1024, 0, p, Options{ connections: 4 }, f, mut progress) or {
		assert false, err.msg()
		return
	}
	assert n == 1024, 'got ${n} bytes written'
	assert progress.value == n, 'progress ${progress.value} != written ${n}'
	assert os.file_size(p) == 1024, 'file is ${os.file_size(p)} bytes'
}

fn test_resume_only_fetches_the_remainder() {
	p := scratch('resume.bin')
	mut f := &FakeFetcher{}
	mut progress := &Progress{}
	n := download('https://example.test/r.bin', 1024, 400, p, Options{ connections: 4 }, f, mut progress) or {
		assert false, err.msg()
		return
	}
	assert n == 624, 'resume fetched ${n}, expected 624'
	assert progress.value == 624, 'progress ${progress.value}'
	assert os.file_size(p) == 1024, 'file is ${os.file_size(p)} bytes'
}

fn test_a_server_that_ignores_range_collapses_to_one_segment() {
	p := scratch('noranges.bin')
	mut f := &FakeFetcher{ ranges: false }
	mut progress := &Progress{}
	n := download('https://example.test/n.bin', 1024, 400, p, Options{ connections: 8 }, f, mut progress) or {
		assert false, err.msg()
		return
	}
	// The 400-byte resume is deliberately dropped: without Range there is no
	// way to ask for the tail, so the only correct plan is from byte zero.
	assert n == 1024, 'got ${n} bytes, expected a full refetch'
	assert os.file_size(p) == 1024, 'file is ${os.file_size(p)} bytes'
}

fn test_a_failed_segment_fails_the_download() {
	p := scratch('failed.bin')
	mut f := &FakeFetcher{ fail_first: true }
	mut progress := &Progress{}
	download('https://example.test/f.bin', 1024, 0, p, Options{ connections: 2 }, f, mut progress) or {
		assert err.msg().contains('1 segment(s) failed'), err.msg()
		return
	}
	assert false, 'a failed segment must not look like success'
}

fn test_an_unknown_length_is_an_error_not_a_zero_byte_file() {
	p := scratch('unknown.bin')
	mut f := &FakeFetcher{ length: 0 }
	mut progress := &Progress{}
	download('https://example.test/u.bin', 0, 0, p, Options{ connections: 2 }, f, mut progress) or {
		assert err.msg().contains('unknown length'), err.msg()
		return
	}
	assert false, 'unknown length must not be reported as an empty download'
}

// CountingFetcher records probes through a shared pointer, so its method can
// keep the immutable receiver the Fetcher interface requires.
struct CountingFetcher {
	length i64
	heads  &int
}

pub fn (f CountingFetcher) head(url string) !Meta {
	unsafe {
		*f.heads = *f.heads + 1
	}
	return Meta{ length: f.length, ranges: true }
}

pub fn (f CountingFetcher) fetch(url string, seg plan.Segment, path string) !i64 {
	return seg.len()
}

fn test_download_with_meta_does_not_probe_a_second_time() {
	p := scratch('oneprobe.bin')
	mut heads := 0
	f := &CountingFetcher{ length: 1024, heads: &heads }
	meta := f.head('https://example.test/once.bin') or { panic(err.msg()) }
	assert heads == 1, 'one probe before starting'
	mut progress := &Progress{}
	n := download_with_meta('https://example.test/once.bin', meta, meta.length, 0, p, Options{ connections: 2 }, f, mut progress) or {
		assert false, err.msg()
		return
	}
	assert n == 1024, 'got ${n}'
	assert heads == 1, 'the transfer probed a second time: ${heads}'
}

// SplitFetcher makes one range slow, so the fast range is guaranteed to finish
// while the other is still running. That is the only moment adaptive splitting
// can do anything, and a scheduler that waits for all slots cannot pass this.
struct SplitFetcher {
	calls &int
}

pub fn (f SplitFetcher) head(url string) !Meta {
	return Meta{ length: 1000, ranges: true }
}

pub fn (f SplitFetcher) fetch(url string, seg plan.Segment, path string) !i64 {
	unsafe {
		*f.calls = *f.calls + 1
	}
	if seg.index == 1 {
		time.sleep(20 * time.millisecond)
	}
	mut file := os.open_file(path, 'r+b')!
	file.seek(seg.first, .start)!
	mut buf := []u8{len: int(seg.len())}
	for i in 0 .. buf.len {
		buf[i] = u8((seg.first + i) % 251)
	}
	file.write(buf)!
	file.close()
	return seg.len()
}

fn test_a_bad_chunk_hash_fails_the_download() {
	p := scratch('chunked.bin')
	mut payload := []u8{len: 10}
	for i in 0 .. payload.len {
		payload[i] = u8(i % 251)
	}
	good := checksum.hash_bytes(payload, 'sha256') or { panic(err.msg()) }
	mut f := &FakeFetcher{ length: 100 }
	mut progress := &Progress{}
	n := download('https://example.test/c.bin', 100, 0, p, Options{
		connections:  1
		chunk_checks: [ChunkCheck{ algo: 'sha256', digest: good, length: 10 }]
	}, f, mut progress) or {
		assert false, err.msg()
		return
	}
	assert n == 100, 'a valid chunk must not change the byte count: ${n}'
	os.rm(p) or {}
	mut bad := &FakeFetcher{ length: 100 }
	mut ignored := &Progress{}
	download('https://example.test/c.bin', 100, 0, p, Options{
		connections:  1
		chunk_checks: [ChunkCheck{ algo: 'sha256', digest: '0000000000000000000000000000000000000000000000000000000000000000', length: 10 }]
	}, bad, mut ignored) or {
		assert err.msg().contains('chunk'), err.msg()
		return
	}
	assert false, 'a corrupt chunk must fail the download'
}

fn test_socks5_and_tls_paths_survive_the_fetcher_conf() {
	conf := FetcherConf{
		proxy:          'socks5://127.0.0.1:1080'
		certificate:    'client.pem'
		private_key:    'client.key'
		ca_certificate: 'ca.pem'
	}
	assert conf.proxy_url_for('https://example.test/f') == 'socks5://127.0.0.1:1080', 'V 0.5.2 net.http accepts socks5:// here'
	assert conf.certificate == 'client.pem' && conf.private_key == 'client.key' && conf.ca_certificate == 'ca.pem', '${conf}'
}

fn test_a_cookie_file_round_trips_into_the_shared_jar() {
	p := scratch('cookies.txt')
	mut first := new_http_fetcher()
	first.state.cookies['sid'] = 'abc'
	assert first.save_cookies(p) or { 0 } == 1, 'one cookie written'
	mut second := new_http_fetcher()
	assert second.load_cookies(p) or { 0 } == 1, 'one cookie loaded'
	assert second.cookie_snapshot()['sid'] == 'abc', second.cookie_snapshot()['sid']
}

fn test_netrc_supplies_auth_only_when_no_user_is_configured() {
	mut creds := map[string]config.Auth{}
	creds['example.test'] = config.Auth{ login: 'bob', password: 'secret' }
	mut h := http.Header{}
	apply_conf_headers(mut h, FetcherConf{ netrc: creds }, 'https://example.test/f.bin')
	assert h.get_custom('Authorization') or { '' }.starts_with('Basic '), 'netrc login should become a Basic header'
	mut explicit := http.Header{}
	apply_conf_headers(mut explicit, FetcherConf{
		http_user:   'alice'
		http_passwd: 'typed'
		netrc:       creds
	}, 'https://example.test/f.bin')
	assert explicit.get_custom('Authorization') or { '' } != h.get_custom('Authorization') or { '' }, 'an explicit user must win'
}

fn test_disk_cache_buffers_small_chunks_until_flush() {
	p := scratch('cache.bin')
	os.write_file(p, '') or { panic(err.msg()) }
	mut w := &ChunkWriter{
		file:        os.open_file(p, 'r+b')!
		cache_limit: 8
		base:        0
	}
	req := &http.Request{ user_ptr: voidptr(w) }
	write_chunk(req, [u8(1), 2, 3], 0, 0, 206) or { panic(err.msg()) }
	assert w.cache.len == 3, 'cache length ${w.cache.len}'
	assert os.file_size(p) == 0, 'a buffered chunk must not reach the file yet'
	assert w.written == 3, 'the accounting counts buffered bytes: ${w.written}'
	write_chunk(req, [u8(4), 5, 6], 0, 0, 206) or { panic(err.msg()) }
	assert os.file_size(p) == 0, 'still below the cache limit'
	write_chunk(req, [u8(7), 8, 9], 0, 0, 206) or { panic(err.msg()) }
	assert w.flushed == 9 && w.cache.len == 0, 'the buffer flushed at the limit: ${w.flushed}/${w.cache.len}'
	w.flush_cache() or { panic(err.msg()) }
	w.file.close()
	bytes := os.read_bytes(p) or { panic(err.msg()) }
	assert bytes.len == 9 && bytes[0] == 1 && bytes[8] == 9, 'flushed bytes keep their order'
}

fn test_a_finished_connection_takes_over_the_largest_running_range() {
	p := scratch('adaptive.bin')
	mut calls := 0
	f := &SplitFetcher{ calls: &calls }
	mut progress := &Progress{}
	n := download('https://example.test/adaptive.bin', 1000, 0, p, Options{
		connections:      2
		dynamic_segments: true
		max_connections:  4
	}, f, mut progress) or {
		assert false, err.msg()
		return
	}
	assert calls >= 3, 'the free slot should have taken over part of the slow range: ${calls}'
	assert n == 1000, 'the extra worker must not change the byte count: ${n}'
	assert progress.value == 1000, 'progress ${progress.value}'
	assert os.file_size(p) == 1000, 'file is ${os.file_size(p)} bytes'
}

fn test_robots_rules_keep_the_longest_prefix() {
	rules := parse_robots_text('User-agent: *\nDisallow: /private\nAllow: /public\n')
	assert rules.disallow == '/private', rules.disallow
	assert rules.allow == '/public', rules.allow
}

fn test_cookie_jar_keeps_the_first_name_value_pair() {
	state := &HttpState{ cookies: map[string]string{}, robots: map[string]RobotsRules{} }
	state.store_cookie('sid=abc123; Path=/; HttpOnly')
	assert state.cookies['sid'] == 'abc123', state.cookies['sid']
}

fn test_a_single_segment_transfer_uses_the_fast_path() {
	p := scratch('single.bin')
	mut f := &FakeFetcher{}
	mut progress := &Progress{}
	n := download('https://example.test/single.bin', 1024, 0, p, Options{ connections: 1 }, f, mut progress) or {
		assert false, err.msg()
		return
	}
	assert n == 1024, 'got ${n}'
	assert os.file_size(p) == 1024, 'file is ${os.file_size(p)} bytes'
}

// A failed single-segment transfer must not leave a full-size file: the next
// run would read its size as "already complete" and never fetch the bytes.
fn test_a_failed_transfer_does_not_leave_a_full_size_file() {
	p := scratch('failed-size.bin')
	mut f := &FakeFetcher{ fail_first: true }
	mut progress := &Progress{}
	download('https://example.test/fsize.bin', 1024, 0, p, Options{ connections: 1 }, f, mut progress) or {
		assert err.msg().contains('1 segment(s) failed'), err.msg()
		assert os.file_size(p) < 1024, 'failed transfer left a ${os.file_size(p)}-byte file'
		return
	}
	assert false, 'a failed segment must not look like success'
}

fn test_live_progress_follows_finished_segments() {
	p := scratch('live.bin')
	mut f := &FakeFetcher{}
	mut progress := &Progress{}
	mut live := new_live_progress()
	n := download('https://example.test/live.bin', 1024, 0, p, Options{
		connections:   4
		live_progress: live
	}, f, mut progress) or {
		assert false, err.msg()
		return
	}
	assert n == 1024, 'got ${n}'
	assert live.get() == n, 'live ${live.get()} != written ${n}'
}

fn test_live_progress_does_not_count_a_failed_segment() {
	p := scratch('live-failed.bin')
	mut f := &FakeFetcher{ fail_first: true }
	mut progress := &Progress{}
	mut live := new_live_progress()
	download('https://example.test/live-failed.bin', 1024, 0, p, Options{
		connections:   2
		live_progress: live
	}, f, mut progress) or {
		// Two 512-byte segments: only the successful one may be reported.
		assert live.get() == 512, 'live ${live.get()} should count only the good segment'
		return
	}
	assert false, 'a failed segment must not look like success'
}

fn test_chunk_writer_reports_live_progress() {
	p := scratch('chunk-live.bin')
	os.write_file(p, '') or { panic(err.msg()) }
	mut live := new_live_progress()
	mut w := &ChunkWriter{
		file:          os.open_file(p, 'r+b')!
		live_progress: live
	}
	req := &http.Request{ user_ptr: voidptr(w) }
	write_chunk(req, [u8(1), 2, 3], 0, 0, 206) or { panic(err.msg()) }
	assert live.get() == 3, 'live ${live.get()}'
	write_chunk(req, [u8(4), 5], 0, 0, 206) or { panic(err.msg()) }
	assert live.get() == 5, 'live ${live.get()}'
	w.file.close()
}

fn test_segment_view_reports_every_launched_segment() {
	p := scratch('segment-view.bin')
	mut f := &FakeFetcher{}
	mut progress := &Progress{}
	mut live := new_live_progress()
	download('https://example.test/seg.bin', 1024, 0, p, Options{
		connections:   4
		live_progress: live
	}, f, mut progress) or {
		assert false, err.msg()
		return
	}
	snap := live.snapshot()
	assert snap.segments_total == 4, '${snap.segments_total}'
	assert snap.segments_done == 4, '${snap.segments_done}'
	mut sum := i64(0)
	mut prev := i64(-1)
	for seg in snap.segments {
		assert seg.closed, 'segment ${seg.first} did not close'
		assert !seg.active, 'segment ${seg.first} still active'
		assert seg.done == seg.last - seg.first + 1, 'segment ${seg.first}: ${seg.done}'
		assert seg.first > prev, 'segments are sorted by offset'
		prev = seg.first
		sum += seg.done
	}
	assert sum == 1024, 'segments add up to the file: ${sum}'
	assert snap.done == 1024, '${snap.done}'
}

fn test_segment_view_marks_a_failed_segment_unclosed() {
	p := scratch('segment-view-fail.bin')
	mut f := &FakeFetcher{ fail_first: true }
	mut progress := &Progress{}
	mut live := new_live_progress()
	download('https://example.test/segf.bin', 1024, 0, p, Options{
		connections:   2
		live_progress: live
	}, f, mut progress) or {
		snap := live.snapshot()
		assert snap.segments_total == 2, '${snap.segments_total}'
		assert snap.segments_done == 1, 'only the good segment closed: ${snap.segments_done}'
		mut open := 0
		for seg in snap.segments {
			if !seg.closed {
				open++
				assert !seg.active, 'a finished worker is no longer active'
			}
		}
		assert open == 1, '${open}'
		return
	}
	assert false, 'a failed segment must not look like success'
}

fn test_chunk_writer_feeds_its_segment_cell() {
	p := scratch('chunk-cell.bin')
	os.write_file(p, '') or { panic(err.msg()) }
	mut live := new_live_progress()
	live.begin_segment(0, 9)
	mut cell := live.cell_at(0) or { panic('segment 0 missing') }
	mut w := &ChunkWriter{
		file:          os.open_file(p, 'r+b')!
		live_progress: live
		seg_cell:      cell
	}
	req := &http.Request{ user_ptr: voidptr(w) }
	write_chunk(req, [u8(1), 2, 3], 0, 0, 206) or { panic(err.msg()) }
	mut c := cell
	assert c.done.load() == 3, '${c.done.load()}'
	write_chunk(req, [u8(4), 5], 0, 0, 206) or { panic(err.msg()) }
	assert c.done.load() == 5, '${c.done.load()}'
	w.file.close()
}

fn test_live_snapshot_carries_swarm_counters() {
	mut live := new_live_progress()
	live.set_peers(7)
	live.set_seeds(3)
	live.add_uploaded(4096)
	snap := live.snapshot()
	assert snap.peers == 7, '${snap.peers}'
	assert snap.seeds == 3, '${snap.seeds}'
	assert snap.uploaded == 4096, '${snap.uploaded}'
}

fn test_copy_segment_streams_a_range() {
	dir := os.join_path(os.temp_dir(), 'fluxdl-transfer-test')
	os.mkdir_all(dir) or {}
	src := os.join_path(dir, 'cache-src.bin')
	dst := os.join_path(dir, 'cache-dst.bin')
	os.write_file_array(src, [u8(0), 1, 2, 3, 4, 5, 6, 7]) or { panic(err.msg()) }
	os.write_file_array(dst, []u8{len: 8}) or { panic(err.msg()) }
	seg := plan.Segment{
		index: 0
		first: 2
		last:  5
	}
	n := copy_segment(src, seg, dst) or { panic(err.msg()) }
	assert n == 4, '${n}'
	got := os.read_bytes(dst) or { panic(err.msg()) }
	assert got[2] == 2 && got[5] == 5, '${got}'
}

fn test_body_cache_replaces_and_drops_files() {
	dir := os.join_path(os.temp_dir(), 'fluxdl-transfer-test')
	os.mkdir_all(dir) or {}
	first := os.join_path(dir, 'body-1.bin')
	second := os.join_path(dir, 'body-2.bin')
	os.write_file(first, 'one') or { panic(err.msg()) }
	os.write_file(second, 'two') or { panic(err.msg()) }
	mut cache := new_body_cache()
	cache.put('u', first, 3)
	assert (cache.get('u') or { CachedBody{} }).path == first
	cache.put('u', second, 3)
	assert !os.exists(first), 'replacing a body deletes the old file'
	assert (cache.get('u') or { CachedBody{} }).path == second
	cache.drop('u')
	assert !os.exists(second), 'dropping a body deletes its file'
	assert cache.get('u') == none
}

fn test_contiguous_prefix() {
	assert contiguous_prefix([]) == 0
	assert contiguous_prefix([ByteRange{ first: 0, last: 9 }]) == 10
	assert contiguous_prefix([ByteRange{ first: 20, last: 29 }, ByteRange{ first: 0, last: 9 }]) == 10
	assert contiguous_prefix([ByteRange{ first: 0, last: 9 }, ByteRange{ first: 10, last: 19 }]) == 20
	assert contiguous_prefix([ByteRange{ first: 5, last: 9 }]) == 0
}

fn test_segment_log_records_completed_ranges() {
	p := scratch('logged.bin')
	mut f := &FakeFetcher{}
	mut progress := &Progress{}
	mut log := new_segment_log()
	n := download('https://example.test/logged.bin', 1024, 0, p, Options{
		connections: 4
		segment_log: log
	}, f, mut progress) or {
		assert false, err.msg()
		return
	}
	assert n == 1024, '${n}'
	assert log.prefix() == n, 'prefix ${log.prefix()} != ${n}'
}

fn test_segment_log_leaves_a_hole_after_a_failure() {
	p := scratch('logged-fail.bin')
	mut f := &FakeFetcher{ fail_first: true }
	mut progress := &Progress{}
	mut log := new_segment_log()
	download('https://example.test/logged-fail.bin', 1024, 0, p, Options{
		connections: 2
		segment_log: log
	}, f, mut progress) or {
		// Segment 0 failed; segment 1 (512..1023) may have completed, but the
		// prefix stops at the hole.
		assert log.prefix() == 0, 'prefix ${log.prefix()}'
		return
	}
	assert false, 'a failed segment must not look like success'
}

fn test_segment_log_saves_and_loads() {
	dir := os.join_path(os.temp_dir(), 'fluxdl-transfer-test')
	os.mkdir_all(dir) or {}
	path := os.join_path(dir, 'ranges.ctl')
	os.rm(path) or {}
	mut log := new_segment_log()
	log.record(0, 9)
	log.record(10, 19)
	log.save(path) or { panic(err.msg()) }
	mut loaded := load_segment_log(path)
	assert loaded.prefix() == 20, '${loaded.prefix()}'
	os.write_file(path, 'not-a-range\n5-4\n7-9') or { panic(err.msg()) }
	mut after := load_segment_log(path)
	assert after.prefix() == 0, 'malformed and inverted ranges are skipped, and 7-9 is a hole at 0'
	os.write_file(path, '0-9x') or { panic(err.msg()) }
	mut garbage := load_segment_log(path)
	assert garbage.prefix() == 0, 'trailing garbage must not parse as a number'
}
