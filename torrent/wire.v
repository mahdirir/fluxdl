// wire.v - adapters that let uTP and encrypted streams use the same BitTorrent
// handshake and message loop as TCP. The transports are created by the client
// behind an explicit option; the uTP socket and its pump live in
// utp_adapter.v.
module torrent

struct UtpWire {
mut:
	sock &UtpSocket
}

fn (mut w UtpWire) read(mut buf []u8) !int {
	return w.sock.read_bytes(mut buf)
}

fn (mut w UtpWire) write(data []u8) ! {
	w.sock.write_bytes(data)!
}

fn (mut w UtpWire) close() {
	w.sock.close_conn()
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
// over it. It is opt-in; TCP remains the default. Delay-based control and
// retransmission are inseparable from net.utp itself; the adapter in
// utp_adapter.v drives its timer from the blocking Wire calls, so no
// background goroutine is required.
pub fn handshake_utp(peer Peer, info_hash []u8, peer_id string) !&Conn {
	mut sock := dial_utp_socket(peer, 10000) or {
		return error('torrent: uTP dial failed: ${err.msg()}')
	}
	return handshake_over(info_hash, peer_id, mut &UtpWire{ sock: sock })
}

// handshake_encrypted opens an MSE/PE-obfuscated stream, then completes the
// BitTorrent handshake inside it. Obfuscation is not privacy: see encryption.v.
pub fn handshake_encrypted(peer Peer, info_hash []u8, peer_id string) !&Conn {
	conn := dial_encrypted(peer, info_hash) or {
		return error('torrent: encrypted dial failed: ${err.msg()}')
	}
	return handshake_over(info_hash, peer_id, mut &MseWire{ conn: conn })
}
