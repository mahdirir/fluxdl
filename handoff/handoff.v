// handoff.v - pure builder/validator for the browser handoff RPC subset.
//
// A browser page must not be able to reach the full local JSON-RPC port: there
// are methods there that write options, read files and shut the daemon down.
// This module decodes the documented envelope, keeps only five methods, strips
// and checks the bearer token, and validates every URI with fluxdl.link before
// an envelope is handed to rpc.Manager. Nothing here opens a socket, reads a
// file, or touches the clock; handler.v is the only I/O edge.
module handoff

import fluxdl.link
import fluxdl.util
import json2

// allowed is the exact method set a browser handoff may reach. Everything else
// (system.multicall, changeGlobalOption, addTorrent, shutdown, ...) stays on
// the ordinary loopback /jsonrpc port, which is for the trusted desktop app.
pub const allowed = [
	'aria2.addUri'
	'aria2.tellStatus'
	'aria2.tellActive'
	'aria2.remove'
	'aria2.getNotices',
]

// path is the only HTTP route this module serves.
pub const path = '/handoff'

// Failure carries the JSON-RPC code alongside the message so the HTTP layer
// can answer with a real error object instead of flattening everything into
// "invalid params".
pub struct Failure {
	Error
pub:
	code int
	text string
}

fn (e Failure) msg() string {
	return e.text
}

// Envelope is the documented Fluxget shape. Params stay dynamic because each
// of the five methods has a different arity.
struct Envelope {
	jsonrpc string
	method  string
	params  []json2.Any = []
	id      ?json2.Any
}

// Call is a validated, token-stripped RPC call. params contains only the
// method's real positional arguments; names holds link.safe_name results for
// addUri, so a caller never has to derive a filename from an untrusted URL
// itself.
pub struct Call {
pub:
	id     ?json2.Any
	method string
	params []json2.Any
	names  []string
}

// is_allowed reports whether method is in the handoff allowlist.
pub fn is_allowed(method string) bool {
	for name in allowed {
		if name == method {
			return true
		}
	}
	return false
}

// build validates an envelope whose bearer token is the first params element.
// A missing or wrong token is rejected before the payload is dispatched.
pub fn build(raw string, secret string) !Call {
	return build_with_header(raw, secret, '')
}

// build_with_header accepts the same envelope when the token arrived in
// X-Rpc-Secret instead. A header token, if present, must match; a params token
// is still stripped and checked when the caller sends one.
pub fn build_with_header(raw string, secret string, header_token string) !Call {
	if secret != '' && header_token != '' && !util.secure_equal(header_token, secret) {
		return Failure{ code: -32000, text: 'Unauthorized' }
	}
	envelope := json2.decode[Envelope](raw) or {
		return Failure{ code: -32700, text: 'Parse error' }
	}
	if envelope.jsonrpc != '' && envelope.jsonrpc != '2.0' {
		return Failure{ code: -32600, text: 'Invalid Request' }
	}
	if envelope.method == '' {
		return Failure{ code: -32600, text: 'Invalid Request' }
	}
	if !is_allowed(envelope.method) {
		return Failure{ code: -32601, text: 'Method not allowed' }
	}

	authenticated := secret == '' || (header_token != '' && util.secure_equal(header_token, secret))
	mut args := envelope.params.clone()
	if args.len > 0 && any_str(args[0]).starts_with('token:') {
		provided := any_str(args[0])[6..]
		if secret != '' && !util.secure_equal(provided, secret) {
			return Failure{ code: -32000, text: 'Unauthorized' }
		}
		args = args[1..]
	} else if !authenticated {
		return Failure{ code: -32000, text: 'Unauthorized' }
	}

	mut names := []string{}
	match envelope.method {
		'aria2.addUri' {
			uris := any_strings(field_from(args, 0))
			if uris.len == 0 {
				return Failure{ code: -32602, text: 'addUri needs a URI' }
			}
			for uri in uris {
				name := display_name(uri) or {
					return Failure{ code: -32602, text: 'addUri needs an HTTP, HTTPS or magnet URI' }
				}
				names << name
			}
			if args.len > 2 {
				return Failure{ code: -32602, text: 'addUri takes at most URIs and options' }
			}
			if args.len == 2 {
				args[1] = sanitize_options(args[1])
			}
		}
		'aria2.tellStatus', 'aria2.remove' {
			if args.len != 1 || !valid_gid(any_str(field_from(args, 0))) {
				return Failure{ code: -32602, text: 'this call needs a 16-character gid' }
			}
		}
		'aria2.tellActive', 'aria2.getNotices' {
			if args.len != 0 {
				return Failure{ code: -32602, text: 'this call takes no parameters' }
			}
		}
		else {}
	}
	return Call{
		id:     envelope.id
		method: envelope.method
		params: args
		names:  names
	}
}

// display_name is the one place a handoff turns an untrusted URL into a file
// name. link.parse has already dropped the query and fragment; safe_name then
// removes what a filesystem refuses. Local .torrent paths are deliberately
// refused: a page must not hand the daemon a path on the user's disk.
pub fn display_name(uri string) !string {
	l := link.parse(uri) or { return error('link: not a fetchable address') }
	if l.kind == .file {
		return error('handoff: addUri does not accept local paths')
	}
	return link.safe_name(l.name)
}

// redact removes an accidentally echoed secret from an outgoing body. It is a
// last line of defence: the allowlist and the fixed error strings mean the
// handler never builds a body containing the token on purpose.
pub fn redact(raw string, secret string) string {
	if secret.len < 4 || !raw.contains(secret) {
		return raw
	}
	return raw.replace(secret, '[redacted]')
}

// payload rebuilds a canonical JSON-RPC envelope from validated fields only.
// Re-encoding, rather than forwarding req.data, is what stops extra fields or
// a smuggled method in the raw body from reaching the manager.
pub fn (c Call) payload(secret string) string {
	mut args := c.params.clone()
	if secret != '' {
		args.prepend(json2.Any('token:' + secret))
	}
	mut obj := map[string]json2.Any{
		'jsonrpc': json2.Any('2.0')
		'method':  json2.Any(c.method)
		'params':  json2.Any(args)
	}
	if id := c.id {
		obj['id'] = id
	}
	return json2.encode(obj)
}

// sanitize_options keeps the knobs a browser may set and forces `out` through
// link.safe_name. Path-changing options such as `dir` are dropped so a page
// cannot steer a download outside the daemon's configured directory.
fn sanitize_options(v json2.Any) json2.Any {
	mut out := map[string]json2.Any{}
	for k, value in any_map(v) {
		if k !in [
			'out',
			'force-sequential',
			'split',
			'max-connection-per-server',
			'min-split-size',
			'checksum',
			'referer',
			'user-agent',
			'header',
		] {
			continue
		}
		mut text := any_str(value)
		if k == 'out' {
			text = link.safe_name(text)
		}
		out[k] = json2.Any(text)
	}
	return json2.Any(out)
}

// valid_gid is the aria2 handle rule from docs/EXTENSIONS.md: 16 hex chars.
fn valid_gid(gid string) bool {
	if gid.len != 16 {
		return false
	}
	for c in gid {
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`) || (c >= `A` && c <= `F`)) {
			return false
		}
	}
	return true
}

fn any_str(v json2.Any) string {
	match v {
		string {
			return v
		}
		else {
			return ''
		}
	}
}

fn any_map(v json2.Any) map[string]json2.Any {
	match v {
		map[string]json2.Any {
			return v
		}
		else {
			return map[string]json2.Any{}
		}
	}
}

fn any_arr(v json2.Any) []json2.Any {
	match v {
		[]json2.Any {
			return v
		}
		else {
			return []json2.Any{}
		}
	}
}

fn any_strings(v json2.Any) []string {
	match v {
		string {
			return [v]
		}
		[]json2.Any {
			mut out := []string{}
			for item in v {
				out << any_str(item)
			}
			return out
		}
		else {
			return []string{}
		}
	}
}

fn field_from(arr []json2.Any, i int) json2.Any {
	if i < arr.len {
		return arr[i]
	}
	return json2.Any(json2.Null{})
}
