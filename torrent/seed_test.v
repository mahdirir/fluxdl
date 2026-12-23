module torrent

import os

fn seed_test_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'fluxdl-seed-test', name)
	os.mkdir_all(dir) or {}
	return dir
}

fn test_seed_reader_serves_a_single_file() {
	dir := seed_test_dir('single')
	os.write_file(os.join_path(dir, 'one.bin'), 'abcdef') or { panic(err.msg()) }
	mut r := SeedReader{
		files: [TorrentFile{
			path:   'one.bin'
			length: 6
		}]
		base:  dir
	}
	defer {
		r.close()
	}
	got := r.read_at(1, 3) or { panic(err.msg()) }
	assert got == 'bcd'.bytes(), '${got}'
}

fn test_seed_reader_crosses_a_file_boundary() {
	dir := seed_test_dir('multi')
	os.write_file(os.join_path(dir, 'a.bin'), 'abcd') or { panic(err.msg()) }
	os.write_file(os.join_path(dir, 'b.bin'), 'efgh') or { panic(err.msg()) }
	mut r := SeedReader{
		files: [TorrentFile{
			path:   'a.bin'
			length: 4
		}, TorrentFile{
			path:   'b.bin'
			length: 4
		}]
		base:  dir
	}
	defer {
		r.close()
	}
	got := r.read_at(2, 4) or { panic(err.msg()) }
	assert got == 'cdef'.bytes(), 'a block spanning two files: ${got}'
	whole := r.read_at(0, 8) or { panic(err.msg()) }
	assert whole == 'abcdefgh'.bytes(), '${whole}'
	r.read_at(6, 4) or {
		assert err.msg().contains('past the end'), err.msg()
		return
	}
	assert false, 'a range past the end must fail'
}

fn test_seed_stop_rule_honours_cancel_and_limits() {
	assert !seed_should_stop(0, 0, 0, 0, false), 'no limit and no cancel keeps seeding'
	assert seed_should_stop(0, 0, 0, 0, true), 'cancel ends an unlimited loop'
	assert seed_should_stop(100, 100, 0, 0, false), 'the ratio target stops'
	assert !seed_should_stop(99, 100, 0, 0, false), 'below the ratio target keeps going'
	assert seed_should_stop(0, 0, 1000 * 1000 * 1000, 1, false), 'the time limit stops'
	assert !seed_should_stop(0, 0, 999 * 1000 * 1000, 1, false), 'before the time limit'
}
