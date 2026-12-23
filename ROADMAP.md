# fluxdl roadmap

The milestones, what each one buys, and what is **not** in it. Ordered by "what
makes this usable", not by what is fun to write.

The rule this roadmap follows: every line that says *done* has a test that would
have caught it being wrong. The two columns that matter are **Proves** and
**Still absent** — the second is the one that keeps the first honest.

## Current status

| Milestone | State |
|---|---|
| M0 · manager brain | ✅ DONE |
| M1 · HTTP transfer | ✅ DONE |
| M2 · RPC cut-over | ✅ DONE |
| M3 · hardening and engine parity | ✅ DONE |
| M4 · FTP | ✅ DONE (whole-file only; no range REST) |
| M5 · BitTorrent | ✅ DONE (encrypted streams are a documented non-goal) |
| M6 · Metalink, checksums | ✅ DONE |

M3 delivered the vpm package, the GitHub Page, cancellation tokens, a bounded
queue, digit validation of untrusted numbers, constant-time token comparison,
JSON-RPC notifications, session restore, readiness and a stall supervisor.
Fluxget's real live cut-over (`rpc/fluxdl_cutover_test.v`, `FLUXDL_BIN=<binary>`) has
passed against this server: 2/2 green, including a complete HTTP download,
mirroring, pause/resume/reorder, options, session save, purge and shutdown.
Its pure `platform/contract_test.v` does not talk to an engine.

## Milestone 0 — the manager's brain ✅ DONE

`plan`, `link`, `session` and the CLI that drives them.
All pure, no sockets.

| | |
|---|---|
| **Adds** | byte-range planning (multi-connection + resume), URL/name/folder derivation, aria2-format session save/load |
| **Proves** | resume from a partial prefix; an overshooting offset plans nothing rather than a bogus `Range`; a corrupt session line costs one entry; the write is atomic |
| **Still absent at this point** | the transfer itself, the daemon, and every later protocol |

## Milestone 1 — HTTP + HTTPS transfer ✅ DONE

`transfer` over `net.http`, with a `Downloader` that writes into a
`plan.Segment` at its offset, and N of them running concurrently per download.

| | |
|---|---|
| **Adds** | multi-connection resumable HTTP(S) download, a one-byte Range probe, per-download options, the `download` CLI |
| **Proves** | a resumed download fetches only the remainder; a server that answers 200 to a Range request is detected and the plan collapses to one segment; a failed segment fails the whole download; every byte written is counted |
| **Still absent at this point** | FTP, BitTorrent, Metalink, checksum verification, mirror liveness probing |

**The trap that was expected:** `net.http.download_file_with_progress` gives no
control over the *connection*, so N connections means N calls, and each one must
open its own file handle at its own offset. The file is now created once before
the workers start, and only shrunk when a stale copy is longer than the plan.
Writes at an offset extend a short file; padding a failed transfer with zeros
would leave a full-size file that the CLI reports as complete.

## Milestone 2 — the RPC surface and the cut-over ✅ DONE

The subset of `aria2.*` Fluxget already calls, on the same loopback HTTP JSON-RPC
shape, so the swap is a host/port change.

| | |
|---|---|
| **Adds** | `addUri`, `tellStatus`, `tellActive`, `tellWaiting`, `tellStopped`, `pause`, `unpause`, `pauseAll`, `unpauseAll`, `remove`, `removeDownloadResult`, `getFiles`, `getServers`, `getUris`, `getOption`, `changeOption`, `getPeers`, `getGlobalStat`, `getVersion`, `getGlobalOption`, `changeGlobalOption`, `saveSession`, `shutdown`, `system.multicall`, `system.listMethods` |
| **Proves** | string-valued numbers; the leading `token:` argument is stripped before dispatch and not repeated inside multicall; a failed download carries `errorCode`/`errorMessage` and never `error`; `saveSession` writes an aria2-format file |
| **Still absent at this point** | BitTorrent; the deliberate wire difference remains: aria2 expands two mirrors into five `getUris` rows, fluxdl returns one row per source |

**Why this order:** it makes the engine replaceable *before* it is good. The
furthest an incomplete engine can get is "runs the app's own contract", and
getting there early means every milestone after it is measured by the app rather
than by my own tests.

**Cut-over result:** Fluxget's `rpc/fluxdl_cutover_test.v` (the real live test,
with `FLUXDL_BIN` swapping the fake for this engine) passed 2/2 against a real
fluxdl daemon. `platform/contract_test.v` is a pure vails test and is not the
engine cut-over. The list above is what made the live test possible.

## Milestone 3 — hardening and engine parity ✅ DONE

Supervision (restart, backoff, readiness), the session round trip, the mirror set
behaviour from Phase 4, and the notice queue. Alongside those, this milestone
covers the work that makes fluxdl safe to publish and to run under Fluxget.

| | |
|---|---|
| **Adds** | vpm package with public modules; GitHub Page; cancellation tokens checked between segments; a bounded queue (10,000 rows); digit validation of CLI, RPC-option and HTTP length inputs; constant-time token comparison; notification handling; a user-owned default session path |
| **Proves** | pause and remove signal a worker's token and a removed row is never recreated; `addUri` past the cap returns an error; 367 tests across twenty-eight test files; full and resumed 1 MiB downloads are byte-identical |
| **Still absent** | nothing from this milestone — session restore, readiness, the notice queue and the remaining protocols arrived in M4–M6 and later passes |

This is the milestone where fluxdl earns its keep: the same tests that prove
Fluxget works against `aria2c` must prove it works against something this repo
controls. That run has not happened yet.

## Milestone 4 — FTP ✅ DONE

An `ftp://` URL gets its own `transfer.Fetcher` over `net.ftp`. The fetcher caches
the whole file in `head()` and writes it from `fetch()`, so a download is
single-connection and cannot resume: V's FTP client has no range REST command.

## Milestone 5 — BitTorrent ✅ DONE

Bencode, `.torrent` metadata, HTTP tracker announce, the peer wire protocol,
rarest-first piece selection and SHA1 verification of every piece are implemented
in `torrent/` and wired into `aria2.addTorrent` and `fluxdl torrent`.

| | |
|---|---|
| **Adds** | bencode decoder, metainfo and magnet parsing, tracker announce (compact and dictionary peer lists), handshake/bitfield/request/piece messages, rarest-first ordering, per-piece SHA1 |
| **Proves** | 367 tests including bencode, metadata, magnet, big-endian helpers and bitfield membership; every piece is verified before it is written |
| **Adds since the core pass** | KRPC DHT fallback with transaction matching, BEP 9 ut_metadata for bare magnets, BEP 11 PEX, opt-in seeding over inbound TCP, and size caps on all peer-supplied frames |
| **Added later** | A BEP 29 uTP channel (`-u`, now on vlib `net.utp` behind a socket adapter in `torrent/utp_adapter.v`) and an MSE/PE-style RC4/DH stream (`-e true|prefer`), both behind a `Wire` interface shared with TCP |
| **Still absent** | Interoperability with stock peers for the non-standard transports (our authenticated MSE and TLS are opt-in protocols both ends must share), and validated third-party uTP interoperability/fairness (`net.utp` states both unvalidated) |

**Security note:** this client still parses swarm data in the same process as
the user's files. The new `sandbox/` module supplies the pure capability checks
and a `Runner` interface for a child process; `FLUXDL_SANDBOX=1` turns the
checks on for CLI/RPC torrents, but fluxdl ships no process Runner by design —
the desktop embedder must supply one before torrent is default-on.

## Milestone 6 — Metalink, checksums ✅ DONE

`metalink/` parses Metalink 4 file entries, URLs and hashes; `checksum/` verifies
`md5`, `sha1` and `sha256`. `aria2.addMetalink` queues a Metalink's files, and a
`checksum` option turns a mismatch into a failed download rather than a warning.

## After the milestones

Work that followed the original milestone list:

- **SFTP** — `sftp://` downloads through an argv-driven external client, with
  batch-path validation and no shell.
- **Cookies and robots** — a locked cookie jar and per-host `robots.txt` rules.
- **Review hardening** — shared hex decoder, digit guards, bounded peer frames,
  PEX/DHT/notice caps, constant-time token comparison, and a mutex around shared
  HTTP state.
- **Performance** — cached status rows, whole array and whole response caches,
  direct JSON writing, streaming checksums, a single-segment fast path and
  parallel DHT lookups.
- **Site** — a feature-focused GitHub Page replacing the milestone display.

Fluxget's live cut-over passed (see M2). Documented limits: uTP third-party
interoperability and congestion fairness are unvalidated upstream (`net.utp`
scope statement); MSE is obfuscation, not privacy; OS-level scheduling
belongs to Fluxget though `guard/` offers opt-in restart rules.

## Milestone 7 — RPC completeness ✅ DONE

Finishes the wire Fluxget already speaks so the cut-over is a host/port change.
Adds `forcePause`/`forcePauseAll`, `forceRemove`, `forceShutdown`,
`purgeDownloadResult`, `changePosition` (POS_SET/POS_CUR/POS_END, bare-number
result), `changeUri` (replace a download's mirror set), `getSessionInfo`
(one id per daemon run), `system.listNotifications`, honest `getServers`
(per-mirror rows instead of `[]`), base64 `addTorrent` blobs, and
`--without-torrent` / `FLUXDL_NO_TORRENT` for deployments without a swarm
sandbox.

| | |
|---|---|
| **Adds** | force variants, queue reorder, mirror replacement, session id, notification list, mirror-derived servers, base64 torrents, torrent kill-switch |
| **Proves** | `rpc_test.v` asserts each method's shape; `getUris` stays one-row-per-source (deliberate difference, see compat note) |
| **Still absent** | `getPeers` stays `[]` for HTTP; torrent peer rows arrive with the peer-list milestone |

## Milestone 8 — resilience and honesty ✅ DONE

Retries (`max-tries` and `max-retries`), timeouts, throttling and HTTP fidelity
— the aria2 options that decide whether a slow mirror ruins a queue. The text
parsers for config files, input files, parameterized URIs, netrc and Mozilla
cookies now live in the pure `config` module, with tests that open no file.

| | |
|---|---|
| **Adds** | `max-concurrent-downloads` gating (waiting vs active), `max-tries`/`retry-delay` already in the worker, `timeout`/`connect-timeout`/`lowest-speed-limit` plumbed to `net.http` `read_timeout`, per-download and global speed limits, `user-agent`/`referer`/custom `header`, cookie load/save (Mozilla format), `netrc` auth, `http-user`/`http-passwd`/`ftp-user`/`ftp-passwd`, proxy (`all-proxy`/`http-proxy`/`https-proxy`/`ftp-proxy`/`no-proxy` + env) via `net.http` `HttpProxy`, `dry-run`, `remote-time`, per-download `checksum=TYPE=DIGEST`, `--conf` config file, `--log` file, `--save-session-interval` autosave, `on-download-complete`/`on-download-error` event hooks (for AV scan) |
| **Proves** | network-free tests for option parsing, throttle math, cookie/netrc parsing, parameterized-URI expansion, input-file decoding; live paths stay behind CLI/RPC |
| **Still absent** | Nothing from this milestone. `socks5://` proxies are accepted by V 0.5.2's `HttpProxy`, and `certificate`/`private-key`/`ca-certificate` are passed to `net.http`'s FetchConfig. |

## Milestone 9 — performance ✅ DONE

What IDM proved: static splits waste connections; adaptive splits win.
`split`/`min-split-size`/`max-connection-per-server` resolve into one count,
`dynamic-segmentation=true` hands non-overlapping pieces to free connections,
and `plan.rebalance` splits a queued range when more slots are free than ranges.
`stream-piece-selector` (`default`/`inorder`/`random`/`geom`) orders pieces;
`uri-selector` (`inorder`/`feedback`/`adaptive`) picks mirrors using a persisted
`server-stat-if`/`server-stat-of` table; `reuse-uri` lets a retry revisit a
failed mirror; `disk-cache` buffers small response chunks before a write.

| | |
|---|---|
| **Adds** | dynamic segmentation (split the largest in-flight segment when a connection frees up), `split`/`min-split-size`/`max-connection-per-server` enforcement, `stream-piece-selector` (`default`/`inorder`/`random`/`geom` for preview), `uri-selector` (`inorder`/`feedback`/`adaptive`) + `server-stat-if/of/timeout` persistence, `reuse-uri`, disk cache to cut small-write I/O |
| **Proves** | segment-rebalance unit tests on pure arithmetic; benchmark before/after on the existing 5,000-download harness |
| **Still absent** | nothing planned — this milestone is arithmetic and accounting, the kind this repo tests well |

## Milestone 10 — torrent and metalink depth ✅ DONE

UDP announces (BEP 15), multi-tracker discovery with `bt-tracker` /
`bt-exclude-tracker`, BEP 19 web seeds with SHA1 verification, DHT node
persistence plus `dht-entry-point`, LPD (BEP 14), `bt-max-peers` /
`bt-request-peer-speed-limit`, seed ratio/time, `select-file` piece subsets,
piece priorities, saved metadata and `follow-torrent`/`follow-metalink=mem`
are wired into `torrent.ClientConfig` and the RPC/CLI. Metalink 3 parsing,
location/language/protocol/os preferences, `metalink-base-uri`, `.sig` save and
chunk checksum verification complete the document path.

`select-file` now writes real multi-file output (with `index-out` overrides),
and `bt-prioritize-piece` understands `head=N`, `tail=N`, `N-M` and single
indices. Env-gated live paths (`FLUXDL_LIVE_URL`, `FLUXDL_LIVE_TORRENT`,
`FLUXDL_LIVE_MANIFEST`) exercise the real network at ≤1 MiB when explicitly
enabled; the default `v test` run stays offline.

| | |
|---|---|
| **Adds** | UDP tracker, web-seeding (BEP19), multi-tracker (`bt-tracker`/`bt-exclude-tracker`), DHT routing-table persistence (`dht.dat`/`dht6.dat` + `dht-entry-point`), LPD, `bt-max-peers`/`bt-request-peer-speed-limit`, `seed-ratio`/`seed-time`, `select-file`/`index-out` selective download, `bt-prioritize-piece`, `bt-save-metadata`/`bt-load-saved-metadata`/`bt-metadata-only`, `follow-torrent`/`follow-metalink` `mem`, Metalink 3.0 + `metalink-location`/`language`/`protocol`/`os` prefs + chunk-checksum validation mid-download + `.sig` save + `metalink-base-uri` |
| **Proves** | tracker/parse tests stay offline; swarm tests behind env-gated ≤1 MiB cap like the existing 1 MiB suite |
| **Still absent** | Embedder-provided sandbox child policies beyond the built-in canonical re-encoder; stock-peer interoperability for the secure transports |

## Milestone 11 — media and integration ✅ DONE

HLS (`.m3u8`) and DASH (`.mpd`) URLs now resolve to a media `Fetcher` through
`transports.Registry`: manifests are parsed offline by the pure `media` module,
variants are chosen by size/bandwidth preferences, segment URLs are resolved and
appended in order (TS concat and MP4 init + numbered segments), and WebVTT can
be exported as `.srt`. A bounded segment count and per-segment size cap keep a
hostile playlist from consuming the disk.

OS-level restart remains Fluxget's job; the pure `scheduler/` module supplies
priority/category/time-window rules a caller applies. `POST /handoff` is a real
loopback endpoint with a five-method allowlist; `handoff/` documents and
enforces the remote-control shape. Hoster/captcha plugins, DRM circumvention,
site spiders and video-site extractors remain declared non-goals.

| | |
|---|---|
| **Adds** | HLS (`.m3u8`) and DASH (`.mpd`) fetchers behind `transports.Registry` (segment fetch + TS concat / MP4 init+segment assembly, quality/audio/subtitle pick, `.srt` export), `input-file` batch + parameterized-URI expansion + `force-sequential`, download categories, scheduler/queues (in Fluxget, not here), browser-extension handoff sketch (loopback POST, same secret model), remote-control shape |
| **Proves** | playlist/manifest parsers + segment planners tested offline; one env-gated ≤1 MiB segment fetch proves the path |
| **Still absent** | hoster/captcha plugins (JDownloader), DRM circumvention, site spider/grabber, video-site extractors (yt-dlp owns that) — will not implement |

## Where the priorities came from

Read against Fluxget's own roadmap: aria2 feature parity is *not* the goal, and
none of these milestones is worth doing if Fluxget stops working to get it. The
order is chosen so that each one is reversible — Milestone 2's cut-over being the
key one, because a reversible cut-over is the only kind anyone will let you do.
