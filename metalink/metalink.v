// metalink.v - the useful subset of Metalink 3 and 4 documents: files, their
// URLs, hashes, chunk hashes and preference tags. A Metalink is untrusted
// input, so unknown elements are ignored and empty fields are skipped rather
// than trusted as filenames. Every rule here is pure and tested offline.
module metalink

import encoding.xml
import fluxdl.checksum

pub struct ChunkHash {
pub:
	algo   string
	digest string
	length i64
}

pub struct Preferences {
pub:
	location []string
	language []string
	protocol []string
	os       []string
}

pub struct MetalinkFile {
pub mut:
	name      string
	urls      []string
	hashes    map[string]string
	chunks    []ChunkHash
	location  []string
	language  []string
	protocol  []string
	os        []string
	signature string
}

pub struct Document {
pub:
	version   string
	files     []MetalinkFile
	signature string
}

// parse returns the usable files declared in a Metalink document.
pub fn parse(raw string) ![]MetalinkFile {
	doc := parse_document(raw) or { return err }
	return doc.files
}

// parse_document also keeps the version and the optional detached signature.
pub fn parse_document(raw string) !Document {
	doc := xml.XMLDocument.from_string(raw)!
	mut out := []MetalinkFile{}
	mut version := doc.root.attributes['version'] or { '' }
	mut signature := ''
	for top in doc.root.children {
		if top is xml.XMLNode && top.name == 'files' {
			for item in top.children {
				if item is xml.XMLNode && item.name == 'file' {
					entry := parse_file(item)
					if entry.name != '' && entry.urls.len > 0 {
						out << entry
					}
				}
			}
		}
		if top is xml.XMLNode && top.name == 'signature' {
			// The signature is kept for the caller to store as `.sig`; fluxdl
			// does not pretend to verify OpenPGP itself.
			signature = text_of(top)
		}
	}
	return Document{
		version:   version
		files:     out
		signature: signature
	}
}

fn parse_file(node xml.XMLNode) MetalinkFile {
	mut file := MetalinkFile{
		name:   node.attributes['name'] or { '' }
		urls:   []
		hashes: map[string]string{}
	}
	for item in node.children {
		if item is xml.XMLNode {
			match item.name {
				'url' {
					u := text_of(item)
					if u != '' {
						file.urls << u
					}
					for key, value in item.attributes {
						if key in ['location', 'language', 'protocol', 'os'] && value != '' {
							match key {
								'location' { file.location << value }
								'language' { file.language << value }
								'protocol' { file.protocol << value }
								'os' { file.os << value }
								else {}
							}
						}
					}
				}
				'hash' {
					algo := item.attributes['type'] or { 'sha256' }
					value := text_of(item)
					if value != '' {
						file.hashes[algo] = value
					}
				}
				'chunk' {
					mut length := i64(0)
					for attr, value in item.attributes {
						if attr == 'length' {
							length = value.i64()
						}
					}
					mut digests := map[string]string{}
					for part in item.children {
						if part is xml.XMLNode && part.name == 'hash' {
							algo := part.attributes['type'] or { 'sha256' }
							digests[algo] = text_of(part)
						}
					}
					for algo, digest in digests {
						file.chunks << ChunkHash{
							algo:   algo
							digest: digest
							length: length
						}
					}
				}
				'signature' {
					file.signature = text_of(item)
				}
				else {}
			}
		}
	}
	return file
}

fn text_of(node xml.XMLNode) string {
	mut text := ''
	for part in node.children {
		match part {
			string {
				text += part
			}
			else {}
		}
	}
	return text.trim_space()
}

// filter applies Metalink location/language/protocol/os preferences. A file
// with no tag for a preferred dimension is kept: a missing tag means "any",
// not "none". With no preferences every file is kept.
pub fn filter(files []MetalinkFile, prefs Preferences) []MetalinkFile {
	mut out := []MetalinkFile{}
	for file in files {
		if !matches(file.location, prefs.location) || !matches(file.language, prefs.language)
			|| !matches(file.protocol, prefs.protocol) || !matches(file.os, prefs.os) {
			continue
		}
		out << file
	}
	return out
}

fn matches(tags []string, wanted []string) bool {
	if wanted.len == 0 || tags.len == 0 {
		return true
	}
	for want in wanted {
		for tag in tags {
			if tag == want {
				return true
			}
		}
	}
	return false
}

// with_base_uri resolves relative file URLs against metalink-base-uri. An
// absolute URL is never rewritten.
pub fn with_base_uri(files []MetalinkFile, base string) []MetalinkFile {
	if base == '' {
		return files
	}
	prefix := if base.ends_with('/') { base } else { base + '/' }
	mut out := []MetalinkFile{}
	for file in files {
		mut resolved := MetalinkFile{
			name:      file.name
			urls:      []
			hashes:    file.hashes
			chunks:    file.chunks
			location:  file.location
			language:  file.language
			protocol:  file.protocol
			os:        file.os
			signature: file.signature
		}
		for url in file.urls {
			resolved.urls << if url.contains('://') { url } else { prefix + url }
		}
		out << resolved
	}
	return out
}

// check_chunks verifies every declared chunk against the bytes at its offset.
// A mismatch is an error the download path turns into a failed download, the
// same outcome as a whole-file checksum mismatch.
pub fn check_chunks(chunks []ChunkHash, data []u8) !bool {
	mut offset := 0
	for chunk in chunks {
		if chunk.length <= 0 || offset + int(chunk.length) > data.len {
			return error('metalink: chunk range is out of bounds')
		}
		got := checksum.hash_bytes(data[offset..offset + int(chunk.length)], chunk.algo) or {
			return error(err.msg())
		}
		if got != chunk.digest {
			return false
		}
		offset += int(chunk.length)
	}
	return true
}
