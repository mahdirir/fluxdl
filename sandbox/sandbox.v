// sandbox.v - the capability boundary for parsing untrusted swarm data.
//
// A true OS process sandbox cannot live inside a library: the thing that needs
// containing is the process that calls it. This module supplies the two halves
// an embedder such as Fluxget needs:
//
//   * Policy - pure size, count and path rules a caller can check before any
//     untrusted byte is decoded; and
//   * Runner - an interface the embedder implements to hand a Job to a child
//     process with no access to the user's files.
//
// This module never starts a process, opens a socket or writes a file.
// dispatch() gates a job and then calls the injected Runner. That keeps every
// rule testable offline: a hostile .torrent or peer frame is rejected before a
// decoder, or a child process, ever sees it.

module sandbox

// Job kinds. A job is named so the embedder can choose the right child entry
// point; the name is not trusted input.
pub const kind_metainfo = 'metainfo'
pub const kind_metadata = 'metadata'
pub const kind_peer_frame = 'peer_frame'

// The default byte caps match the ceilings the torrent package already puts
// on peer frames and ut_metadata. File count and path depth are conservative
// new ceilings for paths that arrive inside a metainfo dictionary.
pub const default_max_metainfo_bytes = 16 * 1024 * 1024
pub const default_max_peer_frame_bytes = 1024 * 1024
pub const default_max_files = 1024
pub const default_max_path_depth = 16

pub struct Policy {
pub:
	max_metainfo_bytes   int
	max_peer_frame_bytes int
	max_files            int
	max_path_depth       int
	// output_root is an anchored, canonical directory. It is required by
	// allows_output_path, but a parse-only Job does not need one: an empty
	// root means "no output path is allowed", never "any output path is".
	output_root string
}

// default_policy returns a usable parsing policy. The output root is left
// empty on purpose: only the embedder knows which directory the user picked.
pub fn default_policy() Policy {
	return Policy{
		max_metainfo_bytes:   default_max_metainfo_bytes
		max_peer_frame_bytes: default_max_peer_frame_bytes
		max_files:            default_max_files
		max_path_depth:       default_max_path_depth
		output_root:          ''
	}
}

// valid reports whether the numeric caps are usable. Zero is a typo in the
// policy, not "unlimited": an unbounded limit is never a safe default.
pub fn (p &Policy) valid() bool {
	return p.max_metainfo_bytes > 0 && p.max_peer_frame_bytes > 0 && p.max_files > 0 && p.max_path_depth > 0
}

pub fn (p &Policy) allows_metainfo_bytes(n int) bool {
	return n >= 0 && n <= p.max_metainfo_bytes
}

pub fn (p &Policy) allows_peer_frame_bytes(n int) bool {
	return n >= 0 && n <= p.max_peer_frame_bytes
}

pub fn (p &Policy) allows_file_count(n int) bool {
	return n >= 0 && n <= p.max_files
}

pub fn (p &Policy) allows_path_depth(depth int) bool {
	return depth > 0 && depth <= p.max_path_depth
}

// allows_relative_path validates a path taken from untrusted metainfo. It
// rejects instead of sanitising: silently turning `../etc/passwd` into
// `etc/passwd` would hide the attempt from the caller that must report it.
pub fn (p &Policy) allows_relative_path(rel string) bool {
	parts := split_relative(rel) or { return false }
	if !p.allows_path_depth(parts.len) {
		return false
	}
	for part in parts {
		if !safe_component(part) {
			return false
		}
	}
	return true
}

// allows_file_paths checks both the file count and every path in a metainfo
// file list, so one hostile entry cannot slip past the aggregate cap.
pub fn (p &Policy) allows_file_paths(paths []string) bool {
	if !p.allows_file_count(paths.len) {
		return false
	}
	for path in paths {
		if !p.allows_relative_path(path) {
			return false
		}
	}
	return true
}

// allows_output_path checks an anchored, canonical path the embedder is about
// to write. Comparison is component-wise after normalising separators, so
// `/data` does not contain `/database`. This is lexical only: the caller must
// resolve symlinks and case (os.real_path does the former) before calling.
pub fn (p &Policy) allows_output_path(path string) bool {
	if p.output_root == '' || !anchored(p.output_root) || !anchored(path) {
		return false
	}
	root := anchored_components(p.output_root) or { return false }
	cand := anchored_components(path) or { return false }
	// The root itself is a directory, not an output file.
	if cand.len <= root.len {
		return false
	}
	for i, part in root {
		if cand[i] != part {
			return false
		}
	}
	mut suffix := []string{}
	for part in cand[root.len..] {
		suffix << part
	}
	return p.allows_relative_path(suffix.join('/'))
}

// split_relative is strict about separators: an empty part means a leading,
// doubled or trailing separator, all of which are rejected here. That is what
// keeps absolute paths, drive letters and UNC prefixes out of metainfo paths.
fn split_relative(raw string) ?[]string {
	if raw == '' {
		return none
	}
	mut out := []string{}
	mut cur := []u8{}
	for c in raw {
		if c == `/` || c == `\\` {
			if cur.len == 0 {
				return none
			}
			out << cur.bytestr()
			cur = []u8{}
		} else {
			cur << c
		}
	}
	if cur.len == 0 {
		return none
	}
	out << cur.bytestr()
	return out
}

fn safe_component(part string) bool {
	if part == '' || part == '.' || part == '..' {
		return false
	}
	for c in part {
		if c < 0x20 || c == 0x7f {
			return false
		}
		// ':' covers drive prefixes and NTFS alternate data streams; the rest
		// are characters Windows refuses in a filename.
		if c == `:` || c == `*` || c == `?` || c == `"` || c == `<` || c == `>` || c == `|` {
			return false
		}
	}
	return true
}

fn ascii_letter(c u8) bool {
	return (c >= `A` && c <= `Z`) || (c >= `a` && c <= `z`)
}

fn anchored(s string) bool {
	if s.len == 0 {
		return false
	}
	return s[0] == `/` || s[0] == `\\` || (s.len >= 2 && s[1] == `:` && ascii_letter(s[0]))
}

// anchored_components drops empty separator runs, so trailing slashes and
// doubled separators in a root or a caller-supplied path normalise away.
fn anchored_components(raw string) ?[]string {
	mut out := []string{}
	mut cur := []u8{}
	for c in raw {
		if c == `/` || c == `\\` {
			if cur.len > 0 {
				out << cur.bytestr()
				cur = []u8{}
			}
		} else {
			cur << c
		}
	}
	if cur.len > 0 {
		out << cur.bytestr()
	}
	if out.len == 0 {
		return none
	}
	return out
}

// Job is one untrusted parse request. `input` is raw swarm data that has not
// been decoded: the gate runs before any decoder sees it.
pub struct Job {
pub:
	kind   string
	input  []u8
	policy Policy
}

// Runner is the process-level boundary. An implementation copies Job.input to
// a child with no access to the user's files and returns the parsed bytes.
// fluxdl deliberately ships no Runner: a library that could spawn its own
// sandbox would just be an unsandboxed library with extra steps.
pub interface Runner {
	run(job Job) ![]u8
}

// gate applies a policy to a job without executing it.
pub fn gate(job Job) ! {
	p := job.policy
	if !p.valid() {
		return error('sandbox: policy has a non-positive limit')
	}
	if job.input.len == 0 {
		return error('sandbox: empty untrusted input')
	}
	match job.kind {
		kind_metainfo, kind_metadata {
			// ut_metadata pieces are metainfo bytes from a peer, so they take
			// the same ceiling as a .torrent file.
			if !p.allows_metainfo_bytes(job.input.len) {
				return error('sandbox: metainfo exceeds policy')
			}
		}
		kind_peer_frame {
			if !p.allows_peer_frame_bytes(job.input.len) {
				return error('sandbox: peer frame exceeds policy')
			}
		}
		else {
			return error('sandbox: unknown job kind')
		}
	}
}

// dispatch gates the job, then hands it to the embedder's Runner. No gate, no
// run: a caller that skips this function has to explain why in review.
pub fn dispatch(runner Runner, job Job) ![]u8 {
	gate(job)!
	return runner.run(job)
}
