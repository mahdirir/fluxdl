module rpc

import fluxdl.checksum
import fluxdl.link
import fluxdl.plan
import fluxdl.torrent
import fluxdl.transfer
import fluxdl.util
import encoding.hex
import os
import time

fn (mut m Manager) add_torrent(meta &torrent.Torrent, opts map[string]string) !string {
	m.mu.lock()
	if m.order.len >= max_downloads {
		m.mu.unlock()
		return error('queue full')
	}
	m.counter++
	mut gid := m.counter.str()
	for gid.len < 16 {
		gid = '0' + gid
	}
	mut dir := opts['dir']
	if dir == '' {
		dir = m.options['dir']
	}
	mut follow := opts['follow-torrent']
	if follow == '' {
		follow = m.options['follow-torrent']
	}
	if follow == 'mem' {
		m.torrents[gid] = meta
	}
	if m.sandbox_active() {
		mut paths := []string{}
		for file in meta.files {
			paths << file.path
		}
		if !m.sandbox_policy.allows_file_paths(paths) {
			m.mu.unlock()
			return error('sandbox: torrent file paths exceed policy')
		}
		output := os.join_path(os.real_path(dir), link.safe_name(meta.name))
		if !m.sandbox_policy.allows_output_path(output) {
			m.mu.unlock()
			return error('sandbox: torrent output path outside the policy root')
		}
	}
	d := Download{
		gid:           gid
		uri:           'magnet:?xt=urn:btih:${hex.encode(meta.info_hash_raw, hex.EncodeParams{})}'
		uris:          []
		status:        'waiting'
		total:         meta.length
		options:       opts
		error_code:    ''
		error_message: ''
		version:       1
	}
	m.downloads[gid] = d
	m.order << gid
	m.cancels[gid] = transfer.new_cancel()
	m.started_at[gid] = i64(time.sys_mono_now())
	m.queue_version++
	m.mu.unlock()
	if m.auto_start && follow != 'mem' {
		go m.run_torrent(gid, meta, dir)
	}
	return gid
}

fn (mut m Manager) run_torrent(gid string, meta &torrent.Torrent, dir string) {
	name := link.safe_name(meta.name)
	m.set_started(gid, meta.length, os.join_path(dir, name), dir, name)
	m.mu.lock()
	conf := m.torrent_config_locked(m.downloads[gid].options)
	m.mu.unlock()
	path := torrent.download_with_config(meta, dir, conf) or {
		m.notice('torrent ${gid} failed: ${err.msg()}')
		m.set_error(gid, 1, err.msg())
		return
	}
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	if gid !in m.downloads {
		return
	}
	mut cur := m.downloads[gid]
	if cur.status != 'active' {
		return
	}
	cur.status = 'complete'
	cur.completed = cur.total
	cur.path = path
	cur.version++
	m.queue_version++
	m.downloads[gid] = cur
	// notice() takes m.mu itself; this worker already holds it, so use the
	// locked variant or the two locks deadlock and every later status call
	// waits forever.
	m.notice_locked('download complete: ${gid}')
}

// set_chunk_checks attaches Metalink chunk hashes to a queued download. The
// worker snapshots them under the same lock as the rest of its options.
pub fn (mut m Manager) set_chunk_checks(gid string, checks []transfer.ChunkCheck) {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	m.chunk_checks[gid] = checks.clone()
}

// torrent_config_locked snapshots the M10 swarm options, per-download first
// with the global settings as fallback. Caller holds m.mu.
fn (m &Manager) torrent_config_locked(per map[string]string) torrent.ClientConfig {
	mut pick := fn [per, m] (key string) string {
		if key in per && per[key] != '' {
			return per[key]
		}
		return m.options[key]
	}
	return torrent.ClientConfig{
		trackers:            split_csv(pick('bt-tracker'))
		exclude_trackers:    split_csv(pick('bt-exclude-tracker'))
		max_peers:           util.int_or(pick('bt-max-peers'), 30)
		request_speed_limit: util.i64_or(pick('bt-request-peer-speed-limit'), 0)
		selected_files:      parse_indices(pick('select-file'))
		prioritize_piece:    pick('bt-prioritize-piece')
		priorities:          map[int]int{}
		save_metadata:       pick('bt-save-metadata')
		load_metadata:       pick('bt-load-saved-metadata')
		metadata_only:       util.is_truthy(pick('bt-metadata-only'))
		dht_data:            pick('dht-file-path')
		dht_entry_points:    split_csv(pick('dht-entry-point'))
		lpd:                 util.is_truthy(pick('bt-lpd'))
		transport:           pick('bt-transport')
		encryption:          pick('bt-encryption')
		tls:                 torrent.TlsWireConfig{ server_name: pick('bt-tls-server-name') }
	}
}

fn split_csv(raw string) []string {
	mut out := []string{}
	for part in raw.split(',') {
		value := part.trim_space()
		if value != '' {
			out << value
		}
	}
	return out
}

fn parse_indices(raw string) []int {
	mut out := []int{}
	for part in split_csv(raw) {
		n := util.int_or(part, 0)
		if n > 0 {
			out << n - 1
		}
	}
	return out
}

fn (mut m Manager) add(uris []string, opts map[string]string) !string {
	m.mu.lock()
	if m.order.len >= max_downloads {
		m.mu.unlock()
		return error('queue full')
	}
	m.counter++
	mut gid := m.counter.str()
	for gid.len < 16 {
		gid = '0' + gid
	}
	d := Download{
		gid:           gid
		uri:           uris[0]
		uris:          uris
		status:        'waiting'
		options:       opts
		error_code:    ''
		error_message: ''
		version:       1
	}
	m.downloads[gid] = d
	m.order << gid
	m.cancels[gid] = transfer.new_cancel()
	m.started_at[gid] = i64(time.sys_mono_now())
	m.queue_version++
	m.mu.unlock()
	if m.auto_start && m.slot_free() {
		go m.run(gid)
	}
	return gid
}

// segment_log returns the per-gid range log, creating it on first use.
fn (mut m Manager) segment_log(gid string) &transfer.SegmentLog {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	if gid in m.logs {
		return m.logs[gid] or { transfer.new_segment_log() }
	}
	log := transfer.new_segment_log()
	m.logs[gid] = log
	return log
}

fn (mut m Manager) run(gid string) {
	// Concurrency gate: aria2's max-concurrent-downloads bounds how many
	// rows are active at once. A row started past the cap stays waiting;
	// the supervisor promotes waiting rows as slots free up.
	if !m.slot_free_for(gid) {
		return
	}
	// Snapshot everything under one lock. Nothing below reads a Manager map
	// again, so concurrent option changes cannot race with this worker.
	mut uris := []string{}
	mut dir := ''
	mut out := ''
	mut conn_opt := ''
	mut min_opt := ''
	mut split_opt := ''
	mut dynamic := false
	mut selector := ''
	mut stream_selector := ''
	mut reuse_uri := false
	mut retry_opt := ''
	mut delay_opt := ''
	mut checksum_opt := ''
	mut cancel := transfer.new_cancel()
	mut hook_start := ''
	mut hook_done := ''
	mut hook_error := ''
	mut http_conf := transfer.FetcherConf{}
	mut dry_run := false
	mut remote_time := false
	mut lowest_speed := i64(0)
	mut chunk_checks := []transfer.ChunkCheck{}
	m.mu.lock()
	if gid in m.downloads {
		d := m.downloads[gid]
		uris = d.uris.clone()
		dir = d.options['dir']
		if dir == '' {
			dir = m.options['dir']
		}
		out = d.options['out']
		conn_opt = d.options['max-connection-per-server']
		if conn_opt == '' {
			conn_opt = m.options['max-connection-per-server']
		}
		min_opt = d.options['min-split-size']
		if min_opt == '' {
			min_opt = m.options['min-split-size']
		}
		split_opt = d.options['split']
		if split_opt == '' {
			split_opt = m.options['split']
		}
		dynamic = util.is_truthy(if 'dynamic-segmentation' in d.options && d.options['dynamic-segmentation'] != '' {
			d.options['dynamic-segmentation']
		} else {
			m.options['dynamic-segmentation']
		})
		selector = d.options['uri-selector']
		if selector == '' {
			selector = m.options['uri-selector']
		}
		stream_selector = d.options['stream-piece-selector']
		if stream_selector == '' {
			stream_selector = m.options['stream-piece-selector']
		}
		reuse_uri = util.is_truthy(if 'reuse-uri' in d.options && d.options['reuse-uri'] != '' {
			d.options['reuse-uri']
		} else {
			m.options['reuse-uri']
		})
		retry_opt = d.options['max-retries']
		if retry_opt == '' {
			retry_opt = d.options['max-tries']
		}
		if retry_opt == '' {
			retry_opt = m.options['max-retries']
		}
		if retry_opt == '' {
			retry_opt = m.options['max-tries']
		}
		delay_opt = d.options['retry-delay']
		if delay_opt == '' {
			delay_opt = m.options['retry-delay']
		}
		checksum_opt = d.options['checksum']
		hook_start = d.options['on-download-start']
		if hook_start == '' {
			hook_start = m.options['on-download-start']
		}
		hook_done = d.options['on-download-complete']
		if hook_done == '' {
			hook_done = m.options['on-download-complete']
		}
		hook_error = d.options['on-download-error']
		if hook_error == '' {
			hook_error = m.options['on-download-error']
		}
		// HTTP fidelity knobs, per-download first, global as fallback.
		http_conf = m.http_conf_locked(d.options)
		dry_run = util.is_truthy(if 'dry-run' in d.options && d.options['dry-run'] != '' {
			d.options['dry-run']
		} else {
			m.options['dry-run']
		})
		remote_time = util.is_truthy(if 'remote-time' in d.options && d.options['remote-time'] != '' {
			d.options['remote-time']
		} else {
			m.options['remote-time']
		})
		if gid in m.chunk_checks {
			chunk_checks = m.chunk_checks[gid].clone()
		}
		lowest_speed = util.i64_or(if 'lowest-speed-limit' in d.options && d.options['lowest-speed-limit'] != '' {
			d.options['lowest-speed-limit']
		} else {
			m.options['lowest-speed-limit']
		}, 0)
	}
	if gid in m.cancels {
		cancel = m.cancels[gid] or { transfer.new_cancel() }
	}
	m.mu.unlock()
	if cancel.is_stopped() || uris.len == 0 {
		return
	}

	if out == '' {
		l := link.parse(uris[0]) or {
			m.set_error(gid, 1, err.msg())
			return
		}
		out = link.safe_name(l.name)
	}
	path := os.join_path(dir, out)

	// The shared HTTP fetcher carries the fidelity knobs; the probe below
	// reads them, so they must be installed before it runs.
	m.http.set_conf(http_conf)

	// Mirror liveness: ask the selector for the next source and record each
	// probe so the next download can prefer a mirror that actually answered.
	mut chosen := ''
	mut meta := transfer.Meta{}
	mut chosen_fetcher := m.fetcher
	mut used := map[string]bool{}
	for {
		mut u := plan.choose_uri(uris, m.server_stats, selector, used)
		if u == '' && reuse_uri && used.len > 0 {
			// Every mirror failed once; reuse-uri lets a retry try them again
			// instead of failing a download permanently after a blip.
			used = map[string]bool{}
			u = plan.choose_uri(uris, m.server_stats, selector, used)
		}
		if u == '' {
			break
		}
		used[u] = true
		if cancel.is_stopped() {
			return
		}
		candidate_fetcher := m.fetcher_for(u)
		probe_start := i64(time.sys_mono_now())
		probe := candidate_fetcher.head(u) or {
			m.record_server(u, false, 0, i64(time.sys_mono_now()) - probe_start)
			m.notice('mirror down for ${gid}: ${err.msg()}')
			continue
		}
		m.record_server(u, true, probe.length, i64(time.sys_mono_now()) - probe_start)
		chosen = u
		meta = probe
		chosen_fetcher = candidate_fetcher
		break
	}
	if chosen == '' {
		m.notice('no live mirror for ${gid}')
		if !cancel.is_stopped() {
			m.set_error(gid, 1, 'no live mirror')
		}
		return
	}
	m.set_started(gid, meta.length, path, dir, out)
	m.set_active_uri(gid, chosen)
	run_hook(hook_start, gid, path)

	// dry-run checks availability without fetching anything: the probe
	// already proved the mirror answers, so record the size and finish
	// without creating a file.
	if dry_run {
		m.mark_dry_complete(gid)
		m.notice('dry-run ok for ${gid}: ${meta.length} bytes at ${chosen}')
		run_hook(hook_done, gid, path)
		return
	}

	min_seg := util.i64_or(min_opt, 0)
	conn := plan.connection_count(meta.length, util.int_or(split_opt, 0), util.int_or(conn_opt, 4), min_seg)
	retries := util.int_or(retry_opt, 0)
	delay_ms := util.i64_or(delay_opt, 1000)
	fetch_start := i64(time.sys_mono_now())
	live := transfer.new_live_progress()
	log := m.segment_log(gid)
	mut lp := log
	done := lp.prefix()
	mut lv := live
	lv.add(done)
	m.mu.lock()
	m.live[gid] = live
	m.mu.unlock()
	opts := transfer.Options{
		connections:      conn
		min_segment:      min_seg
		dynamic_segments: dynamic
		max_connections:  conn
		stream_selector:  stream_selector
		chunk_checks:     chunk_checks
		cancel:           cancel
		live_progress:    live
		segment_log:      log
		timeout_sec:      http_conf.timeout_sec
		speed_limit:      http_conf.speed_limit
		user_agent:       http_conf.user_agent
		referer:          http_conf.referer
		headers:          http_conf.headers
		http_user:        http_conf.http_user
		http_passwd:      http_conf.http_passwd
		proxy:            http_conf.proxy
		no_proxy:         http_conf.no_proxy
	}
	mut succeeded := false
	for attempt := 0; attempt <= retries; attempt++ {
		if cancel.is_stopped() {
			return
		}
		mut progress := &transfer.Progress{}
		transfer.download_with_meta(chosen, meta, meta.length, done, path, opts, chosen_fetcher, mut progress) or {
			m.notice('attempt ${attempt + 1} for ${gid} failed: ${err.msg()}')
			if attempt == retries {
				if !cancel.is_stopped() {
					m.set_error(gid, 1, err.msg())
					run_hook(hook_error, gid, path)
				}
				return
			}
			time.sleep(time.Duration(delay_ms * i64(attempt + 1)) * time.millisecond)
			continue
		}
		succeeded = true
		break
	}
	if !succeeded || cancel.is_stopped() {
		return
	}
	if remote_time && meta.last_modified != '' {
		apply_remote_time(path, meta.last_modified, gid, mut m)
	}
	if lowest_speed > 0 {
		elapsed_s := (i64(time.sys_mono_now()) - fetch_start) / 1000 / 1000 / 1000
		if elapsed_s > 0 && meta.length / elapsed_s < lowest_speed {
			m.notice('slow download for ${gid}: ${meta.length / elapsed_s} B/s below ${lowest_speed} B/s')
		}
	}
	if checksum_opt != '' {
		valid := checksum.verify_file(path, checksum_opt) or {
			m.notice('checksum check failed for ${gid}: ${err.msg()}')
			false
		}
		if !valid {
			if !cancel.is_stopped() {
				m.set_error(gid, 4, 'checksum mismatch')
				run_hook(hook_error, gid, path)
			}
			return
		}
	}

	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	// A removed or paused row must never be resurrected or completed.
	if gid !in m.downloads {
		return
	}
	mut cur := m.downloads[gid]
	if cur.status != 'active' {
		return
	}
	cur.status = 'complete'
	cur.completed = cur.total
	cur.version++
	m.queue_version++
	m.downloads[gid] = cur
	// notice() takes m.mu itself; this worker already holds it, so use the
	// locked variant or the two locks deadlock and every later status call
	// waits forever.
	m.notice_locked('download complete: ${gid}')
	run_hook(hook_done, gid, path)
}

fn (mut m Manager) set_active_uri(gid string, uri string) {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	if gid !in m.downloads {
		return
	}
	mut d := m.downloads[gid]
	d.active_uri = uri
	d.version++
	m.queue_version++
	m.downloads[gid] = d
}

fn (mut m Manager) set_started(gid string, total i64, path string, dir string, out string) {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	if gid !in m.downloads {
		return
	}
	mut d := m.downloads[gid]
	d.status = 'active'
	d.total = total
	d.path = path
	d.dir = dir
	d.out = out
	d.version++
	m.started_at[gid] = i64(time.sys_mono_now())
	m.queue_version++
	m.downloads[gid] = d
}

fn (mut m Manager) set_error(gid string, code int, msg string) {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	if gid !in m.downloads {
		return
	}
	mut d := m.downloads[gid]
	d.status = 'error'
	d.error_code = code.str()
	d.error_message = msg
	d.version++
	m.queue_version++
	m.downloads[gid] = d
}

// http_conf_locked snapshots the HTTP fidelity knobs: per-download options
// win, global options fill the gaps. Caller holds m.mu.
fn (m &Manager) http_conf_locked(per map[string]string) transfer.FetcherConf {
	mut pick := fn [per, m] (key string) string {
		if key in per && per[key] != '' {
			return per[key]
		}
		return m.options[key]
	}
	return transfer.FetcherConf{
		user_agent:     pick('user-agent')
		referer:        pick('referer')
		headers:        pick('header').split('\n')
		http_user:      pick('http-user')
		http_passwd:    pick('http-passwd')
		proxy:          pick_proxy(pick('all-proxy'), pick('http-proxy'), pick('https-proxy'))
		no_proxy:       pick('no-proxy')
		timeout_sec:    util.int_or(pick('timeout'), util.int_or(pick('connect-timeout'),
			60))
		speed_limit:    util.i64_or(pick('max-download-limit'), util.i64_or(pick('max-overall-download-limit'),
			0))
		disk_cache:     util.int_or(pick('disk-cache'), 0)
		certificate:    pick('certificate')
		private_key:    pick('private-key')
		ca_certificate: pick('ca-certificate')
		netrc:          m.netrc.clone()
	}
}

// pick_proxy prefers a scheme-specific proxy over the catch-all.
fn pick_proxy(all_proxy string, http_proxy string, https_proxy string) string {
	if http_proxy != '' {
		return http_proxy
	}
	if https_proxy != '' {
		return https_proxy
	}
	return all_proxy
}

// mark_dry_complete finishes a dry-run row: the mirror answered the probe,
// so the size is known and no file is fetched. Completed stays 0 because
// nothing was written; the notice carries the proof.
fn (mut m Manager) mark_dry_complete(gid string) {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	if gid !in m.downloads {
		return
	}
	mut d := m.downloads[gid]
	if d.status != 'active' {
		return
	}
	d.status = 'complete'
	d.version++
	m.queue_version++
	m.downloads[gid] = d
}

// apply_remote_time stamps the finished file with the server's Last-Modified.
// A date this parser does not understand is a notice, not an error: the
// download itself succeeded.
fn apply_remote_time(path string, header string, gid string, mut m Manager) {
	stamp := transfer.parse_http_date(header) or {
		m.notice('remote-time skipped for ${gid}: ${err.msg()}')
		return
	}
	os.utime(path, stamp, stamp) or { m.notice('remote-time failed for ${gid}: ${err.msg()}') }
}

// run_hook executes an aria2-style event-hook command after a download
// changes state. The command runs with FLUXDL_GID/PATH in the environment;
// an empty command is a no-op. Failures are notices, never queue errors:
// a scanner that crashes must not fail the download it was asked to check.
fn run_hook(cmd string, gid string, path string) {
	if cmd.trim_space() == '' {
		return
	}
	os.setenv('FLUXDL_GID', gid, true)
	os.setenv('FLUXDL_PATH', path, true)
	os.execute(cmd)
}
