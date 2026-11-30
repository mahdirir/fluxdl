// wire.v - adapters that let uTP and encrypted streams use the same BitTorrent
// handshake and message loop as TCP. No socket is opened here: the transports
// are created by the client behind an explicit option.
module torrent

struct UtpWire {
mut:
	conn    &UtpConn
	pending []u8
}

fn (mut w UtpWire) read(mut buf []u8) !int {
	if w.pending.len == 0 {
		w.pending = w.conn.recv() or { return error('torrent: uTP read failed') }
		if w.pending.len == 0 {
			return 0
		}
	}
	n := if buf.len < w.pending.len { buf.len } else { w.pending.len }
	for i := 0; i < n; i++ {
		buf[i] = w.pending[i]
	}
	w.pending = w.pending[n..]
	return n
}

fn (mut w UtpWire) write(data []u8) ! {
	w.conn.send(data)!
}

fn (mut w UtpWire) close() {
	w.conn.close()
}

struct MseWire {
mut:
	conn &MseConn
}

fn (mut w MseWire) read(mut buf []u8) !int {
	return w.conn.read(mut buf)
}

fn (mut w MseWire) write(data []u8) ! {
	w.conn.write(data)!
}

fn (mut w MseWire) close() {
	w.conn.close()
}

// handshake_over runs the 68-byte BitTorrent handshake over any Wire. The
// extension bit is advertised exactly as it is on TCP, so magnets and PEX keep
// working over an encrypted or uTP stream.
fn handshake_over(info_hash []u8, peer_id string, mut wire Wire) !&Conn {
	if info_hash.len != 20 || peer_id.len != 20 {
		return error('torrent: info_hash and peer_id must be 20 bytes')
	}
	mut msg := []u8{}
	msg << u8(19)
	msg << 'BitTorrent protocol'.bytes()
	reserved := negotiated_reserved(false)
	msg << reserved
	msg << info_hash
	msg << peer_id.bytes()
	wire.write(msg)!

	mut reply := []u8{len: 68}
	mut got := 0
	for got < 68 {
		mut slice := unsafe { reply[got..] }
		n := wire.read(mut slice) or { return error('torrent: peer closed during handshake') }
		if n <= 0 {
			return error('torrent: peer closed during handshake')
		}
		got += n
	}
	if reply[0] != u8(19) || reply[1..20].bytestr() != 'BitTorrent protocol' {
		return error('torrent: bad handshake')
	}
	if reply[28..48].bytestr() != info_hash.bytestr() {
		return error('torrent: peer info_hash mismatch')
	}
	mut conn := &Conn{ conn: unsafe { nil } }
	conn.wire = wire
	conn.wire_set = true
	return conn
}

// handshake_utp opens a BEP 29 stream and completes the BitTorrent handshake
// over it. It is opt-in; TCP remains the default.
pub fn handshake_utp(peer Peer, info_hash []u8, peer_id string) !&Conn {
	mut conn := dial_utp(peer, 10000) or {
		return error('torrent: uTP dial failed: ${err.msg()}')
	}
	// Delay-based control and the autonomous retransmit pump are opt-in. Enable
	// both here so the uTP path uses the features this tree ships; the pump is
	// driven from recv()/send(), so no background goroutine is required.
	conn.enable_delay_control()
	conn.enable_auto_retransmit()
	return handshake_over(info_hash, peer_id, mut &UtpWire{ conn: conn })
}

// handshake_encrypted opens an MSE/PE-obfuscated stream, then completes the
// BitTorrent handshake inside it. Obfuscation is not privacy: see encryption.v.
pub fn handshake_encrypted(peer Peer, info_hash []u8, peer_id string) !&Conn {
	conn := dial_encrypted(peer, info_hash) or {
		return error('torrent: encrypted dial failed: ${err.msg()}')
	}
	return handshake_over(info_hash, peer_id, mut &MseWire{ conn: conn })
}
