# JSON-RPC reference

fluxdl exposes an application-facing JSON-RPC API on loopback. The `aria2.*`
method prefix below is a wire contract, not a product name: it is what the
desktop app already sends, so adopting fluxdl does not require changing the
client. See [Why method names start with aria2](#why-method-names-start-with-aria2).

The loopback shape:

- `POST /jsonrpc`, `Content-Type: application/json`;
- a JSON-RPC 2.0 envelope with `jsonrpc`, `id`, and either `result` or `error`;
- a **leading `token:<secret>` argument** on every call; for
  `system.multicall` that token sits on each inner call, not on the batch;
- `X-Rpc-Secret` and `?token=<secret>` are accepted as alternatives.

Every numeric field in a result is a **string** (`"completedLength":"1048576"`).
That is not a stylistic choice — it is the contract Fluxget parses.

Start the server with `fluxdl serve --secret <token>`. With no secret configured,
the token argument is optional. `GET /health` returns 200 once the session has
been restored, and 503 while the daemon is starting. A stall supervisor restarts
downloads that stay active without progress beyond `stall-timeout` seconds.

The live queue is capped at 10,000 downloads; an `addUri` past that limit returns
a JSON-RPC error. `pause` and `remove` signal the worker's cancellation token, so
a transfer stops at the next segment boundary and a removed row is never
recreated by its worker.

## Why method names start with `aria2`

The method strings are part of the public protocol that Fluxget speaks. They are
kept exactly as the app expects so switching engines is a host-and-port change;
renaming them would break the cut-over. The session file uses the same idea:
its flat `--save-session` shape is a compatibility format the app can already
read. Neither is branding, and neither implies the engine is derived from
another project — fluxdl is built from scratch in pure V.

Internal names, docs and CLI use `fluxdl` everywhere. Only the wire protocol
and the on-disk session format keep their established names.

## Methods

### Downloads

| Method | Arguments | Result |
|---|---|---|
| `aria2.addUri` | `[token,] uris, options?` | `gid` (16 chars) |
| `aria2.addTorrent` | `[token,] path-or-base64` | `gid`; a missing path is tried as base64, the shape the RPC client sends |
| `aria2.addMagnet` | `[token,] uri` | `gid`; metadata resolves via DHT or tracker peers |
| `aria2.addMetalink` | `[token,] path` | array of `gid`s |
| `aria2.tellStatus` | `gid` | status object |
| `aria2.tellActive` | — | array of status objects with `status: "active"` |
| `aria2.tellWaiting` | — | array with `status: "waiting"` |
| `aria2.tellStopped` | — | array with `status: "complete"`, `"error"`, `"paused"` or `"removed"` |
| `aria2.pause` / `aria2.unpause` / `aria2.forcePause` | `gid` | `gid` |
| `aria2.pauseAll` / `aria2.unpauseAll` / `aria2.forcePauseAll` | — | `"OK"` |
| `aria2.remove` | `gid` | `gid` |
| `aria2.removeDownloadResult` | `gid` | `gid` |
| `aria2.purgeDownloadResult` | — | `"OK"` — drops `complete`/`error`/`removed` rows, keeps the live queue |
| `aria2.changePosition` | `gid, pos, how` (`POS_SET`, `POS_CUR`, `POS_END`) | the new position, as a JSON **number** |
| `aria2.getFiles` | `gid` | array with one file object |
| `aria2.getUris` | `gid` | array of `{ uri, status }` rows |
| `aria2.getServers` | `gid` | `[]` — tracker list not exposed by this subset |
| `aria2.getPeers` | `gid` | `[]` — peer list not exposed by this subset |
| `aria2.getOption` | `gid` | per-download option map |
| `aria2.changeOption` | `gid, options` | `gid` |

### Session and options

| Method | Arguments | Result |
|---|---|---|
| `aria2.getGlobalStat` | — | speed and count strings |
| `aria2.getVersion` | — | `{ version, enabledFeatures }` (`BitTorrent` is listed: unencrypted swarms work) |
| `aria2.getSessionInfo` | — | `{ sessionId }`, one id per daemon run |
| `aria2.getGlobalOption` | — | settings map, all strings |
| `aria2.changeGlobalOption` | `options` | `"OK"` |
| `aria2.saveSession` | — | `"OK"` — writes aria2-format session |
| `aria2.shutdown` / `aria2.forceShutdown` | — | `"OK"` |
| `aria2.getNotices` | — | array of event strings (fluxdl extension) |

`aria2.addUri` expands parameterised URIs before queuing them. With
`force-sequential=true`, each concrete URI becomes its own row; otherwise they
are mirrors of one row. `checksum` accepts either a bare digest or
`md5=`/`sha1=`/`sha256=DIGEST`. `max-tries` is an alias of `max-retries`;
`split`, `max-connection-per-server`, `min-split-size` and
`dynamic-segmentation` decide how byte ranges are shared; `stream-piece-selector`
(`default`/`inorder`/`random`/`geom`) orders the pieces. Mirrors are chosen by
`uri-selector` (`inorder`/`feedback`/`adaptive`) using a persisted table from
`server-stat-if`/`server-stat-of`, with `reuse-uri` allowing a retry to revisit
a failed mirror. `disk-cache` (bytes) buffers small chunk writes.

Swarm and Metalink options: `bt-tracker`, `bt-exclude-tracker`, `bt-max-peers`,
`bt-request-peer-speed-limit`, `bt-lpd`, `bt-save-metadata`,
`bt-load-saved-metadata`, `bt-metadata-only`, `dht-entry-point`, `dht-file-path`,
`select-file` (1-based, writes real multi-file output), `index-out`,
`bt-prioritize-piece` (`head=N`, `tail=N`, `N-M`, single indices),
`seed-ratio`, `seed-time`, `follow-torrent`/`follow-metalink=mem`,
`metalink-base-uri`, `metalink-location`/`language`/`protocol`/`os` and
`metalink-sig-path`. `all-proxy`/`http-proxy`/`https-proxy` also accept
`socks5://` URLs; `certificate`/`private-key`/`ca-certificate` pass client and
CA certificates to `net.http`. A `netrc` path and a
Mozilla `cookie-file` are read once at daemon startup, and `input-file` queues
an aria2-format batch at startup too.

### System

| Method | Arguments | Result |
|---|---|---|
| `system.multicall` | `[token,] calls` | array of one-element result arrays, or error objects |
| `system.listMethods` | — | array of method names |

An unknown method returns JSON-RPC error `-32601`; a bad token returns `-32000`;
a parse failure returns `-32700`. With `--without-torrent` (or
`FLUXDL_NO_TORRENT=1`), `addTorrent` and `addMagnet` answer
`torrent support is disabled` instead of touching the swarm.

## The four wire quirks

These were established against `aria2c 1.37.0` with `curl`, not read from docs,
and are asserted in `rpc/rpc_test.v`:

1. The token is a **leading** argument, stripped before dispatch. For
   `system.multicall` it is on **each inner call**, with none on the batch.
2. Every number is a **string**, including nested ones like `totalLength`.
3. `aria2.getUris` returns **one row per source, expanded** in aria2 — two URLs
   came back as five rows. fluxdl returns one row per source. This is a known,
   deliberate difference; see [compat/fluxget.md](compat/fluxget.md).
4. `aria2.tellStatus` answers with `errorCode` and `errorMessage` for a failed
   download, and **never** with an `error` field.

## Examples

Add a download with two mirrors:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "aria2.addUri",
  "params": ["token:change-me", ["https://a/f.bin", "https://b/f.bin"], {"dir": "D:/Downloads"}]
}
```

Batch the tick's calls:

```json
{
  "jsonrpc": "2.0",
  "id": 2,
  "method": "system.multicall",
  "params": ["token:change-me", [
    {"methodName": "aria2.tellActive", "params": []},
    {"methodName": "aria2.getGlobalStat", "params": []}
  ]]
}
```
