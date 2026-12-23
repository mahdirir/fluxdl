// rpc.v - the aria2 JSON-RPC subset Fluxget already calls.
//
// The point of this module is the cut-over: same loopback HTTP shape, same
// method names, same string-valued numbers. Fluxget's contract test is the
// real definition of done; the tests here are the cheap checks that catch the
// four wire quirks recorded in docs/compat/fluxget.md before that test runs.
module rpc

import fluxdl.config
import fluxdl.metalink
import fluxdl.plan
import fluxdl.sandbox
import fluxdl.torrent
import fluxdl.transfer
import fluxdl.transports
import os
import sync
import time

pub const version = '0.5.0'

// max_downloads bounds the live queue, the same ceiling the session reader uses.
const max_downloads = 10000

// Download is one row of the queue, in the fields aria2's tellStatus uses.
pub struct Download {
pub mut:
	gid           string
	uri           string
	uris          []string
	status        string
	total         i64
	completed     i64
	path          string
	dir           string
	out           string
	options       map[string]string
	error_code    string
	error_message string
	active_uri    string
	// version changes on every mutation. A status object is encoded once per
	// version and reused by every poll in between, which is the hot path:
	// Fluxget asks for the whole queue on every tick.
	version int
}

// StatusCache is one already-encoded tellStatus row.
struct StatusCache {
	version int
	json    string
}

// ResponseCache is a complete envelope for one repeated read-only request.
struct ResponseCache {
	queue_version   int
	options_version int
	body            string
}

// RowsCache is a whole tellActive/TellWaiting/tellStopped array for one queue
// version. Fluxget polls these every tick; rebuilding 100 row strings per tick
// is the remaining cost after per-row caching.
struct RowsCache {
	version int
	json    string
}

// Manager owns the queue and the settings document. It is shared by the HTTP
// server's worker threads: map reads and writes take mu. Workers snapshot the
// values they need under mu and never read a map after releasing it.
@[heap]
pub struct Manager {
pub mut:
	mu           sync.Mutex
	downloads    map[string]Download
	order        []string
	options      map[string]string
	session_path string
	secret       string
	fetcher      &transfer.Fetcher
	http         &transfer.HttpFetcher
	registry     &transports.Registry
	// read_only is built once from method_specs so every request gets an O(1)
	// lookup instead of allocating the whole method table.
	read_only    map[string]bool
	status_cache map[string]StatusCache
	row_lists    map[string]RowsCache
	responses    map[string]ResponseCache
	cancels      map[string]&transfer.Cancel
	// live holds the worker's atomic byte sink per gid. It is a side map so
	// Download stays free of pointers, which would make every queue access
	// require an `or {}` block in V 0.5.3.
	live       map[string]&transfer.LiveProgress
	logs       map[string]&transfer.SegmentLog
	notices    []string
	started_at map[string]i64
	ready      bool
	// session_id identifies this daemon run on the wire (getSessionInfo).
	// aria2 mints one per process; so do we.
	session_id string
	// no_torrent disables the torrent methods (addTorrent, addMagnet) for
	// deployments that have not cleared a sandbox boundary for parsing
	// untrusted swarm data in the desktop's process. The CLI ships a
	// --without-torrent flag for it; the default stays enabled.
	no_torrent bool
	// sandbox_policy is opt-in: an empty output_root keeps the old in-process
	// behaviour. Fluxget can set a policy and a child-process Runner before
	// serving to move untrusted swarm parsing out of the app's process.
	sandbox_policy sandbox.Policy
	sandbox_runner ?sandbox.Runner
	// netrc is parsed once at startup; every worker shares the snapshot.
	netrc map[string]config.Auth
	// log_path and cookie_path come from --log/--conf. Both are user-owned
	// paths; notices never contain the RPC secret.
	log_path    string
	cookie_path string
	// server_stats is the mirror feedback table, loaded from server-stat-if
	// and flushed to server-stat-of on autosave.
	server_stats map[string]plan.ServerStat
	// In-memory documents for follow-torrent=mem / follow-metalink=mem: the
	// daemon owns the parsed object in this process and queues no worker.
	torrents  map[string]&torrent.Torrent
	metalinks map[string][]metalink.MetalinkFile
	// chunk_checks holds Metalink chunk hashes per gid until the worker reads
	// them, so no checksum data has to be smuggled through option strings.
	chunk_checks map[string][]transfer.ChunkCheck
	// Global results are cached the same way as rows: a version bump on any
	// queue or settings mutation is the only thing that invalidates them.
	queue_version   int
	stat_version    int
	stat_json       string
	options_version int
	option_version  int
	option_json     string
	auto_start      bool
	shutdown        bool
	counter         int
}

// new_manager creates an empty queue with aria2-like defaults.
pub fn new_manager(secret string, session_path string) &Manager {
	mut dir := os.getenv('FLUXDL_DIR')
	if dir == '' {
		dir = os.join_path(os.home_dir(), 'Downloads')
	}
	fetcher := transfer.new_http_fetcher()
	mut read_only := map[string]bool{}
	for spec in method_specs() {
		read_only[spec.name] = spec.read_only
	}
	mut opts := map[string]string{}
	opts['dir'] = dir
	opts['max-connection-per-server'] = '4'
	opts['split'] = '4'
	opts['min-split-size'] = '1048576'
	opts['dynamic-segmentation'] = 'false'
	opts['stream-piece-selector'] = 'default'
	opts['uri-selector'] = 'inorder'
	opts['reuse-uri'] = 'false'
	opts['disk-cache'] = '0'
	opts['server-stat-if'] = ''
	opts['server-stat-of'] = ''
	opts['server-stat-timeout'] = '0'
	opts['bt-tracker'] = ''
	opts['bt-exclude-tracker'] = ''
	opts['bt-max-peers'] = '30'
	opts['bt-request-peer-speed-limit'] = '0'
	opts['bt-lpd'] = 'false'
	opts['bt-metadata-only'] = 'false'
	opts['bt-prioritize-piece'] = ''
	opts['bt-transport'] = 'tcp'
	opts['bt-encryption'] = 'false'
	opts['bt-tls-server-name'] = ''
	opts['bt-save-metadata'] = ''
	opts['bt-load-saved-metadata'] = ''
	opts['dht-entry-point'] = ''
	opts['dht-file-path'] = ''
	opts['seed-ratio'] = '0'
	opts['seed-time'] = '0'
	opts['follow-torrent'] = ''
	opts['follow-metalink'] = ''
	opts['metalink-base-uri'] = ''
	opts['metalink-location'] = ''
	opts['metalink-language'] = ''
	opts['metalink-protocol'] = ''
	opts['metalink-os'] = ''
	opts['metalink-sig-path'] = ''
	opts['continue'] = 'true'
	opts['max-retries'] = '0'
	opts['max-tries'] = '0'
	opts['retry-delay'] = '1000'
	opts['netrc'] = ''
	opts['cookie-file'] = ''
	opts['input-file'] = ''
	opts['force-sequential'] = 'false'
	opts['max-concurrent-downloads'] = '5'
	opts['timeout'] = '60'
	opts['connect-timeout'] = '60'
	opts['lowest-speed-limit'] = '0'
	opts['max-download-limit'] = '0'
	opts['max-upload-limit'] = '0'
	opts['max-overall-download-limit'] = '0'
	opts['max-overall-upload-limit'] = '0'
	opts['user-agent'] = 'fluxdl/${version}'
	opts['referer'] = ''
	opts['header'] = ''
	opts['http-user'] = ''
	opts['http-passwd'] = ''
	opts['ftp-user'] = 'anonymous'
	opts['ftp-passwd'] = 'ARIA2USER@'
	opts['all-proxy'] = ''
	opts['http-proxy'] = ''
	opts['https-proxy'] = ''
	opts['ftp-proxy'] = ''
	opts['no-proxy'] = ''
	opts['certificate'] = ''
	opts['private-key'] = ''
	opts['ca-certificate'] = ''
	opts['dry-run'] = 'false'
	opts['remote-time'] = 'false'
	opts['check-integrity'] = 'false'
	opts['save-session-interval'] = '0'
	opts['on-download-complete'] = ''
	opts['on-download-error'] = ''
	opts['on-download-start'] = ''
	opts['supervisor-interval'] = '30'
	opts['stall-timeout'] = '300'
	return &Manager{
		downloads:      map[string]Download{}
		order:          []
		options:        opts
		netrc:          map[string]config.Auth{}
		server_stats:   map[string]plan.ServerStat{}
		torrents:       map[string]&torrent.Torrent{}
		metalinks:      map[string][]metalink.MetalinkFile{}
		chunk_checks:   map[string][]transfer.ChunkCheck{}
		session_path:   session_path
		secret:         secret
		fetcher:        fetcher
		http:           fetcher
		registry:       transports.with_http(fetcher)
		read_only:      read_only
		status_cache:   map[string]StatusCache{}
		row_lists:      map[string]RowsCache{}
		responses:      map[string]ResponseCache{}
		cancels:        map[string]&transfer.Cancel{}
		live:           map[string]&transfer.LiveProgress{}
		logs:           map[string]&transfer.SegmentLog{}
		started_at:     map[string]i64{}
		auto_start:     true
		session_id:     'fluxdl-${os.getpid()}-${i64(time.sys_mono_now())}'
		sandbox_policy: sandbox.default_policy()
	}
}
