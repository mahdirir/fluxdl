// transports - the one place where URL schemes map to transfer.Fetcher
// implementations. Adding a transport means registering a factory here; CLI
// and RPC both ask the registry, so there is no second registration site.
module transports

import fluxdl.ftp
import fluxdl.media
import fluxdl.sftp
import fluxdl.transfer

pub type Factory = fn () &transfer.Fetcher

pub struct Registry {
mut:
	factories       map[string]Factory
	media_factories map[string]Factory
}

// new returns a registry with the built-in HTTP, FTP and SFTP transports.
pub fn new() &Registry {
	return with_http(transfer.new_http_fetcher())
}

// with_http builds a registry that reuses the supplied HTTP fetcher for
// http/https. Sharing one instance preserves its cookie jar and robots cache
// across downloads; FTP/SFTP still get a fresh fetcher per lookup because each
// caches a whole file body.
pub fn with_http(http_fetcher &transfer.Fetcher) &Registry {
	mut registry := &Registry{ factories: map[string]Factory{} }
	registry.register('http', fn [http_fetcher] () &transfer.Fetcher {
		return http_fetcher
	})
	registry.register('https', fn [http_fetcher] () &transfer.Fetcher {
		return http_fetcher
	})
	registry.register('ftp', fn () &transfer.Fetcher {
		return ftp.new_fetcher()
	})
	registry.register('sftp', fn () &transfer.Fetcher {
		return sftp.new_fetcher()
	})
	registry.register_media('.m3u8', fn () &transfer.Fetcher {
		return media.new_media_fetcher()
	})
	registry.register_media('.mpd', fn () &transfer.Fetcher {
		return media.new_media_fetcher()
	})
	return registry
}

// register adds or replaces the factory for a URL scheme.
pub fn (mut r Registry) register(scheme string, factory Factory) {
	r.factories[scheme] = factory
}

// register_media adds a factory for a manifest suffix. HLS and DASH URLs are
// plain HTTP URLs, so the suffix has to win over the scheme in fetcher_for.
pub fn (mut r Registry) register_media(suffix string, factory Factory) {
	r.media_factories[suffix.to_lower()] = factory
}

// fetcher_for returns a fresh fetcher for the URL's scheme, or none when no
// transport claims it. A fresh fetcher matters: FTP/SFTP keep a per-URL body
// cache, so sharing one across downloads would be wrong.
pub fn (r &Registry) fetcher_for(url string) ?&transfer.Fetcher {
	for suffix, factory in r.media_factories {
		if url.to_lower().ends_with(suffix) {
			return factory()
		}
	}
	colon := url.index('://') or { return none }
	scheme := url[..colon].to_lower()
	if scheme in r.factories {
		factory := r.factories[scheme] or { return none }
		return factory()
	}
	return none
}
