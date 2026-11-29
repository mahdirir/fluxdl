module media

import net.http
import os

// Opt-in live HLS/DASH path. With FLUXDL_LIVE_MANIFEST unset this file returns
// before any read, socket or assertion. When set to a small manifest, one real
// segment is fetched and written with the same 1 MiB ceiling the rest of the
// suite uses. The manifest itself is read through the same capped helper, so
// no read in this file can exceed the cap.
const live_media_cap = 1024 * 1024

fn live_media_get(url string) !http.Response {
	res := http.fetch(
		method:               .get
		url:                  url
		validate:             true
		stop_receiving_limit: live_media_cap
		stop_copying_limit:   live_media_cap
	)!
	if res.status_code != 200 {
		return error('media live: HTTP ${res.status_code} for ${url}')
	}
	// A truncated body must fail, not parse as a shorter valid playlist.
	cl := res.header.get(.content_length) or { '' }
	if cl != '' && cl.i64() > live_media_cap {
		return error('media live: ${url} declares ${cl} bytes, over the cap')
	}
	return res
}

fn live_first_segment(url string, depth int) !string {
	if depth > 4 {
		return error('media live: too many master-playlist redirects')
	}
	manifest := live_media_get(url) or { return err }
	body := manifest.body
	if body.trim_space().starts_with('#EXTM3U') {
		list := parse_m3u8(body) or { return err }
		if list.master {
			variant := select_variant(list.variants, Preferences{}) or {
				return error('media live: no variant matches')
			}
			return live_first_segment(resolve_url(url, variant.uri), depth + 1)
		}
		if list.segments.len == 0 {
			return error('media live: playlist has no segments')
		}
		return resolve_url(url, list.segments[0].uri)
	}
	if body.contains('<MPD') {
		reps := parse_mpd(body) or { return err }
		rep := reps[0]
		mut candidates := []string{}
		if rep.init_url != '' {
			candidates << resolve_url(url, join_base(rep.base_url, rep.init_url))
		}
		for seg in dash_segments(rep) {
			candidates << resolve_url(url, join_base(rep.base_url, seg.uri))
		}
		if candidates.len == 0 {
			return error('media live: manifest has no segments')
		}
		return candidates[0]
	}
	return error('media live: not an HLS playlist or DASH manifest')
}

fn test_live_media_segment_is_fetched_and_written_under_the_cap() {
	manifest_url := os.getenv('FLUXDL_LIVE_MANIFEST')
	if manifest_url == '' {
		return
	}

	dir := os.join_path(os.temp_dir(), 'fluxdl-live-media-${os.getpid()}')
	os.mkdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}

	segment_url := live_first_segment(manifest_url, 0) or {
		assert false, 'FLUXDL_LIVE_MANIFEST resolution failed: ${err.msg()}'
		return
	}
	res := live_media_get(segment_url) or {
		assert false, 'live segment fetch failed: ${err.msg()}'
		return
	}
	assert res.body.len > 0 && res.body.len <= live_media_cap, 'segment ${segment_url} returned ${res.body.len} bytes'

	path := os.join_path(dir, 'segment.bin')
	os.write_file(path, res.body) or {
		assert false, 'cannot write live segment: ${err.msg()}'
		return
	}
	size := os.file_size(path)
	assert size == res.body.len && size <= live_media_cap, 'wrote ${size} bytes, received ${res.body.len}'
}
