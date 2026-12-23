module sandbox

fn policy_with_root(root string) Policy {
	return Policy{
		max_metainfo_bytes:   8
		max_peer_frame_bytes: 8
		max_files:            3
		max_path_depth:       3
		output_root:          root
	}
}

fn tiny_policy() Policy {
	return policy_with_root('C:/Downloads/fluxdl')
}

fn frame_policy() Policy {
	return Policy{
		max_metainfo_bytes:   4
		max_peer_frame_bytes: 8
		max_files:            3
		max_path_depth:       3
		output_root:          'C:/Downloads/fluxdl'
	}
}

fn zeros(n int) []u8 {
	return []u8{len: n}
}

// gate_error turns a denial into a string so one test can cover several
// rejections without an early `return` skipping the rest of them.
fn gate_error(job Job) string {
	gate(job) or { return err.msg() }
	return ''
}

struct EchoRunner {
pub:
	reply []u8
}

fn (r EchoRunner) run(job Job) ![]u8 {
	_ = job
	return r.reply
}

// run_gated returns the runner's reply and the gate's message. A non-empty
// reply on a denial is proof the runner was reached when it should not be.
fn run_gated(runner Runner, job Job) ([]u8, string) {
	out := dispatch(runner, job) or {
		return []u8{}, err.msg()
	}
	return out, ''
}

fn test_default_policy_matches_the_caps_the_torrent_client_already_enforces() {
	p := default_policy()
	assert p.valid(), 'a shipped default must be usable'
	assert p.max_metainfo_bytes == 16 * 1024 * 1024, 'ut_metadata ceiling: ${p.max_metainfo_bytes}'
	assert p.max_peer_frame_bytes == 1024 * 1024, 'peer frame ceiling: ${p.max_peer_frame_bytes}'
	assert p.max_files == 1024, '${p.max_files}'
	assert p.max_path_depth == 16, '${p.max_path_depth}'
	assert p.output_root == '', 'only the embedder knows the user output directory'
}

fn test_a_zero_limit_is_a_broken_policy_not_unlimited() {
	p := Policy{
		max_metainfo_bytes:   0
		max_peer_frame_bytes: 8
		max_files:            3
		max_path_depth:       3
		output_root:          ''
	}
	assert !p.valid(), 'zero must not mean unlimited'
	assert gate_error(Job{ kind: kind_metainfo, input: zeros(1), policy: p }) == 'sandbox: policy has a non-positive limit', 'a broken policy must not reach a runner'
}

fn test_size_rules_allow_the_cap_and_reject_one_more() {
	p := tiny_policy()
	assert p.allows_metainfo_bytes(8), 'the cap is inclusive'
	assert !p.allows_metainfo_bytes(9), 'one byte over the cap is denied'
	assert !p.allows_metainfo_bytes(-1), 'a negative size is nonsense'
	assert p.allows_peer_frame_bytes(8), 'the frame cap is inclusive'
	assert !p.allows_peer_frame_bytes(9), 'one byte over the frame cap is denied'
	assert p.allows_file_count(3), 'the file cap is inclusive'
	assert !p.allows_file_count(4), 'one more file is denied'
	assert p.allows_path_depth(3), 'depth is inclusive'
	assert !p.allows_path_depth(4), 'a deeper path is denied'
	assert !p.allows_path_depth(0), 'an empty path has no depth'
}

fn test_a_metainfo_path_with_parent_traversal_is_rejected() {
	p := tiny_policy()
	assert p.allows_relative_path('sub/file.iso'), 'an ordinary relative path is fine'
	for bad in ['../file.iso', 'a/../file.iso', 'a/../../file.iso', '/etc/passwd', 'C:/secret',
		'\\\\server\\share', 'a//b', 'a/', './file.iso', 'a/./file.iso', ''] {
		assert !p.allows_relative_path(bad), 'metainfo must not name ${bad}'
	}
}

fn test_a_forbidden_path_character_is_rejected_not_renamed() {
	p := tiny_policy()
	for bad in ['a:stream', 'a|b', 'a*b', 'a?b', 'a"b', 'a<b', 'a>b'] {
		assert !p.allows_relative_path(bad), '${bad} must be rejected outright'
	}
	assert p.allows_relative_path('a [final].iso'), 'ordinary punctuation is still allowed'
}

fn test_path_depth_counts_components() {
	p := tiny_policy()
	assert p.allows_relative_path('a/b/c'), 'three components fit'
	assert !p.allows_relative_path('a/b/c/d'), 'a fourth component is too deep'
}

fn test_an_output_path_must_stay_under_the_root() {
	p := tiny_policy()
	assert p.allows_output_path('C:/Downloads/fluxdl/a/b.iso'), 'inside the root'
	assert p.allows_output_path('C:\\Downloads\\fluxdl\\a.iso'), 'both separators normalise'
	assert !p.allows_output_path('C:/Downloads/fluxdl'), 'the root itself is not a file'
	assert !p.allows_output_path('C:/Downloads/fluxdl-other/a.iso'), 'a prefix is not containment'
	assert !p.allows_output_path('D:/Downloads/fluxdl/a.iso'), 'a different drive is outside'
	assert !p.allows_output_path('a/b.iso'), 'a relative path is not anchored'
	assert !p.allows_output_path('C:/Downloads/fluxdl/../secret.iso'), 'parent traversal is outside'
}

fn test_a_posix_root_uses_the_same_component_rule() {
	p := policy_with_root('/data/out')
	assert p.allows_output_path('/data/out/movie.iso'), 'inside a POSIX root'
	assert !p.allows_output_path('/data/outside/movie.iso'), 'a sibling is not a child'
	assert !p.allows_output_path('/data/out/a/b/c/d.iso'), 'depth still applies under the root'
}

fn test_no_root_means_no_output_path_is_allowed() {
	p := policy_with_root('')
	assert !p.allows_output_path('C:/Downloads/fluxdl/a.iso'), 'an unconfigured root denies everything'
	assert p.valid(), 'parse-only jobs still work without an output root'
}

fn test_file_paths_checks_the_count_and_every_path() {
	p := tiny_policy()
	assert p.allows_file_paths(['a.iso', 'b/c.iso', 'd/e/f.iso']), 'three shallow paths fit'
	assert !p.allows_file_paths(['a.iso', 'b.iso', 'c.iso', 'd.iso']), 'more files than the cap'
	assert !p.allows_file_paths(['a.iso', '../b.iso']), 'one hostile path fails the whole list'
}

fn test_gate_lets_an_in_bounds_job_reach_the_runner() {
	job := Job{ kind: kind_metainfo, input: zeros(3), policy: tiny_policy() }
	out, msg := run_gated(EchoRunner{ reply: [u8(7), u8(8)] }, job)
	assert msg == '', msg
	assert out.len == 2, '${out.len}'
	assert out[0] == u8(7), '${out[0]}'
}

fn test_gate_blocks_an_oversized_metainfo_before_the_runner_runs() {
	job := Job{ kind: kind_metainfo, input: zeros(9), policy: tiny_policy() }
	out, msg := run_gated(EchoRunner{ reply: [u8(7)] }, job)
	assert msg == 'sandbox: metainfo exceeds policy', msg
	assert out.len == 0, 'the runner saw ${out.len} bytes it must never have seen'
}

fn test_gate_applies_the_peer_frame_cap_separately() {
	p := frame_policy()
	large := Job{ kind: kind_peer_frame, input: zeros(9), policy: p }
	out, msg := run_gated(EchoRunner{ reply: [u8(7)] }, large)
	assert msg == 'sandbox: peer frame exceeds policy', msg
	assert out.len == 0, 'an oversized peer frame reached the runner: ${out.len}'
	// Eight bytes fit the frame cap but not the stricter metainfo cap.
	ok := Job{ kind: kind_peer_frame, input: zeros(8), policy: p }
	got, why := run_gated(EchoRunner{ reply: [u8(9)] }, ok)
	assert why == '', why
	assert got[0] == u8(9), '${got[0]}'
}

fn test_metadata_bytes_use_the_metainfo_ceiling() {
	p := frame_policy()
	job := Job{ kind: kind_metadata, input: zeros(5), policy: p }
	out, msg := run_gated(EchoRunner{ reply: [u8(7)] }, job)
	assert msg == 'sandbox: metainfo exceeds policy', msg
	assert out.len == 0, 'ut_metadata bytes bypassed the metainfo cap: ${out.len}'
}

fn test_gate_rejects_unknown_kinds_and_empty_input() {
	p := tiny_policy()
	unknown := Job{ kind: 'anything', input: zeros(1), policy: p }
	assert gate_error(unknown) == 'sandbox: unknown job kind', 'an unknown kind must not run'
	empty := Job{ kind: kind_metainfo, input: []u8{}, policy: p }
	assert gate_error(empty) == 'sandbox: empty untrusted input', 'an empty job must not run'
}
