// webseed.v - BEP 19 web seeding: take a piece from an ordinary HTTP URL
// when no peer has it. The SHA1 check is the same one applied to peer data, so
// a web seed is just another source of bytes, never a trusted shortcut.
module torrent

import crypto.sha1
import fluxdl.plan
import fluxdl.transfer
import os

// fetch_web_seed writes one piece at its file offset and verifies it. Only the
// client calls it; no test opens a socket.
pub fn fetch_web_seed(url string, meta &Torrent, index int, path string) !i64 {
	if index < 0 || index >= meta.pieces.len {
		return error('torrent: web seed piece out of range')
	}
	start := i64(index) * i64(meta.piece_length)
	remaining := meta.length - start
	size := if remaining < i64(meta.piece_length) { int(remaining) } else { meta.piece_length }
	if size <= 0 {
		return error('torrent: web seed piece is empty')
	}
	seg := plan.Segment{
		index: index
		first: start
		last:  start + i64(size) - 1
	}
	fetcher := transfer.new_http_fetcher()
	n := fetcher.fetch(url, seg, path) or {
		return error('torrent: web seed failed: ${err.msg()}')
	}
	mut file := os.open_file(path, 'rb') or { return error('torrent: cannot read web seed output') }
	defer {
		file.close()
	}
	mut data := []u8{len: size}
	read := file.read_from(u64(start), mut data) or { return error('torrent: cannot read web seed piece') }
	if read != size {
		return error('torrent: web seed wrote a short piece')
	}
	if sha1.sum(data).bytestr() != meta.pieces[index] {
		return error('torrent: web seed piece ${index} failed SHA1 verification')
	}
	return n
}
