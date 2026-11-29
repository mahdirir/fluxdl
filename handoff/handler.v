// handler.v - loopback-only HTTP edge for the handoff subset.
//
// This is the only file in the module that imports net.http. It wraps the same
// rpc.Manager the desktop app talks to, so there is one queue and one secret,
// not a second control channel. The socket itself is still bound to loopback by
// the caller; the checks here are defence in depth against a page on a remote
// origin (or a rebinding hostname) reaching that socket.
module handoff

import fluxdl.rpc
import fluxdl.util
import json2
import net.http

// Handler serves POST /handoff. It is driven directly by tests, exactly like
// rpc.Handler, so no test ever opens a socket.
pub struct Handler {
pub:
	manager &rpc.Manager
}

// handle answers one HTTP request. The response body is a JSON-RPC envelope in
// every case except a notification, which gets 204 and no body.
pub fn (mut h Handler) handle(req http.Request) http.Response {
	mut res := h.answer(req)
	res.body = redact(res.body, h.manager.secret)
	if res.body == '' {
		res.status_code = 204
	}
	return res
}

fn (mut h Handler) answer(req http.Request) http.Response {
	mut res := http.Response{}
	res.status_code = 200
	res.header.set_custom('Content-Type', 'application/json') or {}

	if route_of(req.url) != path {
		res.status_code = 404
		res.body = error_body(-32600, 'Not found')
		return res
	}
	if req.method != .post {
		res.status_code = 405
		res.body = error_body(-32600, 'POST only')
		return res
	}
	if !loopback_allowed(req) {
		res.status_code = 403
		res.body = error_body(-32000, 'Forbidden origin')
		return res
	}

	header_token := req.header.get_custom('X-Rpc-Secret') or { '' }
	if h.manager.secret != '' && header_token != '' && !util.secure_equal(header_token, h.manager.secret) {
		// Checked before any payload work, and the submitted token is never
		// echoed back: the body is a fixed string.
		res.status_code = 401
		res.body = error_body(-32000, 'Unauthorized')
		return res
	}

	call := build_with_header(req.data, h.manager.secret, header_token) or {
		mut code := -32602
		match err {
			Failure {
				code = err.code
			}
			else {}
		}
		res.body = error_body(code, err.msg())
		if code == -32000 {
			res.status_code = 401
		}
		return res
	}
	res.body = h.manager.handle_payload(call.payload(h.manager.secret))
	return res
}

// loopback_allowed checks what the request itself claims. http.Server fills
// remote_addr from the accepted socket, so a client cannot forge it; Host and
// Origin are additionally checked to stop a rebinding hostname being used as
// a bridge. A request with no Origin is a native host, not a browser page.
pub fn loopback_allowed(req http.Request) bool {
	if req.remote_addr != '' && !is_loopback_peer(req.remote_addr) {
		return false
	}
	if req.host != '' && !is_loopback_host(req.host) {
		return false
	}
	origin := req.header.get_custom('Origin') or { '' }
	if origin != '' && !is_loopback_origin(origin) {
		return false
	}
	return true
}

// is_loopback_peer accepts an `ip:port` or `[ipv6]:port` remote address.
pub fn is_loopback_peer(addr string) bool {
	return is_loopback_ip(strip_port(addr))
}

// is_loopback_host accepts Host with or without a port, including [::1].
pub fn is_loopback_host(value string) bool {
	return is_loopback_ip(strip_port(value))
}

// is_loopback_origin accepts only an http(s) origin whose host is loopback.
// `null`, file://, chrome-extension:// and remote origins are all refused.
pub fn is_loopback_origin(value string) bool {
	raw := value.trim_space()
	sep := raw.index('://') or { return false }
	scheme := raw[..sep].to_lower()
	if scheme != 'http' && scheme != 'https' {
		return false
	}
	rest := raw[sep + 3..]
	slash := rest.index('/') or { rest.len }
	return is_loopback_host(rest[..slash])
}

fn strip_port(value string) string {
	v := value.trim_space()
	if v.starts_with('[') {
		end := v.index(']') or { return v }
		return v[1..end]
	}
	first := v.index(':') or { return v }
	if v[first + 1..].index(':') != none {
		// Unbracketed IPv6, e.g. ::1. It is its own address, not host:port.
		return v
	}
	return v[..first]
}

fn is_loopback_ip(host string) bool {
	h := host.trim_space().to_lower()
	if h == 'localhost' || h == '::1' || h == '0:0:0:0:0:0:0:1' {
		return true
	}
	if !h.starts_with('127.') {
		return false
	}
	parts := h.split('.')
	if parts.len != 4 {
		return false
	}
	for part in parts {
		if !util.all_digits(part) {
			return false
		}
	}
	return true
}

fn route_of(url string) string {
	q := url.index('?') or { return url }
	return url[..q]
}

fn error_body(code int, message string) string {
	return json2.encode(map[string]json2.Any{
		'jsonrpc': json2.Any('2.0')
		'id':      json2.Any(json2.Null{})
		'error':   json2.Any(map[string]json2.Any{
			'code':    json2.Any(code)
			'message': json2.Any(message)
		})
	})
}
