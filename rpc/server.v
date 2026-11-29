// server.v - loopback HTTP JSON-RPC, the shape Fluxget talks to today.
module rpc

import fluxdl.util
import net.http

// Handler serves POST /jsonrpc and answers with a JSON-RPC envelope.
pub struct Handler {
pub:
	manager &Manager
}

// handle answers one HTTP request.
//
// Fluxget uses a leading `token:<secret>` argument on every call and sometimes
// also sends X-Rpc-Secret or ?token=. All three are accepted; a wrong header
// or query token is rejected before the payload is parsed.
pub fn (mut h Handler) handle(req http.Request) http.Response {
	mut res := http.Response{}
	res.status_code = 200
	res.header.set_custom('Content-Type', 'application/json') or {}
	if req.method == .get {
		if req.url.starts_with('/health') && h.manager.is_ready() {
			res.body = '{"status":"ok"}'
			return res
		}
		res.status_code = 503
		res.body = '{"status":"starting"}'
		return res
	}
	if req.method != .post {
		res.status_code = 405
		res.body = '{"jsonrpc":"2.0","error":{"code":-32600,"message":"POST only"}}'
		return res
	}
	if h.manager.secret != '' {
		header_token := req.header.get_custom('X-Rpc-Secret') or { '' }
		query_token := url_token(req.url)
		if (header_token != '' && !util.secure_equal(header_token, h.manager.secret))
			|| (query_token != '' && !util.secure_equal(query_token, h.manager.secret)) {
			res.body = '{"jsonrpc":"2.0","error":{"code":-32000,"message":"Unauthorized"}}'
			return res
		}
	}
	res.body = h.manager.handle_payload(req.data)
	// A JSON-RPC notification has no id and receives no response at all.
	if res.body == '' {
		res.status_code = 204
	}
	return res
}

fn url_token(url string) string {
	q := url.index('?') or { return '' }
	for pair in url[q + 1..].split('&') {
		if pair.starts_with('token=') {
			return pair[6..]
		}
	}
	return ''
}

// serve blocks on addr with the given queue. Pass an addr bound to loopback,
// because the secret is a bearer token and this is not a public API.
//
// no_torrent disables addTorrent and addMagnet for deployments that have not
// cleared a sandbox boundary for parsing untrusted swarm data in the caller's
// process. Explicit CLI torrent commands are unaffected: typing the command is
// the opt-in.
pub fn serve(addr string, secret string, session_path string, no_torrent bool) {
	serve_with_options(addr, secret, session_path, no_torrent, map[string]string{}, '')
}

// serve_with_options is serve with a parsed --conf file and a --log path.
// Keeping one entry point means the CLI and any future embedder get the same
// startup order: options, credentials, session, input file, then readiness.
pub fn serve_with_options(addr string, secret string, session_path string, no_torrent bool, overrides map[string]string, log_path string) {
	serve_with_factory(addr, secret, session_path, no_torrent, overrides, log_path, default_handler)
}

fn default_handler(manager &Manager) http.Handler {
	return &Handler{ manager: manager }
}

pub type HandlerFactory = fn (manager &Manager) http.Handler

// serve_with_factory keeps one startup order but lets a caller install a
// dispatching handler (for example one that also serves the handoff endpoint).
// The factory must not import rpc from a module that rpc imports: handoff
// depends on rpc, so the dispatcher is built by main, not here.
pub fn serve_with_factory(addr string, secret string, session_path string, no_torrent bool, overrides map[string]string, log_path string, factory HandlerFactory) {
	mut manager := new_manager(secret, session_path)
	manager.no_torrent = no_torrent
	manager.apply_overrides(overrides, log_path)
	manager.configure_sandbox()
	manager.load_startup_files()
	manager.restore_session()
	manager.ready = true
	go manager.supervise()
	mut server := http.Server{
		addr:                 addr
		handler:              factory(manager)
		show_startup_message: false
	}
	server.listen_and_serve()
}
