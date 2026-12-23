module torrent

import encoding.hex

fn msec_pattern(start u8, n int) []u8 {
	mut out := []u8{len: n}
	for i := 0; i < n; i++ {
		out[i] = u8(int(start) + i)
	}
	return out
}

fn msec_info_hash() []u8 {
	return ('01234567890123456789').bytes()
}

fn msec_fixed_keys() MseSecureKeys {
	shared := msec_pattern(1, mse_key_len)
	a := msec_pattern(1, mse_key_len)
	b := msec_pattern(101, mse_key_len)
	return derive_mse_secure_keys(shared, msec_info_hash(), a, b) or { panic(err.msg()) }
}

fn msec_expect_initiator_error(keys &MseSecureKeys, frame []u8, needle string) {
	parse_mse_secure_initiator_frame(keys, frame) or {
		assert err.msg().contains(needle), 'wanted "${needle}", got ${err.msg()}'
		return
	}
	assert false, 'expected failure containing "${needle}"'
}

fn msec_expect_responder_error(keys &MseSecureKeys, frame []u8, needle string) {
	parse_mse_secure_responder_frame(keys, frame) or {
		assert err.msg().contains(needle), 'wanted "${needle}", got ${err.msg()}'
		return
	}
	assert false, 'expected failure containing "${needle}"'
}

fn msec_expect_open_error(mut s MseSecureSession, frame []u8, needle string) {
	s.open(frame) or {
		assert err.msg().contains(needle), 'wanted "${needle}", got ${err.msg()}'
		return
	}
	assert false, 'expected failure containing "${needle}"'
}

fn test_mse_secure_hkdf_matches_rfc5869_sha256() {
	ikm := []u8{len: 22, init: 0x0b}
	salt := hex.decode('000102030405060708090a0b0c') or { panic(err.msg()) }
	// RFC 5869's info is raw bytes f0..f9, not the ASCII spelling of the hex.
	info := (hex.decode('f0f1f2f3f4f5f6f7f8f9') or { panic(err.msg()) }).bytestr()
	out := mse_secure_hkdf(ikm, salt, info, 42) or { panic(err.msg()) }
	want := '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865'
	assert hex.encode(out, hex.EncodeParams{}) == want, hex.encode(out, hex.EncodeParams{})
}

fn test_mse_secure_hkdf_empty_salt_vector() {
	ikm := []u8{len: 22, init: 0x0b}
	out := mse_secure_hkdf(ikm, [], '', 42) or { panic(err.msg()) }
	want := '8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8'
	assert hex.encode(out, hex.EncodeParams{}) == want, hex.encode(out, hex.EncodeParams{})
}

fn test_mse_secure_key_derivation_vectors_and_separation() {
	keys := msec_fixed_keys()
	assert hex.encode(keys.session, hex.EncodeParams{}) == '74a5b4244a73d8ccd4ef7e68569b7a75e11a4ccdd3d40aa9983ef8f4194dde0e', hex.encode(keys.session, hex.EncodeParams{})
	assert hex.encode(keys.c2s, hex.EncodeParams{}) == '5cabbd9d86f0ca1538dd8c2dc3f49ce84fd652aa4bd4b490c985a34583c674c4', hex.encode(keys.c2s, hex.EncodeParams{})
	assert hex.encode(keys.s2c, hex.EncodeParams{}) == '328a13f7e587537e8def3b4dbd4535fa183eb57728350aac3398a5a7cedc08f9', hex.encode(keys.s2c, hex.EncodeParams{})
	assert keys.session.bytestr() != keys.c2s.bytestr(), 'direction keys must differ from the root'
	assert keys.c2s.bytestr() != keys.s2c.bytestr(), 'the two directions must be separated'
	mut want := msec_info_hash().clone()
	want << msec_pattern(1, mse_key_len)
	want << msec_pattern(101, mse_key_len)
	assert keys.transcript.bytestr() == want.bytestr(), 'transcript is info hash || initiator pub || responder pub'
}

fn test_mse_secure_info_hash_binds_the_session_key() {
	shared := msec_pattern(1, mse_key_len)
	a := msec_pattern(1, mse_key_len)
	b := msec_pattern(101, mse_key_len)
	k1 := derive_mse_secure_keys(shared, msec_info_hash(), a, b) or { panic(err.msg()) }
	k2 := derive_mse_secure_keys(shared, ('99999999999999999999').bytes(), a, b) or { panic(err.msg()) }
	assert k1.session.bytestr() != k2.session.bytestr(), 'the info hash is the HKDF salt'
	assert k1.c2s.bytestr() != k2.c2s.bytestr(), 'direction keys must inherit the swarm binding'
}

fn test_mse_secure_initiator_frame_vector_and_round_trip() {
	keys := msec_fixed_keys()
	nonce := msec_pattern(0xa0, mse_secure_nonce_len)
	frame := build_mse_secure_initiator_frame(&keys, nonce, msec_info_hash()) or { panic(err.msg()) }
	assert frame.len == mse_secure_handshake_len, '${frame.len}'
	assert hex.encode(frame, hex.EncodeParams{}) == 'a0a1a2a3a4a5a6a7a8a9aaab0f74adc76c37e8322a45ff03aea62aafd9f4e2a088b90d78f05bac6cab9e4739eb5995c78c40788de67bc4f67065b061ec16c928', hex.encode(frame, hex.EncodeParams{})
	got := parse_mse_secure_initiator_frame(&keys, frame) or { panic(err.msg()) }
	assert got.bytestr() == '01234567890123456789', got.bytestr()
}

fn test_mse_secure_responder_frame_vector_and_round_trip() {
	keys := msec_fixed_keys()
	nonce := msec_pattern(0xb0, mse_secure_nonce_len)
	frame := build_mse_secure_responder_frame(&keys, nonce, msec_info_hash()) or { panic(err.msg()) }
	assert frame.len == mse_secure_handshake_len, '${frame.len}'
	assert hex.encode(frame, hex.EncodeParams{}) == 'b0b1b2b3b4b5b6b7b8b9babbc8f1e80c69684e60db572240bdf518b7ba24438f1a8a66564c5db976d73935ada5c870ff5e0864935b0469b1012d0a25e882ef2e', hex.encode(frame, hex.EncodeParams{})
	got := parse_mse_secure_responder_frame(&keys, frame) or { panic(err.msg()) }
	assert got.bytestr() == '01234567890123456789', got.bytestr()
}

fn test_mse_secure_handshake_rejects_tampered_ciphertext() {
	keys := msec_fixed_keys()
	mut frame := build_mse_secure_initiator_frame(&keys, msec_pattern(0xa0, mse_secure_nonce_len), msec_info_hash()) or {
		panic(err.msg())
	}
	frame[mse_secure_nonce_len + 3] ^= 1
	msec_expect_initiator_error(&keys, frame, 'authentication failed')
}

fn test_mse_secure_handshake_rejects_tampered_nonce() {
	keys := msec_fixed_keys()
	mut frame := build_mse_secure_initiator_frame(&keys, msec_pattern(0xa0, mse_secure_nonce_len), msec_info_hash()) or {
		panic(err.msg())
	}
	frame[0] ^= 1
	msec_expect_initiator_error(&keys, frame, 'authentication failed')
}

fn test_mse_secure_handshake_rejects_a_wrong_info_hash_key() {
	keys := msec_fixed_keys()
	frame := build_mse_secure_initiator_frame(&keys, msec_pattern(0xa0, mse_secure_nonce_len), msec_info_hash()) or {
		panic(err.msg())
	}
	other := derive_mse_secure_keys(msec_pattern(1, mse_key_len), ('99999999999999999999').bytes(), msec_pattern(1, mse_key_len), msec_pattern(101, mse_key_len)) or {
		panic(err.msg())
	}
	msec_expect_initiator_error(&other, frame, 'authentication failed')
}

fn test_mse_secure_transcript_binding_detects_a_substituted_public_key() {
	keys := msec_fixed_keys()
	frame := build_mse_secure_initiator_frame(&keys, msec_pattern(0xa0, mse_secure_nonce_len), msec_info_hash()) or {
		panic(err.msg())
	}
	// Same derived keys, but one byte of a DH public key in the transcript
	// changed: this models a relay that substituted a public key in flight.
	mut responder_public := msec_pattern(101, mse_key_len)
	responder_public[5] ^= 1
	tampered := mse_secure_transcript(msec_info_hash(), msec_pattern(1, mse_key_len), responder_public) or {
		panic(err.msg())
	}
	swapped := MseSecureKeys{
		session:    keys.session.clone()
		c2s:        keys.c2s.clone()
		s2c:        keys.s2c.clone()
		transcript: tampered
	}
	msec_expect_initiator_error(&swapped, frame, 'authentication failed')
}

fn test_mse_secure_handshake_rejects_wrong_role_marker() {
	keys := msec_fixed_keys()
	frame := build_mse_secure_initiator_frame(&keys, msec_pattern(0xa0, mse_secure_nonce_len), msec_info_hash()) or {
		panic(err.msg())
	}
	// Parsing the initiator frame as a responder frame uses the wrong key and
	// the wrong marker; both must fail before any plaintext is trusted.
	msec_expect_responder_error(&keys, frame, 'authentication failed')
}

fn test_mse_secure_data_frame_vector_round_trip() {
	keys := msec_fixed_keys()
	mut a := new_mse_secure_session(&keys, true) or { panic(err.msg()) }
	mut b := new_mse_secure_session(&keys, false) or { panic(err.msg()) }
	first := a.seal('hello'.bytes()) or { panic(err.msg()) }
	assert hex.encode(first, hex.EncodeParams{}) == '0000002100000000000000000000000091489623f71c828cc74a279b1a9c5a4e9916dfed69', hex.encode(first, hex.EncodeParams{})
	assert b.open(first) or { panic(err.msg()) }.bytestr() == 'hello', 'first frame decrypts'
}

fn test_mse_secure_data_frames_and_replay_rejection() {
	keys := msec_fixed_keys()
	mut a := new_mse_secure_session(&keys, true) or { panic(err.msg()) }
	mut b := new_mse_secure_session(&keys, false) or { panic(err.msg()) }
	first := a.seal('hello'.bytes()) or { panic(err.msg()) }
	second := a.seal('world'.bytes()) or { panic(err.msg()) }
	assert b.open(first) or { panic(err.msg()) }.bytestr() == 'hello'
	assert b.open(second) or { panic(err.msg()) }.bytestr() == 'world'
	msec_expect_open_error(mut b, second, 'nonce mismatch')
	// The reverse direction works with the same keys but opposite roles.
	reply := b.seal('ack'.bytes()) or { panic(err.msg()) }
	assert a.open(reply) or { panic(err.msg()) }.bytestr() == 'ack'
}

fn test_mse_secure_data_frame_rejects_length_and_truncation() {
	keys := msec_fixed_keys()
	mut b := new_mse_secure_session(&keys, false) or { panic(err.msg()) }
	msec_expect_open_error(mut b, []u8{len: 2}, 'shorter than its length prefix')
	msec_expect_open_error(mut b, [u8(0), 0, 0, 1], 'out of range')
	msec_expect_open_error(mut b, [u8(0), 0, 0, 40, 1, 2, 3], 'frame length')
}

fn test_mse_secure_full_pure_handshake_between_two_peers() {
	secret_a := msec_pattern(3, 20)
	secret_b := msec_pattern(9, 20)
	a := dh_keypair_from_secret(secret_a) or { panic(err.msg()) }
	b := dh_keypair_from_secret(secret_b) or { panic(err.msg()) }
	shared_a := dh_shared_secret(&a, b.public) or { panic(err.msg()) }
	shared_b := dh_shared_secret(&b, a.public) or { panic(err.msg()) }
	assert shared_a.bytestr() == shared_b.bytestr(), 'both sides must derive the same DH secret'
	ih := msec_info_hash()
	keys_a := derive_mse_secure_keys(shared_a, ih, a.public, b.public) or { panic(err.msg()) }
	keys_b := derive_mse_secure_keys(shared_b, ih, a.public, b.public) or { panic(err.msg()) }
	i_frame := build_mse_secure_initiator_frame(&keys_a, msec_pattern(0x11, mse_secure_nonce_len), ih) or {
		panic(err.msg())
	}
	assert parse_mse_secure_initiator_frame(&keys_b, i_frame) or { panic(err.msg()) }.bytestr() == ih.bytestr()
	r_frame := build_mse_secure_responder_frame(&keys_b, msec_pattern(0x22, mse_secure_nonce_len), ih) or {
		panic(err.msg())
	}
	assert parse_mse_secure_responder_frame(&keys_a, r_frame) or { panic(err.msg()) }.bytestr() == ih.bytestr()
	mut sa := new_mse_secure_session(&keys_a, true) or { panic(err.msg()) }
	mut sb := new_mse_secure_session(&keys_b, false) or { panic(err.msg()) }
	msg := sb.seal('bitfield'.bytes()) or { panic(err.msg()) }
	assert sa.open(msg) or { panic(err.msg()) }.bytestr() == 'bitfield'
}

fn test_mse_secure_derive_rejects_bad_lengths() {
	derive_mse_secure_keys([u8(1)], msec_info_hash(), msec_info_hash(), msec_info_hash()) or {
		assert err.msg().contains('shared secret'), err.msg()
		return
	}
	assert false, 'a short shared secret must fail'
	derive_mse_secure_keys(msec_pattern(1, mse_key_len), [u8(1)], msec_info_hash(), msec_info_hash()) or {
		assert err.msg().contains('20-byte info hash'), err.msg()
		return
	}
	assert false, 'a short info hash must fail'
}
