module rpc

import fluxdl.config
import fluxdl.metalink
import fluxdl.sandbox
import fluxdl.session
import fluxdl.torrent
import fluxdl.transfer
import fluxdl.util
import encoding.base64
import json2
import os
import strings

fn option_with_global(m &Manager, per map[string]string, key string) string {
	if key in per && per[key] != '' {
		return per[key]
	}
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	return m.options[key]
}

fn split_option(raw string) []string {
	mut out := []string{}
	for part in raw.split(',') {
		value := part.trim_space()
		if value != '' {
			out << value
		}
	}
	return out
}

// ---- the wire ------------------------------------------------------------

// rpc_request is the JSON-RPC envelope. Decoding straight into a struct avoids
// building a map of Any values for every request, which is the cheapest win
// available on the poll path. Params stay dynamic; they differ per method.
struct RpcRequest {
	method string
	params []json2.Any = []
	id     ?json2.Any
}

// cache_key_for removes the secret from a raw request without decoding it,
// so a repeated read-only call can hit the cache before any JSON work happens.
fn cache_key_for(raw string, secret string) string {
	if secret == '' {
		return raw
	}
	at := raw.index('token:') or { return raw }
	start := at + 6
	if start + secret.len > raw.len || raw[start..start + secret.len] != secret {
		return raw
	}
	return raw[..start] + raw[start + secret.len..]
}

// handle_payload answers one JSON-RPC request body.
//
// A leading `token:<secret>` is checked before dispatch and stripped, so no
// method sees it. There is one deliberate exception: `system.multicall`
// carries the token on EACH inner call, with none on the batch itself — that
// is what Fluxget sends and what aria2 1.37.0 accepts. The older batch-token
// shape is still accepted. Every numeric field in a result is a string,
// including in nested objects.
pub fn (mut m Manager) handle_payload(raw string) string {
	// Try the response cache before decoding. A request carrying a wrong token
	// cannot match: the key built here scrubs only the exact configured secret.
	cache_key := cache_key_for(raw, m.secret)
	m.mu.lock()
	if cache_key in m.responses {
		cached := m.responses[cache_key]
		if cached.queue_version == m.queue_version && cached.options_version == m.options_version {
			m.mu.unlock()
			return cached.body
		}
	}
	m.mu.unlock()

	req := json2.decode[RpcRequest](raw) or {
		return fail(null_id(), -32700, 'Parse error')
	}
	method := req.method
	if method == '' {
		return fail(null_id(), -32600, 'Invalid Request')
	}
	// A request without an id is a JSON-RPC notification: do not answer it.
	// An empty response is the signal the HTTP handler turns into 204.
	id := req.id or { return '' }
	params := req.params

	// A multicall batch is not authed as a whole: the real client puts the
	// token on each inner call. Accept both shapes, but never let a batch
	// without any token through when a secret is configured.
	mut inner_token := false
	if method == 'system.multicall' && m.secret != '' {
		outer_has_token := params.len > 0 && any_str(params[0]).starts_with('token:')
		if !outer_has_token {
			inner_token = true
			for call in any_arr(field_from(params, 0)) {
				c := any_map(call)
				sub := any_arr(field(c, 'params'))
				provided := if sub.len > 0 { any_str(sub[0]) } else { '' }
				if !provided.starts_with('token:') || !util.secure_equal(provided[6..], m.secret) {
					return fail(id, -32000, 'Unauthorized')
				}
			}
		}
	}
	if m.secret != '' && !inner_token {
		provided := if params.len > 0 { any_str(params[0]) } else { '' }
		if !provided.starts_with('token:') || !util.secure_equal(provided[6..], m.secret) {
			return fail(id, -32000, 'Unauthorized')
		}
	}
	// Slicing shares storage; it does not need the clone a mutating local
	// would. The token is checked on the original params, then removed for
	// dispatch exactly as aria2 does.
	args := if params.len > 0 && any_str(params[0]).starts_with('token:') {
		params[1..]
	} else {
		params
	}

	cacheable := m.is_read_only(method)

	if method == 'system.multicall' {
		mut out := strings.new_builder(256)
		out.write_byte(`[`)
		mut first_entry := true
		for call in any_arr(field_from(args, 0)) {
			c := any_map(call)
			name := any_str(field(c, 'methodName'))
			mut sub_params := any_arr(field(c, 'params'))
			// The inner token is auth only: dispatch sees the method's real
			// positional arguments, exactly as it does for a single call.
			if inner_token && sub_params.len > 0 {
				sub_params = sub_params[1..]
			}
			result_json, code, msg := m.dispatch(name, sub_params)
			if !first_entry {
				out.write_byte(`,`)
			}
			first_entry = false
			if code != 0 {
				mut err_obj := map[string]json2.Any{
					'code':    json2.Any(code)
					'message': json2.Any(msg)
				}
				out.write_string(json2.encode(err_obj))
			} else {
				// A successful multicall entry is a one-element array.
				out.write_byte(`[`)
				out.write_string(result_json)
				out.write_byte(`]`)
			}
		}
		out.write_byte(`]`)
		multicall_json := out.str()
		unsafe {
			out.free()
		}
		return ok(id, multicall_json)
	}

	result_json, code, msg := m.dispatch(method, args)
	if code != 0 {
		return fail(id, code, msg)
	}
	body := ok(id, result_json)
	if cacheable {
		m.mu.lock()
		m.responses[cache_key] = ResponseCache{
			queue_version:   m.queue_version
			options_version: m.options_version
			body:            body
		}
		m.mu.unlock()
	}
	return body
}

// dispatch maps a method name to an already-encoded JSON result, an aria2
// error code and a message. Encoding once here, rather than building an Any
// tree for every poll, is the difference between a cheap tick and a costly
// one when the queue has hundreds of rows.
fn (mut m Manager) dispatch(method string, p []json2.Any) (string, int, string) {
	match method {
		'aria2.addUri' {
			uris := any_strings(field_from(p, 0))
			if uris.len == 0 || uris[0] == '' {
				return '""', -32602, 'addUri needs a URI'
			}
			mut opts := map[string]string{}
			if p.len > 1 {
				opts = string_map(p[1])
			}
			// Parameterised URIs are expanded before they reach the queue:
			// one bad brace must not become a request for a literal `{`.
			mut expanded := []string{}
			for u in uris {
				for concrete in config.expand_uri(u) {
					expanded << concrete
				}
			}
			if opts['force-sequential'] == '' {
				m.mu.lock()
				opts['force-sequential'] = m.options['force-sequential']
				m.mu.unlock()
			}
			if util.is_truthy(opts['force-sequential']) {
				mut first_gid := ''
				for u in expanded {
					gid := m.add([u], opts) or { return '""', -32000, err.msg() }
					if first_gid == '' {
						first_gid = gid
					}
				}
				return json2.encode(first_gid), 0, ''
			}
			gid := m.add(expanded, opts) or {
				return '""', -32000, err.msg()
			}
			return json2.encode(gid), 0, ''
		}
		'aria2.tellStatus' {
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			gid := any_str(field_from(p, 0))
			if gid !in m.downloads {
				return 'null', -32000, 'GID not found'
			}
			return m.status_json(gid), 0, ''
		}
		'aria2.tellActive', 'aria2.tellWaiting', 'aria2.tellStopped' {
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			wanted := if method.ends_with('Active') {
				'active'
			} else if method.ends_with('Waiting') {
				'waiting'
			} else {
				''
			}
			cache_key := if wanted == '' { 'stopped' } else { wanted }
			if cache_key in m.row_lists {
				cached := m.row_lists[cache_key]
				if cached.version == m.queue_version && cached.json != '' {
					return cached.json, 0, ''
				}
			}
			// Build the array directly: no slice of row strings and no join copy.
			mut rows := strings.new_builder(512)
			rows.write_byte(`[`)
			mut first_row := true
			for gid in m.order {
				d := m.downloads[gid]
				if wanted != '' && d.status != wanted {
					continue
				}
				if wanted == '' && d.status in ['active', 'paused', 'waiting'] {
					continue
				}
				if !first_row {
					rows.write_byte(`,`)
				}
				first_row = false
				rows.write_string(m.status_json(gid))
			}
			rows.write_byte(`]`)
			result_json := rows.str()
			unsafe {
				rows.free()
			}
			m.row_lists[cache_key] = RowsCache{ version: m.queue_version, json: result_json }
			return result_json, 0, ''
		}
		'aria2.pause', 'aria2.unpause', 'aria2.forcePause' {
			gid := any_str(field_from(p, 0))
			m.mu.lock()
			if gid !in m.downloads {
				m.mu.unlock()
				return 'null', -32000, 'GID not found'
			}
			mut d := m.downloads[gid]
			pausing := method == 'aria2.pause' || method == 'aria2.forcePause'
			mut restart := false
			if pausing {
				d.status = 'paused'
				if gid in m.cancels {
					mut cancel := m.cancels[gid] or { transfer.new_cancel() }
					cancel.stop()
				}
			} else if d.status == 'paused' || d.status == 'waiting' {
				// Pause stopped the worker's token; a restart needs a fresh
				// one. Without a free slot the row waits for the supervisor
				// instead of starting over the cap.
				mut cancel := m.cancels[gid] or { transfer.new_cancel() }
				if cancel.is_stopped() {
					m.cancels[gid] = transfer.new_cancel()
				}
				if m.active_count_locked() < m.max_concurrent_locked() {
					d.status = 'active'
					restart = true
				} else {
					d.status = 'waiting'
				}
			}
			d.version++
			m.queue_version++
			m.downloads[gid] = d
			m.mu.unlock()
			if restart && m.auto_start {
				go m.run(gid)
			}
			return json2.encode(gid), 0, ''
		}
		'aria2.pauseAll', 'aria2.unpauseAll', 'aria2.forcePauseAll' {
			m.mu.lock()
			pausing := method == 'aria2.pauseAll' || method == 'aria2.forcePauseAll'
			mut to_start := []string{}
			if pausing {
				for gid in m.order {
					mut d := m.downloads[gid]
					if d.status in ['active', 'waiting', 'paused'] {
						d.status = 'paused'
						d.version++
						m.downloads[gid] = d
						if gid in m.cancels {
							mut cancel := m.cancels[gid] or { transfer.new_cancel() }
							cancel.stop()
						}
					}
				}
			} else {
				mut slots := m.active_count_locked()
				cap := m.max_concurrent_locked()
				for gid in m.order {
					mut d := m.downloads[gid]
					if d.status != 'paused' {
						continue
					}
					mut cancel := m.cancels[gid] or { transfer.new_cancel() }
					if cancel.is_stopped() {
						m.cancels[gid] = transfer.new_cancel()
					}
					if slots < cap {
						slots++
						d.status = 'active'
						to_start << gid
					} else {
						d.status = 'waiting'
					}
					d.version++
					m.downloads[gid] = d
				}
			}
			m.queue_version++
			m.mu.unlock()
			if m.auto_start {
				for gid in to_start {
					go m.run(gid)
				}
			}
			return '"OK"', 0, ''
		}
		'aria2.remove', 'aria2.forceRemove', 'aria2.removeDownloadResult' {
			gid := any_str(field_from(p, 0))
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			if gid !in m.downloads {
				return 'null', -32000, 'GID not found'
			}
			mut d := m.downloads[gid]
			d.status = 'removed'
			d.version++
			m.queue_version++
			m.downloads[gid] = d
			if gid in m.cancels {
				(m.cancels[gid] or { transfer.new_cancel() }).stop()
			}
			if method == 'aria2.removeDownloadResult' {
				m.order = m.order.filter(|it| it != gid)
				m.downloads.delete(gid)
				m.status_cache.delete(gid)
				m.cancels.delete(gid)
				m.live.delete(gid)
				m.logs.delete(gid)
			}
			return json2.encode(gid), 0, ''
		}
		'aria2.getFiles', 'aria2.getUris', 'aria2.getServers', 'aria2.getPeers' {
			gid := any_str(field_from(p, 0))
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			if gid !in m.downloads {
				return 'null', -32000, 'GID not found'
			}
			d := m.downloads[gid]
			if method == 'aria2.getUris' {
				mut rows := []json2.Any{}
				for u in d.uris {
					state := if d.active_uri == '' || d.active_uri == u {
						'used'
					} else {
						'waiting'
					}
					rows << json2.Any(map[string]json2.Any{
						'uri':    u
						'status': state
					})
				}
				return json2.encode(rows), 0, ''
			}
			if method == 'aria2.getFiles' {
				mut rows := []json2.Any{}
				rows << json2.Any(map[string]json2.Any{
					'index':           '1'
					'path':            d.path
					'length':          d.total.str()
					'completedLength': m.completed_now(gid).str()
					'selected':        'true'
					'uris':            json2.Any([]json2.Any{})
				})
				return json2.encode(rows), 0, ''
			}
			// BitTorrent peers are not in this engine. An honest empty
			// list is better than a row that pretends to be a peer.
			if method == 'aria2.getPeers' {
				return '[]', 0, ''
			}
			// getServers reports one entry per mirror, aria2's shape:
			// [{index, servers:[{uri,currentUri,downloadSpeed}]}].
			// Speeds are not tracked per mirror, so they report 0.
			mut parts := []string{}
			for i, u in d.uris {
				cur := if d.active_uri == '' || d.active_uri == u { u } else { '' }
				parts << '{"uri":' + json2.encode(u) + ',"currentUri":' +
					json2.encode(cur) + ',"downloadSpeed":"0"}'
				_ = i
			}
			return '[{"index":"1","servers":[' + parts.join(',') + ']}]', 0, ''
		}
		'aria2.getOption' {
			gid := any_str(field_from(p, 0))
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			if gid !in m.downloads {
				return 'null', -32000, 'GID not found'
			}
			return json2.encode(any_map_of_strings(m.downloads[gid].options)), 0, ''
		}
		'aria2.changeOption' {
			gid := any_str(field_from(p, 0))
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			if gid !in m.downloads {
				return 'null', -32000, 'GID not found'
			}
			mut d := m.downloads[gid]
			for k, v in string_map(field_from(p, 1)) {
				d.options[k] = v
			}
			d.version++
			m.queue_version++
			m.downloads[gid] = d
			return json2.encode(gid), 0, ''
		}
		'aria2.getGlobalOption' {
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			if m.option_version == m.options_version && m.option_json != '' {
				return m.option_json, 0, ''
			}
			m.option_json = json2.encode(any_map_of_strings(m.options))
			m.option_version = m.options_version
			return m.option_json, 0, ''
		}
		'aria2.changeGlobalOption' {
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			for k, v in string_map(field_from(p, 0)) {
				m.options[k] = v
			}
			m.options_version++
			return '"OK"', 0, ''
		}
		'aria2.getGlobalStat' {
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			if m.stat_version == m.queue_version && m.stat_json != '' {
				return m.stat_json, 0, ''
			}
			mut active := 0
			mut waiting := 0
			mut stopped := 0
			for gid in m.order {
				match m.downloads[gid].status {
					'active' {
						active++
					}
					'waiting' {
						waiting++
					}
					else {
						stopped++
					}
				}
			}
			mut stat := map[string]json2.Any{
				'downloadSpeed':   '0'
				'uploadSpeed':     '0'
				'numActive':       active.str()
				'numWaiting':      waiting.str()
				'numStopped':      stopped.str()
				'numStoppedTotal': stopped.str()
			}
			m.stat_json = json2.encode(stat)
			m.stat_version = m.queue_version
			return m.stat_json, 0, ''
		}
		'aria2.getVersion' {
			return '{"version":"1.37.0-${version}","enabledFeatures":["BitTorrent"]}', 0, ''
		}
		'aria2.saveSession' {
			m.mu.lock()
			mut entries := []session.Entry{}
			for gid in m.order {
				d := m.downloads[gid]
				mut opts := map[string]string{}
				for k, v in d.options {
					opts[k] = v
				}
				entries << session.Entry{
					uri:     d.uri
					options: opts
				}
			}
			m.mu.unlock()
			session.save(m.session_path, entries) or {
				return 'null', -32000, err.msg()
			}
			return '"OK"', 0, ''
		}
		'aria2.addTorrent' {
			if m.no_torrent {
				return 'null', -32000, 'torrent support is disabled'
			}
			mut raw := torrent_bytes(any_str(field_from(p, 0))) or {
				return 'null', -32000, err.msg()
			}
			if m.sandbox_active() {
				job := sandbox.Job{
					kind:   sandbox.kind_metainfo
					input:  raw
					policy: m.sandbox_policy
				}
				if runner := m.sandbox_runner {
					raw = sandbox.dispatch(runner, job) or {
						return 'null', -32000, err.msg()
					}
				} else {
					sandbox.gate(job) or { return 'null', -32000, err.msg() }
				}
			}
			meta := torrent.parse(raw) or {
				return 'null', -32000, err.msg()
			}
			mut opts := map[string]string{}
			if p.len > 1 {
				opts = string_map(p[1])
			}
			gid := m.add_torrent(meta, opts) or {
				return 'null', -32000, err.msg()
			}
			return json2.encode(gid), 0, ''
		}
		'aria2.addMagnet' {
			if m.no_torrent {
				return 'null', -32000, 'torrent support is disabled'
			}
			uri := any_str(field_from(p, 0))
			meta := torrent.parse_magnet(uri) or {
				return 'null', -32000, err.msg()
			}
			mut opts := map[string]string{}
			if p.len > 1 {
				opts = string_map(p[1])
			}
			gid := m.add_torrent(meta, opts) or {
				return 'null', -32000, err.msg()
			}
			return json2.encode(gid), 0, ''
		}
		'aria2.addMetalink' {
			path := any_str(field_from(p, 0))
			raw := os.read_file(path) or {
				return 'null', -32000, 'cannot read metalink: ${err.msg()}'
			}
			mut call_opts := map[string]string{}
			if p.len > 1 {
				call_opts = string_map(p[1])
			}
			doc := metalink.parse_document(raw) or {
				return 'null', -32000, err.msg()
			}
			mut prefs := metalink.Preferences{
				location: split_option(option_with_global(m, call_opts, 'metalink-location'))
				language: split_option(option_with_global(m, call_opts, 'metalink-language'))
				protocol: split_option(option_with_global(m, call_opts, 'metalink-protocol'))
				os:       split_option(option_with_global(m, call_opts, 'metalink-os'))
			}
			files := metalink.with_base_uri(metalink.filter(doc.files, prefs),
				option_with_global(m, call_opts, 'metalink-base-uri'))
			if doc.signature != '' {
				sig_path := option_with_global(m, call_opts, 'metalink-sig-path')
				if sig_path != '' {
					os.write_file(sig_path, doc.signature) or {}
				}
			}
			if option_with_global(m, call_opts, 'follow-metalink') == 'mem' {
				gid := m.store_metalink(files) or { return 'null', -32000, err.msg() }
				return json2.encode(gid), 0, ''
			}
			mut gids := []json2.Any{}
			for file in files {
				mut opts := map[string]string{
					'out': file.name
				}
				for algo in ['sha256', 'sha1', 'md5'] {
					if algo in file.hashes {
						opts['checksum'] = file.hashes[algo]
						break
					}
				}
				gid := m.add(file.urls, opts) or { continue }
				mut checks := []transfer.ChunkCheck{}
				for chunk in file.chunks {
					checks << transfer.ChunkCheck{
						algo:   chunk.algo
						digest: chunk.digest
						length: chunk.length
					}
				}
				if checks.len > 0 {
					m.set_chunk_checks(gid, checks)
				}
				gids << json2.Any(gid)
			}
			return json2.encode(gids), 0, ''
		}
		'aria2.getNotices' {
			return json2.encode(m.drain_notices()), 0, ''
		}
		'aria2.shutdown', 'aria2.forceShutdown' {
			m.mu.lock()
			m.shutdown = true
			m.mu.unlock()
			return '"OK"', 0, ''
		}
		'aria2.purgeDownloadResult' {
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			// aria2 drops finished rows and keeps the live queue: complete,
			// error and removed go, active/waiting/paused stay.
			mut kept := []string{}
			for gid in m.order {
				d := m.downloads[gid]
				if d.status in ['complete', 'error', 'removed'] {
					m.downloads.delete(gid)
					m.status_cache.delete(gid)
					m.cancels.delete(gid)
					m.started_at.delete(gid)
					continue
				}
				kept << gid
			}
			m.order = kept
			m.queue_version++
			return '"OK"', 0, ''
		}
		'aria2.getSessionInfo' {
			return '{"sessionId":"${m.session_id}"}', 0, ''
		}
		'aria2.changePosition' {
			gid := any_str(field_from(p, 0))
			pos := util.i64_or(any_num_str(field_from(p, 1)), 0)
			how := any_str(field_from(p, 2))
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			if gid !in m.downloads {
				return 'null', -32000, 'GID not found'
			}
			idx := m.order.index(gid)
			if idx < 0 {
				return 'null', -32000, 'GID not found'
			}
			// The new position is a bare JSON number: the client reads it as
			// an integer, and a quoted string would decode as a silent zero.
			new_pos := match how {
				'POS_SET' {
					clamp_pos(pos, m.order.len - 1)
				}
				'POS_CUR' {
					clamp_pos(i64(idx) + pos, m.order.len - 1)
				}
				'POS_END' {
					clamp_pos(i64(m.order.len) + pos, m.order.len - 1)
				}
				else {
					return 'null', -32602, 'changePosition needs POS_SET, POS_CUR or POS_END'
				}
			}
			m.order.delete(idx)
			m.order.insert(int(new_pos), gid)
			m.queue_version++
			return new_pos.str(), 0, ''
		}
		'system.listMethods' {
			mut names := []json2.Any{}
			for n in method_names() {
				names << json2.Any(n)
			}
			return json2.encode(names), 0, ''
		}
		'system.listNotifications' {
			return json2.encode(method_names()), 0, ''
		}
		'aria2.changeUri' {
			gid := any_str(field_from(p, 0))
			del_uris := any_strings(field_from(p, 2))
			add_uris := any_strings(field_from(p, 3))
			m.mu.lock()
			defer {
				m.mu.unlock()
			}
			if gid !in m.downloads {
				return 'null', -32000, 'GID not found'
			}
			mut d := m.downloads[gid]
			mut removed := 0
			mut kept := []string{}
			for u in d.uris {
				if u in del_uris {
					removed++
					continue
				}
				kept << u
			}
			mut added := 0
			for u in add_uris {
				if u == '' || u in kept {
					continue
				}
				if p.len > 4 {
					pos := util.int_or(any_num_str(field_from(p, 4)), kept.len)
					if pos < 0 {
						kept.prepend(u)
					} else if pos >= kept.len {
						kept << u
					} else {
						kept.insert(pos, u)
					}
				} else {
					kept << u
				}
				added++
			}
			if kept.len == 0 {
				return 'null', -32602, 'changeUri would leave no URIs'
			}
			d.uris = kept
			d.uri = kept[0]
			if d.active_uri != '' && d.active_uri !in kept {
				d.active_uri = ''
			}
			d.version++
			m.queue_version++
			m.downloads[gid] = d
			return '[${removed},${added}]', 0, ''
		}
		else {
			return 'null', -32601, 'Method not found'
		}
	}
}

// clamp_pos keeps a queue position inside 0..max. A move past either end
// lands on the end rather than failing: a drag handle has no invalid drop.
fn clamp_pos(pos i64, max int) i64 {
	if pos < 0 {
		return 0
	}
	if pos > i64(max) {
		return i64(max)
	}
	return pos
}

// torrent_bytes reads a .torrent from a path, or decodes the base64 blob the
// JSON-RPC client sends when the file lives on the caller's side. A path that
// does not exist is tried as base64 before it is reported missing.
fn torrent_bytes(arg string) ![]u8 {
	if arg == '' {
		return error('addTorrent needs a .torrent path or base64 data')
	}
	if os.exists(arg) {
		return os.read_file(arg) or { return error('cannot read torrent: ${err.msg()}') }.bytes()
	}
	if !looks_like_base64(arg) {
		return error('cannot read torrent: no such file ${arg}')
	}
	decoded := base64.decode(arg)
	if decoded.len == 0 {
		return error('cannot read torrent: bad base64 data')
	}
	return decoded
}

fn looks_like_base64(s string) bool {
	if s.len == 0 || s.len % 4 != 0 {
		return false
	}
	for c in s {
		if (c >= `A` && c <= `Z`) || (c >= `a` && c <= `z`) || (c >= `0` && c <= `9`)
			|| c == `+` || c == `/` || c == `=` {
			continue
		}
		return false
	}
	return true
}
