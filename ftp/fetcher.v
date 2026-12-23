// ftp.v - a transfer.Fetcher backed by V's net.ftp client.
//
// net.ftp exposes whole-file GET only, so an FTP URL is fetched once into a
// shared cache by head() and written from there by fetch(). Ranges are reported
// as unsupported: the manager collapses to one connection.
module ftp

import fluxdl.plan
import fluxdl.transfer
import net.ftp as netftp
import os
import time

pub struct Target {
pub:
	addr string
	user string
	pass string
	path string
}

// parse_target reads ftp://[user:pass@]host[:port]/path into a target.
pub fn parse_target(raw string) !Target {
	if !raw.starts_with('ftp://') {
		return error('ftp: not an ftp:// URL: ${raw}')
	}
	mut rest := raw[6..]
	mut user := 'anonymous'
	mut pass := 'anonymous@'
	at := rest.index('@') or { -1 }
	if at >= 0 {
		creds := rest[..at]
		rest = rest[at + 1..]
		colon := creds.index(':') or { -1 }
		if colon >= 0 {
			user = creds[..colon]
			pass = creds[colon + 1..]
		} else {
			user = creds
		}
	}
	slash := rest.index('/') or { -1 }
	mut addr := if slash >= 0 { rest[..slash] } else { rest }
	path := if slash >= 0 { rest[slash..] } else { '/' }
	if !addr.contains(':') {
		addr += ':21'
	}
	return Target{
		addr: addr
		user: user
		pass: pass
		path: path
	}
}

// Fetcher is an FTP transport whose whole-file body lives on disk between
// head() and fetch().
pub struct Fetcher {
	cache &transfer.BodyCache
}

// new_fetcher creates a Fetcher with an empty per-URL body cache.
pub fn new_fetcher() &Fetcher {
	return &Fetcher{ cache: transfer.new_body_cache() }
}

// head downloads the file once and caches it on disk for fetch().
pub fn (f Fetcher) head(url string) !transfer.Meta {
	target := parse_target(url) or {
		return error('ftp: ${err.msg()}')
	}
	mut client := netftp.new()
	defer {
		client.close() or {}
	}
	client.connect(target.addr) or {
		return error('ftp: connect failed: ${err.msg()}')
	}
	client.login(target.user, target.pass) or {
		return error('ftp: login failed: ${err.msg()}')
	}
	data := client.get(target.path) or {
		return error('ftp: get failed: ${err.msg()}')
	}
	cache_path := os.join_path(os.temp_dir(), 'fluxdl-ftp-${os.getpid()}-${i64(time.sys_mono_now())}.bin')
	os.write_file_array(cache_path, data) or {
		return error('ftp: cannot cache body: ${err.msg()}')
	}
	f.cache.put(url, cache_path, data.len)
	return transfer.Meta{
		length: data.len
		ranges: false
	}
}

// fetch streams the cached body at the segment offset and drops the cache
// once the whole file has been copied.
pub fn (f Fetcher) fetch(url string, seg plan.Segment, path string) !i64 {
	cached := f.cache.get(url) or {
		return error('ftp: no cached body for ${url}')
	}
	n := transfer.copy_segment(cached.path, seg, path)!
	if seg.first == 0 && seg.len() == cached.length {
		mut cache := f.cache
		cache.drop(url)
	}
	return n
}
