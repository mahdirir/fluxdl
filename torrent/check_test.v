module torrent

import crypto.sha1
import os

fn piece_hash(data []u8) string {
	return sha1.sum(data).bytestr()
}

fn check_dir(name string) string {
	dir := os.join_path(os.temp_dir(), name)
	os.mkdir_all(dir) or {}
	return dir
}

fn test_check_existing_pieces_single_file() {
	dir := check_dir('fluxdl-check-test')
	path := os.join_path(dir, 'data.bin')
	body := 'abcdefgh'.bytes()
	os.write_file_array(path, body) or { panic(err.msg()) }
	meta := Torrent{
		name:         'data.bin'
		length:       8
		piece_length: 4
		pieces:       [piece_hash(body[0..4]), piece_hash(body[4..8])]
		files:        [TorrentFile{ path: 'data.bin', length: 8 }]
	}
	have := check_existing_pieces(meta, path, false)
	assert have == [true, true], '${have}'
	mut corrupt := body.clone()
	corrupt[5] = `z`
	os.write_file_array(path, corrupt) or { panic(err.msg()) }
	after := check_existing_pieces(meta, path, false)
	assert after == [true, false], '${after}'
}

fn test_check_existing_pieces_multi_file() {
	dir := check_dir('fluxdl-check-test-multi')
	a := 'aaa'.bytes()
	b := 'bbb'.bytes()
	os.write_file_array(os.join_path(dir, 'a.bin'), a) or { panic(err.msg()) }
	os.write_file_array(os.join_path(dir, 'b.bin'), b) or { panic(err.msg()) }
	mut stream := a.clone()
	stream << b
	// The byte stream is aaa+bbb; piece length 4 gives aaab and bb.
	meta := Torrent{
		name:         'multi'
		length:       6
		piece_length: 4
		pieces:       [piece_hash(stream[0..4]), piece_hash(stream[4..6])]
		files:        [TorrentFile{ path: 'a.bin', length: 3 },
			TorrentFile{ path: 'b.bin', length: 3 }]
	}
	have := check_existing_pieces(meta, dir, true)
	assert have == [true, true], '${have}'
}

fn test_piece_size_handles_the_short_last_piece() {
	meta := Torrent{
		length:       10
		piece_length: 4
	}
	assert piece_size(meta, 0) == 4
	assert piece_size(meta, 2) == 2
}
