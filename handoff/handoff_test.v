module handoff

import fluxdl.plan
import fluxdl.rpc
import fluxdl.transfer
import json2
import net.http
import os

// A fetcher that never opens a socket. With auto_start disabled no worker is
// spawned at all; the fetcher is installed so a future accidental worker
// cannot turn these tests into network traffic.
struct TestFetcher {}

pub fn (f TestFetcher) head(url string) !transfer.Meta {
	return transfer.Meta{ length: 1024, ranges: true }
}

pub fn (f TestFetcher) fetch(url string, seg plan.Segment, path string) !i64 {
	return seg.len()
}

fn new_test_manager(secret string) &rpc.Manager {
	dir := os.join_path(os.temp_dir(), 'fluxdl-handoff-test')
	os.mkdir_all(dir) or {}
	mut m := rpc.new_manager(secret, os.join_path(dir, 'test.session'))
	m.auto_start = false
	m.fetcher = &TestFetcher{}
	m.options['dir'] = dir
	return m
}

fn make_request(raw string, token string, origin string, host string, remote string) http.Request {
	mut req := http.Request{
		method:      .post
		url:         path
		host:        if host == '' { '127.0.0.1:9009' } else { host }
		data:        raw
		remote_addr: if remote == '' { '127.0.0.1:12345' } else { remote }
	}
	if token != '' {
		req.header.set_custom('X-Rpc-Secret', token) or {}
	}
	if origin != '' {
		req.header.set_custom('Origin', origin) or {}
	}
	return req
}

fn add_uri_payload(secret string, uri string) string {
	if secret == '' {
		return '{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["${uri}"]]}'
	}
	return '{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":["token:${secret}",["${uri}"]]}'
}

fn decode_any(raw string) json2.Any {
	return json2.decode[json2.Any](raw) or { json2.Any('') }
}

fn field(obj map[string]json2.Any, key string) json2.Any {
	if key in obj {
		return obj[key] or { json2.Any(json2.Null{}) }
	}
	return json2.Any(json2.Null{})
}

fn any_code(v json2.Any) string {
	match v {
		int {
			return v.str()
		}
		i64 {
			return v.str()
		}
		f64 {
			return int(v).str()
		}
		else {
			return ''
		}
	}
}

fn result_of(body string) json2.Any {
	return field(any_map(decode_any(body)), 'result')
}

fn error_of(body string) map[string]json2.Any {
	return any_map(field(any_map(decode_any(body)), 'error'))
}

fn test_allowlist_is_exactly_five_methods() {
	for name in ['aria2.addUri', 'aria2.tellStatus', 'aria2.tellActive', 'aria2.remove',
		'aria2.getNotices'] {
		assert is_allowed(name), '${name} must be allowed'
	}
	for name in ['system.multicall', 'aria2.changeGlobalOption', 'aria2.addTorrent', 'aria2.tellWaiting',
		'aria2.getGlobalOption', 'aria2.shutdown'] {
		assert !is_allowed(name), '${name} must not be reachable from a browser page'
	}
	assert allowed.len == 5, '${allowed.len}'
}

fn test_builder_strips_token_and_names_the_file() {
	secret := 's3cret'
	raw := '{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":["token:s3cret",' +
		'["https://example.test/dir/file.bin?token=abc#frag"]]}'
	call := build(raw, secret) or { panic(err.msg()) }
	assert call.method == 'aria2.addUri', call.method
	assert call.params.len == 1, 'the token must not remain a positional argument: ${call.params.len}'
	assert call.names == ['file.bin'], 'query and fragment must not reach the name: ${call.names}'
	assert call.payload(secret).contains('token:s3cret'), 'the manager still needs its bearer token'
}

fn test_arbitrary_method_is_rejected_before_it_reaches_the_manager() {
	secret := 's3cret'
	mut m := new_test_manager(secret)
	mut h := Handler{ manager: m }
	before := m.options['dir']
	raw := '{"jsonrpc":"2.0","id":1,"method":"aria2.changeGlobalOption","params":["token:s3cret",{"dir":"D:/escape"}]}'
	res := h.handle(make_request(raw, '', '', '', ''))
	err := error_of(res.body)
	assert any_code(field(err, 'code')) == '-32601', res.body
	assert m.options['dir'] == before, 'the rejected method must not mutate settings'
}

fn test_wrong_header_token_is_rejected_before_parse() {
	secret := 's3cret'
	mut m := new_test_manager(secret)
	mut h := Handler{ manager: m }
	raw := '{not json at all'
	res := h.handle(make_request(raw, 'wrong-token-should-not-appear', '', '', ''))
	assert res.status_code == 401, '${res.status_code}'
	assert any_str(field(error_of(res.body), 'message')) == 'Unauthorized', res.body
	assert !res.body.contains('wrong-token-should-not-appear'), 'a bad token must not be echoed: ${res.body}'
}

fn test_missing_token_is_unauthorized() {
	mut m := new_test_manager('s3cret')
	mut h := Handler{ manager: m }
	raw := add_uri_payload('', 'https://example.test/a.bin')
	res := h.handle(make_request(raw, '', '', '', ''))
	assert res.status_code == 401, '${res.status_code} ${res.body}'
}

fn test_non_loopback_origin_host_and_peer_are_rejected() {
	mut m := new_test_manager('')
	mut h := Handler{ manager: m }
	raw := add_uri_payload('', 'https://example.test/a.bin')
	for origin in ['https://evil.test', 'null', 'chrome-extension://abcdef', 'http://[::2]:9009'] {
		res := h.handle(make_request(raw, '', origin, '', ''))
		assert res.status_code == 403, 'origin ${origin}: ${res.status_code} ${res.body}'
	}
	mut res := h.handle(make_request(raw, '', 'http://127.0.0.1:9009', 'evil.test:9009', ''))
	assert res.status_code == 403, 'a rebinding hostname must fail: ${res.status_code}'
	res = h.handle(make_request(raw, '', '', '', '10.0.0.7:1234'))
	assert res.status_code == 403, 'a remote peer must fail: ${res.status_code}'
}

fn test_loopback_origins_are_accepted() {
	mut m := new_test_manager('')
	mut h := Handler{ manager: m }
	raw := add_uri_payload('', 'https://example.test/a.bin')
	for origin in ['http://127.0.0.1:9009', 'http://localhost:9009', 'http://[::1]:9009'] {
		res := h.handle(make_request(raw, '', origin, '', ''))
		assert res.status_code == 200, 'origin ${origin}: ${res.status_code} ${res.body}'
		assert any_str(result_of(res.body)).len == 16, res.body
	}
}

fn test_get_and_unknown_route_are_rejected() {
	mut m := new_test_manager('')
	mut h := Handler{ manager: m }
	raw := add_uri_payload('', 'https://example.test/a.bin')
	mut get := make_request(raw, '', '', '', '')
	get.method = .get
	mut res := h.handle(get)
	assert res.status_code == 405, '${res.status_code}'
	mut other := make_request(raw, '', '', '', '')
	other.url = '/jsonrpc'
	res = h.handle(other)
	assert res.status_code == 404, '${res.status_code}'
}

fn test_status_active_remove_and_notices_round_trip() {
	secret := 's3cret'
	mut m := new_test_manager(secret)
	mut h := Handler{ manager: m }
	res := h.handle(make_request(add_uri_payload(secret, 'https://example.test/f.bin'), '', '', '', ''))
	gid := any_str(result_of(res.body))
	assert gid.len == 16, res.body

	status_raw := '{"jsonrpc":"2.0","id":2,"method":"aria2.tellStatus","params":["token:s3cret","${gid}"]}'
	status := any_map(result_of(h.handle(make_request(status_raw, '', '', '', '')).body))
	assert any_str(field(status, 'gid')) == gid, '${status}'
	match field(status, 'totalLength') {
		string {
			assert any_str(field(status, 'totalLength')) == '0', 'numeric fields stay strings'
		}
		else {
			assert false, 'totalLength was not a string'
		}
	}

	active_raw := '{"jsonrpc":"2.0","id":3,"method":"aria2.tellActive","params":["token:s3cret"]}'
	active := h.handle(make_request(active_raw, '', '', '', ''))
	assert any_arr(result_of(active.body)).len == 0, 'a waiting row is not active: ${active.body}'

	remove_raw := '{"jsonrpc":"2.0","id":4,"method":"aria2.remove","params":["token:s3cret","${gid}"]}'
	removed := h.handle(make_request(remove_raw, '', '', '', ''))
	assert any_str(result_of(removed.body)) == gid, removed.body

	notices_raw := '{"jsonrpc":"2.0","id":5,"method":"aria2.getNotices","params":["token:s3cret"]}'
	notices := h.handle(make_request(notices_raw, '', '', '', ''))
	_ = any_arr(result_of(notices.body))
}

fn test_bad_gid_and_local_path_are_rejected() {
	mut m := new_test_manager('')
	mut h := Handler{ manager: m }
	bad_gid := '{"jsonrpc":"2.0","id":1,"method":"aria2.tellStatus","params":["short"]}'
	mut res := h.handle(make_request(bad_gid, '', '', '', ''))
	assert any_code(field(error_of(res.body), 'code')) == '-32602', res.body
	local := '{"jsonrpc":"2.0","id":2,"method":"aria2.addUri","params":[["C:/secret/thing.torrent"]]}'
	res = h.handle(make_request(local, '', '', '', ''))
	assert any_code(field(error_of(res.body), 'code')) == '-32602', res.body
	scheme := '{"jsonrpc":"2.0","id":3,"method":"aria2.addUri","params":[["file:///etc/passwd"]]}'
	res = h.handle(make_request(scheme, '', '', '', ''))
	assert any_code(field(error_of(res.body), 'code')) == '-32602', res.body
}

fn test_header_token_only_shape_is_accepted() {
	mut m := new_test_manager('s3cret')
	mut h := Handler{ manager: m }
	raw := '{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":[["https://example.test/a.bin"]]}'
	res := h.handle(make_request(raw, 's3cret', '', '', ''))
	assert any_str(result_of(res.body)).len == 16, 'the header token replaces the params token: ${res.body}'
}

fn test_secret_is_never_echoed() {
	mut m := new_test_manager('s3cret')
	mut h := Handler{ manager: m }
	good := h.handle(make_request(add_uri_payload('s3cret', 'https://example.test/a.bin'), '', '', '', ''))
	assert !good.body.contains('s3cret'), good.body
	assert !good.header.contains_custom('X-Rpc-Secret'), 'no response header carries the secret'
	bad := h.handle(make_request(add_uri_payload('s3cret', 'https://example.test/a.bin'), 'wrong-one', '', '', ''))
	assert !bad.body.contains('s3cret'), bad.body
}

fn test_redact_scrubs_a_secret_from_a_body() {
	body := '{"result":"token:s3cret for https://example.test"}'
	clean := redact(body, 's3cret')
	assert !clean.contains('s3cret'), clean
	assert clean.contains('[redacted]'), clean
	assert redact(body, '') == body, 'no configured secret means nothing to scrub'
}

fn test_notification_gets_no_body() {
	mut m := new_test_manager('')
	mut h := Handler{ manager: m }
	raw := '{"jsonrpc":"2.0","method":"aria2.getNotices","params":[]}'
	res := h.handle(make_request(raw, '', '', '', ''))
	assert res.status_code == 204, '${res.status_code}'
	assert res.body == '', res.body
}
