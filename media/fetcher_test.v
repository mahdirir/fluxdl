module media

import fluxdl.transfer
import os

fn media_test_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'fluxdl-media-test', name)
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or {}
	return dir
}

// FakeGet serves deterministic bytes per URL and can fail at one call, which
// is how an interrupted assembly is reproduced without a socket.
struct FakeGet {
mut:
	calls   []string
	fail_at int = -1
}

fn (mut f FakeGet) get(url string, _limit int) ![]u8 {
	f.calls << url
	if f.fail_at >= 0 && f.calls.len - 1 == f.fail_at {
		return error('fake: segment failed')
	}
	return ('[${url}]').bytes()
}

fn media_segments(n int) []MediaSegment {
	mut out := []MediaSegment{}
	for i in 0 .. n {
		out << MediaSegment{
			uri:   'seg${i}.ts'
			index: i
		}
	}
	return out
}

fn read(path string) []u8 {
	return os.read_bytes(path) or { []u8{} }
}

fn test_media_resume_continues_after_an_interrupted_run() {
	dir := media_test_dir('interrupted')
	path := os.join_path(dir, 'out.ts')
	os.write_file(path, '') or { panic(err.msg()) }
	mut failing := FakeGet{ fail_at: 2 }
	assemble(media_segments(4), path, failing.get, unsafe { nil }, unsafe { nil }) or {
		assert err.msg().contains('fake'), err.msg()
	}
	assert failing.calls.len == 3, '${failing.calls}'
	assert os.file_size(path) > 0, 'the first two segments are on disk'

	mut live := transfer.new_live_progress()
	mut resumed := FakeGet{}
	assemble(media_segments(4), path, resumed.get, live, unsafe { nil }) or { panic(err.msg()) }
	assert resumed.calls == ['seg2.ts', 'seg3.ts'], 'only the missing segments: ${resumed.calls}'
	assert !os.exists(segment_log_path(path)), 'a finished assembly drops its log'

	clean := os.join_path(dir, 'clean.ts')
	os.write_file(clean, '') or { panic(err.msg()) }
	mut all := FakeGet{}
	assemble(media_segments(4), clean, all.get, unsafe { nil }, unsafe { nil }) or { panic(err.msg()) }
	assert read(path) == read(clean), 'the resumed file differs from one clean run'
	assert live.snapshot().done == os.file_size(path), 'the UI total includes the resumed prefix'
}

fn test_media_resume_drops_the_unlogged_tail() {
	dir := media_test_dir('tail')
	path := os.join_path(dir, 'out.ts')
	os.write_file(path, '') or { panic(err.msg()) }
	mut failing := FakeGet{ fail_at: 2 }
	assemble(media_segments(3), path, failing.get, unsafe { nil }, unsafe { nil }) or {}
	trusted := os.file_size(path)
	// A killed write leaves bytes the log never recorded.
	mut tail := os.open_file(path, 'ab') or { panic(err.msg()) }
	tail.write('half a segment'.bytes()) or { panic(err.msg()) }
	tail.close()
	mut resumed := FakeGet{}
	assemble(media_segments(3), path, resumed.get, unsafe { nil }, unsafe { nil }) or { panic(err.msg()) }
	assert resumed.calls == ['seg2.ts'], '${resumed.calls}'
	assert os.file_size(path) > trusted, 'the file grew by exactly the refetched segment'
	assert read(path).bytestr().starts_with('[seg0.ts][seg1.ts][seg2.ts]'), 'the junk tail is gone'
}

fn test_media_resume_restarts_after_a_playlist_change() {
	dir := media_test_dir('changed')
	path := os.join_path(dir, 'out.ts')
	os.write_file(path, '') or { panic(err.msg()) }
	mut failing := FakeGet{ fail_at: 2 }
	assemble(media_segments(3), path, failing.get, unsafe { nil }, unsafe { nil }) or {}
	mut changed := media_segments(3)
	changed[1] = MediaSegment{
		uri:   'moved.ts'
		index: 1
	}
	mut resumed := FakeGet{}
	assemble(changed, path, resumed.get, unsafe { nil }, unsafe { nil }) or { panic(err.msg()) }
	assert resumed.calls == ['moved.ts', 'seg2.ts'], 'the unchanged prefix is kept: ${resumed.calls}'
}

fn test_resume_point_rules() {
	segments := media_segments(3)
	saved := [
		MediaLogEntry{
			index:  0
			length: 5
			uri:    'seg0.ts'
		},
		MediaLogEntry{
			index:  1
			length: 7
			uri:    'seg1.ts'
		},
	]
	mut start, mut offset := resume_point([], segments, 0)
	assert start == 0 && offset == 0, 'a fresh start'
	start, offset = resume_point(saved, segments, 12)
	assert start == 2 && offset == 12, 'both entries fit: ${start} ${offset}'
	start, offset = resume_point(saved, segments, 11)
	assert start == 1 && offset == 5, 'an entry past the file end is not trusted: ${start} ${offset}'
	mut other := media_segments(3)
	other[0] = MediaSegment{
		uri:   'x.ts'
		index: 0
	}
	start, offset = resume_point(saved, other, 12)
	assert start == 0 && offset == 0, 'a changed first segment restarts: ${start} ${offset}'
	start, offset = resume_point(saved, media_segments(1), 12)
	assert start == 1 && offset == 5, 'entries past the playlist end are ignored: ${start} ${offset}'
}
