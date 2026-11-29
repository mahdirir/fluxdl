// transfer.v - the engine half: decide which bytes to fetch, fetch them, and
// count what came back.
//
// This module is deliberately split in two. The arithmetic and the counting live
// here and are tested without a socket; the wire lives in transports behind
// the Fetcher interface. A fake Fetcher can therefore prove the manager's rules
// (resume, one segment when the server ignores Range, every byte accounted for)
// in a unit test, which is why those rules are here and not in the HTTP code.
module transfer

import fluxdl.checksum
import fluxdl.plan
import os
import sync
import sync.stdatomic

// Meta is what one short probe tells us about a URL before any real transfer.
//
// `ranges` is the important field. A server that answers a Range request with
// 200 and the whole body cannot be fetched with N connections: every segment
// would write the entire file at its own offset. Detecting that once, before
// spawning anything, is cheaper and safer than discovering it in a worker.
pub struct Meta {
pub:
	length i64
	ranges bool
	// last_modified is the raw Last-Modified response header, if the server
	// sent one. remote-time applies it to the finished file.
	last_modified string
}

// Fetcher is the seam between the manager and the transport.
//
// head does a bounded probe; fetch writes exactly one Segment into `path` and
// returns how many bytes it wrote. Nothing in this module knows that HTTP
// exists, which is what keeps the interesting tests network-free.
pub interface Fetcher {
	head(url string) !Meta
	fetch(url string, seg plan.Segment, path string) !i64
}

// ChunkCheck is one Metalink chunk hash, verified before the download is
// reported complete. A mismatch fails the download like a whole-file checksum.
pub struct ChunkCheck {
pub:
	algo   string
	digest string
	length i64
}

// Options are the per-download knobs Fluxget exposes.
pub struct Options {
pub:
	connections int
	min_segment i64
	// dynamic_segments lets a finished connection take the next queued range
	// instead of sitting idle. max_connections caps how many workers run at
	// once; 0 falls back to connections.
	dynamic_segments bool
	max_connections  int
	// stream_selector orders the queued pieces: `inorder`, `random` or `geom`
	// (preview). The default is sequential.
	stream_selector string
	// chunk_checks are verified after the workers finish and before success.
	chunk_checks []ChunkCheck
	cancel       &Cancel = unsafe { nil }
	// timeout_sec bounds one HTTP response read; 0 keeps net.http's default.
	timeout_sec int
	// speed_limit caps bytes/sec for this download; 0 means unlimited.
	speed_limit i64
	user_agent  string
	referer     string
	// headers are extra `Name: value` request lines.
	headers     []string
	http_user   string
	http_passwd string
	// proxy is an http/https/socks5 URL; no_proxy is a comma list of
	// hosts (or suffixes with a leading dot) that bypass it.
	proxy    string
	no_proxy string
}

// Cancel is a shared stop flag. Pause and remove call stop(); the transfer
// checks it between segments so a queued download can be abandoned.
pub struct Cancel {
mut:
	stopped stdatomic.AtomicVal[bool]
}

// new_cancel creates an unsignalled cancellation token.
pub fn new_cancel() &Cancel {
	return &Cancel{ stopped: stdatomic.new_atomic[bool](false) }
}

// stop records that the owner no longer wants this transfer to continue.
pub fn (mut c Cancel) stop() {
	c.stopped.store(true)
}

// is_stopped reports whether stop() has been called. It is lock-free: workers
// check it between segments, and a mutex there would serialize every segment.
pub fn (mut c Cancel) is_stopped() bool {
	return c.stopped.load()
}

// Progress is a byte counter shared between the workers and the caller.
//
// Each worker owns one result slot, and only the collecting loop calls add,
// so no lock is needed. Keeping progress here rather than in the RPC layer is
// what lets a CLI download print the same number the daemon reports.
pub struct Progress {
pub mut:
	value i64
}

// add records bytes fetched by one segment.
pub fn (mut p Progress) add(n i64) {
	p.value += n
}

struct Result {
	bytes i64
	err   string
}

// download fetches `url` into `path`, resuming from `done` bytes already on disk.
//
// `known` is a length the caller already has (a HEAD from a previous step, or
// a session record). The probe's length wins when it is positive, because a
// stale record is exactly the case a resume has to survive.
//
// The returned number is how many bytes THIS call wrote, not the file size. A
// caller that wants completed bytes adds the resume offset itself.
pub fn download(url string, known i64, done i64, path string, opts Options, fetcher &Fetcher, mut progress Progress) !i64 {
	meta := fetcher.head(url) or {
		return error('transfer: cannot inspect ${url}: ${err.msg()}')
	}
	return download_with_meta(url, meta, known, done, path, opts, fetcher, mut progress)
}

// download_with_meta is the same transfer when the caller already probed the
// URL. A daemon that probed at addUri time must not probe a second time just
// to start the download — that is one extra round trip and one extra byte
// range on every queue item.
pub fn download_with_meta(url string, meta Meta, known i64, done i64, path string, opts Options, fetcher &Fetcher, mut progress Progress) !i64 {
	total := if meta.length > 0 { meta.length } else { known }
	if total <= 0 {
		return error('transfer: unknown length for ${url}')
	}

	mut segs := if !meta.ranges {
		// No Range support: one connection from byte zero. Any `done` is
		// discarded too, since we cannot ask for the tail without Range.
		plan.plan(total, 1, 0)
	} else if opts.dynamic_segments {
		// More ranges than connections: a fast connection takes the next
		// range when it finishes instead of waiting for the slow ones.
		plan.pieces(total, opts.connections, opts.min_segment, done, 4)
	} else {
		plan.resume_plan(total, opts.connections, opts.min_segment, done)
	}
	if opts.stream_selector != '' && opts.stream_selector != 'default' {
		mut ordered := []plan.Segment{}
		for i in plan.stream_order(segs.len, opts.stream_selector, total + done) {
			ordered << segs[i]
		}
		segs = ordered.clone()
	}
	if segs.len == 0 {
		return 0
	}
	if cancel_requested(opts.cancel) {
		return error('transfer: cancelled')
	}

	// Create the file once before any worker starts. N workers racing to
	// create the same path would each truncate it. Writes at an offset extend
	// the file, so only shrink a stale file that is longer than the plan:
	// padding a failed download with zeros would make it look complete.
	if !os.exists(path) {
		os.create(path)!
	}
	if os.file_size(path) > total {
		os.truncate(path, u64(total))!
	}

	// One segment needs no goroutine, channel or wait group. That is the
	// common case for small files and for servers that ignore Range.
	if segs.len == 1 {
		if cancel_requested(opts.cancel) {
			return error('transfer: cancelled')
		}
		n := fetcher.fetch(url, segs[0], path) or {
			return error('transfer: 1 segment(s) failed: ${err.msg()}')
		}
		progress.add(n)
		verify_chunks(path, opts.chunk_checks) or { return err }
		return n
	}

	// Each worker owns exactly one slot of `results`, so no lock is needed to
	// collect its bytes. The completion channel is only a signal: the collecting
	// loop reads the slot after the worker writes it and hands a free slot the
	// next range. Ranges are never fetched twice - splitting an in-flight range
	// would double-count its bytes while the original worker is still writing.
	mut results := []Result{len: segs.len}
	finished_ch := chan int{cap: segs.len}
	mut wg := sync.new_waitgroup()
	mut slots := segs.len
	if opts.dynamic_segments {
		slots = opts.connections
		if opts.max_connections > 0 {
			slots = opts.max_connections
		}
		if slots < 1 {
			slots = 1
		}
		if slots > segs.len {
			slots = segs.len
		}
	}
	mut pending := segs.clone()
	mut next_slot := 0
	mut live := 0
	for pending.len > 0 && live < slots && !cancel_requested(opts.cancel) {
		wg.add(1)
		go fetch_one_at(url, path, pending[0], next_slot, fetcher, mut results, finished_ch, wg)
		pending = pending[1..]
		next_slot++
		live++
	}
	for live > 0 {
		slot := <-finished_ch
		live--
		if opts.dynamic_segments && results[slot].err == '' && !cancel_requested(opts.cancel) && pending.len < slots - live {
			// The pure rebalance turns one remaining range into two when more
			// slots are free than ranges waiting: the last range would
			// otherwise keep all but one connection idle at the finish.
			pending = plan.rebalance(pending, [], slots - live, opts.min_segment)
		}
		for pending.len > 0 && live < slots && !cancel_requested(opts.cancel) {
			wg.add(1)
			go fetch_one_at(url, path, pending[0], next_slot, fetcher, mut results, finished_ch, wg)
			pending = pending[1..]
			next_slot++
			live++
		}
	}
	wg.wait()
	if cancel_requested(opts.cancel) {
		return error('transfer: cancelled')
	}

	mut written := i64(0)
	mut failures := 0
	mut first_error := ''
	for r in results {
		if r.err != '' {
			failures++
			if first_error == '' {
				first_error = r.err
			}
			continue
		}
		written += r.bytes
		progress.add(r.bytes)
	}
	if failures > 0 {
		return error('transfer: ${failures} segment(s) failed: ${first_error}')
	}
	verify_chunks(path, opts.chunk_checks) or { return err }
	return written
}

fn verify_chunks(path string, checks []ChunkCheck) ! {
	if checks.len == 0 {
		return
	}
	bytes := os.read_bytes(path) or { return error('transfer: cannot read ${path} for chunk checks') }
	mut offset := 0
	for chunk in checks {
		if chunk.length <= 0 || offset + int(chunk.length) > bytes.len {
			return error('transfer: chunk range is out of bounds')
		}
		got := checksum.hash_bytes(bytes[offset..offset + int(chunk.length)], chunk.algo) or {
			return error(err.msg())
		}
		if got != chunk.digest {
			return error('transfer: chunk ${offset} failed ${chunk.algo} verification')
		}
		offset += int(chunk.length)
	}
}

fn cancel_requested(c &Cancel) bool {
	return c != unsafe { nil } && c.is_stopped()
}

fn fetch_one_at(url string, path string, seg plan.Segment, index int, fetcher &Fetcher, mut results []Result, finished_ch chan int, wg &sync.WaitGroup) {
	defer {
		wg.done()
	}
	n := fetcher.fetch(url, seg, path) or {
		results[index] = Result{ err: err.msg() }
		finished_ch <- index
		return
	}
	results[index] = Result{ bytes: n }
	finished_ch <- index
}
