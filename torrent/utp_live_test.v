module torrent

import net
import net.utp
import os
import time

// Opt-in loopback check for the net.utp adapter. Without
// FLUXDL_UTP_LOOPBACK this file returns before opening a socket, so the
// default `v test .` stays offline. With it set, a net.utp server peer on
// 127.0.0.1 answers the BitTorrent handshake and sends a payload larger
// than one uTP datagram; the client side is the real handshake_utp path.
// Both ends use net.utp, so this validates fluxdl's socket pump (flush,
// tick at deadline, monotonic clock, blocking read/write), not third-party
// interoperability - upstream states that remains unvalidated.

fn utp_test_now(last u64) u64 {
	return utp_monotonic(last, u64(time.now().unix_micro()))
}

fn utp_test_pattern(n int) []u8 {
	mut out := []u8{len: n}
	for i := 0; i < n; i++ {
		out[i] = u8((i * 31 + 7) & 0xff)
	}
	return out
}

fn utp_loopback_send(socket &net.UdpConn, addr net.Addr, output utp.Output) {
	for datagram in output.outgoing {
		socket.write_to(addr, datagram) or {}
	}
}

fn utp_loopback_server(socket &net.UdpConn, info_hash []u8) {
	mut conn := utp.new_server(60000, utp.Config{ max_receive_packet_size: utp_recv_buffer_len }) or {
		return
	}
	mut last_now := utp_test_now(0)
	// Sentinel address, only sent to once have_peer is set from a real
	// datagram. next_timeout uses 0 for "no timer": deadlines here are
	// epoch microseconds, so a real one is never 0.
	mut peer_addr := net.new_ip(0, [4]u8{})
	mut have_peer := false
	mut next_timeout := u64(0)
	mut buf := []u8{len: utp_recv_buffer_len}
	mut handshake := []u8{}
	mut replied := false
	deadline := last_now + u64(15_000_000)
	for {
		last_now = utp_test_now(last_now)
		if last_now >= deadline {
			break
		}
		mut now := last_now
		if next_timeout != 0 && now >= next_timeout {
			mut out := conn.tick(now) or { return }
			next_timeout = out.next_timeout or { u64(0) }
			if have_peer {
				utp_loopback_send(socket, peer_addr, out)
			}
			continue
		}
		mut wait_us := deadline - now
		if next_timeout != 0 && next_timeout > now && next_timeout - now < wait_us {
			wait_us = next_timeout - now
		}
		mut wait_ms := (wait_us + 999) / 1000
		if wait_ms == 0 {
			wait_ms = 1
		}
		socket.set_read_timeout(time.Duration(wait_ms) * time.millisecond)
		n, addr := socket.read(mut buf) or { continue }
		peer_addr = addr
		have_peer = true
		last_now = utp_test_now(last_now)
		now = last_now
		mut out := conn.poll(buf[..n].clone(), now) or { continue }
		next_timeout = out.next_timeout or { u64(0) }
		utp_loopback_send(socket, addr, out)
		last_now = utp_test_now(last_now)
		mut res := conn.read(65536, last_now) or { continue }
		next_timeout = res.output.next_timeout or { u64(0) }
		utp_loopback_send(socket, addr, res.output)
		if res.data.len > 0 {
			handshake << res.data
		}
		if !replied && handshake.len >= 68 {
			if handshake[0] != u8(19) || handshake[28..48].bytestr() != info_hash.bytestr() {
				return
			}
			mut reply := []u8{}
			reply << u8(19)
			reply << 'BitTorrent protocol'.bytes()
			reply << []u8{len: 8}
			reply << info_hash
			reply << '-FLUX01-000000000000'.bytes()
			last_now = utp_test_now(last_now)
			mut w1 := conn.write(reply, last_now) or { return }
			next_timeout = w1.next_timeout or { u64(0) }
			utp_loopback_send(socket, addr, w1)
			last_now = utp_test_now(last_now)
			mut w2 := conn.write(utp_test_pattern(5000), last_now) or { return }
			next_timeout = w2.next_timeout or { u64(0) }
			utp_loopback_send(socket, addr, w2)
			replied = true
		}
	}
}

// utp_loopback_listen binds the first free port in a small loopback range.
// net.UdpConn has no local-address getter, so the harness cannot ask the
// OS for an ephemeral port it can then hand to the client.
fn utp_loopback_listen() !(&net.UdpConn, int) {
	for candidate in 27183 .. 27193 {
		if s := net.listen_udp('127.0.0.1:${candidate}') {
			return s, candidate
		}
	}
	return error('no loopback UDP port available in 27183..27193')
}

fn test_utp_loopback_handshake_and_payload() {
	if os.getenv('FLUXDL_UTP_LOOPBACK') == '' {
		return
	}
	info_hash := []u8{len: 20, init: u8(index + 1)}
	mut sock, port := utp_loopback_listen() or {
		assert false, err.msg()
		return
	}
	spawn utp_loopback_server(sock, info_hash)
	mut conn := handshake_utp(Peer{ ip: '127.0.0.1', port: port }, info_hash, '-FLUX01-000000000000') or {
		assert false, 'uTP loopback dial failed: ${err.msg()}'
		return
	}
	mut payload := []u8{len: 5000}
	conn.read_exact(mut payload) or {
		assert false, 'uTP loopback payload read failed: ${err.msg()}'
		return
	}
	assert payload == utp_test_pattern(5000), 'loopback payload must arrive byte-exact and in order'
	conn.close()
	sock.close() or {}
}
