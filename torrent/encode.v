// encode.v - canonical bencode for the safe subset of metainfo.
//
// The decoder in metainfo.v accepts any bencode a peer might send. This file
// is the other direction: given a parsed Torrent (or a decoded BValue), it
// emits one deterministic byte sequence. Canonical here means:
//
//   * dictionary keys are sorted by their raw bytes;
//   * integers have no leading zeros (i64's decimal form is already canonical);
//   * string lengths are decimal byte counts, never estimated from runes;
//   * no unknown fields survive - only what torrent.parse reads is written.
//
// That last rule is the security boundary: a hostile metainfo may carry extra
// extension dictionaries, and re-encoding it through here drops them. A child
// process can therefore hand a caller a normalized document it can re-parse
// without ever seeing the original bytes again.
//
// This file is pure: no sockets, no files, no clock, no process.

module torrent

import strings

// encode_value renders any decoded BValue as canonical bencode. It is used by
// the sandbox child to normalize non-metainfo frames and by tests to build
// byte-exact fixtures without hand-writing length prefixes.
pub fn encode_value(v BValue) []u8 {
	mut b := strings.new_builder(128)
	write_value(mut b, v)
	out := b.str().bytes()
	unsafe {
		b.free()
	}
	return out
}

fn write_value(mut b strings.Builder, v BValue) {
	match v {
		i64 {
			b.write_u8(`i`)
			b.write_decimal(v)
			b.write_u8(`e`)
		}
		string {
			write_bstring(mut b, v)
		}
		[]BValue {
			b.write_u8(`l`)
			for item in v {
				write_value(mut b, item)
			}
			b.write_u8(`e`)
		}
		map[string]BValue {
			b.write_u8(`d`)
			mut keys := []string{cap: v.len}
			for key, _ in v {
				keys << key
			}
			keys.sort()
			for key in keys {
				write_bstring(mut b, key)
				value := v[key] or { continue }
				write_value(mut b, value)
			}
			b.write_u8(`e`)
		}
	}
}

fn write_bstring(mut b strings.Builder, s string) {
	b.write_decimal(i64(s.len))
	b.write_u8(`:`)
	b.write_string(s)
}

// encode renders a parsed Torrent back to canonical metainfo bytes. It keeps
// exactly the fields the parser reads: announce, announce-list, url-list, and
// info with name, piece length, pieces and the file table. httpseeds and any
// extension fields are deliberately not part of the safe subset, so they are
// dropped rather than copied through a trust boundary.
//
// The single-file / multi-file shape is inferred from the file table. parse()
// always fills files with at least one entry, using name as the path for a
// single-file torrent; detecting that shape keeps the info dictionary (and so
// the info hash) stable for the common case.
pub fn encode(t &Torrent) ![]u8 {
	if t.name == '' {
		return error('torrent encode: empty name')
	}
	if t.piece_length <= 0 {
		return error('torrent encode: bad piece length')
	}
	if t.pieces.len == 0 {
		return error('torrent encode: no pieces')
	}
	for piece in t.pieces {
		if piece.len != 20 {
			return error('torrent encode: piece hash is not 20 bytes')
		}
	}

	mut info := map[string]BValue{}
	info['name'] = BValue(t.name)
	info['piece length'] = BValue(i64(t.piece_length))
	mut raw_pieces := strings.new_builder(t.pieces.len * 20)
	for piece in t.pieces {
		raw_pieces.write_string(piece)
	}
	info['pieces'] = BValue(raw_pieces.str())
	unsafe {
		raw_pieces.free()
	}

	single_file := t.files.len == 0 || (t.files.len == 1 && t.files[0].path == t.name)
	if single_file {
		info['length'] = BValue(t.length)
	} else {
		mut entries := []BValue{cap: t.files.len}
		for file in t.files {
			mut entry := map[string]BValue{}
			mut parts := []BValue{cap: 4}
			for part in split_path(file.path) {
				parts << BValue(part)
			}
			entry['path'] = BValue(parts)
			entry['length'] = BValue(file.length)
			entries << BValue(entry)
		}
		info['files'] = BValue(entries)
	}

	mut root := map[string]BValue{}
	if t.announce != '' {
		root['announce'] = BValue(t.announce)
	}
	if t.announce_list.len > 0 {
		mut urls := []BValue{cap: t.announce_list.len}
		for url in t.announce_list {
			urls << BValue(url)
		}
		root['announce-list'] = BValue(urls)
	}
	if t.web_seeds.len > 0 {
		mut urls := []BValue{cap: t.web_seeds.len}
		for url in t.web_seeds {
			urls << BValue(url)
		}
		root['url-list'] = BValue(urls)
	}
	root['info'] = BValue(info)
	return encode_value(BValue(root))
}

// split_path undoes the '/' join that parse() applies to a BEP 3 path list.
fn split_path(path string) []string {
	mut out := []string{}
	mut cur := []u8{}
	for c in path.bytes() {
		if c == `/` {
			out << cur.bytestr()
			cur = []u8{}
		} else {
			cur << c
		}
	}
	out << cur.bytestr()
	return out
}
