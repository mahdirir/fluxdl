// settings.v - process-wide files the daemon reads once at startup.
//
// Everything here is reached from the CLI or the RPC server, never from a
// test: the parsers themselves live in the pure `config` module, so file IO
// stays at the edge and the format rules are tested without touching disk.
module rpc

import fluxdl.config
import fluxdl.metalink
import fluxdl.plan
import fluxdl.sandbox
import fluxdl.util
import os

// configure_sandbox turns the boundary on when FLUXDL_SANDBOX is set. The
// embedder can then install a child-process Runner; without one, only the pure
// size and path rules are enforced and parsing remains in this process.
pub fn (mut m Manager) configure_sandbox() {
	if os.getenv('FLUXDL_SANDBOX') == '' {
		return
	}
	root := os.real_path(m.options['dir'])
	policy := sandbox.default_policy()
	m.sandbox_policy = sandbox.Policy{
		max_metainfo_bytes:   policy.max_metainfo_bytes
		max_peer_frame_bytes: policy.max_peer_frame_bytes
		max_files:            policy.max_files
		max_path_depth:       policy.max_path_depth
		output_root:          root
	}
	// An embedder that supplies a child binary moves swarm parsing out of this
	// process. Without it only the size/path gates above are active, which is
	// why FLUXDL_SANDBOX alone is not advertised as a process boundary.
	mut child := os.getenv('FLUXDL_SANDBOX_CHILD')
	if child == '' {
		// Self-spawn the built-in child: the sandbox is now usable without an
		// embedder-supplied binary. An embedder may still override it.
		child = os.executable()
	}
	m.set_sandbox_runner(&sandbox.ProcessRunner{
		executable:       child
		extra_argv:       ['sandbox-child']
		max_output_bytes: sandbox.default_max_output_bytes
		timeout_ms:       sandbox.default_timeout_ms
	})
}

pub fn (mut m Manager) set_sandbox_runner(runner sandbox.Runner) {
	m.sandbox_runner = runner
}

fn (m &Manager) sandbox_active() bool {
	return m.sandbox_policy.output_root != ''
}

// apply_overrides merges a parsed --conf file into the global options before
// the server starts. After startup these maps are mutex-guarded.
pub fn (mut m Manager) apply_overrides(overrides map[string]string, log_path string) {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	for key, value in overrides {
		m.options[key] = value
	}
	m.options_version++
	m.log_path = log_path
	if m.options['cookie-file'] != '' {
		m.cookie_path = m.options['cookie-file']
	}
}

// load_startup_files reads netrc, the cookie jar and the input file. Missing
// files are not errors: a daemon must start on a machine with no dotfiles.
pub fn (mut m Manager) load_startup_files() {
	m.load_netrc()
	m.load_cookies()
	m.load_server_stats()
	m.load_input_file()
}

fn (mut m Manager) load_server_stats() {
	path := m.options['server-stat-if']
	if path == '' || !os.exists(path) {
		return
	}
	raw := os.read_file(path) or {
		m.notice('server stats not read: ${err.msg()}')
		return
	}
	for s in plan.decode_server_stats(raw) {
		m.server_stats[s.uri] = s
	}
	m.notice('server stats loaded ${m.server_stats.len} row(s)')
}

// store_metalink keeps a parsed document in memory for follow-metalink=mem:
// the caller owns it in this process and no network worker is started.
pub fn (mut m Manager) store_metalink(files []metalink.MetalinkFile) !string {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	if m.order.len >= max_downloads {
		return error('queue full')
	}
	m.counter++
	mut gid := m.counter.str()
	for gid.len < 16 {
		gid = '0' + gid
	}
	m.metalinks[gid] = files.clone()
	return gid
}

// record_server folds one probe into the feedback table. Round trips are
// averaged rather than replaced so a single fast probe cannot hide a slow
// mirror for the rest of the daemon's life.
pub fn (mut m Manager) record_server(uri string, ok bool, bytes i64, rtt_ns i64) {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	old := m.server_stats[uri]
	mut s := plan.ServerStat{
		uri:       uri
		successes: old.successes
		failures:  old.failures
		bytes:     old.bytes
		rtt_ns:    old.rtt_ns
	}
	if ok {
		s.successes++
		s.bytes = bytes
	} else {
		s.failures++
	}
	if rtt_ns > 0 {
		s.rtt_ns = if old.rtt_ns > 0 { (old.rtt_ns + rtt_ns) / 2 } else { rtt_ns }
	}
	m.server_stats[uri] = s
}

// save_server_stats flushes the mirror feedback table with a temp file and a
// rename, so a crash cannot leave a half-written table that poisons the next
// daemon run.
pub fn (mut m Manager) save_server_stats() {
	path := m.options['server-stat-of']
	if path == '' {
		return
	}
	mut rows := []plan.ServerStat{}
	for _, s in m.server_stats {
		rows << s
	}
	tmp := path + '.tmp'
	os.write_file(tmp, plan.encode_server_stats(rows)) or {
		m.notice('server stats not written: ${err.msg()}')
		return
	}
	os.mv(tmp, path) or { m.notice('server stats not renamed: ${err.msg()}') }
}

fn (mut m Manager) load_netrc() {
	mut path := m.options['netrc']
	if path == '' {
		path = os.join_path(os.home_dir(), '.netrc')
	}
	if !os.exists(path) {
		return
	}
	raw := os.read_file(path) or {
		m.notice('netrc not read: ${err.msg()}')
		return
	}
	m.netrc = config.parse_netrc(raw)
	m.notice('netrc loaded ${m.netrc.len} host(s)')
}

fn (mut m Manager) load_cookies() {
	if m.cookie_path == '' {
		return
	}
	if !os.exists(m.cookie_path) {
		return
	}
	n := m.http.load_cookies(m.cookie_path) or {
		m.notice('cookie file not read: ${err.msg()}')
		return
	}
	m.notice('cookie jar loaded ${n} cookie(s)')
}

// load_input_file queues an aria2-format input file, one row per URI for
// force-sequential and one mirror set otherwise. Parameterised URIs expand
// here so a corrupt brace cannot reach the transport layer.
pub fn (mut m Manager) load_input_file() int {
	path := m.options['input-file']
	if path == '' {
		return 0
	}
	raw := os.read_file(path) or {
		m.notice('input file not read: ${err.msg()}')
		return 0
	}
	mut added := 0
	for entry in config.parse_input(raw) {
		mut opts := map[string]string{}
		for key, value in entry.options {
			opts[key] = value
		}
		if opts['force-sequential'] == '' {
			opts['force-sequential'] = m.options['force-sequential']
		}
		mut uris := []string{}
		for u in config.expand_uri(entry.uri) {
			uris << u
		}
		if uris.len == 0 {
			continue
		}
		if util.is_truthy(opts['force-sequential']) {
			for u in uris {
				m.add([u], opts) or {
					m.notice('input file skipped ${u}: ${err.msg()}')
					continue
				}
				added++
			}
		} else {
			m.add(uris, opts) or {
				m.notice('input file skipped ${entry.uri}: ${err.msg()}')
				continue
			}
			added++
		}
	}
	m.notice('input file queued ${added} download(s)')
	return added
}
