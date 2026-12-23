// media.v - pure playlist and manifest parsing for HLS and DASH.
//
// Everything here works on text. Nothing opens a socket or writes a file, so
// a hostile playlist can be tested without a network and a media fetcher only
// has to turn the resulting plan into requests.
module media

import encoding.xml
import strings

pub struct Variant {
pub:
	uri       string
	bandwidth int
	width     int
	height    int
}

pub struct MediaSegment {
pub:
	uri      string
	duration f64
	index    int
}

pub struct HlsPlaylist {
pub:
	variants []Variant
	segments []MediaSegment
	// master is true when the document lists variants rather than segments.
	master bool
}

pub struct Preferences {
pub:
	max_width     int
	max_height    int
	min_bandwidth int
	audio         string
	subtitle      string
}

// parse_m3u8 reads both master playlists (EXT-X-STREAM-INF) and media
// playlists (EXTINF). Unknown tags are skipped, which is how a new HLS tag
// degrades to "ignore" instead of breaking an existing download.
pub fn parse_m3u8(raw string) !HlsPlaylist {
	mut variants := []Variant{}
	mut segments := []MediaSegment{}
	mut pending_bandwidth := 0
	mut pending_width := 0
	mut pending_height := 0
	mut pending_duration := 0.0
	mut saw_tag := false
	for line in raw.split_into_lines() {
		mut s := line.trim_space()
		if s == '' {
			continue
		}
		if s.starts_with('#EXT-X-STREAM-INF:') {
			saw_tag = true
			mut attrs := s[18..].split(',')
			for attr in attrs {
				mut kv := attr.trim_space().split('=')
				if kv.len != 2 {
					continue
				}
				match kv[0] {
					'BANDWIDTH' {
						pending_bandwidth = kv[1].int()
					}
					'RESOLUTION' {
						wh := kv[1].split('x')
						if wh.len == 2 {
							pending_width = wh[0].int()
							pending_height = wh[1].int()
						}
					}
					else {}
				}
			}
			continue
		}
		if s.starts_with('#EXTINF:') {
			saw_tag = true
			colon := s.index(':') or { continue }
			pending_duration = s[colon + 1..].trim_space().f64()
			continue
		}
		if s.starts_with('#') {
			continue
		}
		if s.starts_with('#EXTM3U') {
			continue
		}
		if pending_bandwidth > 0 {
			variants << Variant{
				uri:       s
				bandwidth: pending_bandwidth
				width:     pending_width
				height:    pending_height
			}
			pending_bandwidth = 0
			pending_width = 0
			pending_height = 0
		} else {
			segments << MediaSegment{
				uri:      s
				duration: pending_duration
				index:    segments.len
			}
			pending_duration = 0
		}
	}
	if variants.len > 0 {
		return HlsPlaylist{ variants: variants, master: true }
	}
	if !saw_tag {
		return error('media: not an HLS playlist')
	}
	return HlsPlaylist{ segments: segments }
}

pub struct DashRepresentation {
pub mut:
	id             string
	bandwidth      int
	width          int
	height         int
	base_url       string
	init_url       string
	media_template string
	duration       f64
	start_number   int
	count          int
}

// parse_mpd reads the useful subset of a DASH manifest: representations and
// their segment template. Other adaptation sets are ignored.
pub fn parse_mpd(raw string) ![]DashRepresentation {
	doc := xml.XMLDocument.from_string(raw)!
	mut out := []DashRepresentation{}
	duration_total := parse_duration(doc.root.attributes['mediaPresentationDuration'] or { '' })
	visit_mpd(doc.root, duration_total, mut out)
	if out.len == 0 {
		return error('media: no DASH representations')
	}
	return out
}

fn visit_mpd(node xml.XMLNode, total f64, mut out []DashRepresentation) {
	for child in node.children {
		if child is xml.XMLNode {
			if child.name == 'Representation' {
				out << parse_representation(child, total)
				continue
			}
			visit_mpd(child, total, mut out)
		}
	}
}

fn parse_duration(raw string) f64 {
	if raw.len < 2 || raw[0] != `P` || raw[1] != `T` {
		return 0
	}
	s := raw[2..]
	mut hours := 0.0
	mut minutes := 0.0
	mut seconds := 0.0
	mut rest := s
	if rest.contains('H') {
		parts := rest.split('H')
		hours = parts[0].f64()
		rest = parts[1]
	}
	if rest.contains('M') {
		parts := rest.split('M')
		minutes = parts[0].f64()
		rest = parts[1]
	}
	if rest.contains('S') {
		parts := rest.split('S')
		seconds = parts[0].f64()
	}
	return hours * 3600 + minutes * 60 + seconds
}

fn parse_representation(node xml.XMLNode, total f64) DashRepresentation {
	mut rep := DashRepresentation{
		id:           node.attributes['id'] or { '' }
		bandwidth:    (node.attributes['bandwidth'] or { '0' }).int()
		width:        (node.attributes['width'] or { '0' }).int()
		height:       (node.attributes['height'] or { '0' }).int()
		start_number: 1
	}
	for child in node.children {
		if child is xml.XMLNode {
			match child.name {
				'BaseURL' {
					rep.base_url = text_of(child)
				}
				'SegmentTemplate' {
					rep.init_url = child.attributes['initialization'] or { '' }
					rep.media_template = child.attributes['media'] or { '' }
					rep.duration = (child.attributes['duration'] or { '0' }).f64()
					rep.start_number = (child.attributes['startNumber'] or { '1' }).int()
				}
				else {}
			}
		}
	}
	if rep.duration > 0 && total > 0 {
		rep.count = int(total / rep.duration)
	}
	return rep
}

fn text_of(node xml.XMLNode) string {
	mut out := ''
	for part in node.children {
		if part is string {
			out += part
		}
	}
	return out.trim_space()
}

// select_variant prefers the largest representation within the caller's size
// and bandwidth ceiling. An empty result means no variant qualifies.
pub fn select_variant(variants []Variant, prefs Preferences) ?Variant {
	mut best := Variant{}
	mut found := false
	for v in variants {
		if prefs.max_width > 0 && v.width > prefs.max_width {
			continue
		}
		if prefs.max_height > 0 && v.height > prefs.max_height {
			continue
		}
		if prefs.min_bandwidth > 0 && v.bandwidth < prefs.min_bandwidth {
			continue
		}
		if !found || v.bandwidth > best.bandwidth {
			best = v
			found = true
		}
	}
	if found {
		return best
	}
	return none
}

// dash_segments expands a representation's segment template into concrete
// relative URLs. A template without a count yields no segments rather than an
// infinite loop.
pub fn dash_segments(rep DashRepresentation) []MediaSegment {
	mut out := []MediaSegment{}
	if rep.count <= 0 || rep.media_template == '' {
		return out
	}
	for i := 0; i < rep.count; i++ {
		n := rep.start_number + i
		url := rep.media_template.replace('$Number$', n.str()).replace('$Bandwidth$', rep.bandwidth.str())
		out << MediaSegment{
			uri:      url
			duration: rep.duration
			index:    i
		}
	}
	return out
}

// resolve_url joins a reference against the document URL. Absolute URLs and
// protocol-relative URLs are passed through or given the document's scheme.
pub fn resolve_url(base string, reference string) string {
	if reference.starts_with('http://') || reference.starts_with('https://') {
		return reference
	}
	if reference.starts_with('//') {
		scheme := if base.starts_with('https://') { 'https:' } else { 'http:' }
		return scheme + reference
	}
	cut := base.last_index('/') or { return reference }
	return base[..cut + 1] + reference
}

// vtt_to_srt converts WebVTT cue timestamps to SubRip, the export format a
// download manager can hand to a player without further tooling.
pub fn vtt_to_srt(raw string) string {
	mut out := strings.new_builder(256)
	mut index := 0
	for line in raw.split_into_lines() {
		mut s := line.trim_space()
		if s == '' || s == 'WEBVTT' || s.starts_with('NOTE') || s.starts_with('Kind:') || s.starts_with('Language:') {
			continue
		}
		if s.contains(' --> ') {
			index++
			times := s.split(' --> ')
			if times.len != 2 {
				continue
			}
			out.write_string('${index}\n${vtt_time(times[0])} --> ${vtt_time(times[1])}\n')
			continue
		}
		out.write_string(s + '\n')
	}
	return out.str()
}

fn vtt_time(s string) string {
	parts := s.trim_space().split('.')
	clock := parts[0]
	mut millis := ''
	if parts.len > 1 {
		millis = parts[1]
		if millis.len > 3 {
			millis = millis[..3]
		}
		for millis.len < 3 {
			millis += '0'
		}
	} else {
		millis = '000'
	}
	return clock.replace('.', ',') + ',' + millis
}
