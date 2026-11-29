module transports

import fluxdl.plan
import fluxdl.transfer

struct SharedFetcher {}

pub fn (f SharedFetcher) head(url string) !transfer.Meta {
	return transfer.Meta{ length: 1, ranges: false }
}

pub fn (f SharedFetcher) fetch(url string, seg plan.Segment, path string) !i64 {
	return 1
}

fn test_with_http_reuses_the_supplied_fetcher() {
	shared := &SharedFetcher{}
	registry := with_http(shared)
	a := registry.fetcher_for('https://example.test/a') or { panic('missing') }
	b := registry.fetcher_for('http://example.test/b') or { panic('missing') }
	unsafe {
		assert voidptr(a) == voidptr(b), 'http and https must return the same fetcher'
	}
}

fn test_scheme_is_case_insensitive() {
	registry := new()
	assert registry.fetcher_for('HTTPS://example.test/f') != none, 'uppercase scheme'
}

fn test_manifest_suffix_wins_over_the_http_scheme() {
	registry := new()
	hls := registry.fetcher_for('https://example.test/master.M3U8') or {
		assert false, 'an HLS URL must get a media fetcher'
		return
	}
	dash := registry.fetcher_for('https://example.test/stream.mpd') or {
		assert false, 'a DASH URL must get a media fetcher'
		return
	}
	unsafe {
		assert voidptr(hls) != voidptr(registry.fetcher_for('https://example.test/a') or { panic('missing') }), 'media must not be the plain HTTP fetcher'
		assert voidptr(dash) != voidptr(hls), 'each lookup gets its own media fetcher'
	}
}
