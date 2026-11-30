module torrent

fn test_set_and_check_reserved_bit_round_trip() {
	mut reserved := []u8{len: 8}
	assert !peer_advertises_tls(reserved), 'a plain handshake must not advertise FLUX-TLS'
	set_tls_reserved_bit(mut reserved)
	assert peer_advertises_tls(reserved), 'the FLUX-TLS bit must be readable after setting it'
	assert reserved[tls_ext_reserved_byte] == tls_ext_mask, 'the advertised bit must be exactly the reserved mask'
}

fn test_tls_bit_does_not_disturb_other_reserved_bits() {
	mut reserved := []u8{len: 8}
	reserved[5] = 0x10
	reserved[7] = 0x05
	set_tls_reserved_bit(mut reserved)
	assert reserved[5] == 0x10, 'BEP 10 (magnets/PEX) must survive the TLS advertisement'
	assert reserved[7] == 0x05, 'byte 7 capability bits must survive the TLS advertisement'
	assert peer_advertises_tls(reserved), 'the TLS bit must be set alongside them'
}

fn test_short_reserved_array_is_safe() {
	mut short := []u8{len: 1}
	set_tls_reserved_bit(mut short)
	assert short.len == 1, 'a malformed reserved array must not be grown'
	assert !peer_advertises_tls(short), 'a short reserved array cannot advertise TLS'
	assert !peer_advertises_tls([]u8{}), 'an empty reserved array cannot advertise TLS'
}

fn test_negotiated_reserved_advertises_only_when_asked() {
	plain := negotiated_reserved(false)
	assert !peer_advertises_tls(plain), 'the plain reserved bytes stay compatible with ordinary peers'
	assert plain[5] == 0x10, 'BEP 10 must be advertised even without TLS'
	secure := negotiated_reserved(true)
	assert peer_advertises_tls(secure), 'the TLS handshake reserved bytes must advertise the bit'
	assert secure[5] == 0x10, 'the TLS handshake must keep BEP 10 too'
	assert secure.bytestr() != plain.bytestr(), 'advertising TLS must change the reserved bytes'
}

fn test_prefer_upgrades_when_peer_advertises() {
	assert decide_tls(.prefer, true) == .upgrade, 'prefer mode must use TLS with a capable peer'
	assert decide_after_attempt(.prefer, true) == .upgrade, 'a successful TLS probe must map to upgrade'
}

fn test_prefer_falls_back_when_peer_does_not_advertise() {
	assert decide_tls(.prefer, false) == .fallback, 'prefer mode must fall back, not fail, on a plain peer'
	assert decide_after_attempt(.prefer, false) == .fallback, 'a failed TLS probe must map to fallback'
}

fn test_require_refuses_downgrade() {
	assert decide_tls(.require, false) == .refuse, 'mandatory TLS must refuse a plain peer'
	assert decide_after_attempt(.require, false) == .refuse, 'a failed TLS probe must refuse in require mode'
}

fn test_require_upgrades_when_peer_advertises() {
	assert decide_tls(.require, true) == .upgrade, 'mandatory TLS must still upgrade a capable peer'
}

fn test_off_never_upgrades() {
	assert decide_tls(.off, true) == .fallback, 'TLS is opt-in: off ignores even a capable peer'
	assert decide_tls(.off, false) == .fallback, 'off stays on the plain path'
}

fn test_decision_matrix_is_total() {
	modes := [TlsMode.off, TlsMode.prefer, TlsMode.require]
	advertised := [false, true]
	for mode in modes {
		for capability in advertised {
			from_policy := decide_tls(mode, capability)
			from_probe := decide_after_attempt(mode, capability)
			assert from_policy == from_probe, 'both entry points must agree on the same observation'
		}
	}
}

fn test_handshake_limits_are_bounded() {
	assert handshake_within_limits(tls_max_handshake_bytes, tls_max_handshake_ms), 'the stated caps must accept their own boundary'
	assert handshake_within_limits(68, 1000), 'an ordinary 68-byte reply inside the timeout is fine'
	assert !handshake_within_limits(tls_max_handshake_bytes + 1, 1000), 'a reply over the byte cap must be rejected'
	assert !handshake_within_limits(68, tls_max_handshake_ms + 1), 'a reply past the time cap must be rejected'
	assert !handshake_within_limits(-1, 1000), 'a negative byte count is not a valid reply'
	assert !handshake_within_limits(68, -1), 'a negative duration is not a valid reply'
}
