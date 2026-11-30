// utp.v - BEP 29 uTP framing over UDP, usable as an alternative to TCP for
// peer connections. All encode/decode helpers and the reliability state
// machines (utp_state.v) are pure; the only socket code is behind
// dial_utp/UtpConn, which tests never call.
//
// Scope of this implementation: the version 1 fixed header (20 bytes), the
// linked extension chain, in-order reassembly with a bounded out-of-order
// buffer, selective ACKs (extension type 1), retransmission on timeout with
// exponential backoff, a window-based congestion controller with slow start
// and congestion avoidance, plus an opt-in LEDBAT delay controller and an
// opt-in bounded autonomous retransmit loop. A single datagram is still
// capped at utp_default_mtu bytes, so it is not a drop-in replacement for
// libutp for large piece blocks. See the README/ROADMAP integration notes
// before enabling it by default for swarm traffic.
module torrent

import crypto.rand
import net
import time

pub const utp_version = u8(1)
pub const utp_st_data = u8(0)
pub const utp_st_fin = u8(1)
pub const utp_st_state = u8(2)
pub const utp_st_reset = u8(3)
pub const utp_st_syn = u8(4)
pub const utp_header_len = 20
pub const utp_default_window = u32(1024 * 1024)

pub struct UtpExtension {
pub:
	kind u8
	data []u8
}

pub struct UtpPacket {
pub:
	typ            u8
	version        u8
	connection_id  u16
	timestamp_diff u32
	window_size    u32
	seq_nr         u16
	ack_nr         u16
	payload        []u8
pub mut:
	// V 0.5.2 treats pub: fields as immutable; ACK builders need to append,
	// and senders need to stamp the v1 timestamp.
	timestamp  u32
	extensions []UtpExtension
}

fn utp_be16(data []u8) u16 {
	return (u16(data[0]) << 8) | u16(data[1])
}

fn utp_put_be16(mut out []u8, value u16) {
	out << u8(value >> 8)
	out << u8(value)
}

fn utp_be32(data []u8) u32 {
	return (u32(data[0]) << 24) | (u32(data[1]) << 16) | (u32(data[2]) << 8) | u32(data[3])
}

fn utp_put_be32(mut out []u8, value u32) {
	out << u8(value >> 24)
	out << u8(value >> 16)
	out << u8(value >> 8)
	out << u8(value)
}

// encode_utp_packet writes the BEP 29 v1 header followed by the extension
// chain and payload. The first extension type lives in header byte 1; each
// chain entry is [next_type, len, data] and the chain ends with next_type 0.
pub fn encode_utp_packet(packet &UtpPacket) ![]u8 {
	if packet.version != utp_version {
		return error('torrent: unsupported uTP version ${packet.version}')
	}
	if packet.typ > utp_st_syn {
		return error('torrent: invalid uTP packet type ${packet.typ}')
	}
	mut out := []u8{}
	out << (packet.typ << 4) | (packet.version & 0x0f)
	out << if packet.extensions.len > 0 { packet.extensions[0].kind } else { u8(0) }
	utp_put_be16(mut out, packet.connection_id)
	utp_put_be32(mut out, packet.timestamp)
	utp_put_be32(mut out, packet.timestamp_diff)
	utp_put_be32(mut out, packet.window_size)
	utp_put_be16(mut out, packet.seq_nr)
	utp_put_be16(mut out, packet.ack_nr)
	for i, ext in packet.extensions {
		if ext.data.len > 255 {
			return error('torrent: uTP extension ${ext.kind} exceeds 255 bytes')
		}
		next := if i + 1 < packet.extensions.len { packet.extensions[i + 1].kind } else { u8(0) }
		out << next
		out << u8(ext.data.len)
		out << ext.data
	}
	out << packet.payload
	return out
}

// decode_utp_packet parses a complete UDP datagram. It rejects short
// headers, unknown versions/types and truncated extension chains, returning
// an error rather than a half-parsed packet.
pub fn decode_utp_packet(data []u8) !UtpPacket {
	if data.len < utp_header_len {
		return error('torrent: short uTP header ${data.len}')
	}
	version := data[0] & 0x0f
	typ := data[0] >> 4
	if version != utp_version {
		return error('torrent: unsupported uTP version ${version}')
	}
	if typ > utp_st_syn {
		return error('torrent: invalid uTP packet type ${typ}')
	}
	mut extensions := []UtpExtension{}
	mut kind := data[1]
	mut offset := utp_header_len
	for kind != 0 {
		if extensions.len >= 16 {
			return error('torrent: too many uTP extensions')
		}
		if offset + 2 > data.len {
			return error('torrent: truncated uTP extension header')
		}
		next := data[offset]
		length := int(data[offset + 1])
		offset += 2
		if offset + length > data.len {
			return error('torrent: truncated uTP extension data')
		}
		extensions << UtpExtension{ kind: kind, data: data[offset..offset + length].clone() }
		offset += length
		kind = next
	}
	// `data` outlives this call in the channel path; share it like peer.v
	// shares piece blocks, so a full window is not copied on every packet.
	return UtpPacket{
		typ:            typ
		version:        version
		connection_id:  utp_be16(data[2..4])
		timestamp:      utp_be32(data[4..8])
		timestamp_diff: utp_be32(data[8..12])
		window_size:    utp_be32(data[12..16])
		seq_nr:         utp_be16(data[16..18])
		ack_nr:         utp_be16(data[18..20])
		extensions:     extensions
		payload:        unsafe { data[offset..] }
	}
}

pub fn new_utp_syn(connection_id u16, seq_nr u16) UtpPacket {
	return UtpPacket{
		typ:           utp_st_syn
		version:       utp_version
		connection_id: connection_id
		window_size:   utp_default_window
		seq_nr:        seq_nr
	}
}

pub fn new_utp_state(connection_id u16, seq_nr u16, ack_nr u16, window_size u32) UtpPacket {
	return UtpPacket{
		typ:           utp_st_state
		version:       utp_version
		connection_id: connection_id
		window_size:   window_size
		seq_nr:        seq_nr
		ack_nr:        ack_nr
	}
}

pub fn new_utp_data(connection_id u16, seq_nr u16, ack_nr u16, window_size u32, payload []u8) UtpPacket {
	return UtpPacket{
		typ:           utp_st_data
		version:       utp_version
		connection_id: connection_id
		window_size:   window_size
		seq_nr:        seq_nr
		ack_nr:        ack_nr
		payload:       payload
	}
}

// UtpConn is the socket half of the channel. It stamps outgoing packets with
// a microsecond clock so a peer can measure one-way delay, and it feeds the
// delay controller from the v1 timestamps it receives (or from an RTT proxy
// when they are zero). recv() keeps the reassembly state; send() records
// outstanding packets for the retransmission pump.
pub struct UtpConn {
mut:
	socket   &net.UdpConn
	send_id  u16
	recv_id  u16
	seq_nr   u16
	ack_nr   u16
	closed   bool
	receiver UtpReceiver
	sender   UtpSender
	pump     UtpRetransmitPump
}

// dial_utp performs the BEP 29 ST_SYN -> ST_STATE exchange. It is the only
// place in this file that opens a socket; tests never call it. The random
// connection id is the receive id, and send packets use id + 1 as required
// by the spec.
pub fn dial_utp(peer Peer, timeout_ms int) !&UtpConn {
	socket := net.dial_udp('${peer.ip}:${peer.port}')!
	socket.set_read_timeout(time.Duration(timeout_ms) * time.millisecond)
	id_bytes := rand.bytes(2) or { return error('torrent: cannot create uTP connection id') }
	recv_id := (u16(id_bytes[0]) << 8) | u16(id_bytes[1])
	syn := new_utp_syn(recv_id, 1)
	wire := encode_utp_packet(&syn) or { return err }
	socket.write(wire) or { return err }
	mut buf := []u8{len: 1500}
	n, _ := socket.read(mut buf) or { return err }
	reply := decode_utp_packet(buf[..n]) or { return err }
	if reply.typ != utp_st_state {
		return error('torrent: uTP SYN got type ${reply.typ}')
	}
	return &UtpConn{
		socket:   socket
		// The SYN carries recv_id; every packet we send afterwards uses
		// recv_id + 1, while replies from the peer keep the original id.
		send_id:  recv_id + 1
		recv_id:  recv_id
		seq_nr:   2
		ack_nr:   reply.seq_nr
		receiver: new_utp_receiver(reply.seq_nr, utp_receive_buffer_limit)
		// Our first data packet is seq 2, so seq 1 is the pre-send base.
		sender:   new_utp_sender(utp_default_mtu, utp_default_rto_ticks, 1)
		pump:     new_utp_retransmit_pump()
	}
}

fn utp_now_ticks() u64 {
	return u64(time.now().unix_milli())
}

fn utp_now_us() u64 {
	return u64(time.now().unix_micro())
}

// enable_delay_control opts into the LEDBAT window alongside cwnd. It is off
// by default so existing callers keep exactly the window-based behaviour.
pub fn (mut c UtpConn) enable_delay_control() {
	c.sender.enable_delay_control()
}

// enable_auto_retransmit opts into the bounded timer loop. recv() still pumps
// retransmissions either way; this only lets run_retransmit_loop start.
pub fn (mut c UtpConn) enable_auto_retransmit() {
	c.pump.enabled = true
}

// try_retransmit is the non-blocking pump called from send()/recv(): it never
// reads the socket, it only writes packets whose deadline has passed, driven
// by the pure sender.due_time calculation.
pub fn (mut c UtpConn) try_retransmit() !int {
	now := utp_now_ticks()
	if c.sender.inflight.len == 0 || c.sender.due_time(now) != 0 {
		return 0
	}
	mut sent := 0
	for p in c.sender.on_timeout(now) {
		mut packet := new_utp_data(c.send_id, p.seq_nr, c.ack_nr, u32(c.sender.effective_cwnd()), p.payload)
		packet.timestamp = utp_now_us()
		wire := encode_utp_packet(&packet) or { return err }
		c.socket.write(wire) or { return err }
		sent++
	}
	return sent
}

fn (mut c UtpConn) retransmit_due() ! {
	c.try_retransmit() or { return err }
}

// run_retransmit_loop is the autonomous pump: a deliberately bounded loop
// that sleeps for the pure due_time delay and retransmits one packet per
// round. It is inert unless enable_auto_retransmit() was called, and nothing
// spawns it in tests - the caller owns the goroutine if it wants one.
pub fn (mut c UtpConn) run_retransmit_loop(max_rounds int) !int {
	if !c.pump.enabled || c.closed || max_rounds <= 0 {
		return 0
	}
	mut done := 0
	for done < max_rounds && !c.closed {
		now := utp_now_ticks()
		wait := c.pump.wait_ms(now, &c.sender)
		if wait > 0 {
			time.sleep(time.Duration(wait) * time.millisecond)
		}
		if !c.pump.due(utp_now_ticks(), &c.sender) {
			break
		}
		sent := c.try_retransmit() or { return err }
		c.pump.record_round()
		done++
		if sent == 0 {
			break
		}
	}
	return done
}

// send_ack advertises the cumulative ACK plus the selective ACK bitfield for
// any packets still waiting in the receive buffer.
fn (mut c UtpConn) send_ack() ! {
	mut packet := new_utp_state(c.send_id, c.seq_nr, c.receiver.ack_nr, u32(c.receiver.remaining_bytes()))
	packet.timestamp = utp_now_us()
	if ext := c.receiver.sack_extension() {
		packet.extensions << ext
	}
	wire := encode_utp_packet(&packet) or { return err }
	c.socket.write(wire) or { return err }
}

pub fn (mut c UtpConn) send(payload []u8) ! {
	if c.closed {
		return error('torrent: uTP connection is closed')
	}
	if payload.len > utp_default_mtu {
		return error('torrent: uTP payload ${payload.len} exceeds one datagram')
	}
	c.retransmit_due() or { return err }
	if !c.sender.can_send() {
		return error('torrent: uTP congestion window is full')
	}
	mut packet := new_utp_data(c.send_id, c.seq_nr, c.receiver.ack_nr, u32(c.sender.effective_cwnd()), payload)
	packet.timestamp = utp_now_us()
	wire := encode_utp_packet(&packet) or { return err }
	c.socket.write(wire) or { return err }
	c.sender.on_send(c.seq_nr, payload, utp_now_ticks())
	c.seq_nr++
	c.ack_nr = c.receiver.ack_nr
}

pub fn (mut c UtpConn) recv() ![]u8 {
	if c.closed {
		return error('torrent: uTP connection is closed')
	}
	for {
		if ready := c.receiver.pop_ready() {
			return ready
		}
		c.try_retransmit() or { return err }
		mut buf := []u8{len: 1500}
		n, _ := c.socket.read(mut buf) or { return err }
		packet := decode_utp_packet(buf[..n]) or { return err }
		if packet.typ == utp_st_reset || packet.typ == utp_st_fin {
			c.closed = true
			return error('torrent: uTP peer closed the connection')
		}
		if packet.connection_id != c.recv_id {
			return error('torrent: uTP packet from another connection')
		}
		if packet.typ == utp_st_state {
			// Read the RTT before on_ack removes the acknowledged packet.
			now_ms := utp_now_ticks()
			rtt := c.sender.rtt_for_ack(packet.ack_nr, now_ms) or { 0 }
			c.sender.on_ack(packet.ack_nr, utp_sack_bitfield(&packet))
			delay_ms := utp_delay_sample(utp_now_us(), packet.timestamp, rtt)
			c.sender.on_delay_sample(delay_ms)
			continue
		}
		if packet.typ != utp_st_data {
			continue
		}
		c.receiver.on_data(packet.seq_nr, packet.payload)
		c.ack_nr = c.receiver.ack_nr
		c.send_ack() or { return err }
	}
}

pub fn (mut c UtpConn) close() {
	if c.closed {
		return
	}
	c.closed = true
	c.socket.close() or {}
}
