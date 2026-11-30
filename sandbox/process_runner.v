// process_runner.v - the opt-in, embedder-supplied process boundary.
//
// sandbox.v deliberately ships no Runner: a library that could spawn its own
// sandbox would just be an unsandboxed library with extra steps. This file is
// the other half: a concrete Runner the embedder can install when it has a
// child executable it trusts (a path it owns, never a path from swarm data).
// Nothing here runs unless main.v / rpc constructs a ProcessRunner.
//
// The contract is intentionally narrow:
//   * the child is started from an argv array - there is no shell and no
//     command string, so there is nothing to inject into;
//   * the job's raw input bytes travel only through the child's stdin, never
//     through argv (where NUL bytes and quoting would be a problem);
//   * job.kind is a trusted constant from this module, passed as a flag;
//   * stdout is drained in bounded chunks and never exceeds max_output_bytes;
//   * a wall-clock deadline kills a child that does not answer.
//
// This is the impure process edge of the package: it is reachable only from
// main.v / rpc configuration, never from plan, link, session or a plain
// `v test` run. The pure helpers below (build_command, take_capped) are kept
// separate from the spawn so they can be exercised offline.

module sandbox

import os
import time

pub const default_max_output_bytes = 1024 * 1024
pub const default_timeout_ms = 5000

// ProcessRunner hands a gated Job to a child executable. executable and
// extra_argv are supplied by the embedder (a path and fixed flags); fluxdl
// never ships or discovers a child itself. max_output_bytes and timeout_ms
// must be positive - zero is a typo, not "unlimited".
pub struct ProcessRunner {
pub:
	executable       string
	extra_argv       []string
	max_output_bytes int
	timeout_ms       int
}

// shell_has_meta reports whether byte c is one we refuse to place in a literal
// argv token. Control bytes (NUL, CR, LF, TAB, DEL) cover the injection tricks
// that rely on line breaks or embedded NULs; the rest are the characters a
// shell would act on. Backslash and colon stay allowed because Windows paths
// need them, and spaces are harmless in an argv array.
fn shell_has_meta(c u8) bool {
	if c < 0x20 || c == 0x7f {
		return true
	}
	return c == 0x3b || c == 0x26 || c == 0x7c || c == 0x24 || c == 0x60
		|| c == 0x22 || c == 0x27 || c == 0x3c || c == 0x3e || c == 0x28 || c == 0x29
		|| c == 0x7b || c == 0x7d || c == 0x5b || c == 0x5d || c == 0x2a || c == 0x3f
		|| c == 0x21 || c == 0x23 || c == 0x7e
}

fn safe_arg(s string) bool {
	if s == '' {
		return false
	}
	for c in s {
		if shell_has_meta(c) {
			return false
		}
	}
	return true
}

// build_command assembles the literal argv array for a job. It is pure: no
// process, no socket, no file. The untrusted Job.input is never copied into a
// token - only the trusted kind constant appears, as `--kind <kind>`. The
// caller appends nothing else; the child gets raw bytes on stdin.
pub fn build_command(job Job, executable string, extra_argv []string) ![]string {
	if !safe_arg(executable) {
		return error('sandbox: child executable is empty or has shell metacharacters')
	}
	match job.kind {
		kind_metainfo, kind_metadata, kind_peer_frame {}
		else {
			return error('sandbox: cannot build a command for an unknown job kind')
		}
	}
	mut argv := []string{cap: 3 + extra_argv.len}
	argv << executable
	for arg in extra_argv {
		if !safe_arg(arg) {
			return error('sandbox: extra argv token has shell metacharacters')
		}
		argv << arg
	}
	argv << '--kind'
	argv << job.kind
	return argv
}

// take_capped appends at most (max - out.len) bytes from chunk and returns the
// new length. Keeping the arithmetic in one pure function makes the "never
// over the cap" rule testable without starting a child.
fn take_capped(mut out []u8, chunk []u8, max int) int {
	room := max - out.len
	if room <= 0 || chunk.len == 0 {
		return out.len
	}
	n := if chunk.len < room { chunk.len } else { room }
	out << chunk[..n]
	return out.len
}

// run gates the job again (a caller may skip dispatch), then starts the child
// from the literal argv array. stdin carries the raw job bytes; stdout is
// drained in small reads and clipped at max_output_bytes. Reaching the cap or
// the deadline kills the child so it cannot block forever on a full pipe.
pub fn (r ProcessRunner) run(job Job) ![]u8 {
	gate(job)!
	if r.max_output_bytes <= 0 {
		return error('sandbox: process runner output cap must be positive')
	}
	if r.timeout_ms <= 0 {
		return error('sandbox: process runner timeout must be positive')
	}
	argv := build_command(job, r.executable, r.extra_argv)!

	mut child := os.new_process(r.executable)
	child.set_args(argv[1..])
	child.set_redirect_stdio()
	child.run()
	if job.input.len > 0 {
		child.stdin_write(job.input.bytestr())
	}

	mut out := []u8{}
	deadline := time.now().unix_milli() + i64(r.timeout_ms)
	for {
		if time.now().unix_milli() >= deadline {
			child.signal_kill()
			child.wait()
			child.close()
			return error('sandbox: child exceeded the timeout')
		}
		chunk := child.stdout_read()
		if chunk.len > 0 {
			take_capped(mut out, chunk.bytes(), r.max_output_bytes)
		}
		if out.len >= r.max_output_bytes {
			break
		}
		if !child.is_alive() {
			// The child closed stdout; drain anything still buffered once.
			for {
				tail := child.stdout_read()
				if tail.len == 0 {
					break
				}
				take_capped(mut out, tail.bytes(), r.max_output_bytes)
				if out.len >= r.max_output_bytes {
					break
				}
			}
			break
		}
		time.sleep(time.millisecond)
	}
	// A child we stopped reading from early may still be writing; kill it
	// rather than letting wait() block on a full pipe.
	if child.is_alive() && out.len >= r.max_output_bytes {
		child.signal_kill()
	}
	child.wait()
	code := child.code
	child.close()
	if code != 0 {
		return error('sandbox: child exited with code ${code}')
	}
	return out
}
