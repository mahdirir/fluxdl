// checksum.v - md5/sha1/sha256 over bytes or a completed file.
//
// A checksum is only useful when a mismatch changes the outcome, so verify_file
// returns a boolean the caller must act on rather than logging a warning.
module checksum

import crypto.md5
import crypto.sha1
import crypto.sha256
import encoding.hex
import os

// hash_bytes returns the lowercase hex digest of data with the named algorithm.
pub fn hash_bytes(data []u8, algo string) !string {
	match algo.to_lower() {
		'md5' {
			return hex.encode(md5.sum(data), hex.EncodeParams{})
		}
		'sha1' {
			return hex.encode(sha1.sum(data), hex.EncodeParams{})
		}
		'sha256' {
			return hex.encode(sha256.sum(data), hex.EncodeParams{})
		}
		else {
			return error('checksum: unsupported algorithm ${algo}')
		}
	}
}

// hash_file streams a completed download through the digest in 64 KiB chunks.
// A 4 GiB file must not become a 4 GiB string just to be verified.
pub fn hash_file(path string, algo string) !string {
	mut file := os.open_file(path, 'rb')!
	defer {
		file.close()
	}
	mut buf := []u8{len: 64 * 1024}
	match algo.to_lower() {
		'md5' {
			mut digest := md5.new()
			for {
				n := file.read(mut buf) or {
					if err is os.Eof {
						break
					}
					return err
				}
				if n == 0 {
					break
				}
				digest.write(buf[..n])!
			}
			return hex.encode(digest.sum([]), hex.EncodeParams{})
		}
		'sha1' {
			mut digest := sha1.new()
			for {
				n := file.read(mut buf) or {
					if err is os.Eof {
						break
					}
					return err
				}
				if n == 0 {
					break
				}
				digest.write(buf[..n])!
			}
			return hex.encode(digest.sum([]), hex.EncodeParams{})
		}
		'sha256' {
			mut digest := sha256.new()
			for {
				n := file.read(mut buf) or {
					if err is os.Eof {
						break
					}
					return err
				}
				if n == 0 {
					break
				}
				digest.write(buf[..n])!
			}
			return hex.encode(digest.sum([]), hex.EncodeParams{})
		}
		else {
			return error('checksum: unsupported algorithm ${algo}')
		}
	}
}

// Spec is one `checksum` option: either `TYPE=DIGEST` or a bare digest whose
// length identifies the algorithm.
pub struct Spec {
pub:
	algo   string
	digest string
}

// parse_spec is pure so the wire form can be tested without a file.
pub fn parse_spec(expected string) !Spec {
	s := expected.trim_space().to_lower()
	mut algo := ''
	mut want := s
	at := s.index('=') or { -1 }
	if at > 0 {
		algo = s[..at]
		want = s[at + 1..]
	} else {
		algo = match s.len {
			32 { 'md5' }
			40 { 'sha1' }
			64 { 'sha256' }
			else { '' }
		}
	}
	if algo != 'md5' && algo != 'sha1' && algo != 'sha256' {
		return error('checksum: expected digest must be md5=, sha1= or sha256=')
	}
	needed := if algo == 'md5' {
		32
	} else if algo == 'sha1' {
		40
	} else {
		64
	}
	if want.len != needed {
		return error('checksum: ${algo} digest must be ${needed} hex chars')
	}
	return Spec{ algo: algo, digest: want }
}

// verify_file picks the algorithm from `TYPE=DIGEST` (or the digest length)
// and compares. A malformed spec fails the download instead of being a warning.
pub fn verify_file(path string, expected string) !bool {
	spec := parse_spec(expected) or { return error(err.msg()) }
	got := hash_file(path, spec.algo)!
	return got == spec.digest
}
