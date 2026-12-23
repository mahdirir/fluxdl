// tls_wire.v - optional TLS transport for peer connections.
//
// MSE only obfuscates; the certificate-verified alternative is a TLS upgrade
// over the same TCP socket, exposed as a Wire so peer.v needs no changes.
// build_tls_plan is pure: it validates the server name and maps options to the
// values passed to net.ssl.SSLConnectConfig. Only upgrade_to_tls/tls_dial open
// or negotiate a socket, and tests never call them.
module torrent

import net
import net.ssl
import time

pub const tls_handshake_timeout = 10 * time.second

pub struct TlsWireConfig {
pub:
	// server_name is used for SNI and certificate hostname verification. It
	// overrides the dial hostname; it must be a bare DNS name.
	server_name string
	// ca_file is a PEM file with trusted roots. Empty means the platform trust
	// store. ca_pem holds the same material inline and takes precedence.
	ca_file string
	ca_pem  string
	// Optional mutual-TLS client certificate/key, as paths or inline PEM.
	client_cert_file string
	client_key_file  string
	client_cert_pem  string
	client_key_pem   string
}

pub struct TlsPlan {
pub:
	hostname               string
	verify                 string
	cert                   string
	cert_key               string
	validate               bool
	in_memory_verification bool
}

// tls_name_ok accepts only DNS-name characters. A colon, slash, space or NUL
// in SNI is either a protocol injection or a name that cannot be verified
// against a certificate, so it is rejected before any socket is opened.
fn tls_name_ok(name string) bool {
	if name.len == 0 || name.len > 253 || name.starts_with('.') || name.ends_with('.') || name.contains('..') {
		return false
	}
	bytes := name.bytes()
	for i := 0; i < bytes.len; i++ {
		c := bytes[i]
		allowed := (c >= 0x61 && c <= 0x7a) || (c >= 0x41 && c <= 0x5a)
			|| (c >= 0x30 && c <= 0x39) || c == 0x2e || c == 0x2d || c == 0x5f
		if !allowed {
			return false
		}
	}
	return true
}

pub fn build_tls_plan(options TlsWireConfig, hostname string) !TlsPlan {
	name := if options.server_name != '' {
		options.server_name.trim_space()
	} else {
		hostname.trim_space()
	}
	if !tls_name_ok(name) {
		return error('torrent: TLS needs a valid DNS server name for certificate verification')
	}
	if options.ca_file != '' && options.ca_pem != '' {
		return error('torrent: TLS CA file and PEM are mutually exclusive')
	}
	if options.client_cert_file != '' && options.client_cert_pem != '' {
		return error('torrent: TLS client certificate file and PEM are mutually exclusive')
	}
	if options.client_key_file != '' && options.client_key_pem != '' {
		return error('torrent: TLS client key file and PEM are mutually exclusive')
	}
	verify := if options.ca_pem != '' { options.ca_pem } else { options.ca_file }
	cert := if options.client_cert_pem != '' {
		options.client_cert_pem
	} else {
		options.client_cert_file
	}
	key := if options.client_key_pem != '' {
		options.client_key_pem
	} else {
		options.client_key_file
	}
	if (cert == '') != (key == '') {
		return error('torrent: TLS client certificate and key must be supplied together')
	}
	return TlsPlan{
		hostname:               name
		verify:                 verify
		cert:                   cert
		cert_key:               key
		validate:               true
		in_memory_verification: options.ca_pem != '' || options.client_cert_pem != '' || options.client_key_pem != ''
	}
}

// ssl_config uses only fields common to both net.ssl backends (mbedtls and
// openssl). Backend-specific fields such as read_timeout are deliberately not
// set here.
fn (p TlsPlan) ssl_config() ssl.SSLConnectConfig {
	return ssl.SSLConnectConfig{
		verify:                 p.verify
		cert:                   p.cert
		cert_key:               p.cert_key
		validate:               p.validate
		in_memory_verification: p.in_memory_verification
	}
}

pub struct TlsWire {
mut:
	socket &net.TcpConn
	secure &ssl.SSLConn
}

pub fn (mut w TlsWire) read(mut buf []u8) !int {
	return w.secure.read(mut buf)
}

pub fn (mut w TlsWire) write(data []u8) ! {
	w.secure.write(data) or { return err }
}

pub fn (mut w TlsWire) close() {
	w.secure.close() or {}
	w.socket.close() or {}
}

// upgrade_to_tls negotiates TLS on an existing TCP connection. Verification is
// always on: build_tls_plan refuses to produce an unnamed or invalid plan.
pub fn upgrade_to_tls(mut socket &net.TcpConn, options TlsWireConfig, hostname string) !&TlsWire {
	plan := build_tls_plan(options, hostname) or { return err }
	socket.set_read_timeout(tls_handshake_timeout)
	mut secure := ssl.new_ssl_conn(plan.ssl_config()) or { return err }
	secure.connect(mut socket, plan.hostname) or {
		secure.close() or {}
		return err
	}
	return &TlsWire{
		socket: socket
		secure: secure
	}
}

pub fn tls_dial(peer Peer, options TlsWireConfig) !&TlsWire {
	mut socket := net.dial_tcp('${peer.ip}:${peer.port}') or { return err }
	return upgrade_to_tls(mut socket, options, peer.ip)
}

// handshake_tls is the drop-in client integration point: TLS first, then the
// ordinary BitTorrent handshake inside it.
pub fn handshake_tls(peer Peer, info_hash []u8, peer_id string, options TlsWireConfig) !&Conn {
	mut wire := tls_dial(peer, options) or { return err }
	return handshake_over(info_hash, peer_id, mut wire) or {
		wire.close()
		return err
	}
}
