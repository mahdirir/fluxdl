// seed.v - serve completed pieces to inbound peers (BEP 3). Seeding is opt-in:
// a download does not automatically become an upload.
module torrent

import fluxdl.link
import fluxdl.transfer
import net
import os
import sync
import time

struct SeedCounter {
mut:
	mu       sync.Mutex
	uploaded i64
	peers    int
}

fn read_exact(socket &net.TcpConn, mut buf []u8) ! {
	mut got := 0
	for got < buf.len {
		mut slice := unsafe { buf[got..] }
		n := socket.read(mut slice) or { return error('seed: peer closed') }
		if n <= 0 {
			return error('seed: peer closed')
		}
		got += n
	}
}

fn send(socket &net.TcpConn, id u8, payload []u8) ! {
	mut msg := []u8{}
	put_be32(mut msg, payload.len + 1)
	msg << id
	msg << payload
	socket.write(msg) or { return error('seed: write failed') }
}

// SeedReader reads a torrent's payload by global offset. One handle per file
// is kept open for the life of a peer, and a request that crosses a file
// boundary of a multi-file torrent is served from both files in order.
struct SeedReader {
	files []TorrentFile
	// base is the directory the torrent's files live under: the file itself
	// for a single-file torrent, the torrent folder for a multi-file one.
	base string
mut:
	handles map[string]os.File
}

fn new_seed_reader(meta &Torrent, dir string) SeedReader {
	base := os.join_path(dir, link.safe_name(meta.name))
	if meta.files.len > 1 {
		return SeedReader{
			files: meta.files
			base:  base
		}
	}
	return SeedReader{
		files: meta.files
		base:  dir
	}
}

fn (mut r SeedReader) handle(index int) !os.File {
	file := r.files[index]
	target := if r.files.len > 1 {
		os.join_path(r.base, safe_relative(file.path))
	} else {
		os.join_path(r.base, link.safe_name(file.path))
	}
	if h := r.handles[target] {
		return h
	}
	h := os.open_file(target, 'rb') or { return error('seed: cannot open ${target}: ${err.msg()}') }
	r.handles[target] = h
	return h
}

fn (mut r SeedReader) read_at(offset i64, size int) ![]u8 {
	if size <= 0 {
		return []
	}
	mut out := []u8{cap: size}
	mut at := i64(0)
	mut start := offset
	mut left := i64(size)
	for i, file in r.files {
		if left <= 0 {
			break
		}
		fstart := at
		fend := at + file.length
		at = fend
		if fend <= start {
			continue
		}
		rel := if start > fstart { start - fstart } else { i64(0) }
		want := if fend - fstart - rel < left { fend - fstart - rel } else { left }
		mut h := r.handle(i)!
		mut buf := []u8{len: int(want)}
		n := h.read_from(u64(rel), mut buf) or {
			return error('seed: read failed at ${rel} for ${want}: ${err.msg()}')
		}
		if n != int(want) {
			return error('seed: short read')
		}
		out << buf
		left -= want
		start += want
	}
	if out.len != size {
		return error('seed: range past the end of the torrent')
	}
	return out
}

fn (mut r SeedReader) close() {
	for _, f in r.handles {
		mut h := f
		h.close()
	}
	r.handles.clear()
}

fn seed_peer(socket &net.TcpConn, meta &Torrent, dir string, mut counter &SeedCounter) {
	counter.mu.lock()
	counter.peers++
	counter.mu.unlock()
	defer {
		counter.mu.lock()
		counter.peers--
		counter.mu.unlock()
		socket.close() or {}
	}
	mut handshake_bytes := []u8{len: 68}
	read_exact(socket, mut handshake_bytes) or { return }
	if handshake_bytes[0] != u8(19) || handshake_bytes[1..20].bytestr() != 'BitTorrent protocol' {
		return
	}
	if handshake_bytes[28..48].bytestr() != meta.info_hash_raw.bytestr() {
		return
	}
	mut reply := []u8{}
	reply << u8(19)
	reply << 'BitTorrent protocol'.bytes()
	mut reserved := []u8{len: 8}
	reply << reserved
	reply << meta.info_hash_raw
	reply << peer_id.bytes()
	socket.write(reply) or { return }

	bitfield_size := (meta.pieces.len + 7) / 8
	mut bits := []u8{len: bitfield_size}
	for i := 0; i < bitfield_size; i++ {
		bits[i] = u8(0xff)
	}
	if meta.pieces.len % 8 != 0 {
		bits[bitfield_size - 1] = u8(0xff) << u8(8 - meta.pieces.len % 8)
	}
	send(socket, 5, bits) or { return }
	send(socket, 1, []) or { return }

	mut reader := new_seed_reader(meta, dir)
	defer {
		reader.close()
	}
	for {
		mut head := []u8{len: 4}
		read_exact(socket, mut head) or { return }
		length := be32(head)
		if length == 0 {
			continue
		}
		if length < 0 || length > max_message_size {
			return
		}
		mut body := []u8{len: length}
		read_exact(socket, mut body) or { return }
		if body[0] == u8(2) {
			send(socket, 1, []) or { return }
		}
		if body[0] != u8(6) || body.len < 13 {
			continue
		}
		index := be32(body[1..5])
		begin := be32(body[5..9])
		size := be32(body[9..13])
		if index < 0 || index >= meta.pieces.len || size <= 0 || size > 1024 * 1024 {
			continue
		}
		offset := i64(index) * i64(meta.piece_length) + i64(begin)
		block := reader.read_at(offset, size) or { continue }
		mut payload := []u8{}
		put_be32(mut payload, index)
		put_be32(mut payload, begin)
		payload << block
		send(socket, 7, payload) or { return }
		counter.mu.lock()
		counter.uploaded += i64(block.len)
		counter.mu.unlock()
	}
}

// should_stop is the pure seed-limit rule: a ratio of zero means "no ratio
// limit", and a time of zero or less means "no time limit". Either limit being
// reached ends the seeding loop.
pub fn should_stop(uploaded i64, target_bytes i64, elapsed_ns i64, seconds int) bool {
	if target_bytes > 0 && uploaded >= target_bytes {
		return true
	}
	return seconds > 0 && elapsed_ns >= i64(seconds) * 1000 * 1000 * 1000
}

// seed_should_stop adds the caller's cancel token to should_stop, so a UI can
// end a seed loop that has no ratio or time limit.
fn seed_should_stop(uploaded i64, target_bytes i64, elapsed_ns i64, seconds int, cancelled bool) bool {
	return cancelled || should_stop(uploaded, target_bytes, elapsed_ns, seconds)
}

fn seed_cancelled(c &transfer.Cancel) bool {
	if c == unsafe { nil } {
		return false
	}
	mut token := c
	return token.is_stopped()
}

// SeedOptions are the knobs of a controllable seed loop. The zero value seeds
// on 6881 with no limits until the process ends.
pub struct SeedOptions {
pub:
	port  int = 6881
	ratio f64
	// seconds caps how long the loop runs; 0 means no time limit.
	seconds int
	// cancel ends the loop within one accept timeout.
	cancel &transfer.Cancel = unsafe { nil }
	// live_progress receives uploaded bytes and the connected peer count.
	live_progress &transfer.LiveProgress = unsafe { nil }
	// accept_timeout_ms bounds one accept wait so cancel and the limits are
	// checked even when no peer connects.
	accept_timeout_ms int = 200
}

// SeedReport says what one seed run served.
pub struct SeedReport {
pub:
	uploaded   i64
	elapsed_ms i64
}

// seed serves a completed torrent until stopped, with the default options.
pub fn seed(meta &Torrent, dir string, port int) ! {
	seed_with_options(meta, dir, SeedOptions{ port: port })!
}

// seed_with_limits keeps the ratio/time CLI shape on top of seed_with_options.
pub fn seed_with_limits(meta &Torrent, dir string, port int, ratio f64, seconds int) ! {
	seed_with_options(meta, dir, SeedOptions{
		port:    port
		ratio:   ratio
		seconds: seconds
	})!
}

// seed_with_options listens for inbound peers and serves pieces until a
// limit, the cancel token or the listener fails. The accept wait is bounded,
// so stopping does not need a peer to connect first.
pub fn seed_with_options(meta &Torrent, dir string, opts SeedOptions) !SeedReport {
	port := if opts.port > 0 { opts.port } else { 6881 }
	mut listener := net.listen_tcp(.ip, '0.0.0.0:${port}', net.ListenOptions{}) or {
		return error('seed: cannot listen: ${err.msg()}')
	}
	defer {
		listener.close() or {}
	}
	path := os.join_path(dir, link.safe_name(meta.name))
	if !os.exists(path) {
		return error('seed: completed file not found')
	}
	target := if opts.ratio > 0 { i64(f64(meta.length) * opts.ratio) } else { i64(0) }
	start := i64(time.sys_mono_now())
	mut counter := &SeedCounter{}
	if opts.accept_timeout_ms > 0 {
		listener.set_accept_timeout(time.millisecond * opts.accept_timeout_ms)
	}
	mut reported := i64(0)
	for {
		counter.mu.lock()
		uploaded := counter.uploaded
		peers := counter.peers
		counter.mu.unlock()
		if opts.live_progress != unsafe { nil } {
			mut live := opts.live_progress
			live.add_uploaded(uploaded - reported)
			live.set_peers(peers)
			reported = uploaded
		}
		elapsed := i64(time.sys_mono_now()) - start
		if seed_should_stop(uploaded, target, elapsed, opts.seconds, seed_cancelled(opts.cancel)) {
			return SeedReport{
				uploaded:   uploaded
				elapsed_ms: elapsed / 1000 / 1000
			}
		}
		conn := listener.accept() or { continue }
		go seed_peer(conn, meta, dir, mut counter)
	}
}
