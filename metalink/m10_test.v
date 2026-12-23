module metalink

const metalink3_doc = '<?xml version="1.0"?><metalink version="3.0"><files>' +
	'<file name="a.iso"><url location="de" protocol="https">https://h/a.iso</url>' +
	'<hash type="sha256">ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad</hash>' +
	'<chunk length="3"><hash type="sha256">ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad</hash></chunk>' +
	'</file></files><signature>abc</signature></metalink>'

fn test_metalink3_document_keeps_version_signature_and_preferences() {
	parsed := parse_document(metalink3_doc) or {
		assert false, err.msg()
		return
	}
	assert parsed.version == '3.0', parsed.version
	assert parsed.signature == 'abc', parsed.signature
	assert parsed.files.len == 1, '${parsed.files.len}'
	assert parsed.files[0].location == ['de'], '${parsed.files[0].location}'
	assert parsed.files[0].protocol == ['https'], '${parsed.files[0].protocol}'
	assert parsed.files[0].chunks.len == 1, '${parsed.files[0].chunks.len}'
}

fn test_preferences_drop_files_that_do_not_match() {
	files := parse(metalink3_doc) or { panic(err.msg()) }
	assert filter(files, Preferences{ location: ['de'] }).len == 1, 'a matching location keeps the file'
	assert filter(files, Preferences{ location: ['fr'] }).len == 0, 'a different location drops it'
	assert filter(files, Preferences{ os: ['linux'] }).len == 1, 'an untagged dimension means any'
}

fn test_base_uri_resolves_only_relative_urls() {
	files := parse('<metalink version="3.0"><files><file name="a"><url>part.iso</url>' +
		'<url>https://other/part.iso</url></file></files></metalink>') or { panic(err.msg()) }
	resolved := with_base_uri(files, 'https://h/mirror')
	assert resolved[0].urls[0] == 'https://h/mirror/part.iso', resolved[0].urls[0]
	assert resolved[0].urls[1] == 'https://other/part.iso', resolved[0].urls[1]
}

fn test_chunk_hashes_are_checked_before_a_download_is_complete() {
	files := parse(metalink3_doc) or { panic(err.msg()) }
	assert check_chunks(files[0].chunks, 'abc'.bytes()) or { false }, 'matching chunk'
	assert !(check_chunks(files[0].chunks, 'abd'.bytes()) or { false }), 'a corrupt chunk is a failure'
	assert check_chunks([], ''.bytes()) or { false }, 'no declared chunks means nothing to check'
}
