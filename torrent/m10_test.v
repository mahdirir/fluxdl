module torrent

import encoding.hex

fn multi_tracker_torrent() []u8 {
	return ('d8:announce9:tracker-x13:announce-listll9:tracker-ael9:tracker-bee8:url-listl13:http://seed/ae4:infod6:lengthi1e4:name5:hello12:piece lengthi16384e6:pieces20:01234567890123456789ee').bytes()
}

fn test_metainfo_keeps_tiers_and_web_seeds() {
	t := parse(multi_tracker_torrent()) or {
		assert false, err.msg()
		return
	}
	assert t.announce_list.len == 2, '${t.announce_list}'
	assert t.announce_list[1] == 'tracker-b', t.announce_list[1]
	assert t.web_seeds.len == 1 && t.web_seeds[0] == 'http://seed/a', '${t.web_seeds}'
	assert t.info_hash_raw.len == 20, 'the info hash must survive the new fields'
}

fn test_tracker_options_merge_and_exclude_without_duplicates() {
	t := parse(multi_tracker_torrent()) or {
		assert false, err.msg()
		return
	}
	urls := t.trackers(['tracker-c', 'tracker-a'], ['tracker-b'])
	assert urls == ['tracker-x', 'tracker-a', 'tracker-c'], '${urls}'
}

fn test_magnet_keeps_every_tracker_not_only_the_first() {
	m := parse_magnet('magnet:?xt=urn:btih:0123456789012345678901234567890123456789&tr=http%3A%2F%2Fa%2Fannounce&tr=udp%3A%2F%2Fb%3A6881') or {
		assert false, err.msg()
		return
	}
	assert m.announce_list.len == 2, '${m.announce_list}'
	assert m.announce == 'http://a/announce', m.announce
}

fn test_udp_replies_are_matched_to_their_transaction() {
	mut connect := []u8{}
	put_be32(mut connect, 0)
	put_be32(mut connect, 7)
	put_be64(mut connect, 12345)
	assert parse_udp_connect(connect, 7) or { 0 } == 12345, 'the connect id is quoted back'
	parse_udp_connect(connect, 8) or {
		assert err.msg().contains('bad UDP connect'), err.msg()
		return
	}
	assert false, 'a reply to another transaction must be ignored'
}

fn test_udp_announce_decodes_compact_peers_after_the_header() {
	mut reply := []u8{}
	put_be32(mut reply, 1)
	put_be32(mut reply, 3)
	put_be32(mut reply, 1800)
	put_be32(mut reply, 1)
	put_be32(mut reply, 2)
	reply << [u8(93), 184, 104, 1, 26, 225]
	peers := parse_udp_announce(reply, 3) or {
		assert false, err.msg()
		return
	}
	assert peers.len == 1, '${peers.len}'
	assert peers[0].ip == '93.184.104.1' && peers[0].port == 6881, '${peers[0]}'
}

fn test_lpd_message_round_trips_the_info_hash_and_port() {
	hash := hex.decode('0123456789012345678901234567890123456789') or { panic(err.msg()) }
	raw := encode_lpd(hash, 6999)
	msg := parse_lpd(raw) or {
		assert false, 'LPD message did not parse'
		return
	}
	assert msg.port == 6999, '${msg.port}'
	assert msg.info_hash.bytestr() == hash.bytestr(), 'the info hash must survive the headers'
}

fn test_saved_dht_nodes_reject_bad_lines() {
	nodes := decode_nodes('router.example:6881\nbad-port:abc\n\n')
	assert nodes.len == 1 && nodes[0] == 'router.example:6881', '${nodes}'
	assert encode_nodes(nodes) == 'router.example:6881\n', encode_nodes(nodes)
}

fn test_piece_priority_wins_and_rarest_is_the_tie_break() {
	mut availability := map[int]int{}
	availability[0] = 1
	availability[1] = 9
	mut priorities := map[int]int{}
	priorities[1] = 5
	order := piece_order(3, availability, priorities, [])
	assert order[0] == 1, 'the prioritised piece goes first: ${order}'
	assert order[1] == 2 && order[2] == 0, 'rarest first for the rest: ${order}'
	subset := piece_order(3, availability, priorities, [2])
	assert subset == [2], 'selective download fetches only chosen pieces: ${subset}'
}

fn multi_file_torrent() []u8 {
	return ('d8:announce9:tracker-x4:infod5:filesld6:lengthi4e4:pathl5:a.binee' +
		'd6:lengthi2e4:pathl5:b.bineee' +
		'4:name3:foo12:piece lengthi4e6:pieces40:' +
		'0123456789012345678901234567890123456789' + 'ee').bytes()
}

fn test_multi_file_piece_targets_map_to_the_right_file_and_offset() {
	t := parse(multi_file_torrent()) or {
		assert false, err.msg()
		return
	}
	assert t.files.len == 2 && t.length == 6, '${t.files.len} files, ${t.length} bytes'
	first := piece_targets(&t, 0)
	assert first.len == 1 && first[0].file_index == 0 && first[0].length == 4, '${first}'
	second := piece_targets(&t, 1)
	assert second.len == 1, 'the second piece is entirely in the second file: ${second}'
	assert second[0].file_index == 1 && second[0].offset == 0 && second[0].length == 2, '${second[0]}'
}

fn test_select_file_maps_to_overlapping_pieces() {
	t := parse(multi_file_torrent()) or {
		assert false, err.msg()
		return
	}
	chosen := pieces_for_files(&t, [2])
	assert chosen == [1], 'file 2 starts at byte 4, inside piece 1: ${chosen}'
	all := pieces_for_files(&t, [1, 2])
	assert all == [0, 1], 'both files select both pieces: ${all}'
}

fn test_aria2_priority_expression_sets_head_and_tail() {
	priorities := parse_piece_priorities('head=1,tail=1,2-3', 5)
	assert priorities[0] == 2 && priorities[4] == 2, 'head and tail are strongest: ${priorities}'
	assert priorities[1] == 1 && priorities[2] == 1, 'an explicit range is next: ${priorities}'
	assert 3 !in priorities, 'piece four was not named: ${priorities}'
}

fn test_seed_limits_are_satisfied_by_either_ratio_or_time() {
	assert should_stop(100, 100, 0, 0), 'ratio reached'
	assert should_stop(0, 100, 10 * 1000 * 1000 * 1000, 10), 'time reached'
	assert !should_stop(99, 100, 9 * 1000 * 1000 * 1000, 10), 'neither reached yet'
	assert !should_stop(0, 0, 0, 0), 'no limits means keep seeding'
}
