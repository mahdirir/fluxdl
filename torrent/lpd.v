// lpd.v - local peer discovery (BEP 14) on 239.192.152.143:6771.
//
// The wire format is pure and tested offline. The multicast send/listen lives
// behind the torrent client, never behind v test.
module torrent

import encoding.hex
import net
import strings
import time

const lpd_group = '239.192.152.143:6771'

pub struct LpdAnnouncement {
pub:
	info_hash []u8
	port      int
	host      string
}

// encode_lpd builds one BT-SEARCH message. `Infohash` is the hex info hash;
// the cookie is fixed because fluxdl sends no active-extensions string.
pub fn encode_lpd(info_hash []u8, port int) string {
	mut b := strings.new_builder(256)
	b.write_string('BT-SEARCH * HTTP/1.1\r\n')
	b.write_string('Host: ${lpd_group}\r\n')
	b.write_string('Port: ${port}\r\n')
	b.write_string('Infohash: ${hex.encode(info_hash, hex.EncodeParams{})}\r\n')
	b.write_string('cookie: fluxdl\r\n\r\n')
	return b.str()
}

// parse_lpd reads the handful of headers LPD defines. A message for another
// info hash still parses; the caller decides which swarms to join.
pub fn parse_lpd(raw string) ?LpdAnnouncement {
	if !raw.starts_with('BT-SEARCH') {
		return none
	}
	mut hash_hex := ''
	mut port := 0
	mut host := ''
	for line in raw.split_into_lines() {
		colon := line.index(':') or { continue }
		name := line[..colon].trim_space().to_lower()
		value := line[colon + 1..].trim_space()
		match name {
			'port' {
				port = value.int()
			}
			'infohash' {
				hash_hex = value.to_lower()
			}
			'host' {
				host = value
			}
			else {}
		}
	}
	if hash_hex.len != 40 || port <= 0 || port > 65535 {
		return none
	}
	decoded := hex.decode(hash_hex) or { return none }
	return LpdAnnouncement{
		info_hash: decoded
		port:      port
		host:      host
	}
}

// discover_lpd announces once on the local network and listens briefly for
// answers to the same info hash. It is best effort: many hosts block multicast
// and LPD is only a discovery accelerator, never the only peer source.
pub fn discover_lpd(info_hash []u8, port int, wait_ms int) ![]Peer {
	mut out := []Peer{}
	socket := net.listen_udp('0.0.0.0:6771') or {
		return error('lpd: cannot listen: ${err.msg()}')
	}
	defer {
		socket.close() or {}
	}
	socket.set_read_timeout(time.Duration(wait_ms) * time.millisecond)
	sender := net.dial_udp(lpd_group) or { return error('lpd: cannot dial group: ${err.msg()}') }
	defer {
		sender.close() or {}
	}
	sender.write_string(encode_lpd(info_hash, port)) or { return error('lpd: write failed') }
	deadline := i64(time.sys_mono_now()) + i64(wait_ms) * 1000 * 1000
	for i64(time.sys_mono_now()) < deadline {
		mut buf := []u8{len: 4096}
		n, _ := socket.read(mut buf) or { break }
		if msg := parse_lpd(buf[..n].bytestr()) {
			if msg.info_hash.bytestr() != info_hash.bytestr() {
				continue
			}
			mut ip := msg.host
			colon := ip.last_index(':') or { continue }
			ip = ip[..colon]
			if ip.starts_with('[') && ip.ends_with(']') {
				ip = ip[1..ip.len - 1]
			}
			if ip != '' {
				out << Peer{ ip: ip, port: msg.port }
			}
		}
	}
	return out
}
