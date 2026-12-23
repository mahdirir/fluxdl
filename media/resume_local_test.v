module media

import fluxdl.plan
import fluxdl.transfer
import net.http
import os
import sync
import time

// Opt-in loopback proof of the resume path. With FLUXDL_LOCAL_MEDIA unset this
// file returns before any socket. When set, a local HLS server counts segment
// requests and one interrupted assembly is resumed: the finished prefix must
// not be fetched again and the output must equal a clean run.

@[heap]
struct ResumeCounter {
mut:
	mu    sync.Mutex
	calls map[string]int
}

struct ResumeHandler {
	counter &ResumeCounter
}

fn (h ResumeHandler) handle(req http.Request) http.Response {
	mut c := h.counter
	key := req.url.all_after_last('/')
	c.mu.lock()
	c.calls[key] = (c.calls[key] or { 0 }) + 1
	c.mu.unlock()
	if req.url.ends_with('.m3u8') {
		return http.Response{
			body:        '#EXTM3U\n#EXTINF:1,\nseg0.ts\n#EXTINF:1,\nseg1.ts\n#EXTINF:1,\nseg2.ts\n#EXTINF:1,\nseg3.ts\n#EXT-X-ENDLIST\n'
			status_code: 200
		}
	}
	return http.Response{
		body:        'payload-${key}'
		status_code: 200
	}
}

fn test_a_real_http_assembly_resumes_without_refetching() {
	if os.getenv('FLUXDL_LOCAL_MEDIA') == '' {
		return
	}
	port := 32000 + os.getpid() % 10000
	mut counter := &ResumeCounter{ calls: map[string]int{} }
	server := &http.Server{
		addr:                 '127.0.0.1:${port}'
		handler:              ResumeHandler{
			counter: counter
		}
		show_startup_message: false
	}
	go server.listen_and_serve()
	time.sleep(300 * time.millisecond)
	base := 'http://127.0.0.1:${port}/index.m3u8'
	dir := os.join_path(os.temp_dir(), 'fluxdl-media-resume')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or {}
	path := os.join_path(dir, 'out.ts')
	first := 'payload-seg0.ts'
	second := 'payload-seg1.ts'
	// What an interrupted run leaves: two segments on disk and two log lines.
	os.write_file(path, first + second) or { panic(err.msg()) }
	os.write_file(path + '.segments', '0\t${first.len}\thttp://127.0.0.1:${port}/seg0.ts\n1\t${second.len}\thttp://127.0.0.1:${port}/seg1.ts\n') or {
		panic(err.msg())
	}
	mut live := transfer.new_live_progress()
	mut f := new_media_fetcher()
	f.live_progress = live
	f.fetch(base, plan.Segment{}, path) or { panic(err.msg()) }
	counter.mu.lock()
	seg0 := counter.calls['seg0.ts'] or { 0 }
	seg1 := counter.calls['seg1.ts'] or { 0 }
	seg2 := counter.calls['seg2.ts'] or { 0 }
	seg3 := counter.calls['seg3.ts'] or { 0 }
	counter.mu.unlock()
	assert seg0 == 0 && seg1 == 0, 'resume refetched the finished prefix: ${seg0} ${seg1}'
	assert seg2 == 1 && seg3 == 1, 'the missing segments were not fetched once: ${seg2} ${seg3}'
	got := os.read_file(path) or { panic(err.msg()) }
	want := first + second + 'payload-seg2.ts' + 'payload-seg3.ts'
	assert got == want, 'output differs: ${got}'
	assert !os.exists(path + '.segments'), 'the log is gone after completion'
	assert live.snapshot().done == want.len, 'the UI total covers the whole file: ${live.snapshot().done}'
}
