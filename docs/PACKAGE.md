# fluxdl as a V package

`fluxdl` is a V package with nineteen public modules and no third-party dependencies.
It builds with V 0.5.3-dev (master at/past `63d79ad`).

## Install

From vpm:

```powershell
v install mahdirir.fluxdl
```

From git, today:

```powershell
v install --git https://github.com/mahdirir/fluxdl
```

`v install` run inside another project also records the dependency in that
project's `v.mod`. For local development, `v link` from this checkout symlinks
it into the modules directory; `v unlink` removes the link.

## Import paths

A VPM package is imported under its full publisher-qualified name. A git
install uses the `v.mod` name only:

| Installed as | Import prefix | Example |
|---|---|---|
| `mahdirir.fluxdl` (vpm) | `mahdirir.fluxdl` | `import mahdirir.fluxdl.plan` |
| `fluxdl` (`--git`) | `fluxdl` | `import fluxdl.plan` |

In either case the module name you write code against is just the last
component (`plan`, `link`, …), because V flattens module prefixes.

## Public modules

| Module | What it gives you | Good for |
|---|---|---|
| `plan` | `Segment`, `plan`, `resume_plan`, `range_header`, `covers`, `total_len` | computing byte ranges without a socket |
| `link` | `Kind`, `Link`, `parse`, `safe_name`, `suggest`, `magnet_name`, `percent_decode`, `base_name` | deriving names and folders from addresses |
| `session` | `Entry`, `encode`, `decode`, `save`, `load` | aria2-format queue files |
| `transfer` | `Meta`, `Fetcher`, `Options`, `Progress`, `HttpFetcher`, `download`, `download_with_meta` | fetching ranges, with an injectable transport |
| `rpc` | `Manager`, `new_manager`, `Handler`, `serve`, `version` | the loopback JSON-RPC surface Fluxget calls |
| `util` | `all_digits`, `int_or`, `i64_or`, `decode_hex_pair`, `secure_equal` | validating untrusted numbers, hex escapes and secrets |
| `config` | `parse_conf`, `parse_input`, `expand_uri`, `parse_netrc`, cookie file helpers | pure parsers for conf/input/netrc/cookie files |
| `checksum` | `hash_bytes`, `hash_file`, `verify_file`, `parse_spec` | md5/sha1/sha256 verification, including `TYPE=DIGEST` |
| `metalink` | `MetalinkFile`, `parse`, `parse_document`, `filter`, `check_chunks` | Metalink 3/4 files, URLs, preferences and chunk hashes |
| `media` | `parse_m3u8`, `parse_mpd`, `select_variant`, `MediaFetcher`, `vtt_to_srt` | HLS/DASH playlists and segment assembly |
| `ftp` | `Fetcher`, `new_fetcher`, `parse_target` | whole-file FTP downloads |
| `sftp` | `Fetcher`, `new_fetcher`, `parse_target` | whole-file SFTP downloads via the system client |
| `transports` | `Registry`, `new`, `register`, `register_media`, `fetcher_for`, `Factory` | one registration point for URL schemes and manifests |
| `torrent` | `Torrent`, `parse`, `download_with_config`, `seed_with_limits`, `discover`, `handshake_utp`, `handshake_encrypted` | bencode, HTTP/UDP trackers, DHT/PEX/LPD/magnets, web seeds, TCP/uTP/obfuscated peer wire, SHA1 pieces, seeding |
| `sandbox` | `Policy`, `default_policy`, `Job`, `gate`, `dispatch`, `Runner` | pure capability checks before untrusted swarm bytes are decoded |
| `scheduler` | `Category`, `Candidate`, `admit`, `order_by_priority` | category/priority/time-window rules (caller applies them) |
| `handoff` | `build`, `Handler`, `is_allowed` | restricted loopback POST /handoff for browser handoff |
| `guard` | `Policy`, `decide`, `child_args`, `Guard.supervise` | opt-in bounded child restarts |
| `plugins` | `Registry`, `Hoster`, `CaptchaService`, `gate_*` | capability-checked hoster/captcha seams; no solvers or bypasses |

`transfer.Fetcher` is the seam for callers that want to own the transport:
implement `head` and `fetch`, then call `transfer.download` with your
implementation. The default `HttpFetcher` is the production one.

A complete library example is in [`examples/library.v`](../examples/library.v).

## Publishing a new version

1. Update `version:` in `v.mod` and the `rpc.version` constant together.
2. Keep `v test .` green and `v fmt -verify .` clean.
3. Commit and push to `main`; `repo_url` and `repo_branch` in `v.mod` point
   there.
4. Register the package once at <https://vpm.vlang.io/new> with GitHub login.
   The registry combines the account and repo into `mahdirir.fluxdl`; the entry
   cannot be edited after submission, so check the name and URL first.
   The repo moved here from `metif12/fluxdl`, whose old vpm entry is retired
   and cannot be renamed — this org address needs its own fresh submission.
5. Tag the repository with `vlang` and `vlang-package` for discoverability.

The package name in `v.mod` stays `fluxdl` — the publisher prefix is added by
vpm, not by the module name.

## What this package is not

It is a library and a CLI, not an OS-level service manager. Fluxget still owns
process restart and deployment; HTTP readiness is exposed via
`GET /health`. Inbound uTP seeding is a non-goal (seeding is TCP-only);
outbound `-u` runs on vlib `net.utp`. The
Fluxget cut-over test lives in Fluxget's repository.
See [ROADMAP.md](../ROADMAP.md) for scope history.
