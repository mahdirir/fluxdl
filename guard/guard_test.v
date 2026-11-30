module guard

// No test in this file spawns a child or sleeps. Everything below exercises
// the pure rules and the argv builder; supervise() is the only os.exec edge and
// belongs to the CLI.

fn rules(base int, max int, jitter int, restarts int, threshold int, window int, interval int, unhealthy int) Policy {
	return Policy{
		base_delay_ms:    base
		max_delay_ms:     max
		jitter_ms:        jitter
		max_restarts:     restarts
		crash_threshold:  threshold
		crash_window_s:   window
		probe_interval_s: interval
		unhealthy_after:  unhealthy
	}
}

fn small_policy() Policy {
	return rules(100, 1000, 20, 2, 10, 60, 30, 3)
}

fn command_error(argv []string) string {
	command(argv) or { return err.msg() }
	return ''
}

fn child_error(args []string) string {
	child_args(args) or { return err.msg() }
	return ''
}

fn decide_reason(p Policy, s State, now_s i64, tick i64) string {
	return p.decide(s, now_s, tick).reason
}

fn test_default_policy_is_valid_and_bounded() {
	p := default_policy()
	assert p.valid(), 'a shipped policy must be usable'
	assert p.base_delay_ms == 1000, '${p.base_delay_ms}'
	assert p.max_delay_ms == 30000, '${p.max_delay_ms}'
	assert p.jitter_ms == 250, '${p.jitter_ms}'
	assert p.max_restarts == 5, '${p.max_restarts}'
	assert p.crash_threshold == 3, '${p.crash_threshold}'
	assert p.crash_window_s == 60, '${p.crash_window_s}'
	assert p.probe_interval_s == 30, '${p.probe_interval_s}'
	assert p.unhealthy_after == 3, '${p.unhealthy_after}'
}

fn test_zero_and_backwards_limits_are_a_broken_policy_not_unlimited() {
	assert !rules(0, 1000, 20, 2, 10, 60, 30, 3).valid(), 'zero base delay'
	assert !rules(100, 99, 20, 2, 10, 60, 30, 3).valid(), 'max below base'
	assert !rules(100, 1000, 101, 2, 10, 60, 30, 3).valid(), 'jitter above base'
	assert !rules(100, 1000, -1, 2, 10, 60, 30, 3).valid(), 'negative jitter'
	assert !rules(100, 1000, 20, 0, 10, 60, 30, 3).valid(), 'zero restarts'
	assert !rules(100, 1000, 20, 2, 0, 60, 30, 3).valid(), 'zero crash threshold'
	assert !rules(100, 1000, 20, 2, 10, 0, 30, 3).valid(), 'zero crash window'
	assert !rules(100, 1000, 20, 2, 10, 60, 0, 3).valid(), 'zero probe interval'
	assert !rules(100, 1000, 20, 2, 10, 60, 30, 0).valid(), 'zero unhealthy threshold'
}

fn test_backoff_doubles_and_caps_without_overflow() {
	p := small_policy()
	attempts := [0, 1, 2, 3, 4, 5]
	expected := [100, 200, 400, 800, 1000, 1000]
	for i, want in expected {
		got := p.backoff_ms(attempts[i])
		assert got == want, 'attempt ${attempts[i]}: ${got}, expected ${want}'
	}
	assert p.backoff_ms(100000) == 1000, 'a large count must not overflow'
	assert default_policy().backoff_ms(100000) == default_max_ms, 'the shipped cap holds'
}

fn test_jitter_is_bounded_and_deterministic() {
	p := small_policy()
	mut seen := map[int]bool{}
	for attempt in [0, 1, 2, 3, 4, 9] {
		base := p.backoff_ms(attempt)
		for tick := i64(0); tick < 40; tick++ {
			d := p.delay_ms(attempt, tick)
			assert d >= base - 20, 'delay ${d} below the jitter floor of ${base - 20}'
			assert d <= base + 20, 'delay ${d} above the jitter ceiling of ${base + 20}'
			assert d >= 0 && d <= 1000, 'delay must stay inside the policy: ${d}'
			assert d == p.delay_ms(attempt, tick), 'the same tick must give the same delay'
			seen[d] = true
		}
	}
	assert seen.len > 1, 'a jitter bound that never varies is not jitter'
	assert default_policy().jitter_ms == 250, 'the shipped bound is finite'
}

fn test_crash_window_counts_and_prunes_only_recent_crashes() {
	p := rules(100, 1000, 20, 2, 10, 10, 30, 3)
	crashes := [i64(5), i64(10), i64(11), i64(19)]
	assert p.recent_crashes(crashes, 20) == 2, 'the window is half-open at its lower edge'
	assert p.recent_crashes(crashes, 15) == 2, 'future crashes do not count'
	assert p.prune_crashes(crashes, 20) == [i64(11), i64(19)], 'old crashes are dropped'
}

fn test_crash_notes_reset_on_a_clean_exit() {
	p := small_policy()
	mut s := State{}
	note_crash(mut s, p, 100)
	note_crash(mut s, p, 101)
	assert s.attempts == 2, '${s.attempts}'
	assert s.crashes.len == 2, '${s.crashes.len}'
	note_clean_exit(mut s)
	assert s.attempts == 0, 'a clean exit ends the streak'
	assert s.crashes.len == 0, 'old crashes must not survive the reset'
}

fn test_probe_policy_is_cadenced_and_needs_consecutive_failures() {
	p := small_policy()
	mut s := State{}
	assert p.probe_due(s, 100), 'a never-probed child is due immediately'
	note_failed_probe(mut s, 100)
	assert !p.unhealthy(s), 'one failure is not a verdict'
	assert !p.probe_due(s, 129), 'a probe before the interval is not due'
	assert p.probe_due(s, 130), 'the interval is inclusive'
	note_failed_probe(mut s, 130)
	assert !p.unhealthy(s), 'two failures are still below the limit'
	note_failed_probe(mut s, 160)
	assert p.unhealthy(s), 'three consecutive failures are unhealthy'
	note_ok_probe(mut s, 190)
	assert !p.unhealthy(s), 'one success clears the streak'
}

fn test_decide_allows_a_restart_with_a_bounded_delay() {
	p := small_policy()
	mut s := State{}
	d := p.decide(s, 1000, 7)
	assert d.restart, d.reason
	assert d.delay_ms >= 80 && d.delay_ms <= 120, 'first-attempt delay: ${d.delay_ms}'
	note_crash(mut s, p, 1000)
	assert p.decide(s, 1001, 8).restart, 'the first crash may be restarted'
}

fn test_decide_stops_at_the_restart_cap() {
	p := small_policy()
	mut s := State{}
	note_crash(mut s, p, 1000)
	note_crash(mut s, p, 1001)
	assert p.decide(s, 1002, 9).restart, 'the second crash is still within the cap'
	note_crash(mut s, p, 1002)
	d := p.decide(s, 1003, 10)
	assert !d.restart, 'a third consecutive crash exceeds max_restarts'
	assert d.reason == 'guard: restart limit reached', d.reason
	assert d.delay_ms == 0, 'a rejected decision must not carry a delay'
}

fn test_decide_stops_at_the_windowed_crash_threshold() {
	p := rules(100, 1000, 20, 9, 2, 60, 30, 3)
	mut s := State{}
	note_crash(mut s, p, 100)
	note_crash(mut s, p, 101)
	assert decide_reason(p, s, 102, 11) == 'guard: crash threshold reached', 'two crashes in the window stop the loop'
	// Old crashes age out: the same streak is allowed again after the window.
	assert p.decide(s, 200, 12).restart, 'an old burst must not block a later restart'
}

fn test_decide_refuses_an_unhealthy_child_and_a_broken_policy() {
	p := small_policy()
	mut s := State{}
	for i := 0; i < 3; i++ {
		note_failed_probe(mut s, i * 30)
	}
	assert decide_reason(p, s, 100, 13) == 'guard: child is unhealthy', 'probe failures outrank restarts'
	bad := rules(0, 1000, 20, 2, 10, 60, 30, 3)
	assert decide_reason(bad, State{}, 100, 13) == 'guard: invalid policy', 'a broken policy never restarts'
}

fn test_command_copies_argv_and_rejects_bad_tokens() {
	mut argv := ['fluxdl.exe', 'download', 'https://example.test/a.bin']
	cmd := command(argv) or { panic(err.msg()) }
	assert cmd == argv, '${cmd}'
	argv[0] = 'changed.exe'
	assert cmd[0] == 'fluxdl.exe', 'command must own its copy of argv'
	assert command_error([]) == 'guard: no child command'
	assert command_error(['']) == 'guard: empty argument 0'
	bad := 'a' + u8(0).ascii_str() + 'b'
	assert command_error(['fluxdl.exe', bad]) == 'guard: NUL in argument 1'
}

fn test_command_refuses_shell_interpreters() {
	for argv in [
		['cmd.exe', '/c', 'dir']
		['C:\\Windows\\System32\\cmd.exe', 'dir']
		['/bin/sh', '-c', 'echo hi']
		['powershell.exe', '-Command', 'Write-Output hi'],
	] {
		assert command_error(argv) == 'guard: shell command is not allowed', '${argv}'
	}
	cmd := command(['fluxdl.exe', 'download']) or { panic(err.msg()) }
	assert cmd.len == 2, '${cmd}'
}

fn test_child_args_requires_the_separator() {
	cmd := child_args(['--', 'fluxdl.exe', 'serve', '--addr', '127.0.0.1:9009']) or {
		panic(err.msg())
	}
	assert cmd == ['fluxdl.exe', 'serve', '--addr', '127.0.0.1:9009'], '${cmd}'
	assert child_error([]) == 'guard: expected -- before the child command'
	assert child_error(['fluxdl.exe']) == 'guard: expected -- before the child command'
	assert child_error(['--']) == 'guard: no child command'
}
