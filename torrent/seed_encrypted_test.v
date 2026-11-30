module torrent

fn test_encrypted_seed_targets_are_pure_and_bounded() {
	target, _, seconds := seed_targets(1000, 1.5, 30)
	assert target == 1500, 'a ratio of 1.5 on 1000 bytes means 1500 uploaded: ${target}'
	assert seconds == 30, seconds.str()
	none_target, _, none_seconds := seed_targets(1000, 0, 0)
	assert none_target == 0 && none_seconds == 0, 'no limits means an unbounded seed'
	assert should_stop(1500, target, 0, 0), 'ratio reached'
}
