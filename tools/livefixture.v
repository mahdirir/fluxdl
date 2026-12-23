// livefixture.v - a self-contained loopback fixture server for the env-gated
// live tests in transfer/ and media/.
//
// Everything served here is generated in memory from fixed seeds: no disk
// reads, no writes, no external services, no randomness that changes between
// runs. The only socket is an HTTP server bound by the caller to loopback, and
// main() refuses any address that is not 127.0.0.1, localhost or [::1].
//
// `v test tools` exercises the pure builders and routers only; it never opens
// a socket. The live tests opt in through FLUXDL_LIVE_URL / FLUXDL_LIVE_MANIFEST.
module main

import net.http
import os
import strings

const version = '0.1.0'
const default_addr = '127.0.0.1:19192'
const file_size = 256 * 1024
const seg0_size = 4096
const seg1_size = 3584
const init_size = 1024
const m4s_size = 2048
const fixed_last_modified = 'Mon, 01 Jan 2024 00:00:00 GMT'

struct ByteRange {
	first int
	last  int
}

struct Fixture {
	file  string
	files map[string]string
}

// binary_payload is a deterministic xorshift32 stream. A varying body matters:
// a constant fill would let a broken Range implementation look like a pass.
fn binary_payload(size int) string {
	mut b := strings.new_builder(size)
	mut state := u32(0x1234_5678)
	for _ in 0 .. size {
		state ^= state << 13
		state ^= state >> 17
		state ^= state << 5
		b.write_u8(u8(state & u32(0xff)))
	}
	return b.str()
}

// ts_payload looks like MPEG-TS: a 0x47 sync byte every 188 bytes, with
// deterministic filler in between. It is a fixture, not a decodable stream.
fn ts_payload(seed int, size int) string {
	mut b := strings.new_builder(size)
	for i := 0; i < size; i++ {
		if i % 188 == 0 {
			b.write_u8(0x47)
		} else {
			b.write_u8(u8((i + seed * 13) & 0xff))
		}
	}
	return b.str()
}

// mp4_payload carries a small well-formed ftyp box followed by deterministic
// bytes, so an ISO-BMFF-aware caller sees a plausible init/media segment.
fn mp4_payload(size int, tag u8) string {
	mut b := strings.new_builder(size)
	b.write_u8(0)
	b.write_u8(0)
	b.write_u8(0)
	b.write_u8(24)
	b.write_string('ftypisom')
	b.write_u8(0)
	b.write_u8(0)
	b.write_u8(0)
	b.write_u8(2)
	b.write_string('isomiso2')
	for i := b.len; i < size; i++ {
		b.write_u8(u8((i * 29 + int(tag) * 7) & 0xff))
	}
	return b.str()
}

fn master_playlist() string {
	return '#EXTM3U\n#EXT-X-VERSION:3\n' +
		'#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360\n' +
		'media.m3u8\n'
}

fn media_playlist() string {
	return '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:5\n' +
		'#EXT-X-MEDIA-SEQUENCE:0\n' +
		'#EXTINF:4.000,\nseg0.ts\n' +
		'#EXTINF:4.000,\nseg1.ts\n' +
		'#EXT-X-ENDLIST\n'
}

// dash_mpd declares two four-second segments. The xmlns is inert for V's
// encoding.xml reader but keeps the document valid for real DASH clients.
fn dash_mpd() string {
	return '<?xml version="1.0" encoding="UTF-8"?>\n' +
		'<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" mediaPresentationDuration="PT8S"' +
		' minBufferTime="PT2S" type="static">\n' +
		'  <Period>\n' +
		'    <AdaptationSet contentType="video" mimeType="video/mp4" segmentAlignment="true">\n' +
		'      <Representation id="v" bandwidth="600000" width="640" height="360">\n' +
		'        <SegmentTemplate timescale="1" initialization="init.mp4"' +
		' media="$Number$.m4s" duration="4" startNumber="1" />\n' +
		'      </Representation>\n' +
		'    </AdaptationSet>\n' +
		'  </Period>\n' +
		'</MPD>\n'
}

fn new_fixture() &Fixture {
	return &Fixture{
		file:  binary_payload(file_size)
		files: {
			'/master.m3u8': master_playlist()
			'/media.m3u8':  media_playlist()
			'/seg0.ts':     ts_payload(0, seg0_size)
			'/seg1.ts':     ts_payload(64, seg1_size)
			'/stream.mpd':  dash_mpd()
			'/init.mp4':    mp4_payload(init_size, 1)
			'/1.m4s':       mp4_payload(m4s_size, 2)
			'/2.m4s':       mp4_payload(m4s_size, 3)
		}
	}
}

fn all_digits(s string) bool {
	if s.len == 0 {
		return false
	}
	for i := 0; i < s.len; i++ {
		c := s[i]
		if c < `0` || c > `9` {
			return false
		}
	}
	return true
}

// parse_range supports the single-range forms a downloader actually sends:
// first-last, first-, -suffix, and the first part of a multi-range request.
fn parse_range(raw string, total int) !ByteRange {
	v := raw.trim_space()
	if !v.starts_with('bytes=') {
		return error('livefixture: unsupported Range unit')
	}
	mut spec := v[6..].trim_space()
	comma := spec.index(',') or { spec.len }
	spec = spec[..comma].trim_space()
	dash := spec.index('-') or { return error('livefixture: malformed Range') }
	left := spec[..dash].trim_space()
	right := spec[dash + 1..].trim_space()
	if left == '' {
		if !all_digits(right) {
			return error('livefixture: malformed suffix Range')
		}
		n := right.int()
		if n <= 0 {
			return error('livefixture: empty suffix Range')
		}
		first := if n >= total { 0 } else { total - n }
		return ByteRange{ first: first, last: total - 1 }
	}
	if !all_digits(left) {
		return error('livefixture: malformed Range start')
	}
	first := left.int()
	if first >= total {
		return error('livefixture: Range start beyond the end of the body')
	}
	mut last := total - 1
	if right != '' {
		if !all_digits(right) {
			return error('livefixture: malformed Range end')
		}
		last = right.int()
		if last < first {
			return error('livefixture: Range end before Range start')
		}
		if last >= total {
			last = total - 1
		}
	}
	return ByteRange{ first: first, last: last }
}

fn content_type_for(path string) string {
	if path.ends_with('.m3u8') {
		return 'application/vnd.apple.mpegurl'
	}
	if path.ends_with('.mpd') {
		return 'application/dash+xml'
	}
	if path.ends_with('.ts') {
		return 'video/mp2t'
	}
	if path.ends_with('.mp4') || path.ends_with('.m4s') {
		return 'video/mp4'
	}
	return 'application/octet-stream'
}

fn text_response(body string, ct string, head bool) http.Response {
	mut r := http.Response{}
	r.status_code = 200
	r.header.set(.content_type, ct)
	r.header.set(.cache_control, 'no-store')
	r.body = body
	// Set explicitly: a HEAD answer has no body, but must still declare the
	// length a GET would have returned.
	r.header.set(.content_length, '${body.len}')
	if head {
		r.body = ''
	}
	return r
}

fn serve_range(body string, req http.Request, ct string) http.Response {
	total := body.len
	mut r := http.Response{}
	r.status_code = 200
	r.header.set(.content_type, ct)
	r.header.set(.accept_ranges, 'bytes')
	r.header.set(.last_modified, fixed_last_modified)
	r.header.set(.cache_control, 'no-store')
	range := req.header.get(.range) or { '' }
	if range != '' {
		br := parse_range(range, total) or {
			r.status_code = 416
			r.header.set(.content_range, 'bytes */${total}')
			r.header.set(.content_length, '0')
			r.body = ''
			return r
		}
		r.status_code = 206
		r.header.set(.content_range, 'bytes ${br.first}-${br.last}/${total}')
		r.body = body[br.first..br.last + 1]
	} else {
		r.body = body
	}
	r.header.set(.content_length, '${r.body.len}')
	if req.method == .head {
		r.body = ''
	}
	return r
}

fn (mut f Fixture) handle(req http.Request) http.Response {
	mut path := req.url
	q := path.index('?') or { path.len }
	path = path[..q]

	if req.method != .get && req.method != .head {
		mut r := http.Response{}
		r.status_code = 405
		r.header.set(.allow, 'GET, HEAD')
		r.header.set(.content_type, 'text/plain')
		r.header.set(.content_length, '17')
		r.body = 'method not allowed'
		return r
	}
	if path == '/health' {
		return text_response('{"status":"ok"}', 'application/json', req.method == .head)
	}
	if path == '/robots.txt' {
		// The HTTP fetcher probes robots.txt once per origin; a clean 200 keeps
		// that probe from showing up as a 404 in the live test output.
		return text_response('User-agent: *\nAllow: /\n', 'text/plain', req.method == .head)
	}
	if path == '/file.bin' {
		return serve_range(f.file, req, 'application/octet-stream')
	}
	if path in f.files {
		return serve_range(f.files[path], req, content_type_for(path))
	}
	mut r := http.Response{}
	r.status_code = 404
	r.header.set(.content_type, 'text/plain')
	r.header.set(.content_length, '9')
	r.body = 'not found'
	return r
}

fn is_loopback_ip(host string) bool {
	h := host.trim_space().to_lower()
	if h == 'localhost' || h == '::1' || h == '0:0:0:0:0:0:0:1' {
		return true
	}
	if !h.starts_with('127.') {
		return false
	}
	parts := h.split('.')
	if parts.len != 4 {
		return false
	}
	for p in parts {
		if !all_digits(p) {
			return false
		}
	}
	return true
}

// parse_loopback_addr accepts only an explicit loopback host with a numeric
// port. Unbracketed IPv6 with a port is rejected; use [::1]:PORT instead.
fn parse_loopback_addr(addr string) ?string {
	s := addr.trim_space()
	if s == '' {
		return none
	}
	if s.starts_with('[') {
		close := s.index(']') or { return none }
		if !is_loopback_ip(s[1..close]) {
			return none
		}
		if close + 1 >= s.len || s[close + 1] != `:` {
			return none
		}
		if !all_digits(s[close + 2..]) {
			return none
		}
		return s
	}
	colon := s.index(':') or { return none }
	host := s[..colon]
	port := s[colon + 1..]
	if port.contains(':') || !is_loopback_ip(host) || !all_digits(port) {
		return none
	}
	return s
}

fn usage() {
	print('livefixture ${version} - in-memory loopback HTTP fixture for fluxdl live tests

Usage:
  livefixture [--addr 127.0.0.1:19192]
  livefixture --version
  livefixture --help

Flags:
  --addr HOST:PORT  Bind address; loopback only: 127.0.0.1:PORT,
                    localhost:PORT or [::1]:PORT. Default ${default_addr}.
  --version         Print the version and exit without opening a socket.
  --help            Print this message and exit.

Routes (all payloads generated in memory; nothing is read or written):
  GET/HEAD /file.bin     deterministic ${file_size}-byte blob, Range + HEAD
  GET      /robots.txt   Allow: / (avoids a 404 on the fetcher probe)
  GET      /health       {"status":"ok"}
  GET      /master.m3u8  HLS master -> media.m3u8
  GET      /media.m3u8   HLS media playlist -> seg0.ts, seg1.ts
  GET      /seg0.ts      deterministic MPEG-TS-like segment
  GET      /seg1.ts      deterministic MPEG-TS-like segment
  GET      /stream.mpd   DASH MPD -> init.mp4, 1.m4s, 2.m4s
  GET      /init.mp4     deterministic ISO-BMFF-like init segment
  GET      /1.m4s        deterministic numbered media segment
  GET      /2.m4s        deterministic numbered media segment

Example:
  v run tools/livefixture.v --addr 127.0.0.1:19192
')
}

fn main() {
	mut addr := default_addr
	args := os.args[1..]
	mut i := 0
	for i < args.len {
		a := args[i]
		if a == '--version' || a == '-V' {
			println(version)
			return
		}
		if a == '--help' || a == '-h' {
			usage()
			return
		}
		if a == '--addr' {
			i++
			if i >= args.len {
				eprintln('livefixture: --addr needs a value')
				usage()
				exit(1)
			}
			addr = args[i]
		} else if a.starts_with('--addr=') {
			addr = a[7..]
		} else {
			eprintln('livefixture: unknown option ${a}')
			usage()
			exit(1)
		}
		i++
	}
	bound := parse_loopback_addr(addr) or {
		eprintln('livefixture: refusing non-loopback or malformed address: ${addr}')
		eprintln('livefixture: use 127.0.0.1:PORT, localhost:PORT or [::1]:PORT')
		exit(1)
	}
	mut fixture := new_fixture()
	mut server := http.Server{
		addr:                 bound
		handler:              fixture
		show_startup_message: false
	}
	println('livefixture ${version} listening on http://${bound}/')
	server.listen_and_serve()
}
