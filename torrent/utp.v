// utp.v - minimal BEP 29 uTP framing over UDP, usable as an alternative to
// TCP for peer connections. All encode/decode helpers are pure; the only
// socket code is behind dial_utp/UtpConn, which tests never call.
//
// Scope of this implementation: the version 1 fixed header (20 bytes), the
// linked extension chain, and a stop-and-wait ST_SYN/ST_STATE/ST_DATA channel.
// It deliberately does NOT implement delay-based congestion control,
// retransmission, reordering or selective ACKs. That makes it usable as a
// lightweight control/data channel but not a drop-in replacement for libutp
// under loss. See README/ROADMAP integration notes before enabling it by
// default for swarm traffic.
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
	timestamp      u32
	timestamp_diff u32
	window_size    u32
	seq_nr         u16
	ack_nr         u16
	extensions     []UtpExtension
	payload        []u8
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

// UtpConn is the socket half of the channel. Timestamps are left at zero:
// they are only meaningful for congestion control, which this minimal
// implementation does not do.
pub struct UtpConn {
mut:
	socket  &net.UdpConn
	send_id u16
	recv_id u16
	seq_nr  u16
	ack_nr  u16
	closed  bool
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
		socket:  socket
		// The SYN carries recv_id; every packet we send afterwards uses
		// recv_id + 1, while replies from the peer keep the original id.
		send_id: recv_id + 1
		recv_id: recv_id
		seq_nr:  2
		ack_nr:  reply.seq_nr
	}
}

pub fn (mut c UtpConn) send(payload []u8) ! {
	if c.closed {
		return error('torrent: uTP connection is closed')
	}
	if payload.len > 1400 {
		return error('torrent: uTP payload ${payload.len} exceeds one datagram')
	}
	packet := new_utp_data(c.send_id, c.seq_nr, c.ack_nr, utp_default_window, payload)
	wire := encode_utp_packet(&packet) or { return err }
	c.socket.write(wire) or { return err }
	c.seq_nr++
}

pub fn (mut c UtpConn) recv() ![]u8 {
	if c.closed {
		return error('torrent: uTP connection is closed')
	}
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
	c.ack_nr = packet.seq_nr
	return packet.payload.clone()
}

pub fn (mut c UtpConn) close() {
	if c.closed {
		return
	}
	c.closed = true
	c.socket.close() or {}
}
