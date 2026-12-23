// fetcher.v - the media transport behind transfer.Fetcher.
//
// A manifest is fetched once, its segments are fetched in order and appended
// into one file. The manager still sees a single non-ranged transfer, so every
// byte is counted by the same accounting code as an HTTP download.
module media

import fluxdl.plan
import fluxdl.transfer
import fluxdl.util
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

// SegmentGet fetches one URL with a byte cap. It is a parameter so the
// assembly rules below can be tested without a socket.
type SegmentGet = fn (string, int) ![]u8

// segment_log_path is the sidecar that remembers which playlist segments are
// already in the output. It lives next to the file so a resumed run finds it
// without new state in the caller.
pub fn segment_log_path(path string) string {
	return path + '.segments'
}

// MediaLogEntry is one completed playlist segment as saved on disk.
struct MediaLogEntry {
	index  int
	length i64
	uri    string
}

// load_media_log reads the sidecar. A missing file is a fresh start and a
// malformed line costs one entry, like the session reader.
fn load_media_log(path string) []MediaLogEntry {
	mut out := []MediaLogEntry{}
	raw := os.read_file(path) or { return out }
	for line in raw.split_into_lines() {
		parts := line.split_n('\t', 3)
		if parts.len < 3 {
			continue
		}
		if !util.all_digits(parts[0]) || !util.all_digits(parts[1]) {
			continue
		}
		out << MediaLogEntry{
			index:  parts[0].int()
			length: parts[1].i64()
			uri:    parts[2]
		}
	}
	return out
}

// resume_point is pure: saved entries are trusted only while they match the
// current playlist in order and fit inside the file. It returns the index of
// the first segment to fetch and the byte offset already on disk.
fn resume_point(saved []MediaLogEntry, segments []MediaSegment, file_size i64) (int, i64) {
	mut next := 0
	mut offset := i64(0)
	for entry in saved {
		if next >= segments.len {
			break
		}
		if entry.index != next || entry.uri != segments[next].uri {
			break
		}
		if offset + entry.length > file_size {
			break
		}
		offset += entry.length
		next++
	}
	return next, offset
}

// append_media_log records one finished segment and closes the handle again.
// Opening per segment keeps the delete at the end of a run safe on Windows,
// where an open file cannot be removed, and a close flushes the line.
fn append_media_log(path string, entry MediaLogEntry) ! {
	mut log := os.open_file(path, 'ab') or { return error('media: cannot open the segment log') }
	log.writeln('${entry.index}\t${entry.length}\t${entry.uri}') or {
		log.close()
		return error('media: cannot record the segment')
	}
	log.close()
}

// fetch assembles the segments into `path`, resuming the ones a previous run
// already wrote and logged. Each segment is bounded; a media playlist cannot
// silently consume an entire disk.
pub fn (f MediaFetcher) fetch(url string, _ plan.Segment, path string) !i64 {
	segments := f.segments_for(url) or { return err }
	return assemble(segments, path, get, f.live_progress, f.cancel)
}

// assemble is the resumable append loop. A segment's log line is flushed
// before the next fetch starts, so a killed process loses at most the segment
// it was fetching; the log, not the file size, is the proof of what the file
// holds.
fn assemble(segments []MediaSegment, path string, get_fn SegmentGet, live &transfer.LiveProgress, cancel &transfer.Cancel) !i64 {
	log_path := segment_log_path(path)
	saved := load_media_log(log_path)
	existing := os.file_size(path)
	start, offset := resume_point(saved, segments, existing)
	// Anything past the trusted prefix is a half-written segment from a
	// killed run: drop it so the file and the log stay in step.
	if existing > offset {
		os.truncate(path, u64(offset)) or { return error('media: cannot trim the partial output') }
	}
	mut file := os.open_file(path, 'r+b') or { return error('media: cannot open output') }
	defer {
		file.close()
	}
	file.seek(offset, .start)!
	if offset > 0 && live != unsafe { nil } {
		// The resumed prefix is real progress: report it so a UI shows the
		// whole file, not just this run's bytes.
		mut lp := live
		lp.add(offset)
		lp.begin_segment(0, offset - 1)
		lp.end_segment(0, offset, true)
	}
	mut written := i64(0)
	mut cells := 0
	for i := start; i < segments.len; i++ {
		segment := segments[i]
		if cancel != unsafe { nil } {
			mut c := cancel
			if c.is_stopped() {
				return error('media: cancelled')
			}
		}
		at := offset + written
		show := live != unsafe { nil } && cells < 64
		if show {
			mut lp := live
			lp.begin_segment(at, -1)
			cells++
		}
		bytes := get_fn(segment.uri, max_segment_bytes) or {
			if show {
				mut lp := live
				lp.end_segment(at, 0, false)
			}
			return err
		}
		if bytes.len > max_segment_bytes {
			return error('media: segment exceeds the size cap')
		}
		file.write(bytes) or { return error('media: cannot write segment') }
		append_media_log(log_path, MediaLogEntry{
			index:  i
			length: bytes.len
			uri:    segment.uri
		}) or { return err }
		written += bytes.len
		if live != unsafe { nil } {
			mut lp := live
			lp.add(i64(bytes.len))
			if show {
				lp.end_segment(at, i64(bytes.len), true)
			}
		}
	}
	os.rm(log_path) or {}
	return written
}
