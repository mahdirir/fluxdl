// tracker.v - HTTP and UDP tracker announces, peer list decoding and the
// multi-tracker fallback. All wire decoders are pure and tested offline; only
// announce* opens a socket.
module torrent

import net
import net.http
import net.urllib
import time

pub struct Peer {
pub:
	ip   string
	port int
}

// parse_compact_peers decodes 6-byte IP/port pairs from a tracker or PEX list.
pub fn parse_compact_peers(raw []u8) ![]Peer {
	if raw.len % 6 != 0 {
		return error('torrent: malformed compact peer list')
	}
	mut out := []Peer{}
	for i := 0; i < raw.len; i += 6 {
		out << Peer{
			ip:   '${u8(raw[i])}.${u8(raw[i + 1])}.${u8(raw[i + 2])}.${u8(raw[i + 3])}'
			port: (int(u8(raw[i + 4])) << 8) | int(u8(raw[i + 5]))
		}
	}
	return out
}

fn be64(data []u8) i64 {
	mut value := u64(0)
	for b in data {
		value = (value << 8) | u64(b)
	}
	return i64(value)
}

fn put_be64(mut out []u8, value i64) {
	for shift in [i64(56), 48, 40, 32, 24, 16, 8, 0] {
		out << u8(value >> shift)
	}
}

// parse_udp_connect decodes the connect reply: action, transaction id and the
// connection id the announce step must quote back.
pub fn parse_udp_connect(raw []u8, tid int) !i64 {
	if raw.len < 16 {
		return error('torrent: short UDP connect reply')
	}
	if be32(raw[0..4]) != 0 || be32(raw[4..8]) != tid {
		return error('torrent: bad UDP connect reply')
	}
	return be64(raw[8..16])
}

// parse_udp_announce decodes action, transaction id, interval, leechers and
// seeders before the compact peer list.
pub fn parse_udp_announce(raw []u8, tid int) ![]Peer {
	if raw.len < 20 {
		return error('torrent: short UDP announce reply')
	}
	if be32(raw[0..4]) != 1 || be32(raw[4..8]) != tid {
		return error('torrent: bad UDP announce reply')
	}
	return parse_compact_peers(raw[20..])
}

fn udp_hostport(url string) string {
	rest := url[6..]
	slash := rest.index('/') or { rest.len }
	return rest[..slash]
}

// announce_udp performs the two-step UDP tracker protocol (BEP 15). It is
// reached only from the client, never from a test.
pub fn announce_udp(url string, info_hash []u8, peer_id string, port int, left i64) ![]Peer {
	if !url.starts_with('udp://') {
		return error('torrent: not a UDP tracker')
	}
	socket := net.dial_udp(udp_hostport(url)) or { return error('torrent: UDP dial: ${err.msg()}') }
	defer {
		socket.close() or {}
	}
	socket.set_read_timeout(4 * time.second)
	tid := int(time.sys_mono_now() & 0x7fffffff)
	mut connect := []u8{}
	put_be64(mut connect, i64(0x41727101980))
	put_be32(mut connect, 0)
	put_be32(mut connect, tid)
	socket.write(connect) or { return error('torrent: UDP connect write: ${err.msg()}') }
	mut reply := []u8{len: 2048}
	mut n, _ := socket.read(mut reply) or { return error('torrent: UDP connect read: ${err.msg()}') }
	connection_id := parse_udp_connect(reply[..n], tid) or { return err }
	mut request := []u8{}
	put_be64(mut request, connection_id)
	put_be32(mut request, 1)
	put_be32(mut request, tid)
	request << info_hash
	mut id := []u8{len: 20}
	for i, c in peer_id.bytes() {
		if i >= id.len {
			break
		}
		id[i] = c
	}
	request << id
	put_be64(mut request, 0)
	put_be64(mut request, left)
	put_be64(mut request, 0)
	put_be32(mut request, 0)
	put_be32(mut request, 0)
	put_be32(mut request, 0)
	put_be32(mut request, -1)
	put_be32(mut request, i32(port))
	socket.write(request) or { return error('torrent: UDP announce write: ${err.msg()}') }
	n, _ = socket.read(mut reply) or { return error('torrent: UDP announce read: ${err.msg()}') }
	return parse_udp_announce(reply[..n], tid)
}

// discover tries every configured tracker, HTTP or UDP, and returns the first
// non-empty peer list. One dead tracker must not fail a swarm that another
// tracker can serve.
pub fn discover(trackers []string, info_hash []u8, peer_id string, port int, left i64) ![]Peer {
	mut last := ''
	for url in trackers {
		if url == '' {
			continue
		}
		peers := if url.starts_with('udp://') {
			announce_udp(url, info_hash, peer_id, port, left)
		} else {
			announce(url, info_hash, peer_id, port, left)
		} or {
			last = err.msg()
			continue
		}
		if peers.len > 0 {
			return peers
		}
	}
	if last != '' {
		return error('torrent: all trackers failed: ${last}')
	}
	return error('torrent: no trackers configured')
}

// announce asks an HTTP tracker for peers. Only compact and dictionary-style
// peer lists are understood; a malformed response is an error.
pub fn announce(announce_url string, info_hash []u8, peer_id string, port int, left i64) ![]Peer {
	if announce_url == '' {
		return error('torrent: magnet has no tracker')
	}
	sep := if announce_url.contains('?') { '&' } else { '?' }
	url := announce_url + sep +
		'info_hash=${urllib.query_escape(info_hash.bytestr())}' +
		'&peer_id=${urllib.query_escape(peer_id)}' +
		'&port=${port}&uploaded=0&downloaded=0&left=${left}' +
		'&compact=1&event=started'
	response := http.fetch(method: .get, url: url, validate: true)!
	if response.status_code != 200 {
		return error('torrent: tracker returned HTTP ${response.status_code}')
	}
	value := decode(response.body.bytes()) or {
		return error('torrent: bad tracker response: ${err.msg()}')
	}
	root := match value {
		map[string]BValue {
			value
		}
		else {
			return error('torrent: tracker response is not a dictionary')
		}
	}
	peers_value := get(root, 'peers') or { return error('torrent: tracker sent no peers') }
	mut out := []Peer{}
	match peers_value {
		string {
			out << parse_compact_peers(peers_value.bytes()) or { return err }
		}
		[]BValue {
			for item in peers_value {
				if item is map[string]BValue {
					out << Peer{
						ip:   string_field(item, 'ip')
						port: int(int_field(item, 'port'))
					}
				}
			}
		}
		else {
			return error('torrent: unsupported peer list format')
		}
	}
	return out
}
