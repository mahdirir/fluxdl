module sandbox

import encoding.hex
import fluxdl.torrent
import os

// By default these tests call run_child in-process. Only the two tests at the
// bottom spawn anything, and only when FLUXDL_LIVE_SANDBOX_CHILD names the
// fluxdl executable to self-spawn. No test opens a socket or writes a file.

const child_single = 'd8:announce14:http://tracker4:infod6:lengthi4e4:name5:a.bin12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxee'

fn traversal_metainfo() []u8 {
	mut entry := map[string]torrent.BValue{}
	entry['length'] = torrent.BValue(i64(1))
	mut parts := []torrent.BValue{}
	parts << torrent.BValue('..')
	parts << torrent.BValue('evil.iso')
	entry['path'] = torrent.BValue(parts)
	mut files := []torrent.BValue{}
	files << torrent.BValue(entry)
	return info_with(torrent.BValue('bundle'), torrent.BValue(files), i64(0))
}

fn name_traversal_metainfo() []u8 {
	return info_with(torrent.BValue('../escape'), none_value(), i64(4))
}

fn none_value() torrent.BValue {
	return torrent.BValue([]torrent.BValue{})
}

fn info_with(name torrent.BValue, files torrent.BValue, length i64) []u8 {
	mut info := map[string]torrent.BValue{}
	info['name'] = name
	info['piece length'] = torrent.BValue(i64(4))
	info['pieces'] = torrent.BValue('xxxxxxxxxxxxxxxxxxxx')
	if length > 0 {
		info['length'] = torrent.BValue(length)
	}
	// An empty list is a harmless stand-in for "no file table": parse() reads
	// a list of dictionaries and ignores any non-dictionary entry.
	info['files'] = files
	mut root := map[string]torrent.BValue{}
	root['announce'] = torrent.BValue('http://tracker')
	root['info'] = torrent.BValue(info)
	return torrent.encode_value(torrent.BValue(root))
}

fn child_error(kind string, input []u8) string {
	run_child(kind, input) or { return err.msg() }
	return ''
}

fn child_job(input []u8) Job {
	return Job{ kind: kind_metainfo, input: input, policy: default_policy() }
}

fn live_child() string {
	return os.getenv('FLUXDL_LIVE_SANDBOX_CHILD')
}

fn test_run_child_emits_canonical_metainfo_without_spawning() {
	out := run_child(kind_metainfo, child_single.bytes()) or { panic(err.msg()) }
	assert out.bytestr() == child_single, out.bytestr()
	again := torrent.parse(out) or { panic(err.msg()) }
	assert again.name == 'a.bin', again.name
	assert again.length == 4, '${again.length}'
}

fn test_run_child_rejects_a_parent_traversal_in_a_file_path() {
	raw := traversal_metainfo()
	// The metainfo is well-formed: the policy, not the decoder, must reject it.
	meta := torrent.parse(raw) or { panic(err.msg()) }
	assert meta.files.len == 1, '${meta.files.len}'
	msg := child_error(kind_metainfo, raw)
	assert msg.contains('unsafe file path'), msg
}

fn test_run_child_rejects_a_parent_traversal_in_the_name() {
	msg := child_error(kind_metainfo, name_traversal_metainfo())
	assert msg.contains('unsafe name'), msg
}

fn test_run_child_rejects_malformed_metainfo_and_bad_kinds() {
	bad_kind := child_error('anything', child_single.bytes())
	assert bad_kind.contains('unknown job kind'), bad_kind
	empty := child_error(kind_metainfo, []u8{})
	assert empty.contains('empty untrusted input'), empty
	bad_meta := child_error(kind_metainfo, 'not bencode'.bytes())
	assert bad_meta.contains('invalid metainfo'), bad_meta
}

fn test_run_child_canonicalises_a_peer_frame() {
	out := run_child(kind_peer_frame, 'd1:zi0003e1:a1:Ae'.bytes()) or { panic(err.msg()) }
	assert out.bytestr() == 'd1:a1:A1:zi3ee', out.bytestr()
}

fn test_child_argv_is_pure_and_carries_only_hex_input() {
	input := child_single.bytes()
	job := child_job(input)
	argv := child_argv(job) or { panic(err.msg()) }
	assert argv.len == 5, '${argv.len}'
	assert argv[0] == 'sandbox-child', argv[0]
	assert argv[1] == '--kind', argv[1]
	assert argv[2] == kind_metainfo, argv[2]
	assert argv[3] == input_flag, argv[3]
	decoded := hex.decode(argv[4]) or { panic(err.msg()) }
	assert decoded == input, 'hex input did not round trip'
	// Nothing in argv may contain a raw untrusted byte or a shell operator.
	for arg in argv {
		for c in arg.bytes() {
			assert c >= 0x20 && c < 0x7f, 'a non-ASCII byte reached argv'
		}
	}
}

fn test_child_argv_gates_before_building_argv() {
	oversized := Job{
		kind:   kind_metainfo
		input:  []u8{len: default_policy().max_metainfo_bytes + 1}
		policy: default_policy()
	}
	child_argv(oversized) or {
		assert err.msg().contains('metainfo exceeds policy'), err.msg()
		return
	}
	assert false, 'an oversized job must not become a child command'
}

// Opt-in only. FLUXDL_LIVE_SANDBOX_CHILD must be the absolute path of the
// fluxdl executable that implements `sandbox-child`; with it unset nothing is
// spawned. os.exec has no stdin channel, so the pure argv helper carries the
// bytes as hex for this one test - production uses stdin via ProcessRunner.
fn test_live_child_self_spawn_when_configured() {
	exe := live_child()
	if exe == '' {
		return
	}
	input := child_single.bytes()
	argv := child_argv(child_job(input)) or { panic(err.msg()) }
	mut full := [exe]
	full << argv
	res := os.exec(full)
	want := run_child(kind_metainfo, input) or { panic(err.msg()) }
	assert res.exit_code == 0, 'child failed: ${res.output}'
	assert res.output == want.bytestr(), 'child output differs from run_child: ${res.output}'
}

// The same spawn, but with a traversal. It must fail in the child even though
// it arrived as valid bencode and passed the size gate.
fn test_live_child_rejects_traversal_when_configured() {
	exe := live_child()
	if exe == '' {
		return
	}
	argv := child_argv(child_job(traversal_metainfo())) or { panic(err.msg()) }
	mut full := [exe]
	full << argv
	res := os.exec(full)
	assert res.exit_code != 0, 'the child accepted a ../ path'
	assert res.output.contains('unsafe file path'), res.output
}
