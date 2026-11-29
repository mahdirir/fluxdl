module torrent

fn test_utp_header_round_trips_every_field() {
	packet := UtpPacket{
		typ:            utp_st_data
		version:        utp_version
		connection_id:  0x1234
		timestamp:      0x0102_0304
		timestamp_diff: 0x0506_0708
		window_size:    0x0910_1112
		seq_nr:         0x2233
		ack_nr:         0x4455
		payload:        [u8(1), 2, 3]
	}
	wire := encode_utp_packet(&packet) or {
		assert false, err.msg()
		return
	}
	assert wire.len == utp_header_len + 3, '${wire.len}'
	assert wire[0] == 0x01, 'type 0 in the high nibble, version 1 in the low: ${wire[0]}'
	assert wire[1] == 0, 'no extension: ${wire[1]}'
	assert utp_be16(wire[2..4]) == 0x1234, '${utp_be16(wire[2..4])}'
	assert utp_be32(wire[4..8]) == 0x0102_0304, '${utp_be32(wire[4..8])}'
	assert utp_be32(wire[8..12]) == 0x0506_0708, '${utp_be32(wire[8..12])}'
	assert utp_be32(wire[12..16]) == 0x0910_1112, '${utp_be32(wire[12..16])}'
	decoded := decode_utp_packet(wire) or {
		assert false, err.msg()
		return
	}
	assert decoded.typ == utp_st_data && decoded.version == utp_version, '${decoded.typ}/${decoded.version}'
	assert decoded.connection_id == 0x1234 && decoded.seq_nr == 0x2233 && decoded.ack_nr == 0x4455, '${decoded}'
	assert decoded.window_size == 0x0910_1112, '${decoded.window_size}'
	assert decoded.payload == [u8(1), 2, 3], '${decoded.payload}'
}

fn test_utp_syn_header_uses_the_bep29_nibble_order() {
	syn := new_utp_syn(0xabcd, 1)
	wire := encode_utp_packet(&syn) or { panic(err.msg()) }
	assert wire.len == utp_header_len, 'a SYN carries no payload: ${wire.len}'
	assert wire[0] == 0x41, 'type 4 in the high nibble, version 1 in the low: ${wire[0]}'
	assert wire[2] == 0xab && wire[3] == 0xcd, 'connection id is big endian: ${wire[2..4]}'
	assert wire[16] == 0 && wire[17] == 1, 'seq_nr is a 16-bit field: ${wire[16..18]}'
}

fn test_utp_extension_chain_survives_round_trip() {
	packet := UtpPacket{
		typ:           utp_st_state
		version:       utp_version
		connection_id: 7
		extensions:    [
			UtpExtension{ kind: 1, data: [u8(0), 0, 0, 3] },
			UtpExtension{ kind: 2, data: [u8(9), 8] },
		]
		payload:       [u8(4), 5]
	}
	wire := encode_utp_packet(&packet) or {
		assert false, err.msg()
		return
	}
	decoded := decode_utp_packet(wire) or {
		assert false, err.msg()
		return
	}
	assert decoded.extensions.len == 2, '${decoded.extensions.len}'
	assert decoded.extensions[0].kind == 1 && decoded.extensions[0].data == [u8(0), 0, 0, 3], '${decoded.extensions[0]}'
	assert decoded.extensions[1].kind == 2 && decoded.extensions[1].data == [u8(9), 8], '${decoded.extensions[1]}'
	assert decoded.payload == [u8(4), 5], '${decoded.payload}'
}

fn test_utp_rejects_a_short_header() {
	decode_utp_packet([u8(1), 2, 3]) or {
		assert err.msg().contains('short uTP header'), err.msg()
		return
	}
	assert false, 'a datagram shorter than 20 bytes must fail'
}

fn test_utp_rejects_an_unknown_version() {
	mut wire := []u8{len: utp_header_len}
	wire[0] = 0x02
	decode_utp_packet(wire) or {
		assert err.msg().contains('unsupported uTP version'), err.msg()
		return
	}
	assert false, 'version 2 must fail'
}

fn test_utp_rejects_a_truncated_extension() {
	mut wire := []u8{len: utp_header_len + 1}
	wire[0] = 0x01
	wire[1] = 1
	wire[utp_header_len] = 0
	decode_utp_packet(wire) or {
		assert err.msg().contains('truncated uTP extension header'), err.msg()
		return
	}
	assert false, 'an extension without a length byte must fail'
}
