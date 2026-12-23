// client.v - orchestrate a torrent download: announce, connect, choose rarest
// pieces first, verify every piece and write it at its file offset.
module torrent

import fluxdl.link
import fluxdl.transfer
import crypto.sha1
import os

const peer_id = '-FLUX01-000000000000'
const max_torrent_size = i64(16) * 1024 * 1024 * 1024

struct PieceScore {
	index    int
	count    int
	priority int
}

// ClientConfig carries the M10 swarm options. A zero value keeps the original
// behaviour: metainfo trackers, 30 peer slots, rarest-first, every file.
pub struct PieceTarget {
pub:
	file_index   int
	path         string
	offset       i64
	piece_offset int
	length       i64
}

pub struct ClientConfig {
pub:
	trackers            []string
	exclude_trackers    []string
	max_peers           int
	request_speed_limit i64
	selected            []int
	selected_files      []int
	index_out           map[int]string
	prioritize_piece    string
	priorities          map[int]int
	save_metadata       string
	load_metadata       string
	metadata_only       bool
	dht_data            string
	dht_entry_points    []string
	lpd                 bool
	// transport is "tcp" (default) or "utp". encryption is "false" (default),
	// "true" or "prefer" (encrypted first, TCP fallback).
	transport string
	// encryption is "false", "true", "prefer", "secure" (authenticated AES-GCM
	// MSE, non-standard) or "prefer_secure" (with a plain fallback).
	encryption string
	// tls is opt-in and non-standard: both ends must agree. server_name gives
	// certificate verification a stable identity for an IP-literal peer.
	tls TlsWireConfig
	// live_progress receives each verified piece's bytes as it is written.
	live_progress &transfer.LiveProgress = unsafe { nil }
	// cancel stops the download between pieces; the partial file stays for
	// the next run, which re-verifies nothing and starts the swarm again.
	cancel &transfer.Cancel = unsafe { nil }
	// check_existing hashes the pieces already on disk before connecting and
	// skips the valid ones. A resumed torrent then only fetches what is
	// missing instead of starting over.
	check_existing bool
}

fn connect_peer(peer Peer, info_hash []u8, peer_id string, transport string, encryption string, tls TlsWireConfig) !&Conn {
	if transport == 'tls' || transport == 'tls-prefer' {
		mode := if transport == 'tls' { TlsMode.require } else { TlsMode.prefer }
		encrypted := encryption == 'true' || encryption == 'prefer'
		return connect_tls_or_fallback(peer, info_hash, peer_id, tls, mode, encrypted)
	}
	if encryption == 'secure' || encryption == 'prefer_secure' {
		return handshake_mse_secure(peer, info_hash, peer_id) or {
			if encryption == 'secure' {
				return err
			}
			return handshake(peer, info_hash, peer_id)
		}
	}
	if transport == 'utp' {
		return handshake_utp(peer, info_hash, peer_id)
	}
	if encryption == 'true' {
		return handshake_encrypted(peer, info_hash, peer_id)
	}
	if encryption == 'prefer' {
		return handshake_encrypted(peer, info_hash, peer_id) or {
			return handshake(peer, info_hash, peer_id)
		}
	}
	return handshake(peer, info_hash, peer_id)
}

// piece_order is pure: higher priority first, then rarest-first as the
// tie-break, with an optional selected-file subset. It replaces the old
// inline sort so the rules can be tested without a swarm.
pub fn piece_order(count int, availability map[int]int, priorities map[int]int, selected []int) []int {
	mut scored := []PieceScore{}
	for i := 0; i < count; i++ {
		if selected.len > 0 && i !in selected {
			continue
		}
		mut prio := 0
		if i in priorities {
			prio = priorities[i]
		}
		mut have := 0
		if i in availability {
			have = availability[i]
		}
		scored << PieceScore{ index: i, count: have, priority: prio }
	}
	scored.sort_with_compare(fn (a &PieceScore, b &PieceScore) int {
		if a.priority != b.priority {
			return b.priority - a.priority
		}
		return a.count - b.count
	})
	mut out := []int{}
	for item in scored {
		out << item.index
	}
	return out
}

fn safe_relative(raw string) string {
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

fn file_start(t &Torrent, index int) i64 {
	mut at := i64(0)
	for i := 0; i < index && i < t.files.len; i++ {
		at += t.files[i].length
	}
	return at
}

// pieces_for_files converts aria2's 1-based select-file indices into the
// pieces that overlap those files. A piece spanning two files belongs to both,
// so selecting either file still fetches the whole shared piece.
pub fn pieces_for_files(t &Torrent, file_indices []int) []int {
	mut out := []int{}
	for one_based in file_indices {
		index := one_based - 1
		if index < 0 || index >= t.files.len || t.piece_length <= 0 {
			continue
		}
		start := file_start(t, index)
		end := start + t.files[index].length
		for piece := 0; piece < t.pieces.len; piece++ {
			pstart := i64(piece) * i64(t.piece_length)
			pend := pstart + i64(t.piece_length)
			if pstart < end && pend > start && piece !in out {
				out << piece
			}
		}
	}
	return out
}

// piece_targets maps one piece to the file slices it covers. Offsets are
// relative to each file, and piece_offset is where that slice starts in the
// downloaded piece buffer; no file handle is opened here.
pub fn piece_targets(t &Torrent, index int) []PieceTarget {
	mut out := []PieceTarget{}
	if index < 0 || index >= t.pieces.len || t.piece_length <= 0 {
		return out
	}
	pstart := i64(index) * i64(t.piece_length)
	remaining := t.length - pstart
	plen := if remaining < i64(t.piece_length) { int(remaining) } else { t.piece_length }
	if plen <= 0 {
		return out
	}
	mut at := i64(0)
	for i, file in t.files {
		fend := at + file.length
		first := if pstart > at { pstart } else { at }
		last := if pstart + i64(plen) < fend { pstart + i64(plen) } else { fend }
		if first < last {
			out << PieceTarget{
				file_index:   i
				path:         file.path
				offset:       first - at
				piece_offset: int(first - pstart)
				length:       last - first
			}
		}
		at = fend
	}
	return out
}

// parse_piece_priorities understands aria2's bt-prioritize-piece expression:
// `head=N`, `tail=N`, `N-M` and single 1-based indices. Larger numbers win;
// the availability sort stays the tie-break.
pub fn parse_piece_priorities(raw string, count int) map[int]int {
	mut out := map[int]int{}
	for token in raw.split(',') {
		t := token.trim_space()
		if t == '' {
			continue
		}
		if t.starts_with('head=') {
			n := t[5..].int()
			for i := 0; i < n && i < count; i++ {
				out[i] = 2
			}
		} else if t.starts_with('tail=') {
			n := t[5..].int()
			for i := 0; i < n && count - 1 - i >= 0; i++ {
				out[count - 1 - i] = 2
			}
		} else if t.contains('-') {
			parts := t.split('-')
			if parts.len != 2 {
				continue
			}
			first := parts[0].int()
			last := parts[1].int()
			for i := first; i <= last && i <= count; i++ {
				if i > 0 {
					out[i - 1] = 1
				}
			}
		} else {
			n := t.int()
			if n > 0 && n <= count {
				out[n - 1] = 1
			}
		}
	}
	return out
}

// download fetches a .torrent into dir and returns the completed file path.
// resolve_magnet asks tracker peers for the info dictionary over ut_metadata.
pub fn resolve_magnet(magnet &Torrent) !&Torrent {
	mut peers := []Peer{}
	urls := magnet.trackers([], [])
	if urls.len > 0 {
		peers = discover(urls, magnet.info_hash_raw, peer_id, 6881, 0) or { [] }
	}
	if peers.len == 0 {
		mut dht := new_dht()
		peers = dht.find_peers(magnet.info_hash_raw) or { [] }
	}
	if peers.len == 0 {
		return error('torrent: no peers from tracker or DHT for magnet')
	}
	for peer in peers {
		mut conn := connect_peer(peer, magnet.info_hash_raw, peer_id, 'tcp', 'false', TlsWireConfig{}) or { continue }
		metadata := fetch_metadata(mut conn, magnet.info_hash_raw) or {
			conn.close()
			continue
		}
		conn.close()
		parsed := parse(metadata) or { continue }
		if parsed.info_hash_raw.bytestr() == magnet.info_hash_raw.bytestr() {
			return &parsed
		}
	}
	return error('torrent: no peer supplied valid metadata')
}

pub fn download(t &Torrent, dir string) !string {
	return download_with_config(t, dir, ClientConfig{})
}

// download_with_config is the same swarm path with the M10 options applied:
// multiple trackers, a peer cap, selective pieces with priorities and optional
// metadata save/load. The network still lives only behind this entry point.
pub fn download_with_config(t &Torrent, dir string, conf ClientConfig) !string {
	mut meta := unsafe { t }
	if t.pieces.len == 0 {
		meta = resolve_magnet(t) or { return err }
	} else if conf.load_metadata != '' {
		raw := os.read_file(conf.load_metadata) or {
			return error('torrent: cannot load saved metadata: ${err.msg()}')
		}
		mut parsed := parse(raw.bytes()) or { return err }
		meta = &parsed
		if meta.info_hash_raw.bytestr() != t.info_hash_raw.bytestr() {
			return error('torrent: saved metadata hash mismatch')
		}
	}
	if conf.save_metadata != '' && meta.info_raw.len > 0 {
		os.write_file(conf.save_metadata, meta.info_raw.bytestr()) or {
			return error('torrent: cannot save metadata: ${err.msg()}')
		}
	}
	if conf.metadata_only {
		return ''
	}
	// A malicious .torrent can declare an enormous length; do not create a
	// huge sparse file on its say-so.
	if meta.length <= 0 || meta.length > max_torrent_size {
		return error('torrent: length ${meta.length} out of range')
	}
	multi := meta.files.len > 1
	path := os.join_path(dir, link.safe_name(meta.name))
	if multi {
		os.mkdir_all(path) or { return error('torrent: cannot create output folder') }
		mut at := i64(0)
		for file in meta.files {
			rel := safe_relative(file.path)
			parts := rel.split('/')
			mut parent := path
			for part in parts[..parts.len - 1] {
				parent = os.join_path(parent, part)
				os.mkdir_all(parent)!
			}
			target := os.join_path(parent, parts[parts.len - 1])
			if !os.exists(target) {
				mut created := os.create(target)!
				created.close()
			}
			if os.file_size(target) != file.length {
				os.truncate(target, u64(file.length))!
			}
			at += file.length
		}
		if at != meta.length {
			return error('torrent: file lengths do not add up')
		}
	} else {
		if !os.exists(path) {
			mut created := os.create(path)!
			created.close()
		}
		if os.file_size(path) != meta.length {
			os.truncate(path, u64(meta.length))!
		}
	}

	// Resume: hash what is already on disk before touching the swarm. A
	// complete torrent then needs no peers at all.
	mut have := []bool{}
	if conf.check_existing {
		have = check_existing_pieces(meta, path, multi)
		mut verified := i64(0)
		mut complete := true
		for i, ok in have {
			if ok {
				verified += piece_size(meta, i)
			} else {
				complete = false
			}
		}
		if verified > 0 && conf.live_progress != unsafe { nil } {
			mut live := conf.live_progress
			live.add(verified)
		}
		if complete && meta.pieces.len > 0 {
			return path
		}
	}

	mut selected := conf.selected.clone()
	if conf.selected_files.len > 0 {
		selected = pieces_for_files(meta, conf.selected_files)
	}
	mut priorities := conf.priorities.clone()
	if conf.prioritize_piece != '' {
		priorities = parse_piece_priorities(conf.prioritize_piece, meta.pieces.len)
	}

	mut peers := []Peer{}
	urls := meta.trackers(conf.trackers, conf.exclude_trackers)
	if urls.len > 0 {
		peers = discover(urls, meta.info_hash_raw, peer_id, 6881, meta.length) or { [] }
	}
	if conf.lpd && peers.len == 0 {
		peers = discover_lpd(meta.info_hash_raw, 6881, 2000) or { [] }
	}
	if peers.len == 0 {
		mut dht := new_dht()
		if conf.dht_data != '' {
			dht.load(conf.dht_data) or {}
		}
		if conf.dht_entry_points.len > 0 {
			dht.set_entry_points(conf.dht_entry_points)
		}
		peers = dht.find_peers(meta.info_hash_raw) or { [] }
		if conf.dht_data != '' {
			dht.save(conf.dht_data) or {}
		}
	}
	if peers.len == 0 {
		return error('torrent: no peers from tracker, LPD or DHT')
	}
	mut limit := 30
	if conf.max_peers > 0 {
		limit = conf.max_peers
	}
	mut conns := []&Conn{}
	for peer in peers {
		if conns.len >= limit {
			break
		}
		mut conn := connect_peer(peer, meta.info_hash_raw, peer_id, conf.transport, conf.encryption, conf.tls) or { continue }
		conn.wait_until_unchoke() or {
			conn.close()
			continue
		}
		if conf.request_speed_limit > 0 {
			conn.request_delay_ns = i64(block_size) * 1000 * 1000 * 1000 / conf.request_speed_limit
		}
		conns << conn
	}
	if conns.len == 0 {
		return error('torrent: no usable peers')
	}

	// PEX: peers met through the extension protocol join the same pool.
	mut discovered := []Peer{}
	for conn in conns {
		discovered << conn.pex_peers
	}
	for peer in discovered {
		if conns.len >= limit {
			break
		}
		mut conn := connect_peer(peer, meta.info_hash_raw, peer_id, conf.transport, conf.encryption, conf.tls) or { continue }
		conn.wait_until_unchoke() or {
			conn.close()
			continue
		}
		if conf.request_speed_limit > 0 {
			conn.request_delay_ns = i64(block_size) * 1000 * 1000 * 1000 / conf.request_speed_limit
		}
		conns << conn
	}

	// Rarest-first: a piece held by fewer peers is fetched earlier.
	mut availability := map[int]int{}
	for conn in conns {
		for i := 0; i < meta.pieces.len; i++ {
			if conn.has_piece(i) {
				availability[i]++
			}
		}
	}
	if conf.live_progress != unsafe { nil } {
		mut live := conf.live_progress
		live.set_peers(conns.len)
	}
	// Sort once by availability and priority: O(n log n) instead of a selection
	// sort over every piece pair, which matters on a large swarm.
	order := piece_order(meta.pieces.len, availability, priorities, selected)

	defer {
		for conn in conns {
			conn.close()
		}
	}
	for index in order {
		if conf.cancel != unsafe { nil } {
			mut cancel := conf.cancel
			if cancel.is_stopped() {
				return error('torrent: cancelled')
			}
		}
		if have.len > 0 && have[index] {
			continue
		}
		mut data := []u8{}
		mut piece_error := ''
		for conn in conns {
			if !conn.has_piece(index) {
				continue
			}
			data = conn.piece(meta, index) or {
				piece_error = err.msg()
				continue
			}
			break
		}
		if data.len == 0 {
			for seed in meta.web_seeds {
				scratch_path := os.join_path(os.temp_dir(), 'fluxdl-webseed-${os.getpid()}.bin')
				if !os.exists(scratch_path) {
					mut created := os.create(scratch_path)!
					created.close()
				}
				if os.file_size(scratch_path) < meta.length {
					os.truncate(scratch_path, u64(meta.length))!
				}
				if fetch_web_seed(seed, meta, index, scratch_path) or { continue } > 0 {
					data = read_piece(scratch_path, index * meta.piece_length, meta.piece_length) or { continue }
					os.rm(scratch_path) or {}
					break
				}
			}
		}
		if data.len == 0 {
			if piece_error != '' {
				return error('torrent: no peer or web seed supplied piece ${index} (${piece_error})')
			}
			return error('torrent: no peer or web seed supplied piece ${index}')
		}
		write_piece(meta, conf, path, multi, index, data) or { return err }
		if conf.live_progress != unsafe { nil } {
			mut live := conf.live_progress
			live.add(i64(data.len))
		}
	}
	return path
}

fn read_piece(path string, offset int, length int) ![]u8 {
	mut file := os.open_file(path, 'rb')!
	defer {
		file.close()
	}
	mut buf := []u8{len: length}
	n := file.read_from(u64(offset), mut buf) or { return error('torrent: cannot read web seed piece') }
	if n != length {
		return error('torrent: short web seed piece')
	}
	return buf
}

fn write_piece(meta &Torrent, conf ClientConfig, root string, multi bool, index int, data []u8) ! {
	if !multi {
		mut file := os.open_file(root, 'r+b')!
		defer {
			file.close()
		}
		file.seek(i64(index) * i64(meta.piece_length), .start)!
		file.write(data)!
		return
	}
	for target in piece_targets(meta, index) {
		out := if target.file_index in conf.index_out {
			conf.index_out[target.file_index]
		} else {
			os.join_path(root, safe_relative(target.path))
		}
		mut file := if os.exists(out) { os.open_file(out, 'r+b')! } else { os.create(out)! }
		file.seek(target.offset, .start)!
		end := target.piece_offset + int(target.length)
		file.write(data[target.piece_offset..end])!
		file.close()
	}
}

// piece_size returns the byte length of one piece; the last one is short.
fn piece_size(meta &Torrent, index int) i64 {
	start := i64(index) * meta.piece_length
	remaining := meta.length - start
	if remaining <= 0 {
		return 0
	}
	return if remaining > meta.piece_length { meta.piece_length } else { remaining }
}

// check_existing_pieces hashes every piece already on disk. A missing or short
// file simply leaves the piece unmarked.
fn check_existing_pieces(meta &Torrent, root string, multi bool) []bool {
	mut have := []bool{len: meta.pieces.len}
	for index in 0 .. meta.pieces.len {
		data := read_piece_from_disk(meta, root, multi, index) or { continue }
		if sha1.sum(data).bytestr() == meta.pieces[index] {
			have[index] = true
		}
	}
	return have
}

// read_piece_from_disk reads one piece back from the output file(s), in
// piece_targets order for a multi-file torrent.
fn read_piece_from_disk(meta &Torrent, root string, multi bool, index int) ![]u8 {
	length := int(piece_size(meta, index))
	mut out := []u8{len: length}
	if !multi {
		mut file := os.open_file(root, 'rb')!
		defer {
			file.close()
		}
		n := file.read_from(u64(i64(index) * meta.piece_length), mut out) or { return err }
		if n != length {
			return error('torrent: short read for piece ${index}')
		}
		return out
	}
	for target in piece_targets(meta, index) {
		path := os.join_path(root, safe_relative(target.path))
		if !os.exists(path) {
			return error('torrent: missing file for piece ${index}')
		}
		mut file := os.open_file(path, 'rb')!
		mut buf := []u8{len: int(target.length)}
		n := file.read_from(u64(target.offset), mut buf) or {
			file.close()
			return err
		}
		file.close()
		if n != int(target.length) {
			return error('torrent: short read for piece ${index}')
		}
		for i in 0 .. buf.len {
			out[target.piece_offset + i] = buf[i]
		}
	}
	return out
}
