// http_fetcher.v - the HTTP transport behind transfer.Fetcher.
//
// It uses V's net.http for TLS, redirects and chunked encoding (ADR-0002). The
// one thing it adds is a progress callback that writes each chunk into the
// shared output file at the segment's offset: net.http writes from zero, and a
// multi-connection download needs N independent cursors into one file.
module transfer

import fluxdl.config
import fluxdl.plan
import fluxdl.util
import encoding.base64
import net.http
import net.urllib
import os
import sync
import time

struct RobotsRules {
	allow    string
	disallow string
}

pub struct HttpState {
mut:
	mu      sync.Mutex
	cookies map[string]string
	// One entry per host, not per path: robots.txt does not change between URLs.
	robots map[string]RobotsRules
	conf   FetcherConf
}

// FetcherConf is the HTTP fidelity knob set: headers, auth, proxy, limits.
// The manager snapshots per-download/global options into it before each
// download; head/fetch read a copy under the mutex so concurrent downloads
// with different options do not race. Tests set it directly.
pub struct FetcherConf {
pub mut:
	user_agent  string = 'fluxdl'
	referer     string
	headers     []string
	http_user   string
	http_passwd string
	proxy       string
	no_proxy    string
	timeout_sec int
	speed_limit i64
	// disk_cache buffers small response chunks before writing them. It is a
	// byte count; 0 writes each chunk straight to the file.
	disk_cache int
	// Mutual TLS and a caller-supplied trust store. Paths are passed straight
	// to net.http's FetchConfig; empty means the platform trust store and no
	// client certificate.
	certificate    string
	private_key    string
	ca_certificate string
	// netrc is parsed once at startup by the caller, so no request reads a
	// credential file. An explicit http-user always wins over netrc.
	netrc map[string]config.Auth
	// live_progress receives every body chunk as it is written. One fetcher
	// is shared by concurrent downloads, so per-download progress needs one
	// fetcher per download.
	live_progress &LiveProgress = unsafe { nil }
}

// set_conf replaces the fetcher's fidelity knobs.
pub fn (mut f HttpFetcher) set_conf(c FetcherConf) {
	f.state.mu.lock()
	defer {
		f.state.mu.unlock()
	}
	f.state.conf = c
}

fn (f HttpFetcher) conf_snapshot() FetcherConf {
	f.state.mu.lock()
	defer {
		f.state.mu.unlock()
	}
	return f.state.conf
}

// proxy_for returns the configured proxy URL for host, or '' when the host
// is in no_proxy or no proxy is configured.
pub fn proxy_for(proxy string, no_proxy string, host string) string {
	if proxy.trim_space() == '' {
		return ''
	}
	for raw in no_proxy.split(',') {
		rule := raw.trim_space().to_lower()
		if rule == '' {
			continue
		}
		h := host.to_lower()
		if rule == '*' || h == rule {
			return ''
		}
		if rule.starts_with('.') && h.ends_with(rule) {
			return ''
		}
	}
	return proxy
}

// effective_user_agent falls back to the default when no knob is set.
pub fn (c FetcherConf) effective_user_agent() string {
	if c.user_agent.trim_space() == '' {
		return 'fluxdl'
	}
	return c.user_agent
}

// read_timeout_ns converts the knob to the nanoseconds net.http expects.
// Non-positive keeps the library default of 30s.
pub fn (c FetcherConf) read_timeout_ns() i64 {
	if c.timeout_sec <= 0 {
		return 30 * 1000 * 1000 * 1000
	}
	return i64(c.timeout_sec) * 1000 * 1000 * 1000
}

// proxy_url_for resolves which proxy (if any) applies to url.
pub fn (c FetcherConf) proxy_url_for(url string) string {
	host := host_of(url)
	if host == '' {
		return ''
	}
	return proxy_for(c.proxy, c.no_proxy, host)
}

fn host_of(url string) string {
	rest := url.index('://') or { return '' }
	after := url[rest + 3..]
	slash := after.index('/') or { return after.to_lower() }
	return after[..slash].to_lower()
}

// apply_conf_headers adds referer, basic auth and custom headers to h.
// Custom headers are `Name: value` lines; malformed ones are skipped rather
// than sent half-formed.
fn apply_conf_headers(mut h http.Header, conf FetcherConf, url string) {
	if conf.referer != '' {
		h.set(.referer, conf.referer)
	}
	mut user := conf.http_user
	mut passwd := conf.http_passwd
	if user == '' && conf.netrc.len > 0 {
		if auth := config.netrc_for(conf.netrc, host_of(url)) {
			user = auth.login
			passwd = auth.password
		}
	}
	if user != '' {
		h.set(.authorization, 'Basic ' + base64.encode_str('${user}:${passwd}'))
	}
	for raw in conf.headers {
		colon := raw.index(':') or { continue }
		name := raw[..colon].trim_space()
		value := raw[colon + 1..].trim_space()
		if name == '' || value == '' {
			continue
		}
		h.set_custom(name, value) or { continue }
	}
}

pub struct HttpFetcher {
mut:
	state &HttpState
}

// new_http_fetcher creates a fetcher with a cookie jar and robots cache.
pub fn new_http_fetcher() &HttpFetcher {
	return &HttpFetcher{
		state: &HttpState{
			cookies: map[string]string{}
			robots:  map[string]RobotsRules{}
		}
	}
}

fn (mut s HttpState) remember(key string, rules RobotsRules) {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	// A bounded cache: an origin stream must not grow this without limit.
	if s.robots.len >= 1024 {
		s.robots.clear()
	}
	s.robots[key] = rules
}

fn (s &HttpState) allowed(key string) ?RobotsRules {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if key in s.robots {
		return s.robots[key] or { return none }
	}
	return none
}

fn (mut s HttpState) store_cookie(header string) {
	first := header.split(';')[0]
	parts := first.split('=')
	if parts.len < 2 || parts[0].trim_space() == '' {
		return
	}
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	s.cookies[parts[0].trim_space()] = parts[1..].join('=').trim_space()
}

fn (f HttpFetcher) cookie_snapshot() map[string]string {
	f.state.mu.lock()
	defer {
		f.state.mu.unlock()
	}
	return f.state.cookies.clone()
}

// load_cookies merges a Mozilla cookie file into the jar. The jar is keyed by
// name only, so domain/path/expiry are parsed for round-tripping but are not
// enforced here; that limitation is documented rather than hidden.
pub fn (mut f HttpFetcher) load_cookies(path string) !int {
	raw := os.read_file(path) or { return error('transfer: cannot read cookie file ${path}') }
	mut loaded := 0
	f.state.mu.lock()
	for c in config.parse_mozilla_cookies(raw) {
		if c.name != '' {
			f.state.cookies[c.name] = c.value
			loaded++
		}
	}
	f.state.mu.unlock()
	return loaded
}

// save_cookies writes the jar in Mozilla format. Names are sorted so the same
// jar always produces the same file, which makes a round trip testable.
pub fn (f HttpFetcher) save_cookies(path string) !int {
	jar := f.cookie_snapshot()
	mut names := []string{}
	for name in jar.keys() {
		names << name
	}
	names.sort()
	mut cookies := []config.Cookie{}
	for name in names {
		cookies << config.Cookie{
			domain: '.fluxdl.local'
			path:   '/'
			name:   name
			value:  jar[name]
		}
	}
	tmp := path + '.tmp'
	os.write_file(tmp, config.encode_mozilla_cookies(cookies)) or {
		return error('transfer: cannot write cookie file ${tmp}: ${err.msg()}')
	}
	os.mv(tmp, path) or { return error('transfer: cannot rename cookie file: ${err.msg()}') }
	return cookies.len
}

fn origin_of(url string) !string {
	parsed := urllib.parse(url) or { return error('transfer: bad URL ${url}') }
	port_text := parsed.port()
	scheme := parsed.scheme
	default_port := if scheme == 'https' { '443' } else { '80' }
	p := if port_text == '' { default_port } else { port_text }
	return '${scheme}://${parsed.host}:${p}'
}

fn path_of(url string) string {
	rest := url[url.index('://') or { return '/' } + 3..]
	slash := rest.index('/') or { return '/' }
	return rest[slash..]
}

// robots_allowed caches parsed rules per host, so a second URL on the same
// origin never fetches /robots.txt again.
fn robots_allowed(state &HttpState, url string) !bool {
	origin := origin_of(url) or { return true }
	path := path_of(url)
	mut rules := RobotsRules{}
	if cached := state.allowed(origin) {
		rules = cached
	} else {
		rules = parse_robots(origin)
		state.remember(origin, rules)
	}
	if rules.disallow == '' {
		return true
	}
	if !path.starts_with(rules.disallow) {
		return true
	}
	// Longest matching prefix wins over a shorter Disallow.
	return rules.allow != '' && path.starts_with(rules.allow) && rules.allow.len > rules.disallow.len
}

fn parse_robots(origin string) RobotsRules {
	response := http.fetch(
		method:               .get
		url:                  origin + '/robots.txt'
		validate:             true
		stop_receiving_limit: 65536
	) or {
		return RobotsRules{}
	}
	if response.status_code != 200 {
		return RobotsRules{}
	}
	return parse_robots_text(response.body)
}

fn parse_robots_text(body string) RobotsRules {
	mut applies := false
	mut allow := ''
	mut disallow := ''
	for raw in body.split_into_lines() {
		line := raw.trim_space()
		if line.starts_with('#') || line == '' {
			continue
		}
		colon := line.index(':') or { continue }
		name := line[..colon].trim_space().to_lower()
		value := line[colon + 1..].trim_space().to_lower()
		if name == 'user-agent' {
			applies = value == '*' || value.contains('fluxdl')
			continue
		}
		if !applies {
			continue
		}
		if name == 'allow' && value.len > allow.len {
			allow = value
		}
		if name == 'disallow' && value != '' && value.len > disallow.len {
			disallow = value
		}
	}
	return RobotsRules{ allow: allow, disallow: disallow }
}

// head probes one byte to learn the length and whether Range is honoured.
//
// A 206 with Content-Range means the server supports ranges and tells us the
// total. A 200 means it ignored the header and sent the whole body; we still
// get Content-Length, and report ranges = false so the manager collapses to a
// single connection. The probe body is capped at 64 bytes.
pub fn (f HttpFetcher) head(url string) !Meta {
	allowed := robots_allowed(f.state, url) or { true }
	if !allowed {
		return error('transfer: robots.txt disallows ${url}')
	}
	conf := f.conf_snapshot()
	mut h := http.Header{}
	h.set(.range, 'bytes=0-0')
	apply_conf_headers(mut h, conf, url)
	purl := conf.proxy_url_for(url)
	mut proxy := unsafe { nil }
	if purl != '' {
		proxy = http.new_http_proxy(purl) or { unsafe { nil } }
	}
	// stop_receiving_limit matters when the server ignores Range: without it,
	// a one-byte probe would still pull the entire body over the wire before
	// discarding all but 64 bytes.
	res := http.fetch(
		method:               .get
		url:                  url
		header:               h
		validate:             true
		stop_copying_limit:   64
		cookies:              f.cookie_snapshot()
		stop_receiving_limit: 64
		user_agent:           conf.effective_user_agent()
		read_timeout:         conf.read_timeout_ns()
		proxy:                proxy
		cert:                 conf.certificate
		cert_key:             conf.private_key
		verify:               conf.ca_certificate
	)!
	if cookie := res.header.get_custom('set-cookie') {
		f.state.store_cookie(cookie)
	}
	if res.status_code == 206 {
		cr := res.header.get(.content_range) or {
			return error('transfer: a 206 without Content-Range from ${url}')
		}
		slash := last_slash(cr)
		if slash < 0 {
			return error('transfer: malformed Content-Range "${cr}"')
		}
		length := util.i64_or(cr[slash + 1..], 0)
		if length <= 0 {
			return error('transfer: bad length in Content-Range "${cr}"')
		}
		return Meta{
			length:        length
			ranges:        true
			last_modified: res.header.get(.last_modified) or { '' }
		}
	}
	length := util.i64_or(res.header.get(.content_length) or { '0' }, 0)
	return Meta{
		length:        length
		ranges:        false
		last_modified: res.header.get(.last_modified) or { '' }
	}
}

// fetch streams exactly one segment into path at its byte offset.
//
// net.http's own StreamingDownloader only forwards chunks for a 200 answer,
// which is the wrong filter here: a successful ranged answer is 206. Using
// FetchConfig.on_progress_body directly receives every body chunk with its
// status code, so we can accept 206 and still never write a redirect body.
pub fn (f HttpFetcher) fetch(url string, seg plan.Segment, path string) !i64 {
	allowed := robots_allowed(f.state, url) or { true }
	if !allowed {
		return error('transfer: robots.txt disallows ${url}')
	}
	conf := f.conf_snapshot()
	mut h := http.Header{}
	h.set(.range, seg.range_header())
	apply_conf_headers(mut h, conf, url)
	mut cell := &SegmentCell(unsafe { nil })
	if conf.live_progress != unsafe { nil } {
		mut lp := conf.live_progress
		if c := lp.cell_at(seg.first) {
			cell = c
		}
	}
	mut w := &ChunkWriter{
		file:          os.open_file(path, 'r+b')!
		speed_limit:   conf.speed_limit
		started_ns:    i64(time.sys_mono_now())
		cache_limit:   conf.disk_cache
		base:          seg.first
		live_progress: conf.live_progress
		seg_cell:      cell
	}
	w.file.seek(seg.first, .start)!
	defer {
		w.file.close()
	}
	purl := conf.proxy_url_for(url)
	mut proxy := unsafe { nil }
	if purl != '' {
		proxy = http.new_http_proxy(purl) or { unsafe { nil } }
	}
	res := http.fetch(
		method:             .get
		url:                url
		header:             h
		validate:           true
		user_ptr:           voidptr(w)
		cookies:            f.cookie_snapshot()
		on_progress_body:   write_chunk
		stop_copying_limit: 64
		user_agent:         conf.effective_user_agent()
		read_timeout:       conf.read_timeout_ns()
		proxy:              proxy
		cert:               conf.certificate
		cert_key:           conf.private_key
		verify:             conf.ca_certificate
	)!
	if cookie := res.header.get_custom('set-cookie') {
		f.state.store_cookie(cookie)
	}
	if res.status_code != 200 && res.status_code != 206 {
		return error('transfer: HTTP ${res.status_code} for ${seg.range_header()}')
	}
	// A cached writer has not written the tail yet; flush before checking the
	// byte count, or a short final write would look like a short response.
	w.flush_cache()!
	// A short segment is a corrupt download, not a success. The output file is
	// only shrunk when stale, not padded to the planned size, so this byte
	// count is the check that catches a truncated body.
	if w.written != seg.len() {
		return error('transfer: segment ${seg.index} wrote ${w.written} of ${seg.len()} bytes')
	}
	return w.written
}

fn last_slash(s string) int {
	for i := s.len - 1; i >= 0; i-- {
		if s[i] == `/` {
			return i
		}
	}
	return -1
}

// parse_http_date reads an IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`)
// into unix seconds. Only the GMT form is accepted: a Last-Modified with
// any other zone is a server bug, and guessing the zone would stamp the
// wrong time. Pure arithmetic, so it is tested without a socket.
pub fn parse_http_date(s string) !i64 {
	parts := s.trim_space().split(' ')
	if parts.len != 6 || !parts[0].ends_with(',') || parts[5] != 'GMT' {
		return error('transfer: bad HTTP date "${s}"')
	}
	if !util.all_digits(parts[1]) || !util.all_digits(parts[3]) {
		return error('transfer: bad HTTP date "${s}"')
	}
	day := parts[1].int()
	month := match parts[2] {
		'Jan' { 1 }
		'Feb' { 2 }
		'Mar' { 3 }
		'Apr' { 4 }
		'May' { 5 }
		'Jun' { 6 }
		'Jul' { 7 }
		'Aug' { 8 }
		'Sep' { 9 }
		'Oct' { 10 }
		'Nov' { 11 }
		'Dec' { 12 }
		else { return error('transfer: bad HTTP month "${parts[2]}"') }
	}
	year := parts[3].int()
	clock := parts[4].split(':')
	if clock.len != 3 || !util.all_digits(clock[0]) || !util.all_digits(clock[1])
		|| !util.all_digits(clock[2]) {
		return error('transfer: bad HTTP time "${parts[4]}"')
	}
	hour := clock[0].int()
	min := clock[1].int()
	sec := clock[2].int()
	if day < 1 || day > 31 || hour > 23 || min > 59 || sec > 60 {
		return error('transfer: out-of-range HTTP date "${s}"')
	}
	return days_to_unix(year, month, day) + i64(hour) * 3600 + i64(min) * 60 + i64(sec)
}

// days_to_unix is Howard Hinnant's days_from_civil shifted to the epoch.
fn days_to_unix(y int, m int, d int) i64 {
	mut year := i64(y)
	mut month := i64(m)
	if month <= 2 {
		year--
		month += 12
	}
	era := if year >= 0 { year } else { year - 399 } / 400
	yoe := year - era * 400
	doy := (153 * (month - 3) + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

// ChunkWriter is the state the callback needs: an open handle, a cursor,
// and the throttle budget. It lives on the heap because the address is
// passed through user_ptr.
struct ChunkWriter {
mut:
	file          os.File
	written       i64
	speed_limit   i64
	started_ns    i64
	cache         []u8
	cache_limit   int
	flushed       i64
	base          i64
	live_progress &LiveProgress = unsafe { nil }
	// seg_cell is this worker's segment in the live view; nil when no view
	// was attached. Resolved once per fetch, never per chunk.
	seg_cell &SegmentCell = unsafe { nil }
}

// flush_cache writes buffered bytes at their absolute offset. The cursor is
// tracked explicitly because a buffered chunk must not move the file handle.
fn (mut w ChunkWriter) flush_cache() ! {
	if w.cache.len == 0 {
		return
	}
	w.file.seek(w.base + w.flushed, .start)!
	w.file.write(w.cache)!
	w.flushed += w.cache.len
	w.cache.clear()
}

fn write_chunk(request &http.Request, chunk []u8, _ u64, _ u64, status_code int) ! {
	if status_code != 200 && status_code != 206 {
		return
	}
	mut w := unsafe { &ChunkWriter(request.user_ptr) }
	if w.cache_limit > 0 {
		w.cache << chunk
		if w.cache.len >= w.cache_limit {
			w.flush_cache()!
		}
	} else {
		w.file.write(chunk)!
		w.flushed += chunk.len
	}
	w.written += chunk.len
	live_add(w.live_progress, i64(chunk.len))
	if w.seg_cell != unsafe { nil } {
		mut lp := w.live_progress
		lp.segment_add(w.seg_cell, i64(chunk.len))
	}
	// Throttle to speed_limit bytes/sec on average: sleep the difference
	// between elapsed time and the time the written bytes are allowed.
	if w.speed_limit > 0 && chunk.len > 0 {
		allowed_ns := w.written * 1000 * 1000 * 1000 / w.speed_limit
		elapsed_ns := i64(time.sys_mono_now()) - w.started_ns
		if allowed_ns > elapsed_ns {
			time.sleep(time.Duration(allowed_ns - elapsed_ns))
		}
	}
}
