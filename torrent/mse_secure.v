// mse_secure.v - authenticated-encrypted peer stream, built on the DH helpers
// in encryption.v but replacing SHA-1/RC4 obfuscation with HKDF-SHA256 and
// AES-256-GCM.
//
// WHAT THIS IS
// ------------
// A non-standard, opt-in transport for peers that both run this code. It is
// NOT interoperable with stock MSE/PHE peers: see encryption.v for that
// obfuscation-only handshake. The BitTorrent handshake and message loop travel
// unchanged inside length-prefixed AES-GCM frames, so the stream satisfies the
// Wire interface in peer.v and needs no changes to Conn.
//
// WHAT IT AUTHENTICATES (AND WHAT IT DOES NOT)
// --------------------------------------------
// The only shared secret in a BitTorrent swarm is the 20-byte info hash. It is
// used as the HKDF salt and is carried, together with BOTH DH public keys, as
// AES-GCM associated data (the "transcript"). Consequences, stated plainly:
//
//   * A peer that does not know the info hash cannot produce a valid tag, and
//     substituting either public key changes the transcript and breaks the tag.
//   * Peer identity is the swarm info hash, NOT a PKI identity. In a public
//     swarm the info hash is derivable from the metainfo and is therefore
//     public. An on-path attacker who knows it can still relay (terminate both
//     DH exchanges with its own keys and re-encrypt both directions). The
//     transcript binding detects that attack only when the info hash is a
//     secret shared by legitimate peers (e.g. a private torrent).
//   * There is no certificate, no forward-secret long-term key and no
//     protection against a malicious peer that already possesses the info
//     hash. This is a privacy upgrade over RC4 obfuscation, not a replacement
//     for TLS with peer authentication.
//
// All derivation, framing, encryption and decryption helpers below are pure:
// no sockets, no http/net and no time. Sockets exist only in dial_mse_secure
// and MseSecureConn, which tests never construct.
module torrent

import crypto.aes
import crypto.hkdf
import crypto.rand
import crypto.sha256
import net
import time

pub const mse_secure_key_len = 32
pub const mse_secure_nonce_len = aes.gcm_nonce_size
pub const mse_secure_tag_len = aes.gcm_tag_size
pub const mse_secure_marker_len = 16
pub const mse_secure_hash_len = 20
pub const mse_secure_handshake_len = mse_secure_nonce_len + mse_secure_marker_len + mse_secure_hash_len + mse_secure_tag_len
// A little more than the peer wire protocol's largest message, plus framing.
pub const mse_secure_max_frame = 1024 * 1024 + 64
pub const mse_secure_context = 'fluxdl-mse-secure-v1'
pub const mse_secure_initiator_marker = 'fluxdl-mse-init-'
pub const mse_secure_responder_marker = 'fluxdl-mse-resp-'

// mse_secure_hkdf is the single HKDF-SHA256 primitive used by this module.
// Kept public and unmodified by callers so it can be checked against RFC 5869.
pub fn mse_secure_hkdf(ikm []u8, salt []u8, info string, key_len int) ![]u8 {
	return hkdf.key(sha256.new, ikm, salt, info, key_len)
}

// MseSecureKeys is the output of the pure derivation step. c2s encrypts
// initiator->responder traffic; s2c encrypts the reverse direction. transcript
// is the AAD bound into every frame.
pub struct MseSecureKeys {
pub:
	session    []u8
	c2s        []u8
	s2c        []u8
	transcript []u8
}

// mse_secure_transcript binds the two DH public keys and the swarm to the
// session. Any change to any of the three changes every GCM tag.
pub fn mse_secure_transcript(info_hash []u8, initiator_public []u8, responder_public []u8) ![]u8 {
	if info_hash.len != mse_secure_hash_len || initiator_public.len != mse_key_len || responder_public.len != mse_key_len {
		return error('torrent: MSE secure transcript needs a 20-byte info hash and two ${mse_key_len}-byte public keys')
	}
	mut out := []u8{cap: mse_secure_hash_len + 2 * mse_key_len}
	out << info_hash
	out << initiator_public
	out << responder_public
	return out
}

// derive_mse_secure_keys turns a DH shared secret into role-separated AES keys.
// The info hash is the HKDF salt (swarm binding); the context strings give
// domain and direction separation. Nothing here depends on the ephemeral
// randomness of the session except through the inputs passed in.
pub fn derive_mse_secure_keys(shared_secret []u8, info_hash []u8, initiator_public []u8, responder_public []u8) !MseSecureKeys {
	if shared_secret.len != mse_key_len {
		return error('torrent: MSE secure shared secret must be ${mse_key_len} bytes')
	}
	if info_hash.len != mse_secure_hash_len {
		return error('torrent: MSE secure needs a 20-byte info hash')
	}
	if initiator_public.len != mse_key_len || responder_public.len != mse_key_len {
		return error('torrent: MSE secure public keys must be ${mse_key_len} bytes')
	}
	session := mse_secure_hkdf(shared_secret, info_hash, mse_secure_context, mse_secure_key_len) or {
		return err
	}
	c2s := mse_secure_hkdf(session, [], '${mse_secure_context}/c2s', mse_secure_key_len) or {
		return err
	}
	s2c := mse_secure_hkdf(session, [], '${mse_secure_context}/s2c', mse_secure_key_len) or {
		return err
	}
	transcript := mse_secure_transcript(info_hash, initiator_public, responder_public) or {
		return err
	}
	return MseSecureKeys{
		session:    session
		c2s:        c2s
		s2c:        s2c
		transcript: transcript
	}
}

fn mse_secure_build_handshake(key []u8, transcript []u8, nonce []u8, marker string, info_hash []u8) ![]u8 {
	if key.len != mse_secure_key_len {
		return error('torrent: MSE secure handshake key must be ${mse_secure_key_len} bytes')
	}
	if nonce.len != mse_secure_nonce_len {
		return error('torrent: MSE secure nonce must be ${mse_secure_nonce_len} bytes')
	}
	if info_hash.len != mse_secure_hash_len {
		return error('torrent: MSE secure handshake needs a 20-byte info hash')
	}
	mut aead := aes.new_aes_gcm(key) or { return err }
	mut plain := marker.bytes()
	plain << info_hash
	ct := aead.encrypt(plain, nonce, transcript) or { return err }
	mut frame := nonce.clone()
	frame << ct
	return frame
}

fn mse_secure_parse_handshake(key []u8, transcript []u8, frame []u8, marker string) ![]u8 {
	if frame.len != mse_secure_handshake_len {
		return error('torrent: MSE secure handshake frame length ${frame.len} != ${mse_secure_handshake_len}')
	}
	if key.len != mse_secure_key_len {
		return error('torrent: MSE secure handshake key must be ${mse_secure_key_len} bytes')
	}
	nonce := frame[..mse_secure_nonce_len]
	mut aead := aes.new_aes_gcm(key) or { return err }
	plain := aead.decrypt(frame[mse_secure_nonce_len..], nonce, transcript) or { return err }
	if plain.len != mse_secure_marker_len + mse_secure_hash_len {
		return error('torrent: MSE secure handshake plaintext length ${plain.len}')
	}
	// The marker is a second, explicit check that the right role answered.
	if plain[..mse_secure_marker_len].bytestr() != marker {
		return error('torrent: MSE secure handshake marker mismatch')
	}
	return plain[mse_secure_marker_len..].clone()
}

// The initiator frame is encrypted with c2s and parsed by the responder.
pub fn build_mse_secure_initiator_frame(keys &MseSecureKeys, nonce []u8, info_hash []u8) ![]u8 {
	return mse_secure_build_handshake(keys.c2s, keys.transcript, nonce, mse_secure_initiator_marker, info_hash)
}

pub fn parse_mse_secure_initiator_frame(keys &MseSecureKeys, frame []u8) ![]u8 {
	return mse_secure_parse_handshake(keys.c2s, keys.transcript, frame, mse_secure_initiator_marker)
}

// The responder frame is encrypted with s2c and parsed by the initiator. The
// same transcript is used in both directions, so a substituted public key is
// rejected by whichever side parses first.
pub fn build_mse_secure_responder_frame(keys &MseSecureKeys, nonce []u8, info_hash []u8) ![]u8 {
	return mse_secure_build_handshake(keys.s2c, keys.transcript, nonce, mse_secure_responder_marker, info_hash)
}

pub fn parse_mse_secure_responder_frame(keys &MseSecureKeys, frame []u8) ![]u8 {
	return mse_secure_parse_handshake(keys.s2c, keys.transcript, frame, mse_secure_responder_marker)
}

// mse_secure_nonce is a 12-byte GCM nonce: a one-byte direction tag followed
// by an 8-byte big-endian sequence number. The two directions already have
// distinct keys; the tag is defence in depth against nonce reuse if a caller
// accidentally shares a key.
fn mse_secure_nonce(direction u8, seq u64) []u8 {
	mut nonce := []u8{len: mse_secure_nonce_len}
	nonce[0] = direction
	for i := 0; i < 8; i++ {
		nonce[mse_secure_nonce_len - 1 - i] = u8(seq >> (8 * u32(i)))
	}
	return nonce
}

// MseSecureSession is a pure, stateful frame codec. It holds no socket, so the
// same code is used by MseSecureConn and by offline tests.
pub struct MseSecureSession {
mut:
	write_aead &aes.AesGcm
	read_aead  &aes.AesGcm
	transcript []u8
	write_dir  u8
	read_dir   u8
	write_seq  u64
	read_seq   u64
}

pub fn new_mse_secure_session(keys &MseSecureKeys, initiator bool) !MseSecureSession {
	write_key := if initiator { keys.c2s } else { keys.s2c }
	read_key := if initiator { keys.s2c } else { keys.c2s }
	return MseSecureSession{
		write_aead: aes.new_aes_gcm(write_key) or { return err }
		read_aead:  aes.new_aes_gcm(read_key) or { return err }
		transcript: keys.transcript.clone()
		write_dir:  if initiator { 0 } else { 1 }
		read_dir:   if initiator { 1 } else { 0 }
	}
}

// seal returns a complete framed packet: 4-byte big-endian payload length,
// 12-byte nonce, ciphertext and 16-byte GCM tag.
pub fn (mut s MseSecureSession) seal(plaintext []u8) ![]u8 {
	if plaintext.len > mse_secure_max_frame - mse_secure_nonce_len - mse_secure_tag_len - 4 {
		return error('torrent: MSE secure plaintext too large')
	}
	nonce := mse_secure_nonce(s.write_dir, s.write_seq)
	ct := s.write_aead.encrypt(plaintext, nonce, s.transcript) or { return err }
	s.write_seq++
	mut frame := []u8{cap: 4 + nonce.len + ct.len}
	mse_put_be32(mut frame, u32(nonce.len + ct.len))
	frame << nonce
	frame << ct
	return frame
}

// open authenticates a complete framed packet, rejects a replayed or
// out-of-order nonce, and returns the plaintext. It is pure apart from the
// read-sequence counter held by the session.
pub fn (mut s MseSecureSession) open(frame []u8) ![]u8 {
	if frame.len < 4 {
		return error('torrent: MSE secure frame shorter than its length prefix')
	}
	total := int(mse_be32(frame[..4]))
	if total <= mse_secure_nonce_len + mse_secure_tag_len || total > mse_secure_max_frame {
		return error('torrent: MSE secure frame length ${total} out of range')
	}
	if frame.len != 4 + total {
		return error('torrent: MSE secure frame length ${frame.len} != ${4 + total}')
	}
	nonce := frame[4..4 + mse_secure_nonce_len]
	expected := mse_secure_nonce(s.read_dir, s.read_seq)
	if nonce.bytestr() != expected.bytestr() {
		return error('torrent: MSE secure nonce mismatch (replay or reorder)')
	}
	plain := s.read_aead.decrypt(frame[4 + mse_secure_nonce_len..], nonce, s.transcript) or {
		return err
	}
	s.read_seq++
	return plain
}

// MseSecureConn is the socket half. Tests never construct one; all of its
// crypto is delegated to the pure MseSecureSession above.
pub struct MseSecureConn {
mut:
	socket  &net.TcpConn
	session MseSecureSession
	pending []u8
}

// dial_mse_secure runs the DH exchange plus the two authenticated handshake
// frames. The returned stream already satisfies the Wire interface in peer.v.
pub fn dial_mse_secure(peer Peer, info_hash []u8) !&MseSecureConn {
	if info_hash.len != mse_secure_hash_len {
		return error('torrent: MSE secure needs a 20-byte info hash')
	}
	socket := net.dial_tcp('${peer.ip}:${peer.port}') or { return err }
	socket.set_read_timeout(10 * time.second)
	keypair := new_dh_keypair() or { return err }
	pad := rand.bytes(64) or { return error('torrent: cannot generate MSE secure padding') }
	step1 := encode_dh_handshake(keypair.public, pad) or { return err }
	socket.write(step1) or { return err }
	mut buf := []u8{len: mse_max_padding + mse_key_len}
	n := mse_read(socket, mut buf, mse_key_len) or { return err }
	peer_hs := parse_dh_handshake(buf[..n]) or { return err }
	shared := dh_shared_secret(&keypair, peer_hs.public_key) or { return err }
	keys := derive_mse_secure_keys(shared, info_hash, keypair.public, peer_hs.public_key) or {
		return err
	}
	nonce := rand.bytes(mse_secure_nonce_len) or { return error('torrent: cannot generate MSE secure nonce') }
	frame := build_mse_secure_initiator_frame(&keys, nonce, info_hash) or { return err }
	socket.write(frame) or { return err }
	mut reply := []u8{len: mse_secure_handshake_len}
	n2 := mse_read(socket, mut reply, mse_secure_handshake_len) or { return err }
	got := parse_mse_secure_responder_frame(&keys, reply[..n2]) or { return err }
	if got.bytestr() != info_hash.bytestr() {
		return error('torrent: MSE secure peer info hash mismatch')
	}
	return &MseSecureConn{
		socket:  socket
		session: new_mse_secure_session(&keys, true) or { return err }
	}
}

pub fn (mut c MseSecureConn) write(data []u8) ! {
	frame := c.session.seal(data) or { return err }
	c.socket.write(frame) or { return err }
}

pub fn (mut c MseSecureConn) read(mut buf []u8) !int {
	for c.pending.len == 0 {
		mut lenbuf := []u8{len: 4}
		n := mse_read(c.socket, mut lenbuf, 4) or { return err }
		if n < 4 {
			return error('torrent: peer closed during MSE secure read')
		}
		total := int(mse_be32(lenbuf))
		if total <= mse_secure_nonce_len + mse_secure_tag_len || total > mse_secure_max_frame {
			return error('torrent: MSE secure frame length ${total} out of range')
		}
		mut wire := []u8{len: total}
		mse_read(c.socket, mut wire, total) or { return err }
		c.pending = c.session.open(wire) or { return err }
	}
	count := if buf.len < c.pending.len { buf.len } else { c.pending.len }
	for i := 0; i < count; i++ {
		buf[i] = c.pending[i]
	}
	c.pending = c.pending[count..]
	return count
}

pub fn (mut c MseSecureConn) close() {
	c.socket.close() or {}
}

// handshake_mse_secure is the integration point for client.v. It completes the
// authenticated transport handshake and then runs the ordinary 68-byte
// BitTorrent handshake over it, exactly as handshake_encrypted does.
pub fn handshake_mse_secure(peer Peer, info_hash []u8, peer_id string) !&Conn {
	mut conn := dial_mse_secure(peer, info_hash) or {
		return error('torrent: MSE secure dial failed: ${err.msg()}')
	}
	return handshake_over(info_hash, peer_id, mut conn)
}
