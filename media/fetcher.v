// fetcher.v - the media transport behind transfer.Fetcher.
//
// A manifest is fetched once, its segments are fetched in order and appended
// into one file. The manager still sees a single non-ranged transfer, so every
// byte is counted by the same accounting code as an HTTP download.
module media

import fluxdl.plan
import fluxdl.transfer
import net.http
import os

const max_manifest_bytes = 4 * 1024 * 1024
const max_segment_bytes = 64 * 1024 * 1024
const max_segments = 10000

pub struct MediaFetcher {
pub mut:
	preferences Preferences
	// live_progress reports each appended segment, so a UI shows a media
	// download moving instead of jumping from zero to done.
	live_progress &transfer.LiveProgress = unsafe { nil }
	// cancel stops the assembly between segments.
	cancel &transfer.Cancel = unsafe { nil }
}

pub fn new_media_fetcher() &MediaFetcher {
	return &MediaFetcher{}
}

fn get(url string, limit int) ![]u8 {
	res := http.fetch(
		method:               .get
		url:                  url
		validate:             true
		stop_receiving_limit: limit
	)!
	if res.status_code != 200 {
		return error('media: HTTP ${res.status_code} for ${url}')
	}
	return res.body.bytes()
}

// segments_for resolves the document to an ordered list of absolute segment
// URLs. A master playlist recursively resolves the selected variant; an MPD
// contributes the initialisation segment before its numbered media segments.
pub fn (f MediaFetcher) segments_for(url string) ![]MediaSegment {
	raw := get(url, max_manifest_bytes) or { return err }
	body := raw.bytestr()
	if url.ends_with('.m3u8') || body.trim_space().starts_with('#EXTM3U') {
		list := parse_m3u8(body) or { return err }
		if list.master {
			variant := select_variant(list.variants, f.preferences) or {
				return error('media: no variant matches the preferences')
			}
			return f.segments_for(resolve_url(url, variant.uri))
		}
		mut out := []MediaSegment{}
		for segment in list.segments {
			if out.len >= max_segments {
				break
			}
			out << MediaSegment{
				uri:      resolve_url(url, segment.uri)
				duration: segment.duration
				index:    out.len
			}
		}
		return out
	}
	if url.ends_with('.mpd') || body.trim_space().starts_with('<MPD') || body.contains('<MPD') {
		reps := parse_mpd(body) or { return err }
		mut chosen := reps[0]
		for rep in reps {
			if f.preferences.max_height > 0 && rep.height <= f.preferences.max_height
				&& rep.bandwidth > chosen.bandwidth {
				chosen = rep
			}
		}
		mut out := []MediaSegment{}
		if chosen.init_url != '' {
			out << MediaSegment{
				uri:      resolve_url(url, join_base(chosen.base_url, chosen.init_url))
				duration: 0
				index:    -1
			}
		}
		for segment in dash_segments(chosen) {
			if out.len >= max_segments {
				break
			}
			out << MediaSegment{
				uri:      resolve_url(url, join_base(chosen.base_url, segment.uri))
				duration: segment.duration
				index:    out.len
			}
		}
		return out
	}
	return error('media: not an HLS playlist or DASH manifest')
}

fn join_base(base string, reference string) string {
	if reference.contains('://') || base == '' {
		return reference
	}
	if base.ends_with('/') {
		return base + reference
	}
	return base + '/' + reference
}

// head reports one non-ranged stream. The real length is unknown until every
// segment has been fetched, so transfer writes it as one segment.
pub fn (f MediaFetcher) head(url string) !transfer.Meta {
	segments := f.segments_for(url) or { return err }
	if segments.len == 0 {
		return error('media: manifest has no segments')
	}
	return transfer.Meta{ length: 1, ranges: false }
}

// fetch assembles the segments into `path`. Each segment is bounded; a media
// playlist cannot silently consume an entire disk.
pub fn (f MediaFetcher) fetch(url string, _ plan.Segment, path string) !i64 {
	segments := f.segments_for(url) or { return err }
	mut file := os.open_file(path, 'r+b') or { return error('media: cannot open output') }
	defer {
		file.close()
	}
	file.seek(0, .start)!
	mut written := i64(0)
	for segment in segments {
		if f.cancel != unsafe { nil } {
			mut cancel := f.cancel
			if cancel.is_stopped() {
				return error('media: cancelled')
			}
		}
		at := written
		if f.live_progress != unsafe { nil } {
			mut live := f.live_progress
			live.begin_segment(at, -1)
		}
		bytes := get(segment.uri, max_segment_bytes) or {
			if f.live_progress != unsafe { nil } {
				mut live := f.live_progress
				live.end_segment(at, 0, false)
			}
			return err
		}
		if bytes.len > max_segment_bytes {
			return error('media: segment exceeds the size cap')
		}
		file.seek(0, .end)!
		file.write(bytes) or { return error('media: cannot write segment') }
		written += bytes.len
		if f.live_progress != unsafe { nil } {
			mut live := f.live_progress
			live.add(i64(bytes.len))
			live.end_segment(at, i64(bytes.len), true)
		}
	}
	return written
}
