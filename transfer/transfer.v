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
import fluxdl.util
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
	// live_progress receives finished segment bytes for transports that do
	// not report chunks themselves. HTTP reports through
	// HttpFetcher's FetcherConf.live_progress instead; set one sink or the
	// other, never both, or every byte is counted twice.
	live_progress &LiveProgress = unsafe { nil }
	// segment_log records each completed segment so a later run can resume
	// from the contiguous prefix instead of guessing from the file size.
	segment_log &SegmentLog = unsafe { nil }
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
// It is heap-declared because its address is shared between worker and caller.
@[heap]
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

// SegmentCell is one running segment's live state. The cell is heap
// allocated once and shared by pointer, so its worker updates the atomics
// without a lock while a UI reads them.
@[heap]
struct SegmentCell {
mut:
	first  i64
	last   i64
	done   stdatomic.AtomicVal[i64]
	active stdatomic.AtomicVal[int]
	closed stdatomic.AtomicVal[int]
}

fn new_segment_cell(first i64, last i64) &SegmentCell {
	return &SegmentCell{
		first:  first
		last:   last
		done:   stdatomic.atomic_value[i64](0)
		active: stdatomic.atomic_value[int](1)
		closed: stdatomic.atomic_value[int](0)
	}
}

// SegmentSnapshot is one segment as a UI sees it: the planned range, the
// bytes written so far, and whether its worker is still running.
pub struct SegmentSnapshot {
pub:
	first  i64
	last   i64
	done   i64
	active bool
	closed bool
}

// LiveSnapshot is one consistent read of a running transfer for a UI.
// uploaded, peers and seeds stay zero for transports that do not report them.
pub struct LiveSnapshot {
pub:
	done           i64
	uploaded       i64
	peers          int
	seeds          int
	segments_total int
	segments_done  int
	segments       []SegmentSnapshot
}

// LiveProgress is a thread-safe byte counter for callers that watch a
// transfer while it runs. Progress stays the plain counter the collecting
// loop owns; this one is atomic so a UI thread can read it at any time.
// It also carries the per-segment and swarm state behind LiveSnapshot.
// It is heap-declared because its address is shared between worker and UI.
@[heap]
pub struct LiveProgress {
mut:
	done          stdatomic.AtomicVal[i64]
	uploaded      stdatomic.AtomicVal[i64]
	peers         stdatomic.AtomicVal[int]
	seeds         stdatomic.AtomicVal[int]
	segments_done stdatomic.AtomicVal[int]
	mu            sync.Mutex
	segments      []&SegmentCell
}

// new_live_progress creates a zeroed live counter.
pub fn new_live_progress() &LiveProgress {
	return &LiveProgress{
		done:          stdatomic.new_atomic[i64](0)
		uploaded:      stdatomic.new_atomic[i64](0)
		peers:         stdatomic.new_atomic[int](0)
		seeds:         stdatomic.new_atomic[int](0)
		segments_done: stdatomic.new_atomic[int](0)
	}
}

// add records n more bytes. It is safe to call from any worker thread.
pub fn (mut p LiveProgress) add(n i64) {
	if n <= 0 {
		return
	}
	p.done.add(n)
}

// get returns the bytes recorded so far.
pub fn (mut p LiveProgress) get() i64 {
	return p.done.load()
}

// add_uploaded counts bytes served to other peers, for seeding views.
pub fn (mut p LiveProgress) add_uploaded(n i64) {
	if n <= 0 {
		return
	}
	p.uploaded.add(n)
}

// set_peers records how many peers are connected right now.
pub fn (mut p LiveProgress) set_peers(peers int) {
	p.peers.store(peers)
}

// set_seeds records how many connected peers are seeds.
pub fn (mut p LiveProgress) set_seeds(seeds int) {
	p.seeds.store(seeds)
}

// begin_segment registers one running segment and returns its id. Segments
// are registered when their worker starts, so the view never shows a range
// that was planned and then rebalanced away.
pub fn (mut p LiveProgress) begin_segment(first i64, last i64) int {
	cell := new_segment_cell(first, last)
	p.mu.lock()
	p.segments << cell
	id := p.segments.len - 1
	p.mu.unlock()
	return id
}

// cell_at finds the cell for a segment starting at `first`. The lookup runs
// once per fetch, never per chunk.
fn (mut p LiveProgress) cell_at(first i64) ?&SegmentCell {
	p.mu.lock()
	defer {
		p.mu.unlock()
	}
	for cell in p.segments {
		if cell.first == first && !cell_closed(cell) {
			return cell
		}
	}
	return none
}

fn cell_closed(cell &SegmentCell) bool {
	mut c := cell
	return c.closed.load() != 0
}

// segment_add records bytes written by one segment's worker. The caller holds
// the cell, so this is lock-free.
fn (mut p LiveProgress) segment_add(cell &SegmentCell, n i64) {
	if n <= 0 || cell == unsafe { nil } {
		return
	}
	mut c := cell
	c.done.add(n)
}

// end_segment closes a segment. A transport that reports no chunks (FTP,
// SFTP) passes its whole byte count here; one that does (HTTP) already added
// them and only needs the state change, which `bytes` guards against by
// being added only when nothing was reported.
pub fn (mut p LiveProgress) end_segment(first i64, bytes i64, complete bool) {
	cell := p.cell_at(first) or { return }
	mut c := cell
	if complete && bytes > 0 && c.done.load() == 0 {
		c.done.store(bytes)
	}
	c.active.store(0)
	if complete {
		c.closed.store(1)
		p.segments_done.add(1)
	}
}

// snapshot returns one consistent view for the UI. It never blocks a worker
// for longer than the short copy of the segment list.
pub fn (mut p LiveProgress) snapshot() LiveSnapshot {
	mut segs := []SegmentSnapshot{}
	p.mu.lock()
	for cell in p.segments {
		mut c := cell
		segs << SegmentSnapshot{
			first:  c.first
			last:   c.last
			done:   c.done.load()
			active: c.active.load() != 0
			closed: c.closed.load() != 0
		}
	}
	p.mu.unlock()
	segs.sort(a.first < b.first)
	return LiveSnapshot{
		done:           p.done.load()
		uploaded:       p.uploaded.load()
		peers:          p.peers.load()
		seeds:          p.seeds.load()
		segments_total: segs.len
		segments_done:  p.segments_done.load()
		segments:       segs
	}
}

// live_add feeds n bytes to p when p is set. Keeping the nil check here means
// callers treat a missing sink as the normal case, not an error.
fn live_add(p &LiveProgress, n i64) {
	if p == unsafe { nil } {
		return
	}
	p.add(n)
}

// ByteRange is one fully written segment, inclusive at both ends.
pub struct ByteRange {
pub:
	first i64
	last  i64
}

// contiguous_prefix returns how many bytes from zero are covered by ranges.
// A multi-connection download writes ranges out of order, so the file size is
// not a safe resume offset; the covered prefix is.
pub fn contiguous_prefix(ranges []ByteRange) i64 {
	mut sorted := ranges.clone()
	sorted.sort(a.first < b.first)
	mut cur := i64(0)
	for r in sorted {
		if r.last < cur {
			continue
		}
		if r.first > cur {
			break
		}
		cur = r.last + 1
	}
	return cur
}

// SegmentLog records fully written segments so a later run can resume from the
// contiguous prefix. Workers finish out of order, so recording is locked;
// heap-declared because the address is shared with the transfer's threads.
@[heap]
pub struct SegmentLog {
mut:
	mu     sync.Mutex
	ranges []ByteRange
}

// new_segment_log creates an empty log.
pub fn new_segment_log() &SegmentLog {
	return &SegmentLog{}
}

// record adds one completed segment. It is public so a caller can restore a
// log from a control file before resuming.
pub fn (mut l SegmentLog) record(first i64, last i64) {
	l.mu.lock()
	l.ranges << ByteRange{
		first: first
		last:  last
	}
	l.mu.unlock()
}

// prefix returns the bytes from zero that are known to be present.
pub fn (mut l SegmentLog) prefix() i64 {
	l.mu.lock()
	defer {
		l.mu.unlock()
	}
	return contiguous_prefix(l.ranges)
}

// save writes the recorded ranges as `first-last` lines. A temp file plus a
// rename keeps a power cut from leaving a half-written control file.
pub fn (mut l SegmentLog) save(path string) ! {
	l.mu.lock()
	mut out := []string{}
	for r in l.ranges {
		out << '${r.first}-${r.last}'
	}
	l.mu.unlock()
	tmp := path + '.tmp'
	os.write_file(tmp, out.join('\n'))!
	os.mv(tmp, path)!
}

// load_segment_log reads a control file. A missing file is an empty log, which
// is the first run, not an error; a malformed line is skipped like a corrupt
// session line.
pub fn load_segment_log(path string) &SegmentLog {
	mut log := new_segment_log()
	raw := os.read_file(path) or { return log }
	for line in raw.split_into_lines() {
		parts := line.trim_space().split('-')
		if parts.len != 2 {
			continue
		}
		// A control file is untrusted input: String.i64 stops at the first
		// non-digit, so '9x' would silently become 9.
		if !util.all_digits(parts[0]) || !util.all_digits(parts[1]) {
			continue
		}
		first := parts[0].i64()
		last := parts[1].i64()
		if first >= 0 && last >= first {
			log.record(first, last)
		}
	}
	return log
}

// record_segment feeds one finished segment to the log when a caller set one.
fn record_segment(log &SegmentLog, seg plan.Segment) {
	if log == unsafe { nil } {
		return
	}
	log.record(seg.first, seg.last)
}

struct Result {
	bytes i64
	err   string
	// seg is kept so the collecting loop can record completed ranges.
	seg plan.Segment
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
	// Writing the destination in place is intentional: a stopped process
	// leaves a partial file that resume reads back through the SegmentLog
	// prefix, and completion is only reported after every segment lands.
	if !os.exists(path) {
		mut created := os.create(path)!
		created.close()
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
		if opts.live_progress != unsafe { nil } {
			mut lp := opts.live_progress
			lp.begin_segment(segs[0].first, segs[0].last)
		}
		n := fetcher.fetch(url, segs[0], path) or {
			if opts.live_progress != unsafe { nil } {
				mut lp := opts.live_progress
				lp.end_segment(segs[0].first, 0, false)
			}
			return error('transfer: 1 segment(s) failed: ${err.msg()}')
		}
		progress.add(n)
		live_add(opts.live_progress, n)
		if opts.live_progress != unsafe { nil } {
			mut lp := opts.live_progress
			lp.end_segment(segs[0].first, n, true)
		}
		record_segment(opts.segment_log, segs[0])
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
		if opts.live_progress != unsafe { nil } {
			mut lp := opts.live_progress
			lp.begin_segment(pending[0].first, pending[0].last)
		}
		go fetch_one_at(url, path, pending[0], next_slot, fetcher, mut results, finished_ch, wg)
		pending = pending[1..]
		next_slot++
		live++
	}
	for live > 0 {
		slot := <-finished_ch
		live--
		if results[slot].err == '' {
			// Report each segment as it lands: the final sum below runs only
			// after every worker finished, which is too late for a progress bar.
			live_add(opts.live_progress, results[slot].bytes)
			record_segment(opts.segment_log, results[slot].seg)
		}
		if opts.live_progress != unsafe { nil } {
			mut lp := opts.live_progress
			lp.end_segment(results[slot].seg.first, results[slot].bytes, results[slot].err == '')
		}
		if opts.dynamic_segments && results[slot].err == '' && !cancel_requested(opts.cancel) && pending.len < slots - live {
			// The pure rebalance turns one remaining range into two when more
			// slots are free than ranges waiting: the last range would
			// otherwise keep all but one connection idle at the finish.
			pending = plan.rebalance(pending, [], slots - live, opts.min_segment)
		}
		for pending.len > 0 && live < slots && !cancel_requested(opts.cancel) {
			wg.add(1)
			if opts.live_progress != unsafe { nil } {
				mut lp := opts.live_progress
				lp.begin_segment(pending[0].first, pending[0].last)
			}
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
		results[index] = Result{
			err: err.msg()
			seg: seg
		}
		finished_ch <- index
		return
	}
	results[index] = Result{
		bytes: n
		seg:   seg
	}
	finished_ch <- index
}

// copy_segment copies one planned segment from a cached whole file into the
// output file at the segment's offset. It streams in 64 KiB blocks, so a
// multi-gigabyte cached body is never resident twice. Transports that can only
// fetch a whole file (FTP, SFTP) use this instead of holding the body in RAM.
pub fn copy_segment(src_path string, seg plan.Segment, dst_path string) !i64 {
	mut src := os.open_file(src_path, 'rb')!
	defer {
		src.close()
	}
	mut dst := os.open_file(dst_path, 'r+b')!
	defer {
		dst.close()
	}
	dst.seek(seg.first, .start)!
	mut copied := i64(0)
	mut buf := []u8{len: 64 * 1024}
	for copied < seg.len() {
		want := if seg.len() - copied > i64(buf.len) { buf.len } else { int(seg.len() - copied) }
		n := src.read_from(u64(seg.first + copied), mut buf[..want]) or { break }
		if n == 0 {
			break
		}
		dst.write(buf[..n])!
		copied += n
	}
	if copied != seg.len() {
		return error('transfer: copied ${copied} of ${seg.len()} bytes')
	}
	return copied
}

// CachedBody is one whole file kept on disk by a transport that cannot fetch
// ranges.
pub struct CachedBody {
pub:
	path   string
	length i64
}

// BodyCache caches whole-file bodies on disk, keyed by URL. Transports without
// range support use it so a multi-gigabyte body is never held in memory.
@[heap]
pub struct BodyCache {
mut:
	entries map[string]CachedBody
}

// new_body_cache creates an empty disk cache.
pub fn new_body_cache() &BodyCache {
	return &BodyCache{ entries: map[string]CachedBody{} }
}

// put records a cached path, replacing (and deleting) any older body for key.
pub fn (mut c BodyCache) put(key string, path string, length i64) {
	if key in c.entries {
		old := c.entries[key]
		// Re-putting the same path must not delete the file we are about to keep.
		if old.path != path {
			os.rm(old.path) or {}
		}
	}
	c.entries[key] = CachedBody{
		path:   path
		length: length
	}
}

// get returns the cached body for key.
pub fn (c &BodyCache) get(key string) ?CachedBody {
	if key in c.entries {
		return c.entries[key]
	}
	return none
}

// drop deletes the cached file and forgets it.
pub fn (mut c BodyCache) drop(key string) {
	if key in c.entries {
		entry := c.entries[key]
		os.rm(entry.path) or {}
		c.entries.delete(key)
	}
}
