module torrent

fn test_tls_plan_uses_server_name_for_verification() {
	opts := TlsWireConfig{
		server_name: 'tracker.example.org'
		ca_file:     'roots.pem'
	}
	plan := build_tls_plan(opts, '10.1.2.3') or { panic(err.msg()) }
	assert plan.hostname == 'tracker.example.org', plan.hostname
	assert plan.validate, 'certificate verification must never be disabled here'
	assert plan.verify == 'roots.pem', plan.verify
	assert !plan.in_memory_verification, 'a file path is not inline PEM'
}

fn test_tls_plan_rejects_an_unnamed_peer() {
	build_tls_plan(TlsWireConfig{}, '') or {
		assert err.msg().contains('valid DNS server name'), err.msg()
		return
	}
	assert false, 'an unnamed peer cannot have its certificate verified'
}

fn test_tls_plan_rejects_a_name_with_a_port_or_space() {
	build_tls_plan(TlsWireConfig{ server_name: 'good.example:443' }, 'good.example') or {
		assert err.msg().contains('valid DNS server name'), err.msg()
		return
	}
	assert false, 'a port must not be smuggled into SNI'
}

fn test_tls_plan_requires_a_matching_client_key_pair() {
	build_tls_plan(TlsWireConfig{
		server_name:     'a.example'
		client_cert_pem: 'CERT'
	}, 'b.example') or {
		assert err.msg().contains('must be supplied together'), err.msg()
		return
	}
	assert false, 'a lone client certificate must fail'
}

fn test_tls_plan_uses_inline_pem_when_given() {
	opts := TlsWireConfig{
		server_name:     'a.example'
		ca_pem:          'CA'
		client_cert_pem: 'CERT'
		client_key_pem:  'KEY'
	}
	plan := build_tls_plan(opts, 'b.example') or { panic(err.msg()) }
	assert plan.verify == 'CA', plan.verify
	assert plan.cert == 'CERT' && plan.cert_key == 'KEY', 'the client pair must survive'
	assert plan.in_memory_verification, 'inline PEM must be flagged for net.ssl'
}
