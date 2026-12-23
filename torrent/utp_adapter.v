// utp_adapter.v - blocking byte-stream adapter over net.utp (BEP 29).
//
// The transport core lives in vlib/net/utp: a caller-driven Conn with no
// socket and no clock of its own. This file owns everything around it that
// fluxdl's Wire interface needs - the UDP socket, a monotonic microsecond
// clock, flushing every Output's datagrams, and pumping poll/tick at the
// Output deadline so retransmissions and SYN retries fire while idle.
// dial_utp_socket is the only place a uTP socket is opened; tests never
// call it (the gated loopback test drives the same pump over 127.0.0.1).
module torrent

import crypto.rand
import net
import net.utp
import time

// One blocking operation gets this long to make progress before the peer is
// treated as dead. It matches the 10 s read timeout the previous socket
// implementation used, so a silent peer is skipped by the swarm loop after
// the same idle gap as a stalled TCP peer.
const utp_op_timeout_us = u64(10_000_000)

// Largest UDP payload a peer may send us. Matches net.utp's default
// max_receive_packet_size, so one reused buffer holds any accepted datagram.
const utp_recv_buffer_len = 65507

// utp_monotonic clamps a wall-clock reading so the sequence handed to
// net.utp never goes backwards: net.utp rejects a backwards clock, and wall
// clocks step (NTP corrections, suspend/resume). Equal readings pass.
fn utp_monotonic(last u64, wall u64) u64 {
	if wall > last {
		return wall
	}
	return last
}

// UtpSocket couples one net.utp client Conn to its UDP socket. All Conn
// calls are serialized through the mut methods here; nothing else touches
// the Conn, its clock, or its timer.
struct UtpSocket {
mut:
	udp          &net.UdpConn
	conn         utp.Conn
	buf          []u8
	last_now     u64
	next_timeout ?u64
	failed       string
	closed       bool
}

fn (mut s UtpSocket) now() u64 {
	s.last_now = utp_monotonic(s.last_now, u64(time.now().unix_micro()))
	return s.last_now
}

// note_output records the timer from an Output and turns terminal events
// into the error every later operation returns. EOF is not terminal here:
// buffered bytes may still be readable after it.
fn (mut s UtpSocket) note_output(output &utp.Output) {
	s.next_timeout = output.next_timeout
	for event in output.events {
		match event {
			.reset {
				s.failed = 'torrent: uTP peer reset the connection'
			}
			.timed_out {
				s.failed = 'torrent: uTP connection timed out'
			}
			else {}
		}
	}
}

// flush sends every datagram an Output produced, in order. Dropping one
// would stall the connection silently (ACKs and window updates travel in
// these datagrams), so a failed write is returned, never skipped.
fn (mut s UtpSocket) flush(output &utp.Output) ! {
	s.note_output(output)
	for datagram in output.outgoing {
		s.udp.write(datagram)!
	}
}

// pump waits for at most one step: the earlier of the connection timer and
// the caller's deadline. A due timer ticks immediately; a socket read that
// times out at the timer also ticks. Invalid datagrams are discarded
// (net.utp permits the caller to drop them) and the caller retries.
fn (mut s UtpSocket) pump(deadline u64) ! {
	if s.failed != '' {
		return error(s.failed)
	}
	if s.closed {
		return error('torrent: uTP connection is closed')
	}
	mut now := s.now()
	if nt := s.next_timeout {
		if now >= nt {
			mut out := s.conn.tick(now)!
			s.flush(&out)!
			return
		}
	}
	if now >= deadline {
		return error('torrent: uTP operation timed out')
	}
	mut wait_us := deadline - now
	if nt := s.next_timeout {
		if nt > now && nt - now < wait_us {
			wait_us = nt - now
		}
	}
	mut wait_ms := (wait_us + 999) / 1000
	if wait_ms == 0 {
		wait_ms = 1
	}
	s.udp.set_read_timeout(time.Duration(wait_ms) * time.millisecond)
	n, _ := s.udp.read(mut s.buf) or {
		now = s.now()
		if now >= deadline {
			return error('torrent: uTP operation timed out')
		}
		if nt := s.next_timeout {
			if now >= nt {
				mut out := s.conn.tick(now)!
				s.flush(&out)!
				return
			}
		}
		return err
	}
	if n == 0 {
		return
	}
	datagram := s.buf[..n].clone()
	mut out := s.conn.poll(datagram, s.now()) or { return }
	s.flush(&out)!
}

// read_bytes fills buf from the byte stream, pumping until data arrives,
// the peer half-closes (returns 0 at EOF), the connection fails, or the
// operation deadline passes. Every read result's Output is flushed, even
// when it carries only a receive-window update.
fn (mut s UtpSocket) read_bytes(mut buf []u8) !int {
	if buf.len == 0 {
		return 0
	}
	if s.failed != '' {
		return error(s.failed)
	}
	if s.closed {
		return error('torrent: uTP connection is closed')
	}
	deadline := s.now() + utp_op_timeout_us
	for {
		mut result := s.conn.read(buf.len, s.now())!
		s.flush(&result.output)!
		if result.data.len > 0 {
			for i := 0; i < result.data.len; i++ {
				buf[i] = result.data[i]
			}
			return result.data.len
		}
		if result.eof {
			return 0
		}
		if s.failed != '' {
			return error(s.failed)
		}
		if s.now() >= deadline {
			return error('torrent: uTP read timed out')
		}
		s.pump(deadline)!
	}
}

// write_bytes accepts all of data into the stream. net.utp's write copies
// into a bounded queue and refuses, consuming nothing, when the queue plus
// in-flight bytes cannot hold the chunk; the retry pumps inbound ACKs
// until space frees or the deadline passes. Chunking bounds one refusal to
// a chunk, so a write larger than the send buffer still completes.
fn (mut s UtpSocket) write_bytes(data []u8) ! {
	if s.failed != '' {
		return error(s.failed)
	}
	if s.closed {
		return error('torrent: uTP connection is closed')
	}
	if data.len == 0 {
		return
	}
	deadline := s.now() + utp_op_timeout_us
	mut offset := 0
	for offset < data.len {
		chunk_len := if data.len - offset > 65536 { 65536 } else { data.len - offset }
		// net.utp copies the chunk before returning, so sharing the
		// caller's slice for the duration of the call is safe.
		chunk := unsafe { data[offset..offset + chunk_len] }
		mut out := s.conn.write(chunk, s.now()) or {
			if s.conn.state() !in [.syn_sent, .connected] {
				return err
			}
			if s.now() >= deadline {
				return error('torrent: uTP write timed out')
			}
			s.pump(deadline)!
			continue
		}
		s.flush(&out)!
		if s.failed != '' {
			return error(s.failed)
		}
		offset += chunk_len
	}
}

// close_conn makes one best-effort attempt to flush the FIN, then closes
// the socket immediately. Wire.close has no half-close and the swarm closes
// connections in a loop, so the graceful-draining state net.utp offers is
// deliberately not waited out; dropping the socket matches the behaviour
// of the uTP implementation this replaced.
fn (mut s UtpSocket) close_conn() {
	if s.closed {
		return
	}
	s.closed = true
	if s.failed == '' && s.conn.state() == .connected {
		if mut out := s.conn.close(s.now()) {
			s.flush(&out) or {}
		}
	}
	s.udp.close() or {}
}

// dial_utp_socket performs the BEP 29 SYN exchange against peer, bounded by
// timeout_ms. It is the only place a uTP socket is opened.
fn dial_utp_socket(peer Peer, timeout_ms int) !&UtpSocket {
	id_bytes := rand.bytes(2) or { return error('torrent: cannot create uTP connection id') }
	recv_id := (u16(id_bytes[0]) << 8) | u16(id_bytes[1])
	mut client := utp.new_client(recv_id, utp.Config{ max_receive_packet_size: utp_recv_buffer_len })!
	socket := net.dial_udp('${peer.ip}:${peer.port}')!
	mut s := &UtpSocket{
		udp:  socket
		conn: client
		buf:  []u8{len: utp_recv_buffer_len}
	}
	mut start_out := s.conn.start(s.now()) or {
		socket.close() or {}
		return err
	}
	s.flush(&start_out) or {
		socket.close() or {}
		return err
	}
	budget_ms := if timeout_ms > 0 { u64(timeout_ms) } else { u64(10000) }
	deadline := s.now() + budget_ms * 1000
	for s.conn.state() != .connected {
		if s.failed != '' {
			socket.close() or {}
			return error(s.failed)
		}
		if s.now() >= deadline {
			socket.close() or {}
			return error('torrent: uTP dial timed out')
		}
		s.pump(deadline) or {
			socket.close() or {}
			return err
		}
	}
	return s
}
