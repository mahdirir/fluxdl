// mse_server.v - the incoming half of the MSE/PE-style handshake.
//
// encryption.v implements the initiator (steps 1-3 outbound, step 4 inbound).
// This file implements the responder: parse the peer's step 1/2 DH blob,
// derive the same two RC4 streams, verify their step 3 in the keyA stream and
// answer with step 4 in the keyB stream. All parsing and derivation are pure;
// only accept_encrypted* touch a socket and tests never call them.
//
// This is obfuscation, not privacy: see encryption.v. The plain BitTorrent
// handshake still runs inside the wrapper (handshake_over in wire.v).
module torrent

import crypto.rand
import net
import time

pub const mse_step1_quiet_timeout = 100 * time.millisecond
pub const mse_step3_header_len = 56
pub const mse_step3_max_len = mse_step3_header_len + 2 * 65535

// MseResponderState owns the two directional streams after the DH secret is
// known. read_stream is keyA (the initiator writes with it); write_stream is
// keyB (the initiator reads with it). Keeping them together is what lets the
// caller continue encrypting payload after step 4.
pub struct MseResponderState {
pub mut:
	secret       []u8
	skey         []u8
	read_stream  Rc4Stream
	write_stream Rc4Stream
}

// responder_state derives the responder's streams from a parsed peer public
// key and the info hash (the MSE shared secret). Pure: no socket, no entropy.
pub fn responder_state(keypair &DhKeypair, peer_public []u8, info_hash []u8) !MseResponderState {
	if info_hash.len != 20 {
		return error('torrent: MSE responder needs a 20-byte info hash')
	}
	secret := dh_shared_secret(keypair, peer_public) or { return err }
	mut read_stream := mse_stream(secret, info_hash, false) or { return err }
	mut write_stream := mse_stream(secret, info_hash, true) or { return err }
	return MseResponderState{
		secret:       secret
		skey:         info_hash.clone()
		read_stream:  read_stream
		write_stream: write_stream
	}
}

// mse_step3_pad_length peeks at the first 16 encrypted bytes with a throwaway
// keyA stream. The MSE step 3 layout is VC(8), crypto_provide(4), pad_c_len(2),
// pad_c(N), ia_len(2), IA -- so the first 16 bytes only reveal pad_c_len.
pub fn mse_step3_pad_length(head []u8, secret []u8, skey []u8) !int {
	if head.len < mse_step3_header_len {
		return error('torrent: short MSE step 3 header ${head.len}')
	}
	mut peek := mse_stream(secret, skey, false) or { return err }
	plain := peek.crypt(head[40..mse_step3_header_len])
	if plain[0..8].bytestr() != mse_vc().bytestr() {
		return error('torrent: MSE step 3 verification constant mismatch')
	}
	return int(mse_be16(plain[12..14]))
}

// mse_step3_length finishes the peek with the pad_c bytes and the ia_len field
// that follows them. Both argument slices are ciphertext; the real read_stream
// stays unconsumed for parse_initiator. Pure and independently testable.
pub fn mse_step3_length(head []u8, extra []u8, secret []u8, skey []u8) !int {
	pad_len := mse_step3_pad_length(head, secret, skey) or { return err }
	if extra.len < pad_len {
		return error('torrent: short MSE step 3 ia_len field ${extra.len}')
	}
	mut peek := mse_stream(secret, skey, false) or { return err }
	// The first 16 encrypted bytes already contain 2 bytes of pad_c, so the
	// ia_len field ends at absolute offset 16 + pad_len.
	mut all := peek.crypt(head[40..mse_step3_header_len])
	all << peek.crypt(extra[..pad_len])
	ia_len := int(mse_be16(all[14 + pad_len..16 + pad_len]))
	total := mse_step3_header_len + pad_len + ia_len
	if total > mse_step3_max_len {
		return error('torrent: MSE step 3 length ${total} exceeds ${mse_step3_max_len}')
	}
	return total
}

// complete_responder_handshake verifies the initiator's req1/req2 markers and
// its RC4 offer. A plaintext-only peer is rejected: this stream always
// encrypts payload and must not claim to have switched to plaintext.
pub fn complete_responder_handshake(mut state MseResponderState, step3 []u8) !MseInitiatorHandshake {
	hs := state.read_stream.parse_initiator(step3, state.secret, state.skey) or { return err }
	if hs.crypto_provide & mse_rc4 == 0 {
		return error('torrent: MSE initiator did not offer RC4')
	}
	return hs
}

// encode_step4 uses keyB, the same stream the initiator uses to read step 4.
pub fn (mut s MseResponderState) encode_step4(pad_d []u8) ![]u8 {
	return s.write_stream.encode_responder(mse_rc4, pad_d)
}

// read_step1 uses a short quiet window because the padding length is only
// known after the peer's whole step 1/2 blob has arrived. A timeout ends the
// window; other socket errors are real failures.
fn read_step1(socket &net.TcpConn) ![]u8 {
	mut buf := []u8{len: mse_max_padding + mse_key_len}
	mut got := 0
	socket.set_read_timeout(mse_step1_quiet_timeout)
	for got < buf.len {
		mut slice := unsafe { buf[got..] }
		mut timed_out := false
		n := socket.read(mut slice) or {
			if err.code() == net.err_timed_out_code {
				timed_out = true
				0
			} else {
				return err
			}
		}
		if timed_out || n <= 0 {
			break
		}
		got += n
	}
	socket.set_read_timeout(10 * time.second)
	if got < mse_key_len {
		return error('torrent: short inbound MSE DH handshake ${got}')
	}
	return buf[..got]
}

fn read_step3(socket &net.TcpConn, secret []u8, skey []u8) ![]u8 {
	mut head := []u8{len: mse_step3_header_len}
	mse_read(socket, mut head, mse_step3_header_len) or { return err }
	pad_len := mse_step3_pad_length(head, secret, skey) or { return err }
	mut extra := []u8{len: pad_len}
	mse_read(socket, mut extra, extra.len) or { return err }
	total := mse_step3_length(head, extra, secret, skey) or { return err }
	mut buf := []u8{len: total}
	for i, b in head {
		buf[i] = b
	}
	for i, b in extra {
		buf[mse_step3_header_len + i] = b
	}
	if total > mse_step3_header_len + extra.len {
		mut tail := unsafe { buf[mse_step3_header_len + extra.len..] }
		mse_read(socket, mut tail, tail.len) or { return err }
	}
	return buf
}

// MseServerStream is a Wire over an accepted, MSE-wrapped TCP connection.
// Any IA from step 3 is kept as already-decrypted pending bytes so the plain
// BitTorrent handshake cannot lose it.
pub struct MseServerStream {
mut:
	socket       &net.TcpConn
	read_stream  Rc4Stream
	write_stream Rc4Stream
	pending      []u8
}

pub fn (mut s MseServerStream) read(mut buf []u8) !int {
	if s.pending.len > 0 {
		n := if buf.len < s.pending.len { buf.len } else { s.pending.len }
		for i := 0; i < n; i++ {
			buf[i] = s.pending[i]
		}
		s.pending = s.pending[n..]
		return n
	}
	n := s.socket.read(mut buf) or { return err }
	if n > 0 {
		plain := s.read_stream.crypt(buf[..n])
		for i, b in plain {
			buf[i] = b
		}
	}
	return n
}

pub fn (mut s MseServerStream) write(data []u8) ! {
	wire := s.write_stream.crypt(data)
	s.socket.write(wire) or { return err }
}

pub fn (mut s MseServerStream) close() {
	s.socket.close() or {}
}

// accept_encrypted_on runs all four responder steps over an already accepted
// socket. It is the only function in this file that performs I/O.
pub fn accept_encrypted_on(socket &net.TcpConn, info_hash []u8) !&MseServerStream {
	if info_hash.len != 20 {
		return error('torrent: MSE needs a 20-byte info hash')
	}
	step1 := read_step1(socket) or {
		socket.close() or {}
		return err
	}
	dh := parse_dh_handshake(step1) or {
		socket.close() or {}
		return err
	}
	keypair := new_dh_keypair() or {
		socket.close() or {}
		return err
	}
	mut state := responder_state(&keypair, dh.public_key, info_hash) or {
		socket.close() or {}
		return err
	}
	step3 := read_step3(socket, state.secret, state.skey) or {
		socket.close() or {}
		return err
	}
	hs := complete_responder_handshake(mut state, step3) or {
		socket.close() or {}
		return err
	}
	pad_d := rand.bytes(16) or { []u8{} }
	step4 := state.encode_step4(pad_d) or {
		socket.close() or {}
		return err
	}
	socket.write(step4) or {
		socket.close() or {}
		return err
	}
	return &MseServerStream{
		socket:       socket
		read_stream:  state.read_stream
		write_stream: state.write_stream
		pending:      hs.ia.clone()
	}
}

pub fn accept_encrypted(listener &net.TcpListener, info_hash []u8) !&MseServerStream {
	socket := listener.accept() or { return err }
	return accept_encrypted_on(socket, info_hash)
}

// accept_encrypted_conn is the drop-in integration point: it finishes the
// plain BitTorrent handshake over the encrypted stream and returns a normal
// Conn for the existing peer loop.
pub fn accept_encrypted_conn(listener &net.TcpListener, info_hash []u8, peer_id string) !&Conn {
	mut stream := accept_encrypted(listener, info_hash) or { return err }
	return handshake_over(info_hash, peer_id, mut stream) or {
		stream.close()
		return err
	}
}
