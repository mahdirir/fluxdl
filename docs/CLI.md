# CLI reference

`fluxdl` is a single binary with two kinds of commands: pure ones that inspect
the engine's decisions, and live ones that touch the network.

Build with V 0.5.3-dev (master at/past `63d79ad` — released 0.5.3 predates `net.utp`):

```powershell
v build -o fluxdl.exe .
```

## Pure commands

These never open a socket. They are safe to run against arbitrary input and are
what the module tests are built around.

### `fluxdl plan <url> <bytes> [connections] [min-segment]`

Prints the byte ranges a download would fetch, both fresh and resumed from half
the file. The point is the arithmetic: even segments, the remainder on segment
zero, nothing past the end.

```powershell
./fluxdl.exe plan https://example.com/big.bin 1048576 4
```

### `fluxdl session <path>`

Reads a compatible flat session file (the `--save-session` shape) and prints how many downloads came back and
how many lines were lost to corruption. A corrupt line costs one entry, never
the queue; the loss count is the interesting half of the output.

### `fluxdl suggest <url>`

Prints the folder a URL implies. The last path segment is the file, the one
before it is the suggestion. It is deliberately shallow — a guess that reaches
further is a guess the user has to undo.

## Live commands

These open network connections and take the same path the RPC server takes.
`download` also accepts `ftp://` and `sftp://` URLs, and `.m3u8`/`.mpd` URLs use
the HLS/DASH media fetcher (segments are appended in order into one file).
`torrent` and `seed` use the BitTorrent modules.

### `fluxdl download <url> [options]`

Fetches one URL into one file, resuming from the bytes already on disk.

| Option | Meaning | Default |
|---|---|---|
| `-d <dir>` | output directory | `FLUXDL_DIR`, else the current directory |
| `-o <name>` | output file name | derived from the URL and sanitised |
| `-x <n>` | connections (byte ranges) | `4` |
| `--min-segment <bytes>` | below this, use one connection | `0` |

### Global flags

`--conf <path>` and `--log <path>` may appear before any command (or be set
with `FLUXDL_CONF` / `FLUXDL_LOG`). The config file is aria2-style
`key=value` lines with `#`/`;` comments; it fills global RPC options and,
for `download`, `split`/`max-connection-per-server`/`min-split-size`. The log
file receives one line per daemon notice, never the RPC secret.

```powershell
./fluxdl.exe --conf D:/Downloads/fluxdl.conf --log D:/Downloads/fluxdl.log serve
```

A config file may set `input-file` to an aria2-format batch: each URI is
queued at startup, with `force-sequential=true` giving one row per URI instead
of one mirror set. `{a,b}`, `{1..5}` and `[1-5]` in a URI are expanded before
the request reaches a transport. `netrc` and `cookie-file` paths are read once
at startup; an explicit `http-user` still wins over `.netrc`.

```powershell
./fluxdl.exe download https://example.com/big.iso -x 8 -d D:/Downloads
```

The output file is created once before the workers start and is only shrunk when
a stale copy is longer than the plan. Each worker opens its own handle at its
own offset, so a resume writes only the remainder and a failed transfer cannot
leave a padded file that looks complete. If the server ignores `Range` and
answers 200, the one-byte probe catches it and the download collapses to a
single connection from byte zero.

### `fluxdl serve [options]`

Runs the loopback JSON-RPC server Fluxget talks to. Bind it to loopback: the
secret is a bearer token, and this is not a public API.

| Option | Meaning | Default |
|---|---|---|
| `--addr <host:port>` | listen address | `127.0.0.1:9009` |
| `--secret <token>` | required leading `token:` argument | `FLUXDL_SECRET` |
| `--session <path>` | flat session file (aria2-compatible shape) | `FLUXDL_SESSION`, else `~/.fluxdl/session` |
| `--without-torrent` | reject `addTorrent`/`addMagnet` (`torrent support is disabled`) | off; also settable via `FLUXDL_NO_TORRENT=1` |

```powershell
./fluxdl.exe serve --addr 127.0.0.1:9009 --secret change-me --session D:/Downloads/fluxdl.session
```

A minimal readiness check (the server also answers `GET /health` with 200 once
the session is restored):

```powershell
curl -s -X POST http://127.0.0.1:9009/jsonrpc `
  -H 'Content-Type: application/json' `
  -d '{"jsonrpc":"2.0","id":1,"method":"aria2.getVersion","params":["token:change-me"]}'
```

`POST /handoff` serves a restricted subset (`addUri`, `tellStatus`,
`tellActive`, `remove`, `getNotices`) for a browser extension's native host,
using the same token and loopback-only checks. See [EXTENSIONS.md](EXTENSIONS.md).

See [RPC.md](RPC.md) for every method and its shape.

### `fluxdl torrent <path> [-d dir] [-u] [-e false|true|prefer]`

Downloads a `.torrent` — or a magnet URI with `xt=urn:btih:...` — using HTTP
trackers, DHT fallback, PEX and the peer wire protocol. Pieces are chosen
rarest-first and verified against the SHA1 hashes in the metainfo. `-u` selects
uTP over vlib `net.utp` (reordering, retransmission, SACK, window- and
delay-based control); `-t tls` requires both ends to opt in
to certificate-verified TLS with `--tls-name` (`-t tls-prefer` falls back to
MSE/TCP); `-e` selects MSE/PE-style obfuscation, and `-e secure` uses
authenticated AES-GCM MSE. The secure and TLS transports are non-standard:
both ends must run the same code. MSE obfuscation is not privacy.

`FLUXDL_SANDBOX=1` enables the pure capability checks from `sandbox/` before
parsing the torrent and before writing its file paths. The daemon accepts the
same switch; an embedder can supply a child-process `Runner` before serving.

### `fluxdl seed <path> [-d dir] [-p port] [-r ratio] [-t seconds]`

Serves a completed torrent to inbound peers over TCP. `-r` stops at that upload
ratio and `-t` stops after that many seconds; either limit alone is enough.
`-E` accepts only MSE/PE-obfuscated inbound peers. Seeding is opt-in; a download
does not automatically become an upload.

### `fluxdl guard -- <child args>`

Opt-in watchdog: runs the child with `os.exec` array form (never a shell) and
restarts it with exponentially bounded backoff, jitter and a crash threshold.
Clock and sleeper are injected in tests; no timer runs under `v test`.

### `fluxdl metalink <path>`

Prints the files, URLs and hashes declared by a Metalink 4 document. To queue
the downloads, use the `aria2.addMetalink` JSON-RPC method instead.

### `fluxdl --version`

Prints the version and exits. Equivalent to `-V`.
