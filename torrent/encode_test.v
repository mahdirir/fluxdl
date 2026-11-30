module torrent

// Each _test.v file is compiled on its own, so fixtures live here rather than
// being borrowed from metainfo_test.v.

const canonical_single = 'd8:announce14:http://tracker4:infod6:lengthi4e4:name5:a.bin12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxee'

// Same document, but info's keys are in parse order instead of sorted order.
// It is valid bencode and must parse to the same Torrent; encode() normalises it.
const scramble_single = 'd8:announce14:http://tracker4:infod4:name5:a.bin12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxx6:lengthi4eee'

fn same_torrent(a &Torrent, b &Torrent) bool {
	if a.announce != b.announce || a.name != b.name || a.piece_length != b.piece_length || a.length != b.length {
		return false
	}
	if a.announce_list.join('|') != b.announce_list.join('|') {
		return false
	}
	if a.web_seeds.join('|') != b.web_seeds.join('|') {
		return false
	}
	if a.pieces.join('|') != b.pieces.join('|') {
		return false
	}
	if a.files.len != b.files.len {
		return false
	}
	for i, file in a.files {
		other := b.files[i]
		if file.path != other.path || file.length != other.length {
			return false
		}
	}
	return true
}

fn multi_root() BValue {
	mut entry := map[string]BValue{}
	entry['length'] = BValue(i64(3))
	mut first_path := []BValue{}
	first_path << BValue('sub')
	first_path << BValue('b.bin')
	entry['path'] = BValue(first_path)
	mut second := map[string]BValue{}
	second['length'] = BValue(i64(5))
	mut second_path := []BValue{}
	second_path << BValue('a.bin')
	second['path'] = BValue(second_path)
	mut info := map[string]BValue{}
	info['name'] = BValue('bundle')
	info['piece length'] = BValue(i64(8))
	info['pieces'] = BValue('abcdefghijklmnopqrst')
	mut files := []BValue{}
	files << BValue(entry)
	files << BValue(second)
	info['files'] = BValue(files)
	mut root := map[string]BValue{}
	root['announce'] = BValue('http://tracker/announce')
	mut trackers := []BValue{}
	trackers << BValue('http://one')
	trackers << BValue('http://two')
	root['announce-list'] = BValue(trackers)
	mut seeds := []BValue{}
	seeds << BValue('http://webseed')
	root['url-list'] = BValue(seeds)
	root['info'] = BValue(info)
	return BValue(root)
}

fn test_encode_value_sorts_dict_keys_and_normalises_integers() {
	value := decode('d1:zi0003e1:a1:Ae'.bytes()) or { panic(err.msg()) }
	got := encode_value(value).bytestr()
	assert got == 'd1:a1:A1:zi3ee', got
}

fn test_encode_value_keeps_binary_strings_byte_exact() {
	raw := [u8(0), u8(10), u8(13), u8(0xff), u8(92)]
	got := encode_value(BValue(raw.bytestr()))
	mut want := '5:'.bytes()
	want << raw
	assert got == want, 'binary string was altered'
}

fn test_encode_is_deterministic_across_calls() {
	first := encode_value(multi_root())
	second := encode_value(multi_root())
	assert first == second, 'canonical output must not depend on map iteration order'
	assert first.bytestr().starts_with('d8:announce23:http://tracker/announce'), first.bytestr()
}

fn test_encode_round_trips_a_single_file_torrent() {
	meta := parse(canonical_single.bytes()) or { panic(err.msg()) }
	out := encode(&meta) or { panic(err.msg()) }
	assert out.bytestr() == canonical_single, out.bytestr()
	again := parse(out) or { panic(err.msg()) }
	assert same_torrent(&meta, &again), 'the re-encoded document changed the parsed fields'
	assert again.info_hash_raw == meta.info_hash_raw, 'a canonical info dictionary must keep its info hash'
}

fn test_encode_canonicalises_a_noncanonical_info_dict() {
	meta := parse(scramble_single.bytes()) or { panic(err.msg()) }
	out := encode(&meta) or { panic(err.msg()) }
	assert out.bytestr() == canonical_single, out.bytestr()
	again := parse(out) or { panic(err.msg()) }
	assert same_torrent(&meta, &again), 'normalising key order must not change the metadata'
	// The raw info bytes did change, which is the point: the old order was not
	// canonical and a stable info hash is only possible after normalisation.
	assert again.info_hash_raw != meta.info_hash_raw, 'the input was not canonical'
}

fn test_encode_round_trips_a_multi_file_torrent() {
	raw := encode_value(multi_root())
	meta := parse(raw) or { panic(err.msg()) }
	assert meta.files.len == 2, '${meta.files.len}'
	out := encode(&meta) or { panic(err.msg()) }
	again := parse(out) or { panic(err.msg()) }
	assert same_torrent(&meta, &again), 'multi-file metadata did not survive a round trip'
	assert again.announce_list.join(',') == 'http://one,http://two', again.announce_list.join(',')
	assert again.web_seeds.join(',') == 'http://webseed', again.web_seeds.join(',')
	assert !out.bytestr().contains('i8e6:length'), 'a multi-file info dictionary must not carry a length'
}

fn test_encode_drops_fields_outside_the_safe_subset() {
	mut root := map[string]BValue{}
	root['announce'] = BValue('http://tracker')
	root['httpseeds'] = BValue('http://template|A\nhttp://template|B')
	root['x-extra'] = BValue('must not cross the boundary')
	mut info := map[string]BValue{}
	info['name'] = BValue('a.bin')
	info['piece length'] = BValue(i64(4))
	info['pieces'] = BValue('xxxxxxxxxxxxxxxxxxxx')
	info['length'] = BValue(i64(4))
	info['x-unknown'] = BValue(i64(1))
	root['info'] = BValue(info)
	meta := parse(encode_value(BValue(root))) or { panic(err.msg()) }
	out := encode(&meta) or { panic(err.msg()) }
	text := out.bytestr()
	assert !text.contains('httpseeds'), 'a non-safelist field survived: ${text}'
	assert !text.contains('x-extra'), 'a non-safelist field survived: ${text}'
	assert !text.contains('x-unknown'), 'a non-safelist field survived: ${text}'
}

fn test_encode_rejects_a_torrent_it_cannot_represent() {
	// A magnet has a name but no metainfo: piece_length and pieces are zero.
	// Torrent fields are immutable, so this is the clean way to feed encode()
	// a Torrent it must refuse rather than emitting nonsense.
	magnet := parse_magnet('magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567') or {
		panic(err.msg())
	}
	encode(&magnet) or {
		assert err.msg().contains('bad piece length'), err.msg()
		return
	}
	assert false, 'a torrent without metainfo must not encode'
}
