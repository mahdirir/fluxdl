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

fn utp_test_payload(n u8) []u8 {
	return [u8(n), u8(n + 1), u8(n + 2)]
}

fn test_utp_sequence_arithmetic_wraps_at_16_bits() {
	assert utp_seq_diff(0, 65535) == 1, '0 is one after 65535'
	assert utp_seq_lt(65535, 0), 'serial comparison must not use plain integers'
	assert !utp_seq_lt(0, 65535), 'serial comparison must not use plain integers'
	assert utp_seq_add(65535, u16(1)) == 0, 'sequence numbers wrap at 16 bits'
	assert utp_seq_add(65534, u16(3)) == 1, 'addition wraps too'
}

fn test_utp_receiver_reassembles_out_of_order_packets() {
	mut r := new_utp_receiver(10, 8)
	assert !r.on_data(12, utp_test_payload(2)), 'seq 12 waits behind a gap'
	assert !r.on_data(14, utp_test_payload(4)), 'seq 14 waits behind a gap'
	assert r.ack_nr == 10, 'the gap must not advance the cumulative ACK'
	assert r.ready.len == 0, 'nothing is deliverable before the gap is filled'

	assert r.on_data(11, utp_test_payload(1)), 'seq 11 closes the gap'
	assert r.ack_nr == 12, 'buffered seq 12 is drained immediately'
	assert r.ready.len == 2, 'two contiguous payloads are ready'
	assert r.on_data(13, utp_test_payload(3)), 'seq 13 drains the last buffered packet'
	assert r.ack_nr == 14, 'all four packets are now acknowledged'
	assert r.ready.len == 4, 'all four payloads are in order'

	first := r.pop_ready() or {
		assert false, 'expected the first ready payload'
		return
	}
	second := r.pop_ready() or {
		assert false, 'expected the second ready payload'
		return
	}
	third := r.pop_ready() or {
		assert false, 'expected the third ready payload'
		return
	}
	fourth := r.pop_ready() or {
		assert false, 'expected the fourth ready payload'
		return
	}
	assert first == utp_test_payload(1), '${first}'
	assert second == utp_test_payload(2), '${second}'
	assert third == utp_test_payload(3), '${third}'
	assert fourth == utp_test_payload(4), '${fourth}'
	assert r.pop_ready() == none, 'the ready queue is drained'
}

fn test_utp_receiver_suppresses_duplicates() {
	mut r := new_utp_receiver(10, 8)
	assert r.on_data(11, utp_test_payload(1))
	assert !r.on_data(11, utp_test_payload(9)), 'a duplicate of an ACKed packet is dropped'
	assert !r.on_data(10, utp_test_payload(8)), 'an old packet is dropped'
	assert !r.on_data(13, utp_test_payload(3)), 'seq 13 waits behind seq 12'
	assert !r.on_data(13, utp_test_payload(4)), 'a duplicate buffered packet is dropped'
	assert r.ready.len == 1, 'only seq 11 was delivered: ${r.ready.len}'
	assert r.buffered.len == 1, 'only one copy of seq 13 is buffered: ${r.buffered.len}'
	assert r.buffered[0].seq_nr == 13
	assert r.buffered[0].payload == utp_test_payload(3), 'the first copy wins'
}

fn test_utp_receiver_bounds_the_out_of_order_buffer() {
	mut r := new_utp_receiver(0, 2)
	assert !r.on_data(2, utp_test_payload(2))
	assert !r.on_data(3, utp_test_payload(3))
	assert !r.on_data(4, utp_test_payload(4)), 'a packet past the limit is dropped'
	assert r.buffered.len == 2, '${r.buffered.len}'
	assert r.buffered[0].seq_nr == 2 && r.buffered[1].seq_nr == 3
	assert r.ack_nr == 0, 'dropped data must not move the ACK'
	assert r.remaining_bytes() == 0
}

fn test_utp_sack_bitfield_marks_the_gap_and_survives_framing() {
	mut r := new_utp_receiver(10, 8)
	assert !r.on_data(12, utp_test_payload(2))
	assert !r.on_data(15, utp_test_payload(5))
	ext := r.sack_extension() or {
		assert false, 'a gap should produce a SACK extension'
		return
	}
	assert ext.kind == utp_sack_kind
	assert ext.data.len == 4, 'extension length is a multiple of four: ${ext.data.len}'
	assert ext.data[0] == u8(1 | 8), 'bits 0 and 3 are set: ${ext.data[0]}'
	assert utp_is_sacked(10, ext.data, 12), 'seq 12 is ack_nr + 2'
	assert utp_is_sacked(10, ext.data, 15), 'seq 15 is ack_nr + 5'
	assert !utp_is_sacked(10, ext.data, 11), 'the missing packet is not SACKed'

	mut ack := new_utp_state(5, 9, r.ack_nr, 4096)
	ack.extensions << ext
	wire := encode_utp_packet(&ack) or {
		assert false, err.msg()
		return
	}
	decoded := decode_utp_packet(wire) or {
		assert false, err.msg()
		return
	}
	bits := utp_sack_bitfield(&decoded)
	assert bits == ext.data, '${bits}'
	assert utp_is_sacked(decoded.ack_nr, bits, 15)
}

fn test_utp_sender_slow_start_adds_one_mtu_per_ack() {
	mut s := new_utp_sender(100, 100, 0)
	assert s.cwnd == 400, '${s.cwnd}'
	assert s.ssthresh == 6400, '${s.ssthresh}'
	for i in 1 .. 5 {
		s.on_send(u16(i), []u8{len: 100}, 0)
	}
	for i in 1 .. 5 {
		assert s.on_ack(u16(i), []u8{}) == 1, 'packet ${i} was outstanding'
		assert s.cwnd == 400 + i * 100, 'slow start grows by one MTU per ACK: ${s.cwnd}'
	}
	assert s.inflight.len == 0
	assert s.can_send()
}

fn test_utp_sender_switches_to_congestion_avoidance_at_ssthresh() {
	mut s := new_utp_sender(100, 100, 0)
	s.ssthresh = 450
	s.on_send(1, []u8{len: 100}, 0)
	assert s.on_ack(1, []u8{}) == 1
	assert s.cwnd == 500, 'slow start runs while cwnd < ssthresh: ${s.cwnd}'

	s.on_send(2, []u8{len: 100}, 0)
	assert s.on_ack(2, []u8{}) == 1
	assert s.cwnd == 520, 'congestion avoidance adds mtu*mtu/cwnd: ${s.cwnd}'
}

fn test_utp_retransmission_uses_exponential_backoff() {
	mut s := new_utp_sender(100, 100, 0)
	s.on_send(1, [u8(7)], 0)
	assert s.due(99).len == 0, 'the RTO has not elapsed'
	assert s.due(100).len == 1, 'the RTO has elapsed'
	assert s.effective_rto() == 100

	got := s.on_timeout(100)
	assert got.len == 1, 'the oldest packet is retransmitted'
	assert got[0].seq_nr == 1
	assert got[0].retransmits == 1
	assert s.backoff == 1, 'the RTO backs off after a timeout'
	assert s.effective_rto() == 200, 'backoff doubles the RTO: ${s.effective_rto()}'
	assert s.ssthresh == 200, 'ssthresh is halved: ${s.ssthresh}'
	assert s.cwnd == 100, 'cwnd restarts at one packet: ${s.cwnd}'
	assert s.due(299).len == 0
	assert s.due(300).len == 1
	assert s.retrans_count == 1
}

fn test_utp_sender_gives_up_after_max_retransmits() {
	mut s := new_utp_sender(100, 10, 0)
	s.on_send(1, [u8(1)], 0)
	mut sent := 0
	for i := 0; i < utp_max_retransmits + 2; i++ {
		sent += s.on_timeout(u64(i * 1000)).len
	}
	assert sent == utp_max_retransmits, '${sent} retransmissions were sent'
	assert s.inflight.len == 0, 'the packet is dropped after the limit'
}

fn test_utp_sender_uses_selective_acks_to_clear_holes() {
	mut s := new_utp_sender(100, 100, 0)
	s.on_send(1, [u8(1)], 0)
	s.on_send(2, [u8(2)], 0)
	s.on_send(3, [u8(3)], 0)
	mut sack := []u8{len: 4}
	assert !utp_is_sacked(1, sack, 3)
	sack[0] = u8(1)
	assert utp_is_sacked(1, sack, 3), 'bit 0 of the SACK is ack_nr + 2'
	assert s.on_ack(1, sack) == 2, 'packets 1 and 3 are acknowledged'
	assert s.inflight.len == 1
	assert s.inflight[0].seq_nr == 2, 'the hole is still outstanding'
	assert s.due(100).len == 1, 'the hole is retransmitted on timeout'
}

fn test_utp_sender_can_send_is_bounded_by_cwnd() {
	mut s := new_utp_sender(100, 100, 0)
	assert s.can_send()
	for i in 1 .. 5 {
		s.on_send(u16(i), []u8{len: 100}, 0)
	}
	assert !s.can_send(), 'four packets fill a four-MTU window: ${s.in_flight_bytes()}'
	assert s.on_ack(1, []u8{}) == 1
	assert s.can_send(), 'an ACK opens one packet of window'
	assert s.dup_acks == 0
	s.on_ack(1, []u8{})
	assert s.dup_acks == 1, 'a repeated ACK is counted as a duplicate'
}
