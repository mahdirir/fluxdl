// config.v - pure parsers for the text files a downloader reads.
//
// Nothing here opens a file or a socket. The CLI and the RPC server do the
// reading and pass in the bytes, which keeps every format rule testable: a bad
// netrc line or a hostile brace expansion cannot become a network request in
// a unit test.
module config

import fluxdl.util
import strings

// Auth is one netrc credential. The map key is the lower-cased host name, with
// `default` holding the fallback entry.
pub struct Auth {
pub:
	login    string
	password string
}

// Cookie is one line of a Mozilla/Netscape cookie file. fluxdl's in-memory jar
// only needs the name and value, but the surrounding fields are kept so that a
// saved jar can be read by a browser and vice versa.
pub struct Cookie {
pub:
	domain             string
	path               string
	name               string
	value              string
	include_subdomains bool
	secure             bool
	http_only          bool
	expiry             i64
}

// Entry is one URI from an aria2-style input file, with its own options.
pub struct Entry {
pub:
	uri     string
	options map[string]string
}

// parse_conf reads an aria2-style configuration file: `key=value` per line,
// with `#` and `;` comments. A value may contain `=`; only the first one splits.
pub fn parse_conf(raw string) map[string]string {
	mut out := map[string]string{}
	for line in raw.split_into_lines() {
		mut s := line.trim_space()
		if s == '' || s.starts_with('#') || s.starts_with(';') {
			continue
		}
		at := s.index('=') or { continue }
		key := s[..at].trim_space()
		if key == '' {
			continue
		}
		out[key] = s[at + 1..].trim_space()
	}
	return out
}

// parse_input reads an aria2 input file. Each line is a URI followed by
// optional `key=value` pairs; a corrupt line costs one entry, never the file.
pub fn parse_input(raw string) []Entry {
	mut out := []Entry{}
	for line in raw.split_into_lines() {
		mut s := line.trim_space()
		if s == '' || s.starts_with('#') || s.starts_with(';') {
			continue
		}
		tokens := s.fields()
		if tokens.len == 0 || out.len >= 10000 || !looks_like_uri(tokens[0]) {
			continue
		}
		mut opts := map[string]string{}
		for tok in tokens[1..] {
			at := tok.index('=') or { continue }
			if at > 0 {
				opts[tok[..at]] = tok[at + 1..]
			}
		}
		out << Entry{
			uri:     tokens[0]
			options: opts
		}
	}
	return out
}

fn looks_like_uri(s string) bool {
	return s.contains('://') || s.starts_with('magnet:') || s.starts_with('/') || (s.len > 2 && s[1] == `:`) || s.contains('\\')
}

// expand_uri expands aria2's parameterised URIs: `{a,b}` choices, `{1..5}`
// and `[1-5]` inclusive ranges. The product is capped so that an untrusted
// input file cannot turn one line into a million requests.
pub fn expand_uri(raw string) []string {
	mut out := [raw]
	for guard := 0; guard < 16; guard++ {
		mut next := []string{}
		mut changed := false
		for s in out {
			brace := s.index('{') or { -1 }
			bracket := s.index('[') or { -1 }
			mut open := -1
			mut closing := u8(0)
			if brace >= 0 && (bracket < 0 || brace < bracket) {
				open = brace
				closing = `}`
			} else if bracket >= 0 {
				open = bracket
				closing = `]`
			}
			close := if open >= 0 { s.index(u8(closing).ascii_str()) or { -1 } } else { -1 }
			if close <= open {
				next << s
				continue
			}
			body := s[open + 1..close]
			choices := group_choices(body, closing == `}`)
			if choices.len == 0 {
				next << s
				continue
			}
			changed = true
			for choice in choices {
				next << s[..open] + choice + s[close + 1..]
				if next.len > 1024 {
					break
				}
			}
			if next.len > 1024 {
				break
			}
		}
		out = next.clone()
		if !changed || out.len > 1024 {
			break
		}
	}
	return out
}

fn group_choices(body string, braces bool) []string {
	if braces && body.contains(',') {
		return body.split(',')
	}
	sep := if braces { '..' } else { '-' }
	parts := body.split(sep)
	if parts.len != 2 || !util.all_digits(parts[0]) || !util.all_digits(parts[1]) {
		return []
	}
	first := parts[0].i64()
	last := parts[1].i64()
	if last - first > 1024 || first > last {
		return []
	}
	mut out := []string{}
	for n := first; n <= last; n++ {
		out << n.str()
	}
	return out
}

// parse_netrc reads the machine/login/password tokens of a .netrc file.
// Tokens may span lines, and an unrecognised token is skipped rather than
// becoming a credential for the next machine.
pub fn parse_netrc(raw string) map[string]Auth {
	mut tokens := []string{}
	for line in raw.split_into_lines() {
		tokens << line.fields()
	}
	mut out := map[string]Auth{}
	mut i := 0
	for i < tokens.len {
		kind := tokens[i]
		if kind != 'machine' && kind != 'default' {
			i++
			continue
		}
		mut name := 'default'
		if kind == 'machine' && i + 1 < tokens.len {
			name = tokens[i + 1].to_lower()
			i += 2
		} else {
			i++
		}
		mut login := ''
		mut password := ''
		for i < tokens.len && tokens[i] != 'machine' && tokens[i] != 'default' {
			if tokens[i] == 'login' && i + 1 < tokens.len {
				login = tokens[i + 1]
				i += 2
			} else if tokens[i] == 'password' && i + 1 < tokens.len {
				password = tokens[i + 1]
				i += 2
			} else {
				i++
			}
		}
		if name != '' {
			out[name] = Auth{ login: login, password: password }
		}
	}
	return out
}

// netrc_for picks the exact host entry, or the `default` fallback. A host that
// appears in the file with no password is not silently upgraded to default.
pub fn netrc_for(creds map[string]Auth, host string) ?Auth {
	key := host.to_lower()
	if key in creds {
		return creds[key]
	}
	if 'default' in creds {
		return creds['default']
	}
	return none
}

// parse_mozilla_cookies reads the tab-separated Netscape cookie format,
// including `#HttpOnly_` prefixed lines. Comments and short lines are skipped.
pub fn parse_mozilla_cookies(raw string) []Cookie {
	mut out := []Cookie{}
	for line in raw.split_into_lines() {
		mut s := line
		if s == '' || (s.starts_with('#') && !s.starts_with('#HttpOnly_')) {
			continue
		}
		http_only := s.starts_with('#HttpOnly_')
		if http_only {
			s = s[10..]
		}
		cols := s.split('\t')
		if cols.len < 7 {
			continue
		}
		out << Cookie{
			domain:             cols[0].trim_space()
			include_subdomains: cols[1].trim_space() == 'TRUE'
			path:               cols[2]
			secure:             cols[3].trim_space() == 'TRUE'
			expiry:             util.i64_or(cols[4], 0)
			name:               cols[5]
			value:              cols[6]
			http_only:          http_only
		}
	}
	return out
}

// encode_mozilla_cookies writes the same format back, in a stable order, so a
// saved jar is byte-comparable in a test.
pub fn encode_mozilla_cookies(cookies []Cookie) string {
	mut b := strings.new_builder(256)
	b.write_string('# Netscape HTTP Cookie File\n')
	for c in cookies {
		prefix := if c.http_only { '#HttpOnly_' } else { '' }
		sub := if c.include_subdomains { 'TRUE' } else { 'FALSE' }
		secure := if c.secure { 'TRUE' } else { 'FALSE' }
		b.write_string('${prefix}${c.domain}\t${sub}\t${c.path}\t${secure}\t${c.expiry}\t${c.name}\t${c.value}\n')
	}
	return b.str()
}

// throttle_ns is how long a writer should wait before sending `bytes` more
// bytes at `limit` bytes per second. Zero and negative limits mean unlimited.
pub fn throttle_ns(bytes i64, limit i64) i64 {
	if limit <= 0 || bytes <= 0 {
		return 0
	}
	if bytes > 1_000_000_000_000 {
		return 1_000_000_000
	}
	return bytes * 1_000_000_000 / limit
}
