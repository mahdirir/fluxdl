// encryption.v - BitTorrent Message Stream Encryption (MSE/PHE) style
// handshake: Diffie-Hellman key agreement over the 768-bit safe prime from
// the MSE spec, SHA-1 key derivation and RC4 stream obfuscation.
//
// Deviation, stated explicitly: this is an MSE-style transport wrapper, not a
// complete privacy layer. RC4 is cryptographically weak and MSE itself only
// promises obfuscation against passive observers; it does not authenticate
// peers beyond the shared-secret (info hash) check. The public dial function
// performs the four handshake steps but does not switch the BitTorrent wire
// protocol to plaintext mode, does not implement incoming connections, and
// does not integrate with Conn in peer.v. Callers own that wiring.
//
// All framing and crypto helpers below are pure and have no socket access.
// Sockets exist only in dial_encrypted/MseConn, which tests never call.
module torrent

import crypto.rand
import crypto.rc4
import crypto.sha1
import net
import time

pub const mse_key_len = 96
pub const mse_max_padding = 512
pub const mse_plaintext = u32(1)
pub const mse_rc4 = u32(2)

// The MSE prime (Oakley-style 768-bit safe prime) and generator 2, exactly as
// published in the Message Stream Encryption v1.0 specification.
const mse_prime = [
	u8(0xff),
	0xff,
	0xff,
	0xff,
	0xff,
	0xff,
	0xff,
	0xff,
	0xc9,
	0x0f,
	0xda,
	0xa2,
	0x21,
	0x68,
	0xc2,
	0x34,
	0xc4,
	0xc6,
	0x62,
	0x8b,
	0x80,
	0xdc,
	0x1c,
	0xd1,
	0x29,
	0x02,
	0x4e,
	0x08,
	0x8a,
	0x67,
	0xcc,
	0x74,
	0x02,
	0x0b,
	0xbe,
	0xa6,
	0x3b,
	0x13,
	0x9b,
	0x22,
	0x51,
	0x4a,
	0x08,
	0x79,
	0x8e,
	0x34,
	0x04,
	0xdd,
	0xef,
	0x95,
	0x19,
	0xb3,
	0xcd,
	0x3a,
	0x43,
	0x1b,
	0x30,
	0x2b,
	0x0a,
	0x6d,
	0xf2,
	0x5f,
	0x14,
	0x37,
	0x4f,
	0xe1,
	0x35,
	0x6d,
	0x6d,
	0x51,
	0xc2,
	0x45,
	0xe4,
	0x85,
	0xb5,
	0x76,
	0x62,
	0x5e,
	0x7e,
	0xc6,
	0xf4,
	0x4c,
	0x42,
	0xe9,
	0xa6,
	0x3a,
	0x36,
	0x21,
	0x00,
	0x00,
	0x00,
	0x00,
	0x00,
	0x09,
	0x05,
	0x63,
]

fn bn_cmp(a []u8, b []u8) int {
	n := if a.len < b.len { a.len } else { b.len }
	for i := 0; i < n; i++ {
		if a[i] != b[i] {
			return if a[i] < b[i] { -1 } else { 1 }
		}
	}
	if a.len < b.len {
		return -1
	}
	if a.len > b.len {
		return 1
	}
	return 0
}

fn bn_sub(mut a []u8, b []u8) {
	// a -= b, caller guarantees a >= b and b.len <= a.len.
	mut borrow := 0
	mut i := a.len - 1
	mut j := b.len - 1
	for i >= 0 {
		mut value := int(a[i]) - borrow
		if j >= 0 {
			value -= int(b[j])
			j--
		}
		if value < 0 {
			a[i] = u8(value + 256)
			borrow = 1
		} else {
			a[i] = u8(value)
			borrow = 0
		}
		i--
	}
}

fn bn_shl1(mut a []u8) u8 {
	mut carry := u8(0)
	for i := a.len - 1; i >= 0; i-- {
		next := a[i] >> 7
		a[i] = (a[i] << 1) | carry
		carry = next
	}
	return carry
}

fn bn_add(mut a []u8, b []u8) u8 {
	mut carry := u8(0)
	for i := a.len - 1; i >= 0; i-- {
		sum := u16(a[i]) + u16(b[i]) + u16(carry)
		a[i] = u8(sum & 0xff)
		carry = u8(sum >> 8)
	}
	return carry
}

// bn_reduce reduces an arbitrary-length big-endian value modulo p. The extra
// top byte in the accumulator keeps the carry from a left shift, so the
// single conditional subtract stays correct even when p is close to 2^768.
fn bn_reduce(data []u8, p []u8) []u8 {
	if data.len == p.len && bn_cmp(data, p) < 0 {
		return data.clone()
	}
	mut acc := []u8{len: p.len + 1}
	mut pp := []u8{len: p.len + 1}
	for i, v in p {
		pp[i + 1] = v
	}
	for byte in data {
		for k := 7; k >= 0; k-- {
			bn_shl1(mut acc)
			if ((byte >> u8(k)) & 1) != 0 {
				acc[acc.len - 1] |= 1
			}
			if bn_cmp(acc, pp) >= 0 {
				bn_sub(mut acc, pp)
			}
		}
	}
	return acc[1..].clone()
}

// bn_bit reads bit k counting from the most significant bit of a big-endian
// value, so a multi-byte exponent is walked in the correct numeric order.
fn bn_bit(data []u8, k int) u8 {
	return (data[k / 8] >> u8(7 - (k % 8))) & 1
}

// bn_mul_mod is bit-serial modular multiplication. It never forms a 192-byte
// product, so the whole DH path stays allocation-light.
fn bn_mul_mod(a []u8, b []u8, p []u8) []u8 {
	n := p.len
	mut res := []u8{len: n + 1}
	mut pp := []u8{len: n + 1}
	mut aa := []u8{len: n + 1}
	for i, v in p {
		pp[i + 1] = v
	}
	for i, v in a {
		aa[i + 1] = v
	}
	for k := 0; k < b.len * 8; k++ {
		set := bn_bit(b, k)
		bn_shl1(mut res)
		if bn_cmp(res, pp) >= 0 {
			bn_sub(mut res, pp)
		}
		if set != 0 {
			bn_add(mut res, aa)
			if bn_cmp(res, pp) >= 0 {
				bn_sub(mut res, pp)
			}
		}
	}
	return res[1..].clone()
}

fn bn_modpow(base []u8, exp []u8, p []u8) []u8 {
	mut result := []u8{len: p.len}
	result[result.len - 1] = 1
	b := bn_reduce(base, p)
	mut start := exp.len * 8
	for k := 0; k < exp.len * 8; k++ {
		if bn_bit(exp, k) != 0 {
			start = k
			break
		}
	}
	for k := start; k < exp.len * 8; k++ {
		result = bn_mul_mod(result, result, p)
		if bn_bit(exp, k) != 0 {
			result = bn_mul_mod(result, b, p)
		}
	}
	return result
}

fn mse_generator() []u8 {
	mut g := []u8{len: mse_key_len}
	g[g.len - 1] = 2
	return g
}

fn mse_valid_public(pubkey []u8) bool {
	mut two := []u8{len: mse_key_len}
	two[two.len - 1] = 2
	mut p_minus_one := mse_prime.clone()
	p_minus_one[p_minus_one.len - 1] -= 1
	return bn_cmp(pubkey, two) > 0 && bn_cmp(pubkey, p_minus_one) < 0
}

pub struct DhKeypair {
pub:
	secret []u8
	public []u8
}

// dh_keypair_from_secret is deterministic so the DH maths can be tested
// offline; the MSE spec requires at least a 128-bit secret and recommends
// 160 bits.
pub fn dh_keypair_from_secret(secret []u8) !DhKeypair {
	if secret.len < 20 || secret.len > mse_key_len {
		return error('torrent: MSE DH secret must be 20..96 bytes')
	}
	return DhKeypair{
		secret: secret.clone()
		public: bn_modpow(mse_generator(), secret, mse_prime)
	}
}

pub fn new_dh_keypair() !DhKeypair {
	secret := rand.bytes(20) or { return error('torrent: cannot generate MSE DH secret') }
	return dh_keypair_from_secret(secret)
}

pub fn dh_shared_secret(keypair &DhKeypair, peer_public []u8) ![]u8 {
	if peer_public.len != mse_key_len {
		return error('torrent: MSE DH public key must be ${mse_key_len} bytes')
	}
	if !mse_valid_public(peer_public) {
		return error('torrent: invalid MSE DH public key')
	}
	return bn_modpow(peer_public, keypair.secret, mse_prime)
}

pub struct DhHandshake {
pub:
	pad_length int
	public_key []u8
}

// encode_dh_handshake emits step 1/2: random padding followed by the 96-byte
// public key. Padding length is bounded by the MSE 512-byte limit.
pub fn encode_dh_handshake(public_key []u8, pad []u8) ![]u8 {
	if public_key.len != mse_key_len {
		return error('torrent: MSE public key must be ${mse_key_len} bytes')
	}
	if pad.len > mse_max_padding {
		return error('torrent: MSE padding exceeds ${mse_max_padding} bytes')
	}
	mut out := pad.clone()
	out << public_key
	return out
}

// parse_dh_handshake reads MSE step 1/2. Nothing follows the public key in
// those steps, so the key is the last 96 bytes and the preceding bytes are
// padding. Scanning every padding offset like a "resync" would be ambiguous:
// a random padding byte is almost always less than p too. The length is
// bounded by the spec's 512-byte padding limit and a bad key is an error.
pub fn parse_dh_handshake(data []u8) !DhHandshake {
	if data.len < mse_key_len || data.len > mse_max_padding + mse_key_len {
		return error('torrent: MSE DH handshake length ${data.len} out of range')
	}
	offset := data.len - mse_key_len
	public_key := data[offset..]
	if !mse_valid_public(public_key) {
		return error('torrent: no valid DH public key in MSE handshake')
	}
	return DhHandshake{
		pad_length: offset
		public_key: public_key.clone()
	}
}

fn mse_hash(label string, data []u8) []u8 {
	mut buf := label.bytes()
	buf << data
	return sha1.sum(buf).bytestr().bytes()
}

fn mse_key(label string, secret []u8, skey []u8) []u8 {
	mut buf := label.bytes()
	buf << secret
	buf << skey
	return sha1.sum(buf).bytestr().bytes()
}

fn mse_vc() []u8 {
	return []u8{len: 8}
}

fn mse_xor(a []u8, b []u8) []u8 {
	mut out := []u8{len: a.len}
	for i, v in a {
		out[i] = v ^ b[i]
	}
	return out
}

fn mse_put_be16(mut out []u8, value u16) {
	out << u8(value >> 8)
	out << u8(value)
}

fn mse_put_be32(mut out []u8, value u32) {
	out << u8(value >> 24)
	out << u8(value >> 16)
	out << u8(value >> 8)
	out << u8(value)
}

fn mse_be16(data []u8) u16 {
	return (u16(data[0]) << 8) | u16(data[1])
}

fn mse_be32(data []u8) u32 {
	return (u32(data[0]) << 24) | (u32(data[1]) << 16) | (u32(data[2]) << 8) | u32(data[3])
}

pub struct Rc4Stream {
mut:
	cipher &rc4.Cipher
}

pub fn new_rc4_stream(key []u8) !Rc4Stream {
	cipher := rc4.new_cipher(key) or { return err }
	// MSE discards the first 1024 bytes of RC4 output before using the stream.
	mut source := []u8{len: 1024}
	mut sink := []u8{len: 1024}
	cipher.xor_key_stream(mut sink, source)
	return Rc4Stream{ cipher: cipher }
}

// mse_stream builds the directional key: A sends with keyA, B with keyB.
pub fn mse_stream(secret []u8, skey []u8, responder bool) !Rc4Stream {
	label := if responder { 'keyB' } else { 'keyA' }
	return new_rc4_stream(mse_key(label, secret, skey))
}

pub fn (mut s Rc4Stream) crypt(data []u8) []u8 {
	mut out := []u8{len: data.len}
	s.cipher.xor_key_stream(mut out, data)
	return out
}

pub struct MseInitiatorHandshake {
pub:
	crypto_provide u32
	pad_c          []u8
	ia             []u8
}

pub struct MseResponderHandshake {
pub:
	crypto_select u32
	pad_d         []u8
}

// encode_initiator emits step 3. The same stream must be kept for payload
// encryption afterwards, so the caller owns the stream state.
pub fn (mut s Rc4Stream) encode_initiator(secret []u8, skey []u8, crypto_provide u32, pad_c []u8, ia []u8) ![]u8 {
	if pad_c.len > 65535 || ia.len > 65535 {
		return error('torrent: MSE step 3 block exceeds 65535 bytes')
	}
	mut out := mse_hash('req1', secret)
	out << mse_xor(mse_hash('req2', skey), mse_hash('req3', secret))
	mut encrypted := []u8{}
	encrypted << mse_vc()
	mse_put_be32(mut encrypted, crypto_provide)
	mse_put_be16(mut encrypted, u16(pad_c.len))
	encrypted << pad_c
	mse_put_be16(mut encrypted, u16(ia.len))
	out << s.crypt(encrypted)
	out << s.crypt(ia)
	return out
}

pub fn encode_mse_initiator(secret []u8, skey []u8, crypto_provide u32, pad_c []u8, ia []u8) ![]u8 {
	mut stream := mse_stream(secret, skey, false) or { return err }
	return stream.encode_initiator(secret, skey, crypto_provide, pad_c, ia)
}

// parse_initiator verifies both SHA-1 markers before decrypting the rest, so
// a wrong info hash or secret is rejected rather than handed to the peer
// protocol. The stream must be keyed with keyA.
pub fn (mut s Rc4Stream) parse_initiator(data []u8, secret []u8, skey []u8) !MseInitiatorHandshake {
	if data.len < 56 {
		return error('torrent: short MSE initiator handshake ${data.len}')
	}
	if data[0..20].bytestr() != mse_hash('req1', secret).bytestr() {
		return error('torrent: MSE req1 hash mismatch')
	}
	expected := mse_xor(mse_hash('req2', skey), mse_hash('req3', secret))
	if data[20..40].bytestr() != expected.bytestr() {
		return error('torrent: MSE req2/req3 hash mismatch')
	}
	plain := s.crypt(data[40..])
	if plain.len < 16 {
		return error('torrent: short MSE encrypted handshake')
	}
	if plain[0..8].bytestr() != mse_vc().bytestr() {
		return error('torrent: MSE verification constant mismatch')
	}
	provide := mse_be32(plain[8..12])
	pad_len := int(mse_be16(plain[12..14]))
	if 14 + pad_len + 2 > plain.len {
		return error('torrent: MSE step 3 length fields exceed the packet')
	}
	pad_c := plain[14..14 + pad_len].clone()
	ia_len := int(mse_be16(plain[14 + pad_len..16 + pad_len]))
	if 16 + pad_len + ia_len > plain.len {
		return error('torrent: MSE step 3 length fields exceed the packet')
	}
	return MseInitiatorHandshake{
		crypto_provide: provide
		pad_c:          pad_c
		ia:             plain[16 + pad_len..16 + pad_len + ia_len].clone()
	}
}

pub fn (mut s Rc4Stream) encode_responder(crypto_select u32, pad_d []u8) ![]u8 {
	if pad_d.len > 65535 {
		return error('torrent: MSE step 4 padding exceeds 65535 bytes')
	}
	mut encrypted := []u8{}
	encrypted << mse_vc()
	mse_put_be32(mut encrypted, crypto_select)
	mse_put_be16(mut encrypted, u16(pad_d.len))
	encrypted << pad_d
	return s.crypt(encrypted)
}

pub fn encode_mse_responder(secret []u8, skey []u8, crypto_select u32, pad_d []u8) ![]u8 {
	mut stream := mse_stream(secret, skey, true) or { return err }
	return stream.encode_responder(crypto_select, pad_d)
}

pub fn (mut s Rc4Stream) parse_responder(data []u8) !MseResponderHandshake {
	plain := s.crypt(data)
	if plain.len < 14 {
		return error('torrent: short MSE responder handshake ${plain.len}')
	}
	if plain[0..8].bytestr() != mse_vc().bytestr() {
		return error('torrent: MSE responder verification constant mismatch')
	}
	selected := mse_be32(plain[8..12])
	pad_len := int(mse_be16(plain[12..14]))
	if 14 + pad_len > plain.len {
		return error('torrent: MSE responder padding exceeds the packet')
	}
	return MseResponderHandshake{
		crypto_select: selected
		pad_d:         plain[14..14 + pad_len].clone()
	}
}

fn mse_read(socket &net.TcpConn, mut buf []u8, minimum int) !int {
	mut got := 0
	for got < minimum && got < buf.len {
		mut slice := unsafe { buf[got..] }
		n := socket.read(mut slice) or { return err }
		if n <= 0 {
			return error('torrent: peer closed during MSE handshake')
		}
		got += n
	}
	return got
}

// MseConn wraps a TCP socket with the two directional RC4 streams negotiated
// by dial_encrypted. Tests never construct one.
pub struct MseConn {
mut:
	socket       &net.TcpConn
	write_stream Rc4Stream
	read_stream  Rc4Stream
}

// dial_encrypted runs MSE steps 1-4. After it returns, callers must write the
// BitTorrent handshake through MseConn.write (an empty IA is sent here).
pub fn dial_encrypted(peer Peer, info_hash []u8) !&MseConn {
	if info_hash.len != 20 {
		return error('torrent: MSE needs a 20-byte info hash')
	}
	socket := net.dial_tcp('${peer.ip}:${peer.port}') or { return err }
	socket.set_read_timeout(10 * time.second)
	keypair := new_dh_keypair() or { return err }
	pad := rand.bytes(64) or { return error('torrent: cannot generate MSE padding') }
	step1 := encode_dh_handshake(keypair.public, pad) or { return err }
	socket.write(step1) or { return err }
	mut buf := []u8{len: 1024}
	n := mse_read(socket, mut buf, mse_key_len) or { return err }
	peer_hs := parse_dh_handshake(buf[..n]) or { return err }
	secret := dh_shared_secret(&keypair, peer_hs.public_key) or { return err }
	mut write_stream := mse_stream(secret, info_hash, false) or { return err }
	step3 := write_stream.encode_initiator(secret, info_hash, mse_rc4, [], []) or { return err }
	socket.write(step3) or { return err }
	mut read_stream := mse_stream(secret, info_hash, true) or { return err }
	n2 := mse_read(socket, mut buf, 14) or { return err }
	response := read_stream.parse_responder(buf[..n2]) or { return err }
	if response.crypto_select & mse_rc4 == 0 {
		return error('torrent: MSE peer did not select RC4')
	}
	return &MseConn{
		socket:       socket
		write_stream: write_stream
		read_stream:  read_stream
	}
}

pub fn (mut c MseConn) write(data []u8) ! {
	wire := c.write_stream.crypt(data)
	c.socket.write(wire) or { return err }
}

pub fn (mut c MseConn) read(mut buf []u8) !int {
	n := c.socket.read(mut buf) or { return err }
	if n > 0 {
		plain := c.read_stream.crypt(buf[..n])
		for i, b in plain {
			buf[i] = b
		}
	}
	return n
}

pub fn (mut c MseConn) close() {
	c.socket.close() or {}
}
