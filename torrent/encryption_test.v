module torrent

fn small_dh_secret(last u8) []u8 {
	mut secret := []u8{len: 20}
	secret[secret.len - 1] = last
	return secret
}

fn test_modular_exponentiation_matches_a_small_prime() {
	p := [u8(23)]
	assert bn_modpow([u8(5)], [u8(3)], p) == [u8(10)], '5^3 mod 23'
	assert bn_modpow([u8(5)], [u8(0)], p) == [u8(1)], 'x^0 mod p must be one'
	assert bn_reduce([u8(28)], p) == [u8(5)], '28 mod 23'
}

fn test_dh_both_sides_derive_the_same_secret() {
	a := dh_keypair_from_secret(small_dh_secret(3)) or {
		assert false, err.msg()
		return
	}
	b := dh_keypair_from_secret(small_dh_secret(5)) or {
		assert false, err.msg()
		return
	}
	assert a.public.len == mse_key_len && b.public.len == mse_key_len, '768-bit public keys'
	secret_a := dh_shared_secret(&a, b.public) or {
		assert false, err.msg()
		return
	}
	secret_b := dh_shared_secret(&b, a.public) or {
		assert false, err.msg()
		return
	}
	assert secret_a.len == mse_key_len, '${secret_a.len}'
	assert secret_a.bytestr() == secret_b.bytestr(), 'the two DH secrets must agree'
}

fn test_dh_rejects_public_keys_outside_the_group() {
	a := dh_keypair_from_secret(small_dh_secret(7)) or { panic(err.msg()) }
	dh_shared_secret(&a, []u8{len: mse_key_len}) or {
		assert err.msg().contains('invalid MSE DH public key'), err.msg()
		return
	}
	assert false, 'zero is not a valid DH public key'
}

fn test_dh_rejects_a_short_public_key() {
	a := dh_keypair_from_secret(small_dh_secret(7)) or { panic(err.msg()) }
	dh_shared_secret(&a, [u8(2), 3]) or {
		assert err.msg().contains('must be 96 bytes'), err.msg()
		return
	}
	assert false, 'a truncated public key must fail'
}

fn test_dh_handshake_keeps_the_public_key_after_random_padding() {
	mut secret := small_dh_secret(11)
	keypair := dh_keypair_from_secret(secret) or { panic(err.msg()) }
	pad := [u8(7), 0, 255, 1]
	wire := encode_dh_handshake(keypair.public, pad) or {
		assert false, err.msg()
		return
	}
	parsed := parse_dh_handshake(wire) or {
		assert false, err.msg()
		return
	}
	assert parsed.pad_length == pad.len, '${parsed.pad_length}'
	assert parsed.public_key.bytestr() == keypair.public.bytestr(), 'the 96-byte key must survive the padding'
}

fn test_dh_handshake_rejects_missing_public_key() {
	parse_dh_handshake([]u8{len: 64}) or {
		assert err.msg().contains('length 64 out of range'), err.msg()
		return
	}
	assert false, 'a handshake shorter than the key must fail'
}

fn test_dh_handshake_rejects_all_zero_data() {
	parse_dh_handshake([]u8{len: 96 + 8}) or {
		assert err.msg().contains('no valid DH public key'), err.msg()
		return
	}
	assert false, 'padding alone is not a public key'
}

fn test_rc4_stream_round_trips_and_continues() {
	key := [u8(1), 2, 3, 4, 5]
	mut writer := new_rc4_stream(key) or {
		assert false, err.msg()
		return
	}
	mut reader := new_rc4_stream(key) or {
		assert false, err.msg()
		return
	}
	first := [u8(9), 8, 7, 6]
	second := [u8(5), 4, 3]
	cipher_first := writer.crypt(first)
	cipher_second := writer.crypt(second)
	assert reader.crypt(cipher_first).bytestr() == first.bytestr(), 'the first chunk decrypts'
	assert reader.crypt(cipher_second).bytestr() == second.bytestr(), 'the stream continues without rekeying'
	assert cipher_first.bytestr() != first.bytestr(), 'the payload must be obfuscated'
}

fn test_mse_initiator_handshake_round_trips() {
	secret := small_dh_secret(13)
	skey := ('01234567890123456789').bytes()
	ia := ('BitTorrent protocol').bytes()
	wire := encode_mse_initiator(secret, skey, mse_rc4 | mse_plaintext, [u8(0), 0], ia) or {
		assert false, err.msg()
		return
	}
	assert !wire.bytestr().contains('BitTorrent protocol'), 'the handshake must be encrypted'
	mut reader := mse_stream(secret, skey, false) or {
		assert false, err.msg()
		return
	}
	parsed := reader.parse_initiator(wire, secret, skey) or {
		assert false, err.msg()
		return
	}
	assert parsed.crypto_provide == mse_rc4 | mse_plaintext, '${parsed.crypto_provide}'
	assert parsed.pad_c == [u8(0), 0], '${parsed.pad_c}'
	assert parsed.ia.bytestr() == ia.bytestr(), 'the initial payload must survive'
}

fn test_mse_initiator_rejects_a_wrong_secret() {
	skey := ('01234567890123456789').bytes()
	wire := encode_mse_initiator(small_dh_secret(13), skey, mse_rc4, [], []) or { panic(err.msg()) }
	mut reader := mse_stream(small_dh_secret(14), skey, false) or { panic(err.msg()) }
	reader.parse_initiator(wire, small_dh_secret(14), skey) or {
		assert err.msg().contains('req1 hash mismatch'), err.msg()
		return
	}
	assert false, 'a wrong DH secret must be rejected'
}

fn test_mse_initiator_rejects_a_wrong_info_hash() {
	secret := small_dh_secret(13)
	skey := ('01234567890123456789').bytes()
	wire := encode_mse_initiator(secret, skey, mse_rc4, [], []) or { panic(err.msg()) }
	mut reader := mse_stream(secret, skey, false) or { panic(err.msg()) }
	reader.parse_initiator(wire, secret, ('99999999999999999999').bytes()) or {
		assert err.msg().contains('req2/req3 hash mismatch'), err.msg()
		return
	}
	assert false, 'a wrong info hash must be rejected'
}

fn test_mse_initiator_rejects_a_tampered_verification_constant() {
	secret := small_dh_secret(13)
	skey := ('01234567890123456789').bytes()
	mut wire := encode_mse_initiator(secret, skey, mse_rc4, [], []) or { panic(err.msg()) }
	wire[40] ^= 1
	mut reader := mse_stream(secret, skey, false) or { panic(err.msg()) }
	reader.parse_initiator(wire, secret, skey) or {
		assert err.msg().contains('verification constant mismatch'), err.msg()
		return
	}
	assert false, 'a corrupted verification constant must fail'
}

fn test_mse_responder_handshake_round_trips() {
	secret := small_dh_secret(17)
	skey := ('abcdefghijabcdefghij').bytes()
	wire := encode_mse_responder(secret, skey, mse_rc4, [u8(1), 2, 3]) or {
		assert false, err.msg()
		return
	}
	mut reader := mse_stream(secret, skey, true) or {
		assert false, err.msg()
		return
	}
	parsed := reader.parse_responder(wire) or {
		assert false, err.msg()
		return
	}
	assert parsed.crypto_select == mse_rc4, '${parsed.crypto_select}'
	assert parsed.pad_d == [u8(1), 2, 3], '${parsed.pad_d}'
}

fn test_mse_responder_rejects_a_short_packet() {
	secret := small_dh_secret(17)
	skey := ('abcdefghijabcdefghij').bytes()
	mut reader := mse_stream(secret, skey, true) or { panic(err.msg()) }
	reader.parse_responder([]u8{len: 4}) or {
		assert err.msg().contains('short MSE responder handshake'), err.msg()
		return
	}
	assert false, 'a truncated response must fail'
}

fn test_new_dh_keypair_produces_a_usable_key() {
	keypair := new_dh_keypair() or {
		assert false, err.msg()
		return
	}
	assert keypair.secret.len == 20, 'MSE recommends a 160-bit secret: ${keypair.secret.len}'
	assert keypair.public.len == mse_key_len, '${keypair.public.len}'
	assert mse_valid_public(keypair.public), 'the generated public key must be in the group'
}
