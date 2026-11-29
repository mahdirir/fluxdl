// main.v - the fluxdl CLI.
//
// Two kinds of command live here. `plan`, `session` and `suggest` are pure and
// exist to make the engine's arithmetic inspectable without a network.
// `download` and `serve` are the real engine, and are thin calls into
// transfer and rpc - a CLI that also holds logic is a CLI
// that cannot be tested by vlib's test runner.
module main

import os
import fluxdl.config
import fluxdl.link
import fluxdl.metalink
import fluxdl.plan
import fluxdl.rpc
import fluxdl.torrent
import fluxdl.transports
import fluxdl.session
import fluxdl.transfer
import fluxdl.util

fn usage() {
	print('fluxdl ${rpc.version} - a download engine in pure V

  fluxdl plan <url> <bytes> [connections] [min-segment]
      Print the byte ranges a download of <bytes> would fetch.

  fluxdl session <path>
      Read a session file and print what came back, and how many lines were
      lost to corruption.

  fluxdl suggest <url>
      Print the folder a URL implies.

  fluxdl download <url> [-d dir] [-o name] [-x connections] [--min-segment bytes]
      Fetch a URL with N ranges, writing one file. Resumes from the bytes
      already on disk.

  fluxdl torrent <path> [-d dir]
      Download a .torrent over HTTP trackers and the peer wire protocol.

  fluxdl seed <path> [-d dir] [-p port] [-r ratio] [-t seconds]
      Serve a completed torrent to inbound peers, optionally until a seed ratio
      or time limit is reached.

  fluxdl metalink <path>
      Print the files, URLs and hashes a Metalink document declares.

  fluxdl serve [--addr 127.0.0.1:9009] [--secret token] [--session path] [--without-torrent]
      Run the loopback JSON-RPC server that Fluxget talks to. --without-torrent disables addTorrent/addMagnet for deployments without a swarm sandbox.

  fluxdl --conf path --log path <command> ...
      Global flags: read aria2-style key=value options from a file and append
      daemon notices to a log. --input-file is an option inside the conf file.

  fluxdl --version
')
}

// global_flags strips --conf and --log before command dispatch. Both are
// process-wide, so a command should never have to know where they appeared.
fn global_flags(argv []string) ([]string, string, string) {
	mut rest := []string{}
	mut conf_path := os.getenv('FLUXDL_CONF')
	mut log_path := os.getenv('FLUXDL_LOG')
	mut i := 1
	for i < argv.len {
		a := argv[i]
		if a == '--conf' && i + 1 < argv.len {
			conf_path = argv[i + 1]
			i += 2
			continue
		}
		if a == '--log' && i + 1 < argv.len {
			log_path = argv[i + 1]
			i += 2
			continue
		}
		rest << a
		i++
	}
	return rest, conf_path, log_path
}

fn read_global_conf(path string) map[string]string {
	if path == '' {
		return map[string]string{}
	}
	raw := os.read_file(path) or {
		eprintln('fluxdl: cannot read config ${path}: ${err.msg()}')
		exit(1)
	}
	return config.parse_conf(raw)
}

fn main() {
	args, conf_path, log_path := global_flags(os.args)
	if args.len < 1 {
		usage()
		exit(1)
	}
	if args[0] == '--version' || args[0] == '-V' {
		println(rpc.version)
		return
	}
	match args[0] {
		'plan' { cmd_plan(args[1..]) }
		'session' { cmd_session(args[1..]) }
		'suggest' { cmd_suggest(args[1..]) }
		'download' { cmd_download(args[1..], conf_path) }
		'metalink' { cmd_metalink(args[1..]) }
		'torrent' { cmd_torrent(args[1..]) }
		'seed' { cmd_seed(args[1..]) }
		'serve' { cmd_serve(args[1..], conf_path, log_path) }
		else {
			usage()
			exit(1)
		}
	}
}

fn cmd_plan(args []string) {
	if args.len < 2 {
		eprintln('plan needs a url and a byte count')
		exit(1)
	}
	url := args[0]
	length := util.i64_or(args[1], 0)
	connections := if args.len > 2 { util.int_or(args[2], 4) } else { 4 }
	min_segment := if args.len > 3 { util.i64_or(args[3], 0) } else { 0 }

	l := link.parse(url) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
	println('url:      ${l.raw}')
	println('name:     ${link.safe_name(l.name)}')
	if l.folder != '' {
		println('folder:   ${l.folder} (suggested)')
	}

	for done in [i64(0), length / 2] {
		segs := plan.resume_plan(length, connections, min_segment, done)
		if segs.len == 0 {
			continue
		}
		println('\n${if done == 0 { 'fresh' } else { 'resuming from ' + done.str() + ' bytes' }}: ' +
			'${plan.total_len(segs)} bytes in ${segs.len} segment(s)')
		for s in segs {
			println('  [${s.index}] rows ${s.first}-${s.last}  ${s.len()} bytes  ${s.range_header()}')
		}
	}
}

fn cmd_session(args []string) {
	if args.len < 1 {
		eprintln('session needs a path')
		exit(1)
	}
	entries, skipped := session.load(args[0])
	println('${entries.len} download(s) came back')
	if skipped > 0 {
		// The number that makes a corrupt file trustworthy instead of scary: a
		// report of what was lost, rather than silence that hides it.
		println('${skipped} line(s) were lost to corruption')
	}
	for e in entries {
		println('  ${e.uri}')
	}
}

fn cmd_suggest(args []string) {
	if args.len < 1 {
		eprintln('suggest needs a url')
		exit(1)
	}
	s := link.suggest(args[0])
	println(if s == '' { 'nothing to suggest from that address' } else { s })
}

// cmd_download is the engine without the daemon: one URL, one file, N ranges.
// It is the same path `fluxdl serve` takes, minus the JSON-RPC envelope.
fn cmd_download(args []string, conf_path string) {
	conf := read_global_conf(conf_path)
	mut url := ''
	mut dir := os.getenv('FLUXDL_DIR')
	if dir == '' {
		dir = os.getwd()
	}
	mut out := ''
	mut connections := 4
	mut min_segment := i64(0)
	mut i := 0
	for i < args.len {
		a := args[i]
		match a {
			'-d' {
				i++
				if i < args.len {
					dir = args[i]
				}
			}
			'-o' {
				i++
				if i < args.len {
					out = args[i]
				}
			}
			'-x' {
				i++
				if i < args.len {
					connections = util.int_or(args[i], 4)
				}
			}
			'--min-segment' {
				i++
				if i < args.len {
					min_segment = util.i64_or(args[i], 0)
				}
			}
			else {
				if url == '' {
					url = a
				}
			}
		}
		i++
	}
	if url == '' {
		eprintln('download needs a url')
		exit(1)
	}
	if conf['split'] != '' {
		connections = util.int_or(conf['split'], connections)
	}
	if conf['max-connection-per-server'] != '' {
		connections = util.int_or(conf['max-connection-per-server'], connections)
	}
	if conf['min-split-size'] != '' {
		min_segment = util.i64_or(conf['min-split-size'], min_segment)
	}

	l := link.parse(url) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
	if out == '' {
		out = link.safe_name(l.name)
	}
	path := os.join_path(dir, out)

	registry := transports.new()
	fetcher := registry.fetcher_for(url) or {
		eprintln('fluxdl: no transport for ${url}')
		exit(1)
	}
	meta := fetcher.head(url) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
	done := if os.exists(path) { os.file_size(path) } else { i64(0) }
	if done >= meta.length {
		println('${path}: already complete (${done} bytes)')
		return
	}
	mut progress := &transfer.Progress{}
	n := transfer.download_with_meta(url, meta, meta.length, done, path, transfer.Options{
		connections: connections
		min_segment: min_segment
	}, fetcher, mut progress) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
	println('${path}: ${progress.value} of ${meta.length} bytes (${n} fetched this run)')
}

fn cmd_seed(args []string) {
	if args.len < 1 {
		eprintln('seed needs a .torrent path')
		exit(1)
	}
	mut dir := os.getenv('FLUXDL_DIR')
	if dir == '' {
		dir = os.getwd()
	}
	mut port := 6881
	mut ratio := 0.0
	mut seconds := 0
	mut i := 1
	for i < args.len {
		if args[i] == '-d' && i + 1 < args.len {
			i++
			dir = args[i]
		} else if args[i] == '-p' && i + 1 < args.len {
			i++
			port = util.int_or(args[i], 6881)
		} else if args[i] == '-r' && i + 1 < args.len {
			i++
			ratio = args[i].f64()
		} else if args[i] == '-t' && i + 1 < args.len {
			i++
			seconds = util.int_or(args[i], 0)
		}
		i++
	}
	raw := os.read_file(args[0]) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
	meta := torrent.parse(raw.bytes()) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
	println('seeding ${meta.name} on ${port}')
	torrent.seed_with_limits(meta, dir, port, ratio, seconds) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
}

fn cmd_torrent(args []string) {
	if args.len < 1 {
		eprintln('torrent needs a .torrent path')
		exit(1)
	}
	mut dir := os.getenv('FLUXDL_DIR')
	if dir == '' {
		dir = os.getwd()
	}
	if args.len > 2 && args[1] == '-d' {
		dir = args[2]
	}
	raw := os.read_file(args[0]) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
	meta := torrent.parse(raw.bytes()) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
	path := torrent.download(meta, dir) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
	println(path)
}

fn cmd_metalink(args []string) {
	if args.len < 1 {
		eprintln('metalink needs a path')
		exit(1)
	}
	raw := os.read_file(args[0]) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
	files := metalink.parse(raw) or {
		eprintln('fluxdl: ${err.msg()}')
		exit(1)
	}
	for file in files {
		println('${file.name}: ${file.urls.len} source(s)')
		for url in file.urls {
			println('  ${url}')
		}
		for algo, digest in file.hashes {
			println('  ${algo}: ${digest}')
		}
	}
}

fn cmd_serve(args []string, conf_path string, log_path string) {
	mut addr := '127.0.0.1:9009'
	mut secret := os.getenv('FLUXDL_SECRET')
	mut session_path := os.getenv('FLUXDL_SESSION')
	mut no_torrent := os.getenv('FLUXDL_NO_TORRENT') != ''
	if session_path == '' {
		// A user-owned directory, not the shared temp folder: another account
		// must not be able to plant the session file this daemon trusts.
		session_path = os.join_path(os.home_dir(), '.fluxdl', 'session')
	}
	mut i := 0
	for i < args.len {
		a := args[i]
		match a {
			'--addr' {
				i++
				if i < args.len {
					addr = args[i]
				}
			}
			'--secret' {
				i++
				if i < args.len {
					secret = args[i]
				}
			}
			'--session' {
				i++
				if i < args.len {
					session_path = args[i]
				}
			}
			'--without-torrent' {
				no_torrent = true
			}
			else {
				eprintln('fluxdl: unknown serve option ${a}')
				exit(1)
			}
		}
		i++
	}
	println('fluxdl ${rpc.version} listening on ${addr} (JSON-RPC POST /jsonrpc)')
	rpc.serve_with_options(addr, secret, session_path, no_torrent, read_global_conf(conf_path), log_path)
}
