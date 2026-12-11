module torrent

// The adapter feeds wall-clock microseconds to net.utp, which rejects a
// backwards clock. utp_monotonic is the clamp that upholds that contract:
// a stepped-back wall clock must return the last value handed out, while a
// forward or equal one passes through unchanged.

fn test_utp_monotonic_clock_never_goes_backwards() {
	assert utp_monotonic(100, 50) == 100, 'a backwards wall clock must hold the last value'
	assert utp_monotonic(100, 100) == 100, 'an equal wall clock is already monotonic'
	assert utp_monotonic(100, 101) == 101, 'a forward wall clock passes through'
	assert utp_monotonic(0, 0) == 0, 'zero is a fixed point, not a special case'
}
