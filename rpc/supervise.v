module rpc

import fluxdl.session
import fluxdl.transfer
import fluxdl.util
import os
import time

// slot_free reports whether another download may go active right now.
fn (mut m Manager) slot_free() bool {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	return m.active_count_locked() < m.max_concurrent_locked()
}

// slot_free_for is the worker-side gate: the row itself may already be
// counted active (restart path), so it gets a pass; otherwise the global
// cap decides.
fn (mut m Manager) slot_free_for(gid string) bool {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	if gid in m.downloads && m.downloads[gid].status == 'active' {
		return true
	}
	return m.active_count_locked() < m.max_concurrent_locked()
}

// active_count_locked counts active rows. Caller holds m.mu.
fn (mut m Manager) active_count_locked() int {
	mut n := 0
	for gid in m.order {
		if m.downloads[gid].status == 'active' {
			n++
		}
	}
	return n
}

// max_concurrent_locked reads max-concurrent-downloads. Caller holds m.mu.
fn (mut m Manager) max_concurrent_locked() int {
	n := util.int_or(m.options['max-concurrent-downloads'], 5)
	if n < 1 {
		return 1
	}
	return n
}

pub fn (mut m Manager) supervise() {
	interval := util.int_or(m.options['supervisor-interval'], 30)
	timeout := util.int_or(m.options['stall-timeout'], 300)
	if interval <= 0 || timeout <= 0 {
		return
	}
	for {
		time.sleep(time.Duration(interval) * time.second)
		m.mu.lock()
		if m.shutdown {
			m.mu.unlock()
			return
		}
		now := i64(time.sys_mono_now())
		mut stalled := []string{}
		for gid in m.order {
			d := m.downloads[gid]
			if d.status != 'active' || d.completed > 0 {
				continue
			}
			start := m.started_at[gid] or { now }
			if now - start > i64(timeout) * i64(time.second) {
				stalled << gid
			}
		}
		// Promote waiting rows while slots are free, in queue order.
		cap := m.max_concurrent_locked()
		mut active := m.active_count_locked()
		mut to_start := []string{}
		for gid in m.order {
			if active >= cap {
				break
			}
			d := m.downloads[gid]
			if d.status == 'waiting' {
				to_start << gid
				active++
			}
		}
		// Periodic session autosave, aria2's --save-session-interval.
		save_interval := util.int_or(m.options['save-session-interval'], 0)
		m.mu.unlock()
		for gid in stalled {
			m.restart_download(gid)
		}
		for gid in to_start {
			if m.auto_start {
				go m.run(gid)
			}
		}
		if save_interval > 0 {
			m.save_now()
		}
	}
}

fn (mut m Manager) restart_download(gid string) {
	m.mu.lock()
	if gid !in m.downloads {
		m.mu.unlock()
		return
	}
	(cancels_or_new(m, gid)).stop()
	mut d := m.downloads[gid]
	if d.status != 'active' {
		m.mu.unlock()
		return
	}
	d.status = 'waiting'
	d.error_code = ''
	d.error_message = ''
	d.version++
	m.started_at[gid] = i64(time.sys_mono_now())
	m.cancels[gid] = transfer.new_cancel()
	m.queue_version++
	m.mu.unlock()
	m.notice('supervisor restarted ${gid}')
	go m.run(gid)
}

fn cancels_or_new(m &Manager, gid string) &transfer.Cancel {
	return m.cancels[gid] or { transfer.new_cancel() }
}

pub fn (mut m Manager) is_ready() bool {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	return m.ready
}

// fetcher_for asks the transport registry. The manager's HTTP fetcher is
// registered for http/https so cookies and robots rules persist across
// downloads; tests inject a fake and unknown schemes fall back to it.
fn (m &Manager) fetcher_for(url string) &transfer.Fetcher {
	return m.registry.fetcher_for(url) or { m.fetcher }
}

// ---- queue mechanics -----------------------------------------------------

// notice records a human-readable event for the caller to drain.
fn (mut m Manager) notice(text string) {
	m.mu.lock()
	m.notice_locked(text)
	m.mu.unlock()
}

// notice_locked is notice's body for callers that already hold m.mu. V's
// Mutex is not reentrant: calling notice() with the lock held deadlocks the
// worker and every RPC status call after it, which is exactly the failure
// the live cut-over test caught.
fn (mut m Manager) notice_locked(text string) {
	// Bounded: an untrusted client can generate failures indefinitely.
	if m.notices.len >= 1024 {
		m.notices = m.notices[1..]
	}
	m.notices << text
	if m.log_path != '' {
		mut file := os.open_file(m.log_path, 'a') or { return }
		file.write_string('${text}\n') or {}
		file.close()
	}
}

// drain_notices returns and clears the pending notices.
pub fn (mut m Manager) drain_notices() []string {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	out := m.notices.clone()
	m.notices.clear()
	return out
}

// save_now writes the queue file without answering an RPC call.
// Failures are recorded as notices: an autosave must never fail a tick.
pub fn (mut m Manager) save_now() {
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
	path := m.session_path
	m.mu.unlock()
	session.save(path, entries) or { m.notice('autosave failed: ${err.msg()}') }
	if m.cookie_path != '' {
		m.http.save_cookies(m.cookie_path) or { m.notice('cookie save failed: ${err.msg()}') }
	}
	m.save_server_stats()
}

// restore_session re-queues the downloads from the aria2-format session file.
// Fluxget owns supervision; this only rebuilds the queue after a restart.
pub fn (mut m Manager) restore_session() int {
	entries, _ := session.load(m.session_path)
	for e in entries {
		mut opts := map[string]string{}
		for k, v in e.options {
			opts[k] = v
		}
		m.add([e.uri], opts) or {
			m.notice('restore skipped ${e.uri}: ${err.msg()}')
			continue
		}
	}
	m.notice('restored ${entries.len} download(s)')
	return entries.len
}
