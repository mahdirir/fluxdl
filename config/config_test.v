module config

fn test_conf_comments_and_values_with_equals_are_parsed() {
	opts := parse_conf('# a comment\n; another\nmax-tries=3\nheader=X-Test: a=b\n\n  dir = /tmp \n')
	assert opts['max-tries'] == '3', opts['max-tries']
	assert opts['header'] == 'X-Test: a=b', opts['header']
	assert opts['dir'] == '/tmp', opts['dir']
}

fn test_input_file_keeps_uri_options_and_skips_corrupt_lines() {
	entries := parse_input('https://a/one.bin dir=/tmp\nbroken\n# comment\nhttps://b/two.bin\n')
	assert entries.len == 2, '${entries.len}'
	assert entries[0].uri == 'https://a/one.bin', entries[0].uri
	assert entries[0].options['dir'] == '/tmp', entries[0].options['dir']
	assert entries[1].options.len == 0, 'a bare URI has no options'
}

fn test_a_parameterised_uri_expands_choices_and_ranges() {
	uris := expand_uri('https://h/f{1..3}-{a,b}.zip')
	assert uris.len == 6, 'three numbers times two letters: ${uris.len}'
	assert uris[0] == 'https://h/f1-a.zip', uris[0]
	assert uris[5] == 'https://h/f3-b.zip', uris[5]
}

fn test_bracket_ranges_expand_inclusively() {
	uris := expand_uri('https://h/f[7-9].bin')
	assert uris.len == 3, '${uris.len}'
	assert uris[2] == 'https://h/f9.bin', uris[2]
}

fn test_an_unbounded_expansion_is_capped() {
	uris := expand_uri('https://h/f{1..5000}.bin')
	assert uris.len <= 1024, 'a hostile range must not become a million requests: ${uris.len}'
}

fn test_netrc_prefers_the_host_and_falls_back_to_default() {
	creds := parse_netrc('machine example.test login bob password secret\ndefault login guest password anon\n')
	host := netrc_for(creds, 'EXAMPLE.TEST') or {
		assert false, 'host entry missing'
		return
	}
	assert host.login == 'bob' && host.password == 'secret', '${host}'
	def := netrc_for(creds, 'unknown.test') or {
		assert false, 'default entry missing'
		return
	}
	assert def.login == 'guest', '${def}'
}

fn test_cookie_file_round_trip_keeps_httponly_and_flags() {
	cookies := [
		Cookie{
			domain:             '.example.test'
			path:               '/'
			name:               'sid'
			value:              'abc=def'
			include_subdomains: true
			secure:             true
			http_only:          true
			expiry:             1700000000
		},
	]
	raw := encode_mozilla_cookies(cookies)
	assert raw.contains('#HttpOnly_.example.test\tTRUE\t/\tTRUE\t1700000000\tsid\tabc=def\n'), raw
	back := parse_mozilla_cookies(raw)
	assert back.len == 1, '${back.len}'
	assert back[0].http_only && back[0].secure && back[0].include_subdomains, '${back[0]}'
	assert back[0].value == 'abc=def', back[0].value
	assert back[0].expiry == 1700000000, '${back[0].expiry}'
}

fn test_throttle_math_is_zero_for_unlimited_and_scales_with_bytes() {
	assert throttle_ns(100, 0) == 0, 'unlimited means no wait'
	assert throttle_ns(100, 100) == 1_000_000_000, 'a second for 100 bytes at 100 B/s'
	assert throttle_ns(10, 100) == 100_000_000, 'a tenth of a second'
}
