// tls_negotiate.v - opt-in TLS capability negotiation for BitTorrent peers.
//
// FLUX-TLS v1 (private extension bit), specified here so the whole engine can
// reason about one wire-level contract:
//   * The BitTorrent handshake carries 8 reserved bytes. FLUX-TLS occupies
//     reserved byte 1, most-significant bit (mask 0x80).
//   * Byte 1 has no assignment in BEP 10 (byte 5 bit 0x10, which peer.v and
//     wire.v already set for magnet metadata and PEX), nor in BEP 5/6/9
//     (byte 7), nor in the legacy Azureus/BitComet bits (byte 0). BEP 3
//     requires peers to ignore reserved bits they do not understand, so an
//     ordinary client treats this advertisement as noise: setting it cannot
//     break interoperability with a plain-swarm peer.
//   * The bit is a capability flag only. It says "this peer is willing to
//     speak TLS on a subsequent connection"; it does not change the framing
//     of the 68-byte handshake itself.
//
// Purity: every decision and reserved-byte helper here is I/O free. The only
// network entry point is connect_tls_or_fallback, which does not open a socket
// itself but delegates to the existing handshake_tls / handshake_encrypted /
// handshake functions. Tests never call it, so `v test` stays offline.
//
// Limits: the negotiation reply is bounded by tls_max_handshake_bytes and
// tls_max_handshake_ms. The existing handshake functions already read a fixed
// 68-byte reply with a 10-second socket timeout; handshake_within_limits is
// the pure statement of that contract for callers that add their own framing.
module torrent

pub const tls_ext_reserved_byte = 1
pub const tls_ext_mask = u8(0x80)
pub const tls_max_handshake_bytes = 4096
pub const tls_max_handshake_ms = i64(10000)

// TlsMode is the caller's policy. off is the zero value so the safe default
// stays plain TCP, exactly as before this file existed.
pub enum TlsMode {
	off
	prefer
	require
}

pub enum TlsDecision {
	upgrade
	fallback
	refuse
}

// set_tls_reserved_bit advertises FLUX-TLS in an 8-byte reserved array. A
// short array is left untouched so a malformed handshake cannot panic.
pub fn set_tls_reserved_bit(mut reserved []u8) {
	if reserved.len <= tls_ext_reserved_byte {
		return
	}
	reserved[tls_ext_reserved_byte] = reserved[tls_ext_reserved_byte] | tls_ext_mask
}

// peer_advertises_tls reads the capability flag from a peer's reserved bytes.
pub fn peer_advertises_tls(reserved []u8) bool {
	if reserved.len <= tls_ext_reserved_byte {
		return false
	}
	return (reserved[tls_ext_reserved_byte] & tls_ext_mask) != 0
}

// negotiated_reserved builds reserved bytes for a handshake that also keeps
// the BEP 10 bit magnet metadata and PEX depend on.
pub fn negotiated_reserved(advertise_tls bool) []u8 {
	mut reserved := []u8{len: 8}
	reserved[5] = 0x10
	if advertise_tls {
		set_tls_reserved_bit(mut reserved)
	}
	return reserved
}

// decide_tls is the whole negotiation state machine, free of I/O:
//   off     + anything          -> fallback (TLS was never requested)
//   prefer  + advertised       -> upgrade
//   prefer  + not advertised   -> fallback (plain/MSE peer still connects)
//   require + advertised       -> upgrade
//   require + not advertised   -> refuse  (never silently downgrade)
pub fn decide_tls(mode TlsMode, peer_advertises bool) TlsDecision {
	if mode == .off {
		return .fallback
	}
	if peer_advertises {
		return .upgrade
	}
	if mode == .require {
		return .refuse
	}
	return .fallback
}

// decide_after_attempt maps a transport probe onto the same state machine.
// A completed TLS handshake is the observation "peer advertises FLUX-TLS".
pub fn decide_after_attempt(mode TlsMode, tls_ok bool) TlsDecision {
	return decide_tls(mode, tls_ok)
}

// handshake_within_limits is the pure byte/time cap for a negotiation reply.
pub fn handshake_within_limits(bytes int, elapsed_ms i64) bool {
	return bytes >= 0 && bytes <= tls_max_handshake_bytes && elapsed_ms >= 0 && elapsed_ms <= tls_max_handshake_ms
}

fn fallback_connect(peer Peer, info_hash []u8, peer_id string, encrypted bool) !&Conn {
	if encrypted {
		return handshake_encrypted(peer, info_hash, peer_id) or {
			return handshake(peer, info_hash, peer_id)
		}
	}
	return handshake(peer, info_hash, peer_id)
}

// connect_tls_or_fallback dials TLS first when policy allows it. A failed TLS
// handshake is treated as "peer did not advertise the bit": prefer mode falls
// back without surfacing the TLS error, require mode refuses the downgrade.
// fallback_encrypted chooses MSE, with plain TCP as MSE's own fallback.
// Test suites never call this; only a CLI/RPC-driven download does.
pub fn connect_tls_or_fallback(peer Peer, info_hash []u8, peer_id string, tls TlsWireConfig, mode TlsMode, fallback_encrypted bool) !&Conn {
	// Start from the optimistic observation; the attempt below is what turns
	// it into "not advertised" when the peer cannot complete TLS.
	decision := decide_tls(mode, true)
	if decision == .upgrade {
		conn := handshake_tls(peer, info_hash, peer_id, tls) or {
			if decide_tls(mode, false) == .refuse {
				return error('torrent: mandatory TLS peer did not advertise FLUX-TLS')
			}
			return fallback_connect(peer, info_hash, peer_id, fallback_encrypted)
		}
		return conn
	}
	if decision == .refuse {
		return error('torrent: mandatory TLS refused with no advertised peer')
	}
	return fallback_connect(peer, info_hash, peer_id, fallback_encrypted)
}
