// seed_encrypted.v - opt-in seeding over an inbound MSE/PE-obfuscated stream.
//
// Plain seeding keeps using seed.v's TCP path. This variant accepts an
// encrypted handshake first, then speaks the same BitTorrent messages over
// the resulting Wire, so the piece-serving rules are unchanged.
module torrent

import fluxdl.link
import net
import os
import time

// seed_targets is pure: convert a ratio and a time limit into the counter and
// clock values the shared should_stop rule understands.
pub fn seed_targets(length i64, ratio f64, seconds int) (i64, i64, int) {
	target := if ratio > 0 { i64(f64(length) * ratio) } else { i64(0) }
	return target, 0, seconds
}

fn seed_peer_encrypted(mut c Conn, meta &Torrent, path string, mut counter &SeedCounter) {
	defer {
		c.close()
	}
	mut handshake_bytes := []u8{len: 68}
	c.read_exact(mut handshake_bytes) or { return }
	if handshake_bytes[0] != u8(19) || handshake_bytes[1..20].bytestr() != 'BitTorrent protocol' {
		return
	}
	if handshake_bytes[28..48].bytestr() != meta.info_hash_raw.bytestr() {
		return
	}
	mut reply := []u8{}
	reply << u8(19)
	reply << 'BitTorrent protocol'.bytes()
	reply << []u8{len: 8}
	reply << meta.info_hash_raw
	reply << peer_id.bytes()
	c.write_bytes(reply) or { return }

	bitfield_size := (meta.pieces.len + 7) / 8
	mut bits := []u8{len: bitfield_size}
	for i := 0; i < bitfield_size; i++ {
		bits[i] = u8(0xff)
	}
	c.send_message(5, bits) or { return }
	c.send_message(1, []) or { return }

	mut file := os.open_file(path, 'rb') or { return }
	defer {
		file.close()
	}
	for {
		msg := c.next_message() or { return }
		if msg.id == 2 {
			c.send_message(1, []) or { return }
			continue
		}
		if msg.id != 6 || msg.payload.len < 13 {
			continue
		}
		index := be32(msg.payload[0..4])
		begin := be32(msg.payload[5..9])
		size := be32(msg.payload[9..13])
		if index < 0 || index >= meta.pieces.len || begin < 0 || size <= 0 || size > 1024 * 1024 {
			continue
		}
		offset := i64(index) * i64(meta.piece_length) + i64(begin)
		if offset + i64(size) > meta.length {
			continue
		}
		mut block := []u8{len: size}
		n := file.read_from(u64(offset), mut block) or { continue }
		if n <= 0 {
			continue
		}
		mut payload := []u8{}
		put_be32(mut payload, index)
		put_be32(mut payload, begin)
		payload << block[..n]
		c.send_message(7, payload) or { return }
		counter.mu.lock()
		counter.uploaded += n
		counter.mu.unlock()
	}
}

// seed_encrypted listens for inbound peers and serves pieces only after an
// MSE/PE handshake. Ratio and time limits work exactly as in seed_with_limits.
pub fn seed_encrypted(meta &Torrent, dir string, port int, ratio f64, seconds int) ! {
	listener := net.listen_tcp(.ip, '0.0.0.0:${port}', net.ListenOptions{}) or {
		return error('seed: cannot listen: ${err.msg()}')
	}
	defer {
		listener.close() or {}
	}
	path := os.join_path(dir, link.safe_name(meta.name))
	if !os.exists(path) {
		return error('seed: completed file not found')
	}
	target, _, _ := seed_targets(meta.length, ratio, seconds)
	start := i64(time.sys_mono_now())
	mut counter := &SeedCounter{}
	for {
		counter.mu.lock()
		uploaded := counter.uploaded
		counter.mu.unlock()
		if should_stop(uploaded, target, i64(time.sys_mono_now()) - start, seconds) {
			return
		}
		mut peer := accept_encrypted_conn(listener, meta.info_hash_raw, peer_id) or { continue }
		go seed_peer_encrypted(mut peer, meta, path, mut counter)
	}
}
