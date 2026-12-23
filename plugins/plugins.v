// plugins.v - isolated extension points, and nothing that implements one.
//
// fluxdl deliberately ships no hoster extractor, captcha solver or DRM tool.
// This module only defines the two interfaces a host may plug in (hoster link
// resolution and captcha handoff), a registry, and the gates every call passes
// through. A plugin cannot ask for a shell, a bypass, or an automated solve:
// those capabilities are rejected at registration, and results are checked
// again on the way out. No file here opens a socket, starts a process or
// implements a site-specific rule.
module plugins

pub const max_payload_bytes = 64 * 1024
pub const max_text_bytes = 4096
pub const max_plugins = 64

// Capability is an explicit request a plugin makes in its manifest. Only the
// first two are grantable; the rest exist so a host can state a forbidden
// capability and have the registry refuse it by name.
pub enum Capability {
	resolve_link
	handoff_captcha
	shell
	drm_circumvention
	solve_captcha
}

// Solver is who answers a captcha. Automated solving is a declared non-goal:
// the challenge may only be passed to a human or an external service.
pub enum Solver {
	human
	external_service
	automated
}

// Manifest is the plugin's own claim about what it does. There is no implicit
// trust: add_hoster / add_service gate it before the plugin is kept.
pub struct Manifest {
pub:
	name         string
	capabilities []Capability
}

// Resolution is the only thing a hoster plugin may return: a fetchable address
// and a display name. No cookies, credentials, scripts or file paths travel
// through this shape.
pub struct Resolution {
pub:
	url  string
	name string
}

// Hoster resolves a hoster page into one direct link. Implementations are
// supplied by the host; this repository ships none.
pub interface Hoster {
	manifest() Manifest
	resolve(url string) !Resolution
}

// Challenge is an opaque handoff payload. `payload` is text or base64 data for
// the solver, never solved bytes; `solver` records who is expected to answer.
pub struct Challenge {
pub:
	id      string
	kind    string
	payload string
	solver  Solver = .human
}

// CaptchaService hands a challenge to a human or an external solver service
// and returns the token that service produced. The plugin never sees a solving
// algorithm and the plugins module never calls a network.
pub interface CaptchaService {
	manifest() Manifest
	handoff(challenge Challenge) !string
}

// Registry is the single registration point. It is empty on creation: every
// plugin must be added by the embedder and pass the same gates.
pub struct Registry {
mut:
	hosters  map[string]Hoster
	services map[string]CaptchaService
}

pub fn new_registry() &Registry {
	return &Registry{
		hosters:  map[string]Hoster{}
		services: map[string]CaptchaService{}
	}
}

// allowed reports whether a capability can be granted at all.
pub fn allowed(c Capability) bool {
	return c == .resolve_link || c == .handoff_captcha
}

fn has_capability(m Manifest, wanted Capability) bool {
	for c in m.capabilities {
		if c == wanted {
			return true
		}
	}
	return false
}

// safe_text rejects empty, oversized and control-byte text. It is used for
// names, ids, kinds and payloads so a plugin cannot smuggle a terminal escape
// or a shell control byte into a host's log or UI.
fn safe_text(s string, max int) bool {
	if s.len == 0 || s.len > max {
		return false
	}
	for c in s {
		if c < 0x20 || c == 0x7f {
			return false
		}
	}
	return true
}

// valid_url accepts only the schemes the engine already knows how to fetch. A
// hoster plugin resolves to a direct link; it never returns a script, a local
// path or a custom scheme for the host to execute.
pub fn valid_url(raw string) bool {
	if !safe_text(raw, max_text_bytes) {
		return false
	}
	lower := raw.to_lower()
	return lower.starts_with('http://') || lower.starts_with('https://')
		|| lower.starts_with('magnet:')
}

// valid_name accepts a display name but no path separators or drive prefixes.
pub fn valid_name(name string) bool {
	if !safe_text(name, max_text_bytes) {
		return false
	}
	for c in name {
		if c == `/` || c == u8(92) || c == `:` || c == `*` || c == `?` {
			return false
		}
	}
	return true
}

// gate_manifest is the capability boundary. A plugin asking for a shell, DRM
// circumvention or an automated solve is rejected, not silently ignored: a
// caller must see that the request was made.
pub fn gate_manifest(m Manifest) ! {
	if !safe_text(m.name, max_text_bytes) {
		return error('plugins: invalid plugin name')
	}
	if m.capabilities.len == 0 {
		return error('plugins: manifest needs a capability')
	}
	for c in m.capabilities {
		match c {
			.shell {
				return error('plugins: a plugin may not use a shell')
			}
			.drm_circumvention {
				return error('plugins: DRM circumvention is not supported')
			}
			.solve_captcha {
				return error('plugins: automated captcha solving is not supported')
			}
			else {}
		}
	}
	if !has_capability(m, .resolve_link) && !has_capability(m, .handoff_captcha) {
		return error('plugins: manifest needs an allowed capability')
	}
}

// gate_resolution checks a plugin result before the host can enqueue it.
pub fn gate_resolution(r Resolution) ! {
	if !valid_url(r.url) {
		return error('plugins: resolution URL is not fetchable')
	}
	if !valid_name(r.name) {
		return error('plugins: resolution name is unsafe')
	}
}

// gate_challenge caps the payload and requires a human or external solver.
pub fn gate_challenge(c Challenge) ! {
	if !safe_text(c.id, max_text_bytes) || !safe_text(c.kind, max_text_bytes) {
		return error('plugins: invalid challenge')
	}
	if !safe_text(c.payload, max_payload_bytes) {
		return error('plugins: challenge payload is empty or exceeds the cap')
	}
	if c.solver == .automated {
		return error('plugins: a human or external service must solve the captcha')
	}
}

// gate_argv is the no-shell rule for hosts that launch a plugin as a child.
// There is deliberately no string-command API: every token is separate and
// shell interpreters are refused as any token, not just argv[0].
pub fn gate_argv(argv []string) ! {
	if argv.len == 0 {
		return error('plugins: empty command')
	}
	for i, a in argv {
		if !safe_text(a, max_text_bytes) {
			return error('plugins: bad argument ${i}')
		}
		if is_shell(shell_name(a)) {
			return error('plugins: no shell may launch a plugin')
		}
	}
}

// shell_name strips a directory and the .exe suffix before the shell check,
// so /bin/sh and C:/Windows/System32/cmd.exe are refused as well as bare names.
fn shell_name(raw string) string {
	mut cut := -1
	for i, c in raw {
		if c == `/` || c == u8(92) {
			cut = i
		}
	}
	mut name := if cut >= 0 { raw[cut + 1..] } else { raw }
	if name.ends_with('.exe') {
		name = name[..name.len - 4]
	}
	return name.to_lower()
}

fn is_shell(name string) bool {
	return name in ['cmd', 'sh', 'bash', 'zsh', 'dash', 'ksh', 'fish', 'powershell', 'pwsh']
}

// add_hoster registers a link resolver only after its manifest passes the
// capability gate and its declared role matches. Names are unique per role.
pub fn (mut r Registry) add_hoster(h Hoster) ! {
	m := h.manifest()
	gate_manifest(m)!
	if !has_capability(m, .resolve_link) {
		return error('plugins: hoster lacks resolve_link')
	}
	if r.hosters.len >= max_plugins {
		return error('plugins: hoster registry is full')
	}
	r.hosters[m.name] = h
}

// add_service applies the same rules to a captcha handoff service.
pub fn (mut r Registry) add_service(s CaptchaService) ! {
	m := s.manifest()
	gate_manifest(m)!
	if !has_capability(m, .handoff_captcha) {
		return error('plugins: service lacks handoff_captcha')
	}
	if r.services.len >= max_plugins {
		return error('plugins: service registry is full')
	}
	r.services[m.name] = s
}

pub fn (r &Registry) hoster(name string) ?Hoster {
	if name in r.hosters {
		return r.hosters[name]
	}
	return none
}

pub fn (r &Registry) service(name string) ?CaptchaService {
	if name in r.services {
		return r.services[name]
	}
	return none
}

// resolve is the only path from a registered hoster to the host. Both the
// input URL and the plugin's answer are gated; a plugin cannot return its way
// past the scheme and name rules.
pub fn (r &Registry) resolve(name string, url string) !Resolution {
	if !valid_url(url) {
		return error('plugins: URL is not fetchable')
	}
	h := r.hoster(name) or { return error('plugins: unknown hoster') }
	out := h.resolve(url) or { return err }
	gate_resolution(out)!
	return out
}

// handoff gates the challenge before a service sees it. The service's reply is
// a token from a human or an external solver; the plugins module never solves
// anything itself.
pub fn (r &Registry) handoff(name string, challenge Challenge) !string {
	gate_challenge(challenge)!
	s := r.service(name) or { return error('plugins: unknown captcha service') }
	return s.handoff(challenge)
}
