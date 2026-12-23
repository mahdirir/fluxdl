module sandbox

import os

// These tests never start a process. They exercise the pure command builder,
// the cap arithmetic and the rejection paths that return before spawn. The one
// live test at the bottom is opt-in via FLUXDL_LIVE_SANDBOX_CHILD.

// Each _test.v file is compiled on its own, so these helpers are local rather
// than reusing the ones in sandbox_test.v.
fn runner_policy() Policy {
	return Policy{
		max_metainfo_bytes:   8
		max_peer_frame_bytes: 8
		max_files:            3
		max_path_depth:       3
		output_root:          'C:/Downloads/fluxdl'
	}
}

fn runner_frame_policy() Policy {
	return Policy{
		max_metainfo_bytes:   4
		max_peer_frame_bytes: 8
		max_files:            3
		max_path_depth:       3
		output_root:          'C:/Downloads/fluxdl'
	}
}

fn runner_zeros(n int) []u8 {
	return []u8{len: n}
}

fn runner_job() Job {
	return Job{ kind: kind_metainfo, input: [u8(1), u8(2), u8(3)], policy: runner_policy() }
}

fn command_error(job Job, executable string, extra_argv []string) string {
	build_command(job, executable, extra_argv) or { return err.msg() }
	return ''
}

fn runner_error(r ProcessRunner, job Job) string {
	r.run(job) or { return err.msg() }
	return ''
}

fn test_build_command_uses_an_argument_array_with_the_kind_as_a_flag() {
	job := runner_job()
	argv := build_command(job, 'C:/sandbox/parse-child.exe', ['--strict', '--quiet']) or {
		assert false, err.msg()
		return
	}
	assert argv.len == 5, '${argv.len}'
	assert argv[0] == 'C:/sandbox/parse-child.exe', argv[0]
	assert argv[1] == '--strict', argv[1]
	assert argv[2] == '--quiet', argv[2]
	assert argv[3] == '--kind', argv[3]
	assert argv[4] == kind_metainfo, argv[4]
}

fn test_build_command_never_puts_input_bytes_in_argv() {
	// Bytes that would be dangerous in a shell string: NUL, newline, a pipe
	// and a quote. They must reach the child on stdin, not in any token.
	job := Job{
		kind:   kind_peer_frame
		input:  [u8(0), u8(10), u8(0x7c), u8(0x22), u8(0xd8), u8(0xff)]
		policy: runner_frame_policy()
	}
	argv := build_command(job, '/opt/sandbox/child', []) or {
		assert false, err.msg()
		return
	}
	for arg in argv {
		for b in arg.bytes() {
			assert b != 0 && b != 10 && b != 0x7c && b != 0x22, 'raw byte leaked into argv: ${arg}'
		}
	}
	assert argv[argv.len - 2] == '--kind', 'kind flag missing'
	assert argv[argv.len - 1] == kind_peer_frame, argv[argv.len - 1]
}

fn test_build_command_rejects_all_three_kinds_without_an_extra_flag_value() {
	for kind in [kind_metainfo, kind_metadata, kind_peer_frame] {
		job := Job{ kind: kind, input: runner_zeros(1), policy: runner_policy() }
		argv := build_command(job, 'child', []) or {
			assert false, '${kind}: ${err.msg()}'
			return
		}
		assert argv.len == 3, '${argv.len}'
		assert argv[2] == kind, '${argv[2]}'
	}
}

fn test_build_command_rejects_shell_metacharacters_in_the_executable() {
	job := runner_job()
	for exe in ['', 'child;rm', 'child|tee', 'child&bg', 'child\ntool', 'child\0tool', 'child$(id)',
		'child`id`', 'child>x', 'child< x', 'child"x', "child'x"] {
		assert command_error(job, exe, []) != '', 'an executable must be a plain token: ${exe}'
	}
}

fn test_build_command_rejects_shell_metacharacters_in_extra_argv() {
	job := runner_job()
	for arg in ['', '--x;y', '--x&y', '--x|y', '--x$y', '--x`y', '--x\ny', '--x\0y', '--x>y', '--x<y',
		'--x"y', "--x'y", '--x*y', '--x?y'] {
		assert command_error(job, 'child', [arg]) != '', 'extra argv must be plain: ${arg}'
	}
}

fn test_build_command_accepts_path_characters_that_are_not_shell_operators() {
	job := runner_job()
	argv := build_command(job, 'C:\\Program Files\\sandbox\\child.exe', ['--dir=C:/out']) or {
		assert false, err.msg()
		return
	}
	assert argv[0] == 'C:\\Program Files\\sandbox\\child.exe', argv[0]
	assert argv[1] == '--dir=C:/out', argv[1]
}

fn test_build_command_rejects_unknown_job_kinds() {
	job := Job{ kind: 'anything', input: runner_zeros(1), policy: runner_policy() }
	assert command_error(job, 'child', []) == 'sandbox: cannot build a command for an unknown job kind', 'an unknown kind must not become a flag'
}

fn test_cap_math_never_exceeds_the_maximum() {
	mut out := []u8{}
	assert take_capped(mut out, [u8(1), u8(2), u8(3)], 5) == 3, '${out.len}'
	assert take_capped(mut out, [u8(4), u8(5), u8(6)], 5) == 5, 'a chunk is clipped to the room left'
	assert take_capped(mut out, [u8(7)], 5) == 5, 'a full buffer stays full'
	assert out == [u8(1), u8(2), u8(3), u8(4), u8(5)], 'the first five bytes win'
	assert take_capped(mut out, [u8(9)], 0) == 5, 'a zero cap appends nothing'
}

fn test_runner_configuration_errors_happen_before_a_spawn() {
	job := runner_job()
	no_exe := ProcessRunner{ executable: '', max_output_bytes: 64, timeout_ms: 1000 }
	assert runner_error(no_exe, job) == 'sandbox: child executable is empty or has shell metacharacters', 'no child may start without an executable'
	bad_cap := ProcessRunner{ executable: 'child', max_output_bytes: 0, timeout_ms: 1000 }
	assert runner_error(bad_cap, job) == 'sandbox: process runner output cap must be positive', 'zero is not unlimited'
	bad_timeout := ProcessRunner{ executable: 'child', max_output_bytes: 64, timeout_ms: 0 }
	assert runner_error(bad_timeout, job) == 'sandbox: process runner timeout must be positive', 'a deadline is required'
}

fn test_runner_re_gates_the_job_before_a_spawn() {
	r := ProcessRunner{ executable: 'child', max_output_bytes: 64, timeout_ms: 1000 }
	oversized := Job{ kind: kind_metainfo, input: runner_zeros(9), policy: runner_policy() }
	assert runner_error(r, oversized) == 'sandbox: metainfo exceeds policy', 'run must not bypass the gate'
	empty := Job{ kind: kind_metainfo, input: []u8{}, policy: runner_policy() }
	assert runner_error(r, empty) == 'sandbox: empty untrusted input', 'an empty job must not spawn'
}

// Opt-in only: with FLUXDL_LIVE_SANDBOX_CHILD unset this returns without
// starting anything. The named child should echo its stdin to stdout and exit
// zero; it is supplied by the embedder, not by fluxdl.
fn test_live_process_runner_when_a_child_is_configured() {
	child := os.getenv('FLUXDL_LIVE_SANDBOX_CHILD')
	if child == '' {
		return
	}
	r := ProcessRunner{ executable: child, max_output_bytes: 4096, timeout_ms: 5000 }
	out := r.run(runner_job()) or {
		assert false, 'live sandbox child failed: ${err.msg()}'
		return
	}
	assert out.len <= 4096, '${out.len}'
}
