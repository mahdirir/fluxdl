module rpc

import fluxdl.plan
import fluxdl.session
import fluxdl.torrent
import fluxdl.transfer
import fluxdl.transports
import encoding.base64
import json2
import os
import strings
import time

// A fetcher that never opens a socket. It lets the RPC tests assert the wire
// shape instead of waiting for a download, which is the whole division of
// labour between this module and transfer.
struct TestFetcher {}

pub fn (f TestFetcher) head(url string) !transfer.Meta {
	return transfer.Meta{ length: 1024, ranges: true }
}

pub fn (f TestFetcher) fetch(url string, seg plan.Segment, path string) !i64 {
	return seg.len()
}

fn new_test_manager(secret string) &Manager {
	dir := os.join_path(os.temp_dir(), 'fluxdl-rpc-test')
	os.mkdir_all(dir) or {}
	p := os.join_path(dir, 'test.session')
	os.rm(p) or {}
	mut m := new_manager(secret, p)
	m.auto_start = false
	m.fetcher = &TestFetcher{}
	m.options['dir'] = dir
	return m
}

fn payload(raw string) json2.Any {
	return json2.decode[json2.Any](raw) or { json2.Any('') }
}

fn result_of(raw string) json2.Any {
	obj := any_map(payload(raw))
	return field(obj, 'result')
}

fn error_of(raw string) json2.Any {
	obj := any_map(payload(raw))
	return field(obj, 'error')
}

fn test_add_uri_returns_a_sixteen_character_gid() {
	mut m := new_test_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := any_str(result_of(raw))
	assert gid.len == 16, 'gid is ${gid}'
	assert m.downloads[gid].status == 'waiting', m.downloads[gid].status
}

fn test_numeric_fields_are_strings_on_the_wire() {
	mut m := new_test_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := any_str(result_of(raw))
	m.set_started(gid, 1024, 'f.bin', 'D:/x', 'f.bin')
	status_raw := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.tellStatus","params":["${gid}"]}')
	status := any_map(result_of(status_raw))
	match field(status, 'totalLength') {
		string {
			assert any_str(field(status, 'totalLength')) == '1024', 'totalLength must be a string'
		}
		else {
			assert false, 'totalLength was not a string'
		}
	}
	assert any_str(field(status, 'gid')) == gid, 'gid round trip'
}

fn test_a_wrong_token_is_rejected() {
	mut m := new_test_manager('s3cret')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	err := any_map(error_of(raw))
	assert any_str(field(err, 'message')) == 'Unauthorized', 'wrong token must be rejected'
}

fn test_a_right_token_is_stripped_before_dispatch() {
	mut m := new_test_manager('s3cret')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":["token:s3cret",["https://a/f.bin"]]}')
	gid := any_str(result_of(raw))
	assert gid.len == 16, 'the token must not become a URI: ${raw}'
	assert m.downloads[gid].uri == 'https://a/f.bin', m.downloads[gid].uri
}

fn test_multicall_wraps_each_result_in_an_array() {
	mut m := new_test_manager('s3cret')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"system.multicall","params":["token:s3cret",[{"methodName":"aria2.getVersion","params":[]},{"methodName":"aria2.tellActive","params":[]}]]}')
	rows := any_arr(result_of(raw))
	assert rows.len == 2, 'two calls in, two results out: ${raw}'
	first := any_arr(rows[0])
	assert first.len == 1, 'a successful multicall result is a one-element array'
	version_obj := any_map(first[0])
	assert any_str(field(version_obj, 'version')).starts_with('1.37.0-'), any_str(field(version_obj, 'version'))
}

// The real client (Fluxget) sends the token on EACH inner call and none on
// the batch. This was found by the live cut-over test: the batch-token shape
// above answered fine while the app's shape returned Unauthorized.
fn test_multicall_carries_the_token_on_inner_calls() {
	mut m := new_test_manager('s3cret')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"system.multicall","params":[[{"methodName":"aria2.getVersion","params":["token:s3cret"]},{"methodName":"aria2.tellActive","params":["token:s3cret"]}]]}')
	rows := any_arr(result_of(raw))
	assert rows.len == 2, 'two calls in, two results out: ${raw}'
	first := any_arr(rows[0])
	assert first.len == 1, 'a successful multicall result is a one-element array: ${raw}'
	version_obj := any_map(first[0])
	assert any_str(field(version_obj, 'version')).starts_with('1.37.0-'), any_str(field(version_obj, 'version'))
	bad := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"system.multicall","params":[[{"methodName":"aria2.getVersion","params":["token:wrong"]}]]}')
	assert any_str(field(any_map(error_of(bad)), 'message')) == 'Unauthorized', bad
}

fn test_a_failed_download_reports_error_code_and_message_not_error() {
	mut m := new_test_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := any_str(result_of(raw))
	m.set_error(gid, 7, 'disk full')
	status_raw := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.tellStatus","params":["${gid}"]}')
	status := any_map(result_of(status_raw))
	assert any_str(field(status, 'errorCode')) == '7', any_str(field(status, 'errorCode'))
	assert any_str(field(status, 'errorMessage')) == 'disk full', any_str(field(status, 'errorMessage'))
	assert 'error' in status == false, 'aria2 never sends an `error` field in tellStatus'
}

fn test_save_session_writes_aria2_format() {
	mut m := new_test_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	assert any_str(result_of(raw)).len == 16, raw
	saved := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.saveSession","params":[]}')
	assert any_str(result_of(saved)) == 'OK', saved
	entries, skipped := session.load(m.session_path)
	assert skipped == 0, '${skipped}'
	assert entries.len == 1, '${entries.len}'
	assert entries[0].uri == 'https://a/f.bin', entries[0].uri
}

fn test_unknown_method_is_a_json_rpc_error() {
	mut m := new_test_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":9,"method":"aria2.notAMethod","params":[]}')
	err := any_map(error_of(raw))
	assert any_num_str(field(err, 'code')) == '-32601', '${raw}'
}

// The status cache is the hot path. These assertions would all fail if a
// mutation forgot to bump the version: the poll would keep answering the
// previously cached bytes.
fn test_the_status_cache_invalidates_on_every_state_change() {
	mut m := new_test_manager('')
	added := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := any_str(result_of(added))

	mut active := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.tellActive","params":[]}')
	assert any_arr(result_of(active)).len == 0, 'a waiting download is not active'

	m.set_started(gid, 1024, 'f.bin', 'D:/x', 'f.bin')
	active = m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.tellActive","params":[]}')
	assert any_arr(result_of(active)).len == 1, 'set_started must invalidate the cache'

	paused := m.handle_payload('{"jsonrpc":"2.0","id":4,"method":"aria2.pause","params":["${gid}"]}')
	assert any_str(result_of(paused)) == gid, paused
	active = m.handle_payload('{"jsonrpc":"2.0","id":5,"method":"aria2.tellActive","params":[]}')
	assert any_arr(result_of(active)).len == 0, 'pause must invalidate the cache'
}

fn test_remove_invalidates_the_status_cache() {
	mut m := new_test_manager('')
	added := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := any_str(result_of(added))
	m.set_started(gid, 1024, 'f.bin', 'D:/x', 'f.bin')
	_ = m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.tellStatus","params":["${gid}"]}')

	_ = m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.remove","params":["${gid}"]}')
	after := m.handle_payload('{"jsonrpc":"2.0","id":4,"method":"aria2.tellStatus","params":["${gid}"]}')
	status := any_map(result_of(after))
	assert any_str(field(status, 'status')) == 'removed', 'remove left a stale cached row: ${after}'
}

fn test_global_stat_and_option_caches_follow_their_mutations() {
	mut m := new_test_manager('')
	mut stat_raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.getGlobalStat","params":[]}')
	assert any_num_str(field(any_map(result_of(stat_raw)), 'numActive')) == '0', stat_raw

	_ = m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	stat_raw = m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.getGlobalStat","params":[]}')
	assert any_num_str(field(any_map(result_of(stat_raw)), 'numWaiting')) == '1', stat_raw

	mut opts_raw := m.handle_payload('{"jsonrpc":"2.0","id":4,"method":"aria2.getGlobalOption","params":[]}')
	assert any_str(field(any_map(result_of(opts_raw)), 'dir')) != '', opts_raw
	_ = m.handle_payload('{"jsonrpc":"2.0","id":5,"method":"aria2.changeGlobalOption","params":[{"dir":"D:/new"}]}')
	opts_raw = m.handle_payload('{"jsonrpc":"2.0","id":6,"method":"aria2.getGlobalOption","params":[]}')
	assert any_str(field(any_map(result_of(opts_raw)), 'dir')) == 'D:/new', opts_raw
}

fn test_direct_json_string_matches_json2() {
	for value in ['plain', 'a"b', 'a\\b', 'line\nbreak', 'tab\there', 'control\u0001'] {
		mut sb := strings.new_builder(64)
		write_json_string(mut sb, value)
		assert sb.str() == json2.encode(value), '${value}: ${sb.str()} != ${json2.encode(value)}'
		unsafe {
			sb.free()
		}
	}
}

fn test_readiness_reflects_manager_state() {
	mut m := new_test_manager('')
	assert !m.is_ready(), 'a new manager is not ready'
	m.ready = true
	assert m.is_ready(), 'readiness flips after restore'
}

fn test_a_notification_gets_no_response() {
	mut m := new_test_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","method":"aria2.getVersion","params":[]}')
	assert raw == '', 'a request without id must not be answered: ${raw}'
}

fn test_pause_and_remove_signal_the_worker_to_stop() {
	mut m := new_test_manager('')
	added := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := any_str(result_of(added))
	cancel := m.cancels[gid] or { panic('no cancel token') }
	assert !cancel.is_stopped(), 'a new worker runs'
	_ = m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.pause","params":["${gid}"]}')
	assert cancel.is_stopped(), 'pause must stop the worker'
}

fn test_unpause_restarts_the_worker() {
	mut m := new_test_manager('')
	added := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := any_str(result_of(added))
	_ = m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.pause","params":["${gid}"]}')
	old := m.cancels[gid] or { panic('no cancel token') }
	assert old.is_stopped(), 'pause stops the token'
	// A restart must go through a fetcher that cannot open a socket.
	m.registry = transports.with_http(&TestFetcher{})
	m.auto_start = true
	unpaused := m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.unpause","params":["${gid}"]}')
	assert any_str(result_of(unpaused)) == gid, unpaused
	fresh := m.cancels[gid] or { panic('no cancel token') }
	assert !fresh.is_stopped(), 'unpause mints a fresh token'
	mut status := ''
	for _ in 0 .. 500 {
		m.mu.lock()
		status = m.downloads[gid].status
		m.mu.unlock()
		if status == 'complete' || status == 'error' {
			break
		}
		time.sleep(2 * time.millisecond)
	}
	assert status == 'complete', status
}

fn test_session_restore_and_notice_queue() {
	mut m := new_test_manager('')
	entries := [session.Entry{
		uri:     'https://a/restored.bin'
		options: map[string]string{}
	}]
	session.save(m.session_path, entries) or { panic(err.msg()) }
	assert m.restore_session() == 1, 'one row restored'

	mut notices := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.getNotices","params":[]}')
	rows := any_arr(result_of(notices))
	assert rows.len >= 1, 'restore records a notice: ${notices}'
	assert any_str(rows[0]).contains('restored 1'), any_str(rows[0])

	notices = m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.getNotices","params":[]}')
	assert any_arr(result_of(notices)).len == 0, 'drain clears the queue'
}

fn test_the_queue_refuses_to_grow_past_the_cap() {
	mut m := new_test_manager('')
	m.order = []string{len: 10000}
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	err := any_map(error_of(raw))
	assert any_str(field(err, 'message')) == 'queue full', raw
}

fn test_force_pause_matches_pause() {
	mut m := new_test_manager('')
	added := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := any_str(result_of(added))
	raw := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.forcePause","params":["${gid}"]}')
	assert any_str(result_of(raw)) == gid, raw
	assert m.downloads[gid].status == 'paused', m.downloads[gid].status
}

fn test_force_pause_all_matches_pause_all() {
	mut m := new_test_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.forcePauseAll","params":[]}')
	assert any_str(result_of(raw)) == 'OK', raw
}

fn test_force_shutdown_matches_shutdown() {
	mut m := new_test_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.forceShutdown","params":[]}')
	assert any_str(result_of(raw)) == 'OK', raw
	assert m.shutdown, 'forceShutdown must stop the daemon'
}

fn test_purge_download_result_drops_only_finished_rows() {
	mut m := new_test_manager('')
	first := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/one.bin"]]}')
	gone := any_str(result_of(first))
	second := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.addUri","params":[["https://a/two.bin"]]}')
	stays := any_str(result_of(second))
	_ = m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.remove","params":["${gone}"]}')
	assert m.downloads[gone].status == 'removed', m.downloads[gone].status
	raw := m.handle_payload('{"jsonrpc":"2.0","id":4,"method":"aria2.purgeDownloadResult","params":[]}')
	assert any_str(result_of(raw)) == 'OK', raw
	assert gone !in m.downloads, 'a removed row must be purged'
	assert stays in m.downloads, 'a live row must survive the purge'
	assert m.order == [stays], 'the queue order must shrink: ${m.order}'
}

fn test_get_session_info_returns_the_daemon_id() {
	mut m := new_test_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.getSessionInfo","params":[]}')
	info := any_map(result_of(raw))
	assert any_str(field(info, 'sessionId')) == m.session_id, raw
	assert m.session_id != '', 'a daemon run must have an id'
}

fn test_change_position_reorders_the_queue() {
	mut m := new_test_manager('')
	mut gids := []string{}
	for i, name in ['one.bin', 'two.bin', 'three.bin'] {
		added := m.handle_payload('{"jsonrpc":"2.0","id":${i + 1},"method":"aria2.addUri","params":[["https://a/${name}"]]}')
		gids << any_str(result_of(added))
	}
	mut raw := m.handle_payload('{"jsonrpc":"2.0","id":9,"method":"aria2.changePosition","params":["${gids[2]}",0,"POS_SET"]}')
	// A bare number, not a quoted string: the client reads the new position
	// as an integer, and a string would decode as a silent zero.
	assert raw.contains('"result":0'), 'the new position must be a JSON number: ${raw}'
	assert m.order[0] == gids[2], 'three.bin must move first: ${m.order}'
	raw = m.handle_payload('{"jsonrpc":"2.0","id":10,"method":"aria2.changePosition","params":["${gids[2]}",2,"POS_CUR"]}')
	assert raw.contains('"result":2'), raw
	raw = m.handle_payload('{"jsonrpc":"2.0","id":11,"method":"aria2.changePosition","params":["${gids[0]}",0,"POS_END"]}')
	assert m.order[m.order.len - 1] == gids[0], 'one.bin must move last: ${m.order}'
	bad := m.handle_payload('{"jsonrpc":"2.0","id":12,"method":"aria2.changePosition","params":["${gids[0]}",0,"SIDEWAYS"]}')
	err := any_map(error_of(bad))
	assert any_str(field(err, 'message')).contains('POS_SET'), bad
	missing := m.handle_payload('{"jsonrpc":"2.0","id":13,"method":"aria2.changePosition","params":["0000000000999999",0,"POS_SET"]}')
	assert any_str(field(any_map(error_of(missing)), 'message')) == 'GID not found', missing
}

// tiny_torrent is the smallest blob torrent.parse accepts: one 1-byte file,
// one 16 KiB piece, one 20-byte hash.
fn tiny_torrent() []u8 {
	return ('d8:announce9:tracker-x4:infod6:lengthi1e4:name5:hello12:piece lengthi16384e6:pieces20:' +
		'01234567890123456789' + 'ee').bytes()
}

fn test_add_torrent_accepts_a_path_or_base64() {
	mut m := new_test_manager('')
	dir := os.join_path(os.temp_dir(), 'fluxdl-rpc-test')
	blob := os.join_path(dir, 'tiny.torrent')
	// A Windows path carries backslashes, which are JSON escapes: double them.
	jblob := blob.replace('\\', '\\\\')
	os.write_file(blob, tiny_torrent().bytestr()) or { panic(err.msg()) }
	by_path := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addTorrent","params":["${jblob}"]}')
	gid := any_str(result_of(by_path))
	assert gid.len == 16, 'a path install must queue: ${by_path}'
	encoded := base64.encode(tiny_torrent())
	by_blob := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.addTorrent","params":["${encoded}"]}')
	gid2 := any_str(result_of(by_blob))
	assert gid2.len == 16, 'a base64 install must queue: ${by_blob}'
	bad := m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.addTorrent","params":["/no/such/file.torrent"]}')
	assert any_str(field(any_map(error_of(bad)), 'message')).contains('cannot read torrent'), bad
}

fn test_no_torrent_disables_swarm_methods() {
	mut m := new_test_manager('')
	m.no_torrent = true
	dir := os.join_path(os.temp_dir(), 'fluxdl-rpc-test')
	blob := os.join_path(dir, 'tiny.torrent')
	jblob := blob.replace('\\', '\\\\')
	os.write_file(blob, tiny_torrent().bytestr()) or { panic(err.msg()) }
	mut denied := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addTorrent","params":["${jblob}"]}')
	assert any_str(field(any_map(error_of(denied)), 'message')) == 'torrent support is disabled', denied
	denied = m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.addMagnet","params":["magnet:?xt=urn:btih:0123456789012345678901234567890123456789"]}')
	assert any_str(field(any_map(error_of(denied)), 'message')) == 'torrent support is disabled', denied
	// Plain downloads are unaffected by the gate.
	allowed := m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	assert any_str(result_of(allowed)).len == 16, allowed
}

fn test_connection_options_are_exposed_on_the_wire() {
	mut m := new_test_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.getGlobalOption","params":[]}')
	obj := any_map(result_of(raw))
	assert any_str(field(obj, 'split')) == '4', any_str(field(obj, 'split'))
	assert any_str(field(obj, 'dynamic-segmentation')) == 'false', any_str(field(obj, 'dynamic-segmentation'))
	assert any_str(field(obj, 'stream-piece-selector')) == 'default', any_str(field(obj, 'stream-piece-selector'))
	assert any_str(field(obj, 'max-tries')) == '0', any_str(field(obj, 'max-tries'))
	assert any_str(field(obj, 'certificate')) == '', 'mutual TLS options are on the wire'
	assert any_str(field(obj, 'private-key')) == '', any_str(field(obj, 'private-key'))
	assert any_str(field(obj, 'ca-certificate')) == '', any_str(field(obj, 'ca-certificate'))
}

fn test_force_sequential_expands_one_uri_into_separate_rows() {
	mut m := new_test_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f[1-2].bin"],{"force-sequential":"true"}]}')
	assert any_str(result_of(raw)).len == 16, raw
	assert m.downloads.len == 2, 'two concrete URIs, two rows: ${m.downloads.len}'
}

fn test_follow_torrent_mem_keeps_the_metainfo_without_a_worker() {
	mut m := new_test_manager('')
	mut opts := map[string]string{}
	opts['follow-torrent'] = 'mem'
	mut meta := torrent.parse(tiny_torrent()) or { panic(err.msg()) }
	gid := m.add_torrent(&meta, opts) or { panic(err.msg()) }
	assert m.torrents.len == 1, 'the parsed document is owned in memory: ${m.torrents.len}'
	stored := m.torrents[gid] or { panic('follow-torrent=mem lost the document') }
	assert stored.name == 'hello', stored.name
	assert !m.downloads[gid].uri.starts_with('magnet:?xt=urn:btih:hello'), 'the magnet URI uses the hash, not the name'
}

fn test_add_metalink_attaches_chunk_checks_to_the_gid() {
	mut m := new_test_manager('')
	dir := os.join_path(os.temp_dir(), 'fluxdl-rpc-test')
	path := os.join_path(dir, 'chunks.metalink')
	xml := '<metalink version="3.0"><files><file name="abc.bin">' +
		'<url>https://example.test/abc.bin</url>' +
		'<chunk length="3"><hash type="sha256">ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad</hash></chunk>' +
		'</file></files></metalink>'
	os.write_file(path, xml) or { panic(err.msg()) }
	payload := '{"jsonrpc":"2.0","id":1,"method":"aria2.addMetalink","params":["${path.replace('\\', '\\\\')}"]}'
	raw := m.handle_payload(payload)
	gids := any_arr(result_of(raw))
	assert gids.len == 1, raw
	gid := any_str(gids[0])
	assert m.chunk_checks[gid].len == 1, 'the chunk hash travels with the row: ${m.chunk_checks[gid].len}'
	assert m.chunk_checks[gid][0].algo == 'sha256', m.chunk_checks[gid][0].algo
}

fn test_mirror_probes_update_the_server_stats_table() {
	mut m := new_test_manager('')
	m.record_server('https://a/f', false, 0, 20)
	m.record_server('https://a/f', true, 1024, 10)
	stat := m.server_stats['https://a/f']
	assert stat.failures == 1 && stat.successes == 1, '${stat}'
	assert stat.bytes == 1024 && stat.rtt_ns == 15, '${stat}'
	path := os.join_path(os.temp_dir(), 'fluxdl-rpc-test', 'server-stats.dat')
	os.rm(path) or {}
	m.options['server-stat-of'] = path
	m.save_server_stats()
	assert os.exists(path), 'the feedback table must survive a restart'
}

fn test_input_file_queues_expanded_uris_with_their_options() {
	mut m := new_test_manager('')
	path := os.join_path(os.temp_dir(), 'fluxdl-rpc-test', 'input.txt')
	os.write_file(path, 'https://a/f{1..2}.bin out=one.bin\n') or { panic(err.msg()) }
	m.options['input-file'] = path
	assert m.load_input_file() == 1, 'one input line becomes one mirror set'
	assert m.downloads.len == 1, '${m.downloads.len}'
	for _, d in m.downloads {
		assert d.uris.len == 2, 'the brace range expanded into mirrors: ${d.uris.len}'
		assert d.options['out'] == 'one.bin', d.options['out']
	}
}

fn test_live_progress_is_visible_and_bypasses_the_cache() {
	mut m := new_test_manager('')
	added := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := any_str(result_of(added))
	m.set_started(gid, 1024, 'f.bin', 'D:/x', 'f.bin')
	// Prime the per-row cache with the zero value.
	_ = m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.tellStatus","params":["${gid}"]}')
	live := transfer.new_live_progress()
	mut lp := live
	lp.add(400)
	m.mu.lock()
	m.live[gid] = live
	m.mu.unlock()
	status := m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.tellStatus","params":["${gid}"]}')
	assert any_num_str(field(any_map(result_of(status)), 'completedLength')) == '400', status
	lp.add(200)
	after := m.handle_payload('{"jsonrpc":"2.0","id":4,"method":"aria2.tellStatus","params":["${gid}"]}')
	assert any_num_str(field(any_map(result_of(after)), 'completedLength')) == '600', 'live progress must not be cached: ${after}'
	lp.add(600)
	clamped := m.handle_payload('{"jsonrpc":"2.0","id":5,"method":"aria2.tellStatus","params":["${gid}"]}')
	assert any_num_str(field(any_map(result_of(clamped)), 'completedLength')) == '1024', 'live progress is clamped to the total: ${clamped}'
}

// FloorFetcher refuses any segment that starts before floor. It proves a
// restarted worker resumed from the recorded prefix rather than byte zero.
struct FloorFetcher {
	floor i64
}

pub fn (f FloorFetcher) head(_url string) !transfer.Meta {
	return transfer.Meta{
		length: 1024
		ranges: true
	}
}

pub fn (f FloorFetcher) fetch(_url string, seg plan.Segment, _path string) !i64 {
	if seg.first < f.floor {
		return error('fetched below the resume floor: ${seg.first}')
	}
	return seg.len()
}

fn test_a_restarted_worker_resumes_from_the_segment_log() {
	mut m := new_test_manager('')
	added := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := any_str(result_of(added))
	// Without resume, the first segment would start at 0 and be refused.
	m.registry = transports.with_http(&FloorFetcher{ floor: 512 })
	log := transfer.new_segment_log()
	mut lg := log
	lg.record(0, 511)
	m.mu.lock()
	m.logs[gid] = log
	mut d := m.downloads[gid]
	d.status = 'active'
	m.downloads[gid] = d
	m.mu.unlock()
	m.run(gid)
	m.mu.lock()
	status := m.downloads[gid].status
	err_msg := m.downloads[gid].error_message
	m.mu.unlock()
	assert status == 'complete', '${status}: ${err_msg}'
}
