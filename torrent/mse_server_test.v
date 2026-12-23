module torrent

fn mse_server_secret(last u8) []u8 {
	mut secret := []u8{len: 20}
	secret[secret.len - 1] = last
	return secret
}

fn test_responder_derives_the_same_keys_as_the_initiator() {
	a := dh_keypair_from_secret(mse_server_secret(23)) or { panic(err.msg()) }
	b := dh_keypair_from_secret(mse_server_secret(29)) or { panic(err.msg()) }
	skey := ('01234567890123456789').bytes()
	initiator_secret := dh_shared_secret(&a, b.public) or { panic(err.msg()) }
	mut initiator_write := mse_stream(initiator_secret, skey, false) or { panic(err.msg()) }
	mut initiator_read := mse_stream(initiator_secret, skey, true) or { panic(err.msg()) }
	step3 := initiator_write.encode_initiator(initiator_secret, skey, mse_rc4, [u8(1), 2], ('IA').bytes()) or {
		panic(err.msg())
	}

	mut state := responder_state(&b, a.public, skey) or { panic(err.msg()) }
	assert state.secret.bytestr() == initiator_secret.bytestr(), 'both sides must derive the same DH secret'
	hs := complete_responder_handshake(mut state, step3) or { panic(err.msg()) }
	assert hs.ia.bytestr() == 'IA', 'the initial payload must survive for the caller'
	step4 := state.encode_step4([]) or { panic(err.msg()) }
	res := initiator_read.parse_responder(step4) or { panic(err.msg()) }
	assert res.crypto_select == mse_rc4, '${res.crypto_select}'

	outbound := ('hello').bytes()
	assert state.read_stream.crypt(initiator_write.crypt(outbound)).bytestr() == outbound.bytestr(), 'initiator keyA payload must decrypt on the responder'
	inbound := ('world').bytes()
	assert initiator_read.crypt(state.write_stream.crypt(inbound)).bytestr() == inbound.bytestr(), 'responder keyB payload must decrypt on the initiator'
}

fn test_responder_rejects_a_wrong_info_hash() {
	a := dh_keypair_from_secret(mse_server_secret(31)) or { panic(err.msg()) }
	b := dh_keypair_from_secret(mse_server_secret(37)) or { panic(err.msg()) }
	skey := ('01234567890123456789').bytes()
	secret_ab := dh_shared_secret(&a, b.public) or { panic(err.msg()) }
	step3 := encode_mse_initiator(secret_ab, skey, mse_rc4, [], []) or { panic(err.msg()) }
	mut state := responder_state(&b, a.public, ('99999999999999999999').bytes()) or { panic(err.msg()) }
	complete_responder_handshake(mut state, step3) or {
		assert err.msg().contains('req2/req3 hash mismatch'), err.msg()
		return
	}
	assert false, 'a peer with a different info hash must be rejected'
}

fn test_responder_rejects_a_plaintext_only_offer() {
	a := dh_keypair_from_secret(mse_server_secret(41)) or { panic(err.msg()) }
	b := dh_keypair_from_secret(mse_server_secret(43)) or { panic(err.msg()) }
	skey := ('abcdefghijabcdefghij').bytes()
	secret_ab := dh_shared_secret(&a, b.public) or { panic(err.msg()) }
	step3 := encode_mse_initiator(secret_ab, skey, mse_plaintext, [], []) or { panic(err.msg()) }
	mut state := responder_state(&b, a.public, skey) or { panic(err.msg()) }
	complete_responder_handshake(mut state, step3) or {
		assert err.msg().contains('did not offer RC4'), err.msg()
		return
	}
	assert false, 'this stream cannot switch to plaintext'
}

fn test_step3_length_comes_from_the_encrypted_header() {
	secret := mse_server_secret(47)
	skey := ('01234567890123456789').bytes()
	wire := encode_mse_initiator(secret, skey, mse_rc4, [u8(0), 1, 2], ('payload').bytes()) or {
		panic(err.msg())
	}
	head := wire[..mse_step3_header_len]
	pad_len := mse_step3_pad_length(head, secret, skey) or { panic(err.msg()) }
	assert pad_len == 3, '${pad_len}'
	extra := wire[mse_step3_header_len..mse_step3_header_len + pad_len]
	length := mse_step3_length(head, extra, secret, skey) or { panic(err.msg()) }
	assert length == wire.len, '${length} vs ${wire.len}'
}

fn test_step3_length_rejects_a_short_or_corrupt_header() {
	secret := mse_server_secret(53)
	skey := ('01234567890123456789').bytes()
	mse_step3_pad_length([]u8{len: 8}, secret, skey) or {
		assert err.msg().contains('short MSE step 3 header'), err.msg()
		return
	}
	assert false, 'a truncated header must fail'
}

fn test_step3_length_rejects_a_corrupt_verification_constant() {
	secret := mse_server_secret(59)
	skey := ('01234567890123456789').bytes()
	mut wire := encode_mse_initiator(secret, skey, mse_rc4, [], []) or { panic(err.msg()) }
	wire[40] ^= 1
	mse_step3_pad_length(wire[..mse_step3_header_len], secret, skey) or {
		assert err.msg().contains('verification constant mismatch'), err.msg()
		return
	}
	assert false, 'a corrupted header marker must fail'
}
