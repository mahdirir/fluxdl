# Extension shapes

fluxdl owns a loopback JSON-RPC port with one bearer secret. Anything that
wants to hand work to it should reuse that model instead of inventing a second
control channel. `POST /handoff` is implemented by the `handoff` module with a
strict five-method allowlist; the remote-control section below is the shape a
trusted tunnel should forward to the same loopback port.

## Browser-extension handoff

A browser extension cannot open arbitrary local ports from a page, but its
native host can POST to `http://127.0.0.1:9009/jsonrpc` with the same envelope
Fluxget uses:

```json
{"jsonrpc":"2.0","id":1,"method":"aria2.addUri",
 "params":["token:<secret>",["https://example.test/file.bin"]]}
```

Rules that matter, and why they are not optional:

1. Bind loopback only. The secret is a bearer token; the server has no
   per-client identity beyond it.
2. Send the token as the first element of `params`, or in `X-Rpc-Secret`.
   A wrong token is rejected before the payload is parsed.
3. Strip query strings and fragments from untrusted URLs before showing a
   filename; `link.safe_name` is the single implementation to reuse.
4. Treat `addUri`'s returned 16-character gid as the only handle. Status and
   removal both take that gid.

A native host that can read `~/.fluxdl/session` is not needed: `saveSession`
and `getNotices` already cross the same port.

## Remote-control shape

There is no public-network listener. A remote controller is a separate process
that terminates a trusted channel (SSH tunnel, VPN) and forwards to loopback.
Its state model is the same three rows Fluxget already polls: `tellActive`,
`tellWaiting`, `tellStopped`. Every numeric field stays a string on the wire,
including inside `system.multicall`.

Host-supplied hoster and captcha-service implementations can be registered
through the `plugins` module, with shell use, DRM circumvention and automated
captcha solving refused at registration and again on every result. No such
implementation ships with fluxdl: video-site extraction belongs to
yt-dlp-style tools, and a human or an external service must solve a captcha.
fluxdl is the downloader they hand a finished URL to.
