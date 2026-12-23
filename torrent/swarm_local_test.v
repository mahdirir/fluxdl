module torrent

import crypto.sha1
import net.http
import os
import time

// LocalTracker answers every announce with the loopback seeder's peer. It is
// enough for a closed swarm: no DHT, no external tracker, no internet.
struct LocalTracker {
	peer_port int
}

pub fn (mut t LocalTracker) handle(_req http.Request) http.Response {
	mut body := 'd8:intervali1e5:peers6:'.bytes()
	body << [u8(127), 0, 0, 1, u8(t.peer_port >> 8), u8(t.peer_port & 0xff)]
	body << `e`
	return http.Response{
		body:        body.bytestr()
		status_code: 200
	}
}

fn serve_local_tracker(port int, peer_port int) {
	mut server := http.Server{
		addr:                 '127.0.0.1:${port}'
		handler:              LocalTracker{ peer_port: peer_port }
		show_startup_message: false
	}
	server.listen_and_serve()
}

fn seed_local(meta &Torrent, dir string, port int) {
	seed(meta, dir, port) or {}
}

// bencode_torrent builds a single-file metainfo with a real piece list.
fn bencode_torrent(name string, data []u8, piece_length int, announce_url string) []u8 {
	mut pieces := ''
	for i := 0; i < data.len; i += piece_length {
		end := if i + piece_length > data.len { data.len } else { i + piece_length }
		pieces += sha1.sum(data[i..end]).bytestr()
	}
	mut out := 'd8:announce${announce_url.len}:${announce_url}4:info'.bytes()
	out << 'd6:lengthi${data.len}e'.bytes()
	out << '4:name${name.len}:${name}'.bytes()
	out << '12:piece lengthi${piece_length}e'.bytes()
	out << '6:pieces${pieces.len}:'.bytes()
	out << pieces.bytes()
	out << 'ee'.bytes()
	return out
}

// This test starts a download, so like the other live tests it only counts
// when FLUXDL_LOCAL_SWARM is set. It runs on any platform with loopback TCP.
fn test_local_swarm_downloads_a_piece_verified_file() {
	if os.getenv('FLUXDL_LOCAL_SWARM') == '' {
		return
	}
	base := os.join_path(os.temp_dir(), 'fluxdl-swarm-test')
	os.rmdir_all(base) or {}
	seed_dir := os.join_path(base, 'seed')
	out_dir := os.join_path(base, 'out')
	os.mkdir_all(seed_dir) or { panic(err.msg()) }
	os.mkdir_all(out_dir) or { panic(err.msg()) }
	mut data := []u8{len: 64 * 1024}
	for i in 0 .. data.len {
		data[i] = u8(i % 251)
	}
	name := 'payload.bin'
	os.write_file_array(os.join_path(seed_dir, name), data) or { panic(err.msg()) }

	base_port := 20000 + os.getpid() % 10000
	tracker_port := base_port
	peer_port := base_port + 1
	raw := bencode_torrent(name, data, 16 * 1024, 'http://127.0.0.1:${tracker_port}/announce')
	meta := parse(raw) or { panic(err.msg()) }

	go serve_local_tracker(tracker_port, peer_port)
	go seed_local(meta, seed_dir, peer_port)
	time.sleep(1000 * time.millisecond)

	path := download_with_config(meta, out_dir, ClientConfig{ max_peers: 5 }) or {
		assert false, 'local swarm download failed: ${err.msg()}'
		return
	}
	got := os.read_bytes(path) or { panic(err.msg()) }
	assert got.len == data.len, 'downloaded ${got.len} of ${data.len}'
	assert got == data, 'downloaded bytes differ from the seeded payload'
}
