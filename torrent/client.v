// client.v - orchestrate a torrent download: announce, connect, choose rarest
// pieces first, verify every piece and write it at its file offset.
module torrent

import fluxdl.link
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
pub struct ClientConfig {
pub:
	trackers            []string
	exclude_trackers    []string
	max_peers           int
	request_speed_limit i64
	selected            []int
	priorities          map[int]int
	save_metadata       string
	load_metadata       string
	metadata_only       bool
	dht_data            string
	dht_entry_points    []string
	lpd                 bool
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
		mut conn := handshake(peer, magnet.info_hash_raw, peer_id) or { continue }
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
	path := os.join_path(dir, link.safe_name(meta.name))
	if !os.exists(path) {
		os.create(path)!
	}
	if os.file_size(path) != meta.length {
		os.truncate(path, u64(meta.length))!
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
		mut conn := handshake(peer, meta.info_hash_raw, peer_id) or { continue }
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
		mut conn := handshake(peer, meta.info_hash_raw, peer_id) or { continue }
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
	// Sort once by availability and priority: O(n log n) instead of a selection
	// sort over every piece pair, which matters on a large swarm.
	order := piece_order(meta.pieces.len, availability, conf.priorities, conf.selected)

	mut file := os.open_file(path, 'r+b')!
	defer {
		file.close()
		for conn in conns {
			conn.close()
		}
	}
	for index in order {
		mut saved := false
		for conn in conns {
			if !conn.has_piece(index) {
				continue
			}
			data := conn.piece(meta, index) or { continue }
			file.seek(i64(index) * i64(meta.piece_length), .start)!
			file.write(data)!
			saved = true
			break
		}
		if !saved {
			for seed in meta.web_seeds {
				fetch_web_seed(seed, meta, index, path) or { continue }
				saved = true
				break
			}
		}
		if !saved {
			return error('torrent: no peer or web seed supplied piece ${index}')
		}
	}
	return path
}
