// dht.v - a small KRPC client (BEP 5) used only as a peer-discovery fallback
// when a tracker is absent or returns no peers. No routing table is kept: a
// bounded iterative lookup is enough to seed the swarm for one download.
module torrent

import crypto.rand
import net
import os
import time

const dht_bootstrap = ['router.bittorrent.com:6881', 'dht.transmissionbt.com:6881']
const max_dht_peers = 2048
const max_dht_queue = 4096

fn bstr(data []u8) string {
	return '${data.len}:${data.bytestr()}'
}

fn dht_query(addr string, payload string) !BValue {
	socket := net.dial_udp(addr) or {
		return error('dht: dial ${addr}: ${err.msg()}')
	}
	defer {
		socket.close() or {}
	}
	socket.set_read_timeout(2 * time.second)
	socket.write_string(payload) or {
		return error('dht: write ${addr}: ${err.msg()}')
	}
	mut buf := []u8{len: 8192}
	n, _ := socket.read(mut buf) or {
		return error('dht: read ${addr}: ${err.msg()}')
	}
	return decode(buf[..n]) or { return error('dht: bad reply from ${addr}: ${err.msg()}') }
}

pub struct Dht {
mut:
	id  []u8
	tid int
	// nodes is the saved routing table: a small bounded list of host:port
	// entries that survives a daemon restart and replaces the public boot-
	// strap nodes when present.
	nodes []string
}

// encode_nodes writes one host:port per line. Pure so a hostile saved table
// can be rejected in a test before any socket is opened.
pub fn encode_nodes(nodes []string) string {
	mut out := ''
	for node in nodes {
		if node == '' || node.len > 256 {
			continue
		}
		out += node + '\n'
	}
	return out
}

// decode_nodes accepts only syntactically valid host:port lines and caps the
// table, so a corrupt dht.dat costs rows rather than the lookup.
pub fn decode_nodes(raw string) []string {
	mut out := []string{}
	for line in raw.split_into_lines() {
		if out.len >= 512 {
			break
		}
		node := line.trim_space()
		at := node.last_index(':') or { continue }
		if at <= 0 || at >= node.len - 1 || !is_all_digits(node[at + 1..]) {
			continue
		}
		out << node
	}
	return out
}

fn is_all_digits(s string) bool {
	for c in s {
		if c < `0` || c > `9` {
			return false
		}
	}
	return s.len > 0
}

pub fn (mut d Dht) remember(addr string) {
	if addr == '' || addr in d.nodes {
		return
	}
	if d.nodes.len >= 512 {
		d.nodes = d.nodes[1..]
	}
	d.nodes << addr
}

pub fn (mut d Dht) set_entry_points(addrs []string) {
	for addr in addrs {
		d.remember(addr)
	}
}

pub fn (mut d Dht) save(path string) ! {
	tmp := path + '.tmp'
	os.write_file(tmp, encode_nodes(d.nodes)) or {
		return error('dht: cannot write ${tmp}: ${err.msg()}')
	}
	os.mv(tmp, path) or { return error('dht: cannot rename saved nodes: ${err.msg()}') }
}

pub fn (mut d Dht) load(path string) ! {
	if !os.exists(path) {
		return
	}
	raw := os.read_file(path) or { return error('dht: cannot read ${path}: ${err.msg()}') }
	d.nodes = decode_nodes(raw)
}

pub fn new_dht() &Dht {
	// Random node ID: a predictable one lets other nodes spoof our identity.
	id := rand.bytes(20) or {
		mut fallback := []u8{len: 20}
		seed_value := i64(time.sys_mono_now())
		for i := 0; i < 20; i++ {
			fallback[i] = u8((seed_value + i64(i) * 7919) % 256)
		}
		fallback
	}
	return &Dht{ id: id, tid: 1 }
}

struct DhtReply {
	addr  string
	tid   string
	value ?BValue
}

fn query_async(addr string, payload string, tid string, ch chan DhtReply) {
	value := dht_query(addr, payload) or {
		ch <- DhtReply{ addr: addr, tid: tid }
		return
	}
	ch <- DhtReply{ addr: addr, tid: tid, value: value }
}

fn collect_reply(reply BValue, tid string, mut peers []Peer, mut queue []string, mut seen map[string]bool) {
	root := match reply {
		map[string]BValue {
			reply
		}
		else {
			return
		}
	}
	// A reply from another transaction is not an answer to this query.
	if string_field(root, 't') != tid {
		return
	}
	response := get(root, 'r') or { return }
	if response is map[string]BValue {
		if values := get(response, 'values') {
			if values is []BValue {
				for value in values {
					if value is string {
						found := parse_compact_peers(value.bytes()) or { [] }
						for peer in found {
							if peers.len >= max_dht_peers {
								break
							}
							peers << peer
						}
					}
				}
			}
		}
		if nodes := get(response, 'nodes') {
			if nodes is string {
				raw := nodes
				for i := 0; i + 26 <= raw.len; i += 26 {
					ip := '${u8(raw[i + 20])}.${u8(raw[i + 21])}.${u8(raw[i + 22])}.${u8(raw[i + 23])}'
					port := (int(u8(raw[i + 24])) << 8) | int(u8(raw[i + 25]))
					next := '${ip}:${port}'
					if !seen[next] && queue.len < max_dht_queue {
						seen[next] = true
						queue << next
					}
				}
			}
		}
	}
}

// find_peers walks bootstrap nodes for peers advertising info_hash. Up to eight
// KRPC queries run at once; a slow node no longer serialises the whole lookup.
pub fn (mut d Dht) find_peers(info_hash []u8) ![]Peer {
	mut queue := if d.nodes.len > 0 { d.nodes.clone() } else { dht_bootstrap.clone() }
	mut seen := map[string]bool{}
	mut peers := []Peer{}
	for round := 0; round < 4 && queue.len > 0; round++ {
		mut batch := []string{}
		for batch.len < 8 && queue.len > 0 {
			addr := queue.pop()
			if !seen[addr] {
				seen[addr] = true
				batch << addr
			}
		}
		if batch.len == 0 {
			break
		}
		ch := chan DhtReply{cap: batch.len}
		for addr in batch {
			d.tid++
			tid := '${d.tid % 256}'
			payload := 'd1:t2:${tid}1:y1:q1:q9:get_peers1:ad2:id' + bstr(d.id) +
				'9:info_hash' + bstr(info_hash) + 'ee'
			go query_async(addr, payload, tid, ch)
		}
		for _ in batch {
			reply := <-ch
			if value := reply.value {
				collect_reply(value, reply.tid, mut peers, mut queue, mut seen)
			}
		}
	}
	for addr in queue {
		d.remember(addr)
	}
	return peers
}
