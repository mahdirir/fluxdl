// guard.v - opt-in, host-owned supervision of a child process.
//
// fluxdl does not own a supervisor: the host (Fluxget) does. This module gives
// that host two things - pure rules it can apply and inspect without a clock or
// a process, and a Guard that runs a child through os.exec's array form. The
// array form is the only spawn path; no string is ever handed to a shell.
//
// Every policy function takes the clock value from its caller. There is no
// `time` import here, so `v test guard` is deterministic and offline, and a
// host can drive the same rules from a monotonic clock or from a test tick.
module guard

import os

pub const default_base_ms = 1000
pub const default_max_ms = 30000
pub const default_jitter_ms = 250
pub const default_max_restarts = 5
pub const default_crash_threshold = 3
pub const default_crash_window_s = 60
pub const default_probe_interval_s = 30
pub const default_unhealthy_after = 3

// Policy is the whole supervisor configuration. A zero field is a typo, not
// "unlimited": an unbounded retry loop is never a safe default.
pub struct Policy {
pub:
	base_delay_ms    int = default_base_ms
	max_delay_ms     int = default_max_ms
	jitter_ms        int = default_jitter_ms
	max_restarts     int = default_max_restarts
	crash_threshold  int = default_crash_threshold
	crash_window_s   int = default_crash_window_s
	probe_interval_s int = default_probe_interval_s
	unhealthy_after  int = default_unhealthy_after
}

// default_policy returns a usable, bounded policy.
pub fn default_policy() Policy {
	return Policy{
		base_delay_ms:    default_base_ms
		max_delay_ms:     default_max_ms
		jitter_ms:        default_jitter_ms
		max_restarts:     default_max_restarts
		crash_threshold:  default_crash_threshold
		crash_window_s:   default_crash_window_s
		probe_interval_s: default_probe_interval_s
		unhealthy_after:  default_unhealthy_after
	}
}

// valid reports whether every limit is usable. Jitter may not exceed the base
// delay: otherwise the lower bound of a first-attempt delay would be negative
// and would have to be clamped, which hides a bad configuration.
pub fn (p &Policy) valid() bool {
	return p.base_delay_ms > 0 && p.max_delay_ms >= p.base_delay_ms && p.jitter_ms >= 0
		&& p.jitter_ms <= p.base_delay_ms && p.max_restarts > 0 && p.crash_threshold > 0
		&& p.crash_window_s > 0 && p.probe_interval_s > 0 && p.unhealthy_after > 0
}

// backoff_ms is the exponential delay for a crash count, before jitter. The
// attempt is clamped by the cap, so a large count cannot overflow an i64.
pub fn (p &Policy) backoff_ms(attempt int) int {
	if attempt <= 0 {
		return p.base_delay_ms
	}
	mut delay := i64(p.base_delay_ms)
	mut i := 0
	for i < attempt && delay < i64(p.max_delay_ms) {
		delay *= 2
		i++
	}
	if delay > i64(p.max_delay_ms) {
		return p.max_delay_ms
	}
	return int(delay)
}

const mix_prime = i64(2654435761)

// jitter_offset is a deterministic value in [-jitter, jitter]. The caller
// supplies `tick`; the module never reads a clock or a PRNG, so the same tick
// always yields the same schedule. Consecutive ticks still spread out because
// the multiplicative hash avoids a small repeating period.
fn jitter_offset(jitter int, tick i64) int {
	if jitter <= 0 {
		return 0
	}
	mixed := (tick * mix_prime) & 0x7fffffff
	span := i64(jitter) * 2 + 1
	return int(mixed % span) - jitter
}

// delay_ms is the actual wait before a restart: exponential backoff plus a
// bounded jitter, clamped to [0, max_delay_ms]. The jitter bound is absolute,
// not a percentage, so a cap near max_delay_ms cannot push the wait past it.
pub fn (p &Policy) delay_ms(attempt int, tick i64) int {
	backoff := p.backoff_ms(attempt)
	raw := i64(backoff) + i64(jitter_offset(p.jitter_ms, tick))
	if raw < 0 {
		return 0
	}
	if raw > i64(p.max_delay_ms) {
		return p.max_delay_ms
	}
	return int(raw)
}

// recent_crashes counts crash timestamps in the half-open window
// (now_s - crash_window_s, now_s]. Old crashes do not keep a recovered child
// from being restarted later.
pub fn (p &Policy) recent_crashes(crashes []i64, now_s i64) int {
	floor := now_s - i64(p.crash_window_s)
	mut n := 0
	for t in crashes {
		if t > floor && t <= now_s {
			n++
		}
	}
	return n
}

// prune_crashes returns only the in-window timestamps, so a long-running
// host's crash list cannot grow without bound.
pub fn (p &Policy) prune_crashes(crashes []i64, now_s i64) []i64 {
	floor := now_s - i64(p.crash_window_s)
	mut out := []i64{}
	for t in crashes {
		if t > floor && t <= now_s {
			out << t
		}
	}
	return out
}

// State is the caller-owned supervision state. It holds no handles and opens
// nothing; every transition below is pure.
pub struct State {
pub mut:
	// attempts counts consecutive crashes since the last clean exit. Crashes
	// are pruned to the policy window before being counted again.
	attempts      int
	crashes       []i64
	failed_probes int
	// last_probe_s is -1 until the first probe, so a host that has never
	// probed is not treated as "due at time zero" twice.
	last_probe_s i64 = -1
}

// note_crash records a crash at a caller-supplied second and bumps the streak.
pub fn note_crash(mut s State, p Policy, now_s i64) {
	s.crashes = p.prune_crashes(s.crashes, now_s)
	s.crashes << now_s
	s.attempts++
}

// note_clean_exit resets the streak: a child that finished normally has not
// been crashing.
pub fn note_clean_exit(mut s State) {
	s.attempts = 0
	s.crashes.clear()
	s.failed_probes = 0
	s.last_probe_s = -1
}

// note_failed_probe and note_ok_probe implement the unhealthy policy. Only
// consecutive failures count; one success clears the streak.
pub fn note_failed_probe(mut s State, now_s i64) {
	s.failed_probes++
	s.last_probe_s = now_s
}

pub fn note_ok_probe(mut s State, now_s i64) {
	s.failed_probes = 0
	s.last_probe_s = now_s
}

// probe_due reports whether a health probe should run at now_s. The caller
// passes the second; nothing here reads a clock.
pub fn (p &Policy) probe_due(s State, now_s i64) bool {
	if s.last_probe_s < 0 {
		return true
	}
	return now_s - s.last_probe_s >= i64(p.probe_interval_s)
}

// unhealthy reports whether the consecutive failed probes passed the limit.
pub fn (p &Policy) unhealthy(s State) bool {
	return s.failed_probes >= p.unhealthy_after
}

// Decision is the restart decision a host applies. `reason` is always a fixed
// string: it is safe to log without interpolating untrusted child output.
pub struct Decision {
pub:
	restart  bool
	delay_ms int
	reason   string
}

// decide combines the restart rules in one pure function: an invalid policy,
// an unhealthy child, too many crashes in the window, or too many consecutive
// crashes all stop the loop. A restart carries an already-jittered delay.
pub fn (p &Policy) decide(s State, now_s i64, tick i64) Decision {
	if !p.valid() {
		return Decision{ reason: 'guard: invalid policy' }
	}
	if p.unhealthy(s) {
		return Decision{ reason: 'guard: child is unhealthy' }
	}
	if p.recent_crashes(s.crashes, now_s) >= p.crash_threshold {
		return Decision{ reason: 'guard: crash threshold reached' }
	}
	if s.attempts > p.max_restarts {
		return Decision{ reason: 'guard: restart limit reached' }
	}
	return Decision{
		restart:  true
		delay_ms: p.delay_ms(s.attempts, tick)
		reason:   'guard: restart'
	}
}

// command validates and copies an argv before os.exec sees it. The array form
// does not invoke a shell, but a host could still put `cmd.exe` or `sh` in
// argv[0], so shell interpreters are refused outright - there is no shell
// between the host and the supervised child.
pub fn command(argv []string) ![]string {
	if argv.len == 0 {
		return error('guard: no child command')
	}
	mut out := []string{len: argv.len}
	for i, a in argv {
		if a == '' {
			return error('guard: empty argument ${i}')
		}
		for c in a {
			if c == 0 {
				return error('guard: NUL in argument ${i}')
			}
		}
		out[i] = a
	}
	if is_shell(exe_name(out[0])) {
		return error('guard: shell command is not allowed')
	}
	return out
}

// child_args strips the CLI's `--` separator and validates the rest. main.v
// passes the tail of `fluxdl guard -- <child args>` straight to it.
pub fn child_args(args []string) ![]string {
	if args.len == 0 || args[0] != '--' {
		return error('guard: expected -- before the child command')
	}
	return command(args[1..])
}

fn exe_name(raw string) string {
	mut cut := -1
	for i, c in raw {
		if c == `/` || c == u8(92) {
			cut = i
		}
	}
	name := if cut >= 0 { raw[cut + 1..] } else { raw }
	lower := name.to_lower()
	if lower.ends_with('.exe') {
		return lower[..lower.len - 4]
	}
	return lower
}

fn is_shell(name string) bool {
	return name in ['cmd', 'sh', 'bash', 'zsh', 'dash', 'ksh', 'fish', 'powershell', 'pwsh']
}

// Clock and Sleeper are supplied by the host. Keeping them out of this module
// means neither a test nor a library importer can accidentally start a timer
// or read a clock; main.v is the one place that binds them to `time`.
pub interface Clock {
	unix_s() i64
}

pub interface Sleeper {
	sleep_ms(ms int)
}

// Guard owns one child command and its policy. It never starts anything on
// construction: only supervise() calls os.exec, and only a CLI command calls
// supervise().
pub struct Guard {
pub:
	policy Policy
	argv   []string
pub mut:
	state State
}

pub fn new(policy Policy, argv []string) !Guard {
	if !policy.valid() {
		return error('guard: invalid policy')
	}
	cmd := command(argv)!
	return Guard{
		policy: policy
		argv:   cmd
		state:  State{}
	}
}

// spawn runs the child once with os.exec's array form and returns its exit
// code. It deliberately does not return the child's output: untrusted bytes
// from a supervised process must not be echoed into a host's log.
pub fn (mut g Guard) spawn() int {
	res := os.exec(g.argv)
	return res.exit_code
}

// supervise runs the child and restarts it according to the policy. The host
// supplies the clock and the sleeper; probe results are fed in with
// note_failed_probe / note_ok_probe between spawns. A zero exit ends the loop,
// and a rejected decision returns the last exit code without spawning again.
pub fn (mut g Guard) supervise(clock Clock, sleeper Sleeper) int {
	mut last := -1
	for {
		now := clock.unix_s()
		last = g.spawn()
		if last == 0 {
			note_clean_exit(mut g.state)
			return 0
		}
		note_crash(mut g.state, g.policy, clock.unix_s())
		decision := g.policy.decide(g.state, clock.unix_s(), now)
		if !decision.restart {
			return last
		}
		sleeper.sleep_ms(decision.delay_ms)
	}
}
