module transfer

import os

// Opt-in live HTTP path. With FLUXDL_LIVE_URL unset this file touches nothing:
// no socket, no filesystem write, no assertion. When the variable is set to a
// small URL, the same manager the unit tests exercise through FakeFetcher runs
// against net.http, with a hard 1 MiB ceiling on the whole transfer.
const live_http_cap = 1024 * 1024

fn live_http_scratch_dir() string {
	dir := os.join_path(os.temp_dir(), 'fluxdl-live-http-${os.getpid()}')
	os.mkdir_all(dir) or {}
	return dir
}

fn test_live_http_download_fetches_and_counts_real_bytes() {
	url := os.getenv('FLUXDL_LIVE_URL')
	if url == '' {
		return
	}

	dir := live_http_scratch_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'payload.bin')

	mut fetcher := new_http_fetcher()
	// head's probe is 64 bytes, so learning the length does not download the
	// body. Refuse anything bigger than the cap before fetch() starts a write.
	meta := fetcher.head(url) or {
		assert false, 'FLUXDL_LIVE_URL probe failed: ${err.msg()}'
		return
	}
	assert meta.length > 0 && meta.length <= live_http_cap, 'FLUXDL_LIVE_URL must point at 1..${live_http_cap} bytes, reported ${meta.length}'

	mut progress := &Progress{}
	// Reuse the probe: a second head() would be a wasted round trip on every
	// live run, and download_with_meta is the path the daemon uses after addUri.
	n := download_with_meta(url, meta, 0, 0, path, Options{ connections: 1 }, fetcher, mut progress) or {
		assert false, 'live HTTP download failed: ${err.msg()}'
		return
	}
	assert n == meta.length, 'downloaded ${n}, probed ${meta.length}'
	assert progress.value == n, 'progress ${progress.value} != downloaded ${n}'
	size := os.file_size(path)
	assert size == n && size <= live_http_cap, 'file size ${size}, counted ${n}'
	bytes := os.read_bytes(path) or {
		assert false, 'cannot read back the live download: ${err.msg()}'
		return
	}
	assert bytes.len > 0 && bytes.len <= live_http_cap, 'readback ${bytes.len} bytes'
}
