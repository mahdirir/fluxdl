module plugins

// Every test here uses local fakes. No plugin is fetched, no process is
// started and no socket is opened: the registry gates are the whole subject.

struct FakeHoster {
	result Resolution
	claim  Manifest
}

fn (h FakeHoster) manifest() Manifest {
	return h.claim
}

fn (h FakeHoster) resolve(url string) !Resolution {
	_ = url
	return h.result
}

struct FakeService {
	claim Manifest
}

fn (s FakeService) manifest() Manifest {
	return s.claim
}

fn (s FakeService) handoff(challenge Challenge) !string {
	if challenge.solver == .automated {
		panic('an automated challenge reached a plugin')
	}
	return 'solver-token'
}

fn claim(name string, caps []Capability) Manifest {
	return Manifest{ name: name, capabilities: caps }
}

fn res(url string, name string) Resolution {
	return Resolution{ url: url, name: name }
}

fn ask(payload string, solver Solver) Challenge {
	return Challenge{
		id:      'c-1'
		kind:    'image'
		payload: payload
		solver:  solver
	}
}

fn repeat_byte(c u8, n int) string {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = c
	}
	return b.bytestr()
}

fn manifest_error(m Manifest) string {
	gate_manifest(m) or { return err.msg() }
	return ''
}

fn resolution_error(r Resolution) string {
	gate_resolution(r) or { return err.msg() }
	return ''
}

fn challenge_error(c Challenge) string {
	gate_challenge(c) or { return err.msg() }
	return ''
}

fn argv_error(argv []string) string {
	gate_argv(argv) or { return err.msg() }
	return ''
}

fn resolve_error(r &Registry, name string, url string) string {
	r.resolve(name, url) or { return err.msg() }
	return ''
}

fn handoff_error(r &Registry, name string, c Challenge) string {
	r.handoff(name, c) or { return err.msg() }
	return ''
}

fn add_hoster_error(mut r Registry, h Hoster) string {
	r.add_hoster(h) or { return err.msg() }
	return ''
}

fn add_service_error(mut r Registry, s CaptchaService) string {
	r.add_service(s) or { return err.msg() }
	return ''
}

fn has_hoster(r &Registry, name string) bool {
	if _ := r.hoster(name) {
		return true
	}
	return false
}

fn has_service(r &Registry, name string) bool {
	if _ := r.service(name) {
		return true
	}
	return false
}

fn test_defaults_are_bounded_and_no_plugin_is_installed() {
	r := new_registry()
	assert r.hosters.len == 0, 'a registry must start empty'
	assert r.services.len == 0, 'a registry must start empty'
	assert max_payload_bytes == 64 * 1024, '${max_payload_bytes}'
	assert max_text_bytes == 4096, '${max_text_bytes}'
	assert max_plugins == 64, '${max_plugins}'
}

fn test_only_resolve_and_handoff_are_grantable_capabilities() {
	assert allowed(.resolve_link), 'link resolution is the point of a hoster'
	assert allowed(.handoff_captcha), 'captcha handoff is the point of a service'
	assert !allowed(.shell), 'no shell'
	assert !allowed(.drm_circumvention), 'no DRM circumvention'
	assert !allowed(.solve_captcha), 'no automated solving'
	good := claim('demo', [.resolve_link, .handoff_captcha])
	gate_manifest(good) or { panic(err.msg()) }
}

fn test_manifest_gate_refuses_forbidden_capabilities_by_name() {
	assert manifest_error(claim('demo', [.shell])) == 'plugins: a plugin may not use a shell'
	assert manifest_error(claim('demo', [.drm_circumvention])) == 'plugins: DRM circumvention is not supported'
	assert manifest_error(claim('demo', [.solve_captcha])) == 'plugins: automated captcha solving is not supported'
	assert manifest_error(claim('demo', [.resolve_link, .solve_captcha])) == 'plugins: automated captcha solving is not supported'
	assert manifest_error(claim('', [.resolve_link])) == 'plugins: invalid plugin name'
	assert manifest_error(claim('demo', [])) == 'plugins: manifest needs a capability'
}

fn test_url_name_and_payload_caps_include_the_limit_and_reject_one_more() {
	assert valid_url('https://example.test/file.bin?token=abc'), 'a query is still a fetchable URL'
	assert valid_url('http://example.test/a'), 'plain HTTP'
	assert valid_url('magnet:?xt=urn:btih:abc'), 'magnets are fetchable'
	for bad in ['', 'file:///etc/passwd', 'javascript:alert(1)', 'C:/secret', 'ftp://example.test/a',
		'https://example.test/' + repeat_byte(u8(97), max_text_bytes)] {
		assert !valid_url(bad), '${bad.len} bytes or a bad scheme must fail'
	}
	assert valid_name('a [final].bin'), 'ordinary punctuation is still a name'
	for bad in ['', 'a/b', 'a\\b', 'C:stream', 'a?b'] {
		assert !valid_name(bad), '${bad} must not become a path'
	}
	assert challenge_error(ask(repeat_byte(u8(97), max_payload_bytes), .human)) == '', 'the cap is inclusive'
	assert challenge_error(ask(repeat_byte(u8(97), max_payload_bytes + 1), .human)) == 'plugins: challenge payload is empty or exceeds the cap'
	assert challenge_error(ask('', .human)) == 'plugins: challenge payload is empty or exceeds the cap'
}

fn test_challenge_gate_requires_a_human_or_an_external_service() {
	assert challenge_error(ask('data', .human)) == ''
	assert challenge_error(ask('data', .external_service)) == ''
	assert challenge_error(ask('data', .automated)) == 'plugins: a human or external service must solve the captcha'
	assert challenge_error(Challenge{
		id:      ''
		kind:    'image'
		payload: 'data'
	}) == 'plugins: invalid challenge'
}

fn test_argv_gate_rejects_shells_and_bad_tokens() {
	gate_argv(['fluxdl.exe', 'download']) or { panic(err.msg()) }
	for argv in [['cmd.exe'], ['/bin/sh', '-c', 'echo hi'], ['fluxdl.exe', 'powershell.exe'],
		['fluxdl.exe', '']] {
		assert argv_error(argv) != '', '${argv} must not be launched'
	}
	assert argv_error([]) == 'plugins: empty command'
	assert argv_error(['cmd.exe']) == 'plugins: no shell may launch a plugin'
}

fn test_registry_accepts_only_matching_gated_roles() {
	mut r := new_registry()
	r.add_hoster(FakeHoster{
		claim:  claim('h1', [.resolve_link])
		result: res('https://example.test/a.bin', 'a.bin')
	}) or { panic(err.msg()) }
	r.add_service(FakeService{ claim: claim('s1', [.handoff_captcha]) }) or { panic(err.msg()) }
	assert has_hoster(r, 'h1'), 'the hoster was registered'
	assert has_service(r, 's1'), 'the service was registered'
	assert !has_hoster(r, 's1'), 'roles do not cross over'
	assert !has_service(r, 'h1'), 'roles do not cross over'
	assert !has_hoster(r, 'missing'), 'an unregistered name is not a plugin'

	bad := FakeHoster{
		claim:  claim('h2', [.shell])
		result: res('https://example.test/b.bin', 'b.bin')
	}
	assert add_hoster_error(mut r, bad) == 'plugins: a plugin may not use a shell'
	wrong_role := FakeHoster{
		claim:  claim('h3', [.handoff_captcha])
		result: res('https://example.test/c.bin', 'c.bin')
	}
	assert add_hoster_error(mut r, wrong_role) == 'plugins: hoster lacks resolve_link'
	assert !has_hoster(r, 'h2') && !has_hoster(r, 'h3'), 'a rejected plugin must not be kept'
}

fn test_registry_gates_a_plugin_result_before_the_host_sees_it() {
	mut r := new_registry()
	r.add_hoster(FakeHoster{
		claim:  claim('bad-url', [.resolve_link])
		result: res('javascript:alert(1)', 'a.bin')
	}) or { panic(err.msg()) }
	r.add_hoster(FakeHoster{
		claim:  claim('bad-name', [.resolve_link])
		result: res('https://example.test/a.bin', '../a.bin')
	}) or { panic(err.msg()) }
	r.add_hoster(FakeHoster{
		claim:  claim('good', [.resolve_link])
		result: res('https://example.test/a.bin', 'a.bin')
	}) or { panic(err.msg()) }

	assert resolve_error(r, 'bad-url', 'https://example.test/page') == 'plugins: resolution URL is not fetchable'
	assert resolve_error(r, 'bad-name', 'https://example.test/page') == 'plugins: resolution name is unsafe'
	assert resolve_error(r, 'missing', 'https://example.test/page') == 'plugins: unknown hoster'
	assert resolve_error(r, 'good', 'file:///etc/passwd') == 'plugins: URL is not fetchable'
	out := r.resolve('good', 'https://example.test/page') or { panic(err.msg()) }
	assert out.url == 'https://example.test/a.bin', out.url
	assert out.name == 'a.bin', out.name
}

fn test_registry_gates_a_challenge_before_a_service_sees_it() {
	mut r := new_registry()
	r.add_service(FakeService{ claim: claim('s1', [.handoff_captcha]) }) or { panic(err.msg()) }
	assert handoff_error(r, 's1', ask('data', .automated)) == 'plugins: a human or external service must solve the captcha'
	assert handoff_error(r, 's1', ask(repeat_byte(u8(97), max_payload_bytes + 1), .human)) == 'plugins: challenge payload is empty or exceeds the cap'
	assert handoff_error(r, 'missing', ask('data', .human)) == 'plugins: unknown captcha service'
	assert handoff_error(r, 's1', ask('data', .external_service)) == '', 'an external solver may be handed off to'
	token := r.handoff('s1', ask('data', .human)) or { panic(err.msg()) }
	assert token == 'solver-token', token
}

fn test_gates_are_not_bypassed_by_direct_calls() {
	// The exported gates are the same ones the registry calls: a host that
	// keeps a plugin reference cannot skip them without writing new code.
	assert resolution_error(res('ftp://example.test/a', 'a')) == 'plugins: resolution URL is not fetchable'
	assert manifest_error(claim('x', [.drm_circumvention, .handoff_captcha])) == 'plugins: DRM circumvention is not supported'
}
