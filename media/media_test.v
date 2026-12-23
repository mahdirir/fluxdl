module media

fn test_master_playlist_keeps_variants_for_selection() {
	raw := '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360\nlow.m3u8\n' +
		'#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1280x720\nhigh.m3u8\n'
	list := parse_m3u8(raw) or {
		assert false, err.msg()
		return
	}
	assert list.master, 'a stream-inf playlist is a master playlist'
	assert list.variants.len == 2, '${list.variants.len}'
	chosen := select_variant(list.variants, Preferences{ max_width: 1000 }) or {
		assert false, 'a 640px variant should fit'
		return
	}
	assert chosen.uri == 'low.m3u8', chosen.uri
}

fn test_media_playlist_keeps_segment_order_and_duration() {
	raw := '#EXTM3U\n#EXTINF:10.0,\nseg0.ts\n#EXTINF:9.5,\nseg1.ts\n'
	list := parse_m3u8(raw) or {
		assert false, err.msg()
		return
	}
	assert !list.master && list.segments.len == 2, '${list.segments.len}'
	assert list.segments[0].uri == 'seg0.ts' && list.segments[0].index == 0, list.segments[0].uri
	assert list.segments[1].duration == 9.5, '${list.segments[1].duration}'
}

fn test_a_random_text_file_is_not_a_playlist() {
	parse_m3u8('hello world') or {
		assert err.msg().contains('not an HLS playlist'), err.msg()
		return
	}
	assert false, 'plain text must be rejected'
}

fn test_mpd_representations_expand_into_numbered_segments() {
	raw := '<?xml version="1.0"?><MPD mediaPresentationDuration="PT8S"><Period>' +
		'<AdaptationSet contentType="video"><Representation id="v" bandwidth="1000000" width="1280" height="720">' +
		'<BaseURL>video/</BaseURL>' +
		'<SegmentTemplate initialization="init.mp4" media="$Number$.m4s" duration="4" startNumber="1" />' +
		'</Representation></AdaptationSet></Period></MPD>'
	reps := parse_mpd(raw) or {
		assert false, err.msg()
		return
	}
	assert reps.len == 1, '${reps.len}'
	assert reps[0].count == 2, '8 seconds of 4-second segments: ${reps[0].count}'
	segments := dash_segments(reps[0])
	assert segments.len == 2, '${segments.len}'
	assert segments[0].uri == '1.m4s' && segments[1].uri == '2.m4s', '${segments[0].uri} ${segments[1].uri}'
	assert reps[0].init_url == 'init.mp4', reps[0].init_url
}

fn test_url_resolution_keeps_absolute_references() {
	assert resolve_url('https://h/a/b.m3u8', 'seg.ts') == 'https://h/a/seg.ts', resolve_url('https://h/a/b.m3u8', 'seg.ts')
	assert resolve_url('https://h/a/b.m3u8', 'https://other/seg.ts') == 'https://other/seg.ts', 'absolute URL'
	assert resolve_url('https://h/a/b.m3u8', '//other/seg.ts') == 'https://other/seg.ts', 'protocol-relative URL'
}

fn test_webvtt_exports_as_subrip() {
	raw := 'WEBVTT\n\n00:00:01.500 --> 00:00:03.250\nHello\n\n00:00:04.000 --> 00:00:05.000\nWorld\n'
	srt := vtt_to_srt(raw)
	assert srt.contains('1\n00:00:01,500 --> 00:00:03,250\nHello\n'), srt
	assert srt.contains('2\n00:00:04,000 --> 00:00:05,000\nWorld\n'), srt
}
