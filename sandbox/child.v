// child.v - the self-contained sandbox process boundary.
//
// sandbox.v defines the policy, process_runner.v defines how an embedder hands
// bytes to a child it owns. This file is the child itself: fluxdl can now ship
// one binary and run `fluxdl sandbox-child --kind <kind>` instead of requiring
// the embedder to provide a parser process.
//
// run_child does three things and nothing else:
//
//   1. gate the raw job against the default policy (size, count, kind);
//   2. decode metainfo inside this process and reject any file path the policy
//      would not allow on disk - rejection is reported, never silently fixed;
//   3. emit the canonical bencode from torrent.encode, dropping fields outside
//      the safe subset.
//
// It never writes a file, opens a socket, starts a process or reads a clock.
// The only I/O a caller performs is feeding stdin and reading stdout, and both
// happen in main.v (or in ProcessRunner), never here.
//
// The argv helper is pure as well: it validates the job and returns the exact
// tokens a caller must pass after the executable. Input is hex-encoded so an
// opt-in test can drive the child with os.exec, which has no stdin channel;
// production keeps raw bytes on stdin and omits --input.

module sandbox

import encoding.hex
import fluxdl.torrent

// The flag the CLI must recognise. Kept as a constant so main.v and tests
// cannot drift apart on spelling.
pub const input_flag = '--input'

// child_argv validates a job and returns the argv tail that invokes it:
// ['sandbox-child', '--kind', kind, '--input', <hex>]. The caller prepends the
// executable path it owns. No shell is involved and no raw byte reaches a
// token: hex is ASCII, so NUL, newlines and quotes cannot be injected.
//
// It is pure - gate() and hex.encode() are the only calls it makes.
pub fn child_argv(job Job) ![]string {
	gate(job)!
	mut argv := []string{cap: 5}
	argv << 'sandbox-child'
	argv << '--kind'
	argv << job.kind
	argv << input_flag
	argv << hex.encode(job.input, hex.EncodeParams{})
	return argv
}

// run_child is the in-process half of the boundary. It produces exactly the
// bytes a caller would receive from `fluxdl sandbox-child --kind <kind>`, so
// tests can exercise the whole policy offline and only opt into a real spawn
// when they want to prove the argv wiring.
pub fn run_child(kind string, input []u8) ![]u8 {
	job := Job{
		kind:   kind
		input:  input
		policy: default_policy()
	}
	gate(job)!
	policy := default_policy()
	match kind {
		kind_metainfo, kind_metadata {
			meta := torrent.parse(input) or {
				return error('sandbox child: invalid metainfo: ${err.msg()}')
			}
			// A name is itself a relative path in a single-file torrent, so it
			// is checked as well as the file table. Count and paths are checked
			// separately: folding the name into the list would make a torrent
			// with exactly max_files files fail for the wrong reason.
			if !policy.allows_relative_path(meta.name) {
				return error('sandbox child: unsafe name in metainfo')
			}
			mut paths := []string{cap: meta.files.len}
			for file in meta.files {
				paths << file.path
			}
			if !policy.allows_file_paths(paths) {
				return error('sandbox child: unsafe file path in metainfo')
			}
			return torrent.encode(&meta) or {
				return error('sandbox child: cannot encode metainfo: ${err.msg()}')
			}
		}
		kind_peer_frame {
			// A peer frame is not metainfo. Normalising its bencode still
			// strips non-canonical integers and dictionary order without ever
			// interpreting a file path or opening a connection.
			value := torrent.decode(input) or {
				return error('sandbox child: invalid peer frame: ${err.msg()}')
			}
			return torrent.encode_value(value)
		}
		else {
			return error('sandbox child: unknown job kind')
		}
	}
}
