// selector.v - pure ordering rules for pieces and mirrors.
//
// A selector never fetches anything. It takes an ordered list and returns an
// order or a choice, so both the preview path and the mirror feedback path can
// be tested without a server. The network layer only applies the answer.
module plan

import strings

// stream_order returns piece indices in the order the named selector wants.
// `default` and `inorder` are sequential, `random` is a seeded shuffle (so a
// test can reproduce it) and `geom` visits the start, then the middle, then
// quarters: enough to preview a video while the rest downloads.
pub fn stream_order(count int, selector string, seed i64) []int {
	mut out := []int{}
	if count <= 0 {
		return out
	}
	mut seen := []bool{len: count}
	match selector {
		'random' {
			mut x := (u64(seed) + 0x9e3779b97f4a7c15) | 1
			for _ in 0 .. count {
				// xorshift64: a small change of seed changes the whole order,
				// unlike an LCG whose low bits repeat with a short period.
				x ^= x << 13
				x ^= x >> 7
				x ^= x << 17
				add_once(mut out, mut seen, int(x % u64(count)))
			}
		}
		'geom' {
			add_once(mut out, mut seen, 0)
			mut level := 1
			for level <= count * 2 && out.len < count {
				mut j := 1
				for j < level * 2 && out.len < count {
					add_once(mut out, mut seen, count * j / (level * 2))
					j += 2
				}
				level *= 2
			}
		}
		else {
			for i in 0 .. count {
				add_once(mut out, mut seen, i)
			}
			return out
		}
	}
	// A shuffle can revisit an index; fill the gaps so every piece appears once.
	for i in 0 .. count {
		add_once(mut out, mut seen, i)
	}
	return out
}

fn add_once(mut out []int, mut seen []bool, i int) {
	if i >= 0 && i < seen.len && !seen[i] {
		seen[i] = true
		out << i
	}
}

// ServerStat is one mirror's observed behaviour, persisted between runs.
pub struct ServerStat {
pub mut:
	uri       string
	successes int
	failures  int
	bytes     i64
	rtt_ns    i64
}

// encode_server_stats writes one tab-separated row per mirror. A stable order
// makes the file byte-comparable in a test.
pub fn encode_server_stats(stats []ServerStat) string {
	mut b := strings.new_builder(256)
	mut rows := stats.clone()
	// Insertion sort keeps the output stable without relying on a comparator
	// API that changed across V versions.
	mut i := 1
	for i < rows.len {
		mut j := i
		for j > 0 && rows[j].uri < rows[j - 1].uri {
			tmp := rows[j]
			rows[j] = rows[j - 1]
			rows[j - 1] = tmp
			j--
		}
		i++
	}
	for s in rows {
		if s.uri == '' {
			continue
		}
		b.write_string('${s.uri}\t${s.successes}\t${s.failures}\t${s.bytes}\t${s.rtt_ns}\n')
	}
	return b.str()
}

// decode_server_stats skips malformed lines and caps the table, so a hostile
// stats file cannot exhaust memory.
pub fn decode_server_stats(raw string) []ServerStat {
	mut out := []ServerStat{}
	for line in raw.split_into_lines() {
		if line == '' || out.len >= 10000 {
			continue
		}
		cols := line.split('\t')
		if cols.len != 5 || cols[0] == '' || !is_int(cols[1]) || !is_int(cols[2]) || !is_int(cols[3]) || !is_int(cols[4]) {
			continue
		}
		out << ServerStat{
			uri:       cols[0]
			successes: cols[1].int()
			failures:  cols[2].int()
			bytes:     cols[3].i64()
			rtt_ns:    cols[4].i64()
		}
	}
	return out
}

fn is_int(s string) bool {
	if s == '' {
		return false
	}
	for c in s {
		if c < `0` || c > `9` {
			return false
		}
	}
	return true
}

// choose_uri picks the next untried mirror. `inorder` follows the list;
// `feedback` prefers a mirror with a good success record and more bytes;
// `adaptive` prefers the lowest observed round trip. An empty result means all
// mirrors have been used and the caller may reset `used` when reuse-uri is on.
pub fn choose_uri(uris []string, stats map[string]ServerStat, selector string, used map[string]bool) string {
	mut best := ''
	mut best_score := f64(0)
	mut best_rtt := i64(0)
	for u in uris {
		if u == '' || u in used {
			continue
		}
		if best == '' {
			best = u
			best_score = score(stats[u], selector)
			best_rtt = latency(stats[u])
			continue
		}
		if selector == 'adaptive' {
			rtt := latency(stats[u])
			if rtt < best_rtt || (rtt == best_rtt && score(stats[u], selector) > best_score) {
				best = u
				best_score = score(stats[u], selector)
				best_rtt = rtt
			}
		} else if selector == 'feedback' && score(stats[u], selector) > best_score {
			best = u
			best_score = score(stats[u], selector)
		}
	}
	return best
}

fn score(s ServerStat, selector string) f64 {
	if selector != 'feedback' && selector != 'adaptive' {
		return 0
	}
	total := s.successes + s.failures
	if total == 0 {
		return 0.5
	}
	rate := f64(s.successes) / f64(total)
	// A small byte term breaks ties between equally reliable mirrors without
	// letting a large download dominate the success rate.
	return rate + f64(s.bytes) / 1_000_000_000_000.0
}

fn latency(s ServerStat) i64 {
	if s.rtt_ns <= 0 {
		return 1_000_000_000_000
	}
	return s.rtt_ns
}
