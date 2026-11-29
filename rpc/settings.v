// settings.v - process-wide files the daemon reads once at startup.
//
// Everything here is reached from the CLI or the RPC server, never from a
// test: the parsers themselves live in the pure `config` module, so file IO
// stays at the edge and the format rules are tested without touching disk.
module rpc

import fluxdl.config
import fluxdl.util
import os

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
	m.load_input_file()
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
