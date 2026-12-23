module torrent

import fluxdl.link
import os

// Opt-in live BitTorrent path. Without FLUXDL_LIVE_TORRENT and FLUXDL_LIVE_DIR
// this file returns before opening a file or a socket. With them set, a real
// .torrent is parsed and the swarm path is exercised into a scratch directory
// under os.temp_dir(). The metainfo length must fit the same 1 MiB ceiling the
// rest of the suite uses, so no downloaded file can grow past it.
const live_torrent_cap = 1024 * 1024

fn live_read_capped(path string) ![]u8 {
	if !os.exists(path) {
		return error('torrent live: ${path} does not exist')
	}
	size := os.file_size(path)
	if size <= 0 || size > live_torrent_cap {
		return error('torrent live: ${path} is ${size} bytes, expected 1..${live_torrent_cap}')
	}
	mut file := os.open_file(path, 'rb') or {
		return error('torrent live: cannot open ${path}: ${err.msg()}')
	}
	defer {
		file.close()
	}
	mut buf := []u8{len: int(size)}
	n := file.read(mut buf) or { return error('torrent live: cannot read ${path}: ${err.msg()}') }
	if n != buf.len {
		return error('torrent live: short read from ${path}: ${n}/${buf.len}')
	}
	return buf
}

fn live_safe_path(raw string) string {
	mut parts := []string{}
	for part in raw.split('/') {
		for piece in part.split('\\') {
			if piece == '' || piece == '.' || piece == '..' {
				continue
			}
			parts << link.safe_name(piece)
		}
	}
	return if parts.len > 0 { parts.join('/') } else { 'unnamed' }
}

fn test_live_torrent_downloads_and_verifies_under_the_cap() {
	torrent_path := os.getenv('FLUXDL_LIVE_TORRENT')
	if torrent_path == '' {
		return
	}
	ref_dir := os.getenv('FLUXDL_LIVE_DIR')
	if ref_dir == '' {
		return
	}

	raw := live_read_capped(torrent_path) or {
		assert false, 'FLUXDL_LIVE_TORRENT is unreadable: ${err.msg()}'
		return
	}
	t := parse(raw) or {
		assert false, 'FLUXDL_LIVE_TORRENT is not valid metainfo: ${err.msg()}'
		return
	}
	assert t.length > 0 && t.length <= live_torrent_cap, 'torrent length ${t.length} exceeds the ${live_torrent_cap} byte cap'
	assert t.piece_length > 0 && t.piece_length <= live_torrent_cap, 'piece length ${t.piece_length} exceeds the cap'
	assert t.pieces.len > 0, 'a torrent with no pieces cannot be verified'

	dir := os.join_path(os.temp_dir(), 'fluxdl-live-torrent-${os.getpid()}')
	os.mkdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}

	// The swarm path is the entry point the CLI and RPC use. It verifies every
	// piece with SHA1 before writing, so a bad peer cannot pass this test.
	out := download(&t, dir) or {
		assert false, 'live swarm download failed: ${err.msg()}'
		return
	}
	assert os.exists(out), 'download returned ${out} but created nothing'

	multi := t.files.len > 1
	for file in t.files {
		path := if multi { os.join_path(out, live_safe_path(file.path)) } else { out }
		assert os.exists(path), 'missing output file ${path}'
		size := os.file_size(path)
		assert size == file.length, '${path} is ${size}, metainfo says ${file.length}'
		if size == 0 {
			continue
		}
		got := live_read_capped(path) or {
			assert false, 'cannot read downloaded file: ${err.msg()}'
			return
		}
		want := live_read_capped(os.join_path(ref_dir, live_safe_path(file.path))) or {
			assert false, 'cannot read FLUXDL_LIVE_DIR reference: ${err.msg()}'
			return
		}
		assert got.bytestr() == want.bytestr(), 'downloaded bytes differ from FLUXDL_LIVE_DIR for ${file.path}'
		assert got.len <= live_torrent_cap, 'read ${got.len} bytes past the cap'
	}
}
