// contract_test.v - the offline half of the Fluxget cut-over contract.
//
// Fluxget's own contract test drives the loopback HTTP server. This file drives
// Manager.handle_payload directly, with no socket and no real download, so the
// seven wire quirks that cut-over depends on are checked on every `v test rpc`.
// It is deliberately a separate test file: V 0.5.2 compiles each _test.v on its
// own, so the small helpers below are duplicated locally rather than borrowed
// from rpc_test.v.
module rpc

import fluxdl.plan
import fluxdl.session
import fluxdl.transfer
import json2
import os

// cut_fetcher never opens a socket. It answers the probe that a worker would
// make, which is all the RPC layer needs to see a plausible meta record.
struct CutFetcher {}

pub fn (f CutFetcher) head(url string) !transfer.Meta {
	return transfer.Meta{ length: 1024, ranges: true }
}

pub fn (f CutFetcher) fetch(url string, seg plan.Segment, path string) !i64 {
	return seg.len()
}

fn cut_manager(secret string) &Manager {
	dir := os.join_path(os.temp_dir(), 'fluxdl-cutover-contract')
	os.mkdir_all(dir) or {}
	path := os.join_path(dir, 'contract.session')
	os.rm(path) or {}
	mut m := new_manager(secret, path)
	// No worker may start: this suite checks wire shape, not downloads.
	m.auto_start = false
	m.fetcher = &CutFetcher{}
	m.options['dir'] = dir
	return m
}

fn cut_payload(raw string) json2.Any {
	return json2.decode[json2.Any](raw) or { json2.Any('') }
}

fn cut_field(obj map[string]json2.Any, key string) json2.Any {
	if key in obj {
		return obj[key] or { json2.Any(json2.Null{}) }
	}
	return json2.Any(json2.Null{})
}

fn cut_map(v json2.Any) map[string]json2.Any {
	match v {
		map[string]json2.Any {
			return v
		}
		else {
			return map[string]json2.Any{}
		}
	}
}

fn cut_arr(v json2.Any) []json2.Any {
	match v {
		[]json2.Any {
			return v
		}
		else {
			return []json2.Any{}
		}
	}
}

fn cut_str(v json2.Any) string {
	match v {
		string {
			return v
		}
		else {
			return ''
		}
	}
}

fn cut_is_string(v json2.Any) bool {
	match v {
		string {
			return true
		}
		else {
			return false
		}
	}
}

fn cut_result(raw string) json2.Any {
	return cut_field(cut_map(cut_payload(raw)), 'result')
}

fn cut_error(raw string) json2.Any {
	return cut_field(cut_map(cut_payload(raw)), 'error')
}

fn cut_strings(v json2.Any) []string {
	mut out := []string{}
	for item in cut_arr(v) {
		out << cut_str(item)
	}
	return out
}

// 1. Fluxget sends `token:<secret>` as the leading argument of every call.
// The manager checks it and removes it before dispatch, so it can never be
// mistaken for a URI. A wrong token must be rejected outright.
fn test_contract_single_call_strips_the_leading_token() {
	mut m := cut_manager('s3cret')
	bad := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":["token:wrong",["https://a/f.bin"]]}')
	assert cut_str(cut_field(cut_map(cut_error(bad)), 'message')) == 'Unauthorized', bad

	raw := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.addUri","params":["token:s3cret",["https://a/f.bin"]]}')
	gid := cut_str(cut_result(raw))
	assert gid.len == 16, 'a valid token must still queue the download: ${raw}'
	assert m.downloads[gid].uris.len == 1, 'the token must not become a source: ${m.downloads[gid].uris}'
	assert m.downloads[gid].uri == 'https://a/f.bin', m.downloads[gid].uri
}

// 2. Fluxget's tick is one system.multicall with the token on EACH inner call
// and none on the batch. Every inner dispatch sees only its real arguments.
fn test_contract_multicall_strips_the_token_from_each_inner_call() {
	mut m := cut_manager('s3cret')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"system.multicall","params":[[{"methodName":"aria2.addUri","params":["token:s3cret",["https://a/f.bin"]]},{"methodName":"aria2.tellActive","params":["token:s3cret"]},{"methodName":"aria2.getVersion","params":["token:s3cret"]}]]}')
	rows := cut_arr(cut_result(raw))
	assert rows.len == 3, 'three calls in, three results out: ${raw}'

	added := cut_arr(rows[0])
	assert added.len == 1, 'a successful multicall entry is a one-element array: ${raw}'
	gid := cut_str(added[0])
	assert gid.len == 16, raw
	assert m.downloads[gid].uri == 'https://a/f.bin', 'the inner token became a URI: ${raw}'
	assert cut_arr(cut_arr(rows[1])[0]).len == 0, 'a waiting row is not active: ${raw}'
	ver := cut_map(cut_arr(rows[2])[0])
	assert cut_str(cut_field(ver, 'version')).starts_with('1.37.0-'), raw

	bad := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"system.multicall","params":[[{"methodName":"aria2.addUri","params":["token:wrong",["https://a/f.bin"]]}]]}')
	assert cut_str(cut_field(cut_map(cut_error(bad)), 'message')) == 'Unauthorized', bad
}

// 3. Every numeric field is a JSON string. An int would decode as a silent zero
// in Fluxget, so this is checked as a type, not just as a value.
fn test_contract_every_number_on_the_wire_is_a_string() {
	mut m := cut_manager('')
	added := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := cut_str(cut_result(added))
	m.set_started(gid, 1048576, 'D:/x/f.bin', 'D:/x', 'f.bin')

	status_raw := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.tellStatus","params":["${gid}"]}')
	status := cut_map(cut_result(status_raw))
	for key in ['gid', 'status', 'totalLength', 'completedLength', 'uploadLength', 'bitfield',
		'downloadSpeed', 'uploadSpeed', 'infoHash', 'numSeeders', 'seeder', 'pieceLength', 'numPieces',
		'connections', 'errorCode', 'errorMessage', 'dir'] {
		assert cut_is_string(cut_field(status, key)), '${key} must be a string: ${status_raw}'
	}
	assert cut_str(cut_field(status, 'totalLength')) == '1048576', status_raw
	assert cut_str(cut_field(status, 'completedLength')) == '0', status_raw

	files := cut_arr(cut_field(status, 'files'))
	assert files.len == 1, status_raw
	file := cut_map(files[0])
	for key in ['index', 'path', 'length', 'completedLength', 'selected'] {
		assert cut_is_string(cut_field(file, key)), 'files[0].${key} must be a string: ${status_raw}'
	}

	stat_raw := m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.getGlobalStat","params":[]}')
	stat := cut_map(cut_result(stat_raw))
	for key in ['downloadSpeed', 'uploadSpeed', 'numActive', 'numWaiting', 'numStopped',
		'numStoppedTotal'] {
		assert cut_is_string(cut_field(stat, key)), 'getGlobalStat.${key} must be a string: ${stat_raw}'
	}
	assert cut_str(cut_field(stat, 'numActive')) == '1', stat_raw
}

// 4. A failed row reports errorCode/errorMessage on tellStatus and never an
// `error` field — that name belongs to the JSON-RPC envelope, not the row.
fn test_contract_failed_row_has_error_code_and_message_not_error() {
	mut m := cut_manager('')
	added := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := cut_str(cut_result(added))
	m.set_error(gid, 7, 'disk full')

	status_raw := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.tellStatus","params":["${gid}"]}')
	status := cut_map(cut_result(status_raw))
	assert cut_str(cut_field(status, 'status')) == 'error', status_raw
	assert cut_str(cut_field(status, 'errorCode')) == '7', status_raw
	assert cut_str(cut_field(status, 'errorMessage')) == 'disk full', status_raw
	assert 'error' in status == false, 'aria2 never sends an error field in tellStatus: ${status_raw}'
	assert 'error' in cut_map(cut_payload(status_raw)) == false, 'a successful call has no envelope error: ${status_raw}'

	// The snapshot path Fluxget polls every tick keeps the same shape.
	stopped_raw := m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.tellStopped","params":[]}')
	stopped := cut_arr(cut_result(stopped_raw))
	assert stopped.len == 1, stopped_raw
	assert 'error' in cut_map(stopped[0]) == false, stopped_raw
	assert cut_str(cut_field(cut_map(stopped[0]), 'errorCode')) == '7', stopped_raw
}

// 5. getUris returns one row per source, AFTER parameterised URIs expand:
// `f[1-3].bin` plus one literal source is four rows, not two.
fn test_contract_get_uris_reports_one_row_per_expanded_source() {
	mut m := cut_manager('')
	added := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f[1-3].bin","https://b/g.bin"]]}')
	gid := cut_str(cut_result(added))
	uris_raw := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.getUris","params":["${gid}"]}')
	rows := cut_arr(cut_result(uris_raw))
	assert rows.len == 4, 'three expanded plus one literal: ${uris_raw}'

	mut seen := map[string]bool{}
	for row in rows {
		obj := cut_map(row)
		uri := cut_str(cut_field(obj, 'uri'))
		assert uri != '', uris_raw
		assert cut_str(cut_field(obj, 'status')) in ['used', 'waiting'], uris_raw
		assert uri !in seen, 'one row per source, no duplicates: ${uris_raw}'
		seen[uri] = true
	}
	for uri in ['https://a/f1.bin', 'https://a/f2.bin', 'https://a/f3.bin', 'https://b/g.bin'] {
		assert uri in seen, '${uri} is missing from getUris: ${uris_raw}'
	}

	// tellStatus.files[0].uris follows the same expanded shape.
	status_raw := m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.tellStatus","params":["${gid}"]}')
	files := cut_arr(cut_field(cut_map(cut_result(status_raw)), 'files'))
	assert files.len == 1, status_raw
	assert cut_arr(cut_field(cut_map(files[0]), 'uris')).len == 4, status_raw
}

// 6. saveSession writes aria2's flat --save-session text, not JSON. That is the
// reversible half of the cut-over: the old engine can read what we write.
fn test_contract_save_session_writes_the_flat_aria2_shape() {
	mut m := cut_manager('')
	one := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/one.bin"],{"dir":"D:/x","out":"one.bin"}]}')
	two := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.addUri","params":[["https://a/two.bin"],{"out":"two.bin"}]}')
	assert cut_str(cut_result(one)).len == 16, one
	assert cut_str(cut_result(two)).len == 16, two

	saved := m.handle_payload('{"jsonrpc":"2.0","id":3,"method":"aria2.saveSession","params":[]}')
	assert cut_str(cut_result(saved)) == 'OK', saved
	raw := os.read_file(m.session_path) or { panic(err.msg()) }
	assert raw.starts_with('https://a/one.bin'), 'the URI is the first line, not JSON: ${raw}'
	assert raw.contains('\n dir=D:/x\n'), 'options are indented aria2-style: ${raw}'
	assert raw.contains('\n out=one.bin\n'), raw
	assert raw.contains('\n\n'), 'a blank line separates entries: ${raw}'

	entries, skipped := session.decode(raw)
	assert skipped == 0, '${skipped}: ${raw}'
	assert entries.len == 2, '${entries.len}: ${raw}'
	assert entries[0].uri == 'https://a/one.bin', entries[0].uri
	assert entries[0].options['out'] == 'one.bin', '${entries[0].options}'
	assert entries[1].uri == 'https://a/two.bin', entries[1].uri
}

// 7. The framework's own examples call listMethods. Every method Fluxget uses
// must be advertised or the app rejects the engine before a single download.
fn test_contract_list_methods_advertises_the_fluxget_subset() {
	mut m := cut_manager('')
	raw := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"system.listMethods","params":[]}')
	names := cut_strings(cut_result(raw))
	assert names.len > 0, raw
	for name in ['aria2.addUri', 'aria2.tellStatus', 'aria2.tellActive', 'aria2.tellWaiting',
		'aria2.tellStopped', 'aria2.getUris', 'aria2.getFiles', 'aria2.getServers',
		'aria2.getGlobalStat', 'aria2.getVersion', 'aria2.getGlobalOption', 'aria2.changeGlobalOption',
		'aria2.pause', 'aria2.unpause', 'aria2.remove', 'aria2.saveSession', 'system.multicall',
		'system.listMethods'] {
		assert name in names, 'Fluxget expects ${name} in listMethods: ${raw}'
	}
}

// 8. "Removed" is final. Fluxget's next polls must not resurrect the row as
// active or waiting; remove also stops the worker token so a late transfer
// cannot write it back into the live queue. Purging drops it for good, and the
// saved session cannot bring it back either.
fn test_contract_removed_row_is_never_recreated() {
	mut m := cut_manager('')
	added := m.handle_payload('{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://a/f.bin"]]}')
	gid := cut_str(cut_result(added))
	cancel := m.cancels[gid] or { panic('every row has a cancel token') }

	removed := m.handle_payload('{"jsonrpc":"2.0","id":2,"method":"aria2.remove","params":["${gid}"]}')
	assert cut_str(cut_result(removed)) == gid, removed
	assert cancel.is_stopped(), 'remove must stop the worker so it cannot recreate the row'

	// The exact tick Fluxget sends, repeated: the row stays removed.
	for id in 3 .. 8 {
		tick := m.handle_payload('{"jsonrpc":"2.0","id":${id},"method":"system.multicall","params":[[{"methodName":"aria2.tellActive","params":[]},{"methodName":"aria2.tellWaiting","params":[]},{"methodName":"aria2.tellStatus","params":["${gid}"]},{"methodName":"aria2.getUris","params":["${gid}"]}]]}')
		rows := cut_arr(cut_result(tick))
		assert rows.len == 4, tick
		assert cut_arr(cut_arr(rows[0])[0]).len == 0, 'a removed row must not be active: ${tick}'
		assert cut_arr(cut_arr(rows[1])[0]).len == 0, 'a removed row must not be waiting: ${tick}'
		status := cut_map(cut_arr(rows[2])[0])
		assert cut_str(cut_field(status, 'status')) == 'removed', tick
		assert cut_arr(cut_arr(rows[3])[0]).len == 1, 'the source is still reported, but no live row: ${tick}'
	}

	purged := m.handle_payload('{"jsonrpc":"2.0","id":9,"method":"aria2.purgeDownloadResult","params":[]}')
	assert cut_str(cut_result(purged)) == 'OK', purged
	after := m.handle_payload('{"jsonrpc":"2.0","id":10,"method":"aria2.tellStatus","params":["${gid}"]}')
	assert cut_str(cut_field(cut_map(cut_error(after)), 'message')) == 'GID not found', after

	saved := m.handle_payload('{"jsonrpc":"2.0","id":11,"method":"aria2.saveSession","params":[]}')
	assert cut_str(cut_result(saved)) == 'OK', saved
	raw := os.read_file(m.session_path) or { panic(err.msg()) }
	assert !raw.contains('https://a/f.bin'), 'a purged row must not survive in the session: ${raw}'
}
