module torrent

// Delay samples: the header timestamp wins, otherwise the RTT proxy is used.

fn test_utp_delay_sample_prefers_the_v1_header_timestamp() {
	// 1_000_000 us peer timestamp, 1_050_000 us local clock -> 50 ms.
	got := utp_delay_sample(1_050_000, u32(1_000_000), 800)
	assert got == 50, 'header gives 50 ms, not the 400 ms RTT proxy: ${got}'
}

fn test_utp_delay_sample_derives_a_deterministic_proxy_from_zero_timestamps() {
	assert utp_simulated_one_way_delay(80) == 40, '${utp_simulated_one_way_delay(80)}'
	// A zero timestamp (what legacy peers send) must fall back to half the RTT.
	assert utp_delay_sample(9_000_000, 0, 80) == 40, '${utp_delay_sample(9_000_000, 0, 80)}'
	// A peer clock ahead of ours saturates to the proxy rather than going negative.
	assert utp_delay_sample(10, u32(9_000_000), 60) == 30, '${utp_delay_sample(10, u32(9_000_000), 60)}'
}

// LEDBAT decisions: increase / hold / decrease.

fn test_utp_delay_increases_the_window_below_half_the_target() {
	mut d := new_utp_delay_controller(100, 100, true)
	start := d.cwnd
	assert d.on_delay_sample(10) == .increase, 'the first sample sets the base and grows'
	assert d.cwnd == start + 100, 'one MTU per good sample: ${d.cwnd}'
	assert d.on_delay_sample(15) == .increase, '5 ms of queuing is below the 50 ms half-target'
	assert d.cwnd == start + 200, '${d.cwnd}'
}

fn test_utp_delay_holds_between_half_and_full_target() {
	mut d := new_utp_delay_controller(100, 100, true)
	assert d.on_delay_sample(10) == .increase, 'establish a 10 ms base'
	before := d.cwnd
	// 10 + 70 = 80 ms queuing: above half the target but below the target.
	assert d.on_delay_sample(80) == .hold, 'a mild queue must not grow or shrink the window'
	assert d.cwnd == before, '${d.cwnd}'
}

fn test_utp_delay_decreases_after_the_noise_filter() {
	mut d := new_utp_delay_controller(100, 100, true)
	assert d.on_delay_sample(10) == .increase, 'establish a 10 ms base'
	before := d.cwnd
	assert d.on_delay_sample(120) == .hold, 'one bad sample is filtered out'
	assert d.cwnd == before, 'the filter must not shrink on a single spike: ${d.cwnd}'
	assert d.on_delay_sample(125) == .decrease, 'two bad samples trigger the decrease'
	assert d.cwnd == before / 2, 'multiplicative decrease: ${d.cwnd}'
	assert d.above_target == 0, 'the filter resets after a decrease'
}

fn test_utp_delay_is_bounded_by_the_maximum_window() {
	mut d := new_utp_delay_controller(100, 100, true)
	d.cwnd = utp_delay_max_cwnd_packets * d.mtu
	for i := 0; i < 10; i++ {
		assert d.on_delay_sample(10) == .increase
	}
	assert d.cwnd == utp_delay_max_cwnd_packets * d.mtu, 'the window cannot grow without bound: ${d.cwnd}'
}

// Negative control for the delay rule: with the controller disabled the same
// overload samples must leave the window alone. Removing the `if !d.enabled`
// guard turns this test red.

fn test_utp_delay_disabled_never_adjusts() {
	mut d := new_utp_delay_controller(100, 100, false)
	start := d.cwnd
	assert d.on_delay_sample(10) == .hold
	for i := 0; i < 5; i++ {
		assert d.on_delay_sample(10_000) == .hold, 'a disabled controller must not react to delay'
	}
	assert d.cwnd == start, 'a disabled controller must not change its window: ${d.cwnd}'
	assert d.base_ms == 0, 'a disabled controller must not even record a base: ${d.base_ms}'
}

fn test_utp_effective_window_is_the_smaller_of_both_controllers() {
	mut d := new_utp_delay_controller(100, 100, true)
	d.cwnd = 200
	assert d.effective_cwnd(400) == 200, 'delay control caps the window'
	d.enabled = false
	assert d.effective_cwnd(400) == 400, 'disabled delay control leaves the window-based value'
}

fn test_utp_sender_keeps_both_windows_until_delay_control_is_enabled() {
	mut s := new_utp_sender(100, 100, 0)
	// Default path is unchanged: the delay controller ignores samples.
	assert s.on_delay_sample(10_000) == .hold
	assert s.effective_cwnd() == 400, '${s.effective_cwnd()}'
	s.enable_delay_control()
	assert s.on_delay_sample(10) == .increase, 'the sender now drives the LEDBAT controller'
	assert s.effective_cwnd() == 400, 'the delay window has grown but cwnd is still smaller'
	s.cwnd = 700
	assert s.effective_cwnd() == 500, 'the smaller delay window is the cap: ${s.effective_cwnd()}'
}

// Pure timer calculation.

fn test_utp_sender_next_timeout_is_the_earliest_deadline() {
	mut s := new_utp_sender(100, 100, 0)
	assert s.next_timeout() == none, 'no inflight packets means no deadline'
	s.on_send(1, [u8(1)], 50)
	s.on_send(2, [u8(2)], 10)
	s.on_send(3, [u8(3)], 200)
	next := s.next_timeout() or {
		assert false, 'an outstanding packet must have a deadline'
		return
	}
	assert next == 110, 'the packet sent at tick 10 expires first: ${next}'
	mut p := new_utp_retransmit_pump()
	p.enabled = true
	assert p.wait_ms(60, &s) == 50, '110 - 60: ${p.wait_ms(60, &s)}'
	assert s.due_time(109) == 1, '${s.due_time(109)}'
	assert s.due_time(110) == 0, 'a deadline that has arrived reports zero wait'
	assert s.due_time(5000) == 0, 'an overdue deadline reports zero wait'
}

fn test_utp_sender_backoff_moves_the_next_deadline() {
	mut s := new_utp_sender(100, 100, 0)
	s.on_send(1, [u8(1)], 0)
	assert s.next_timeout() or { 0 } == 100
	s.on_timeout(100)
	next := s.next_timeout() or {
		assert false, 'the retransmitted packet has a new deadline'
		return
	}
	assert next == 300, 'the backed-off RTO moves the deadline: ${next}'
}

// Negative control for the autonomous rule: a disabled pump never fires,
// however overdue the sender is.

fn test_utp_retransmit_pump_disabled_never_fires() {
	mut s := new_utp_sender(100, 100, 0)
	s.on_send(1, [u8(1)], 0)
	mut p := new_utp_retransmit_pump()
	assert !p.enabled, 'the pump starts disabled'
	assert !p.due(50_000, &s), 'a disabled pump must ignore an overdue packet'
	assert p.wait_ms(50_000, &s) == 0, 'a disabled pump must not ask for a sleep'
	p.record_round()
	assert p.rounds == 1, 'round accounting is independent of the gate'
}

fn test_utp_retransmit_pump_enabled_fires_at_the_deadline() {
	mut s := new_utp_sender(100, 100, 0)
	s.on_send(1, [u8(1)], 10)
	mut p := new_utp_retransmit_pump()
	p.enabled = true
	assert !p.due(50, &s), 'not due before the RTO'
	assert p.wait_ms(50, &s) == 60, '${p.wait_ms(50, &s)}'
	assert p.due(110, &s), 'due exactly at the deadline'
	assert p.due(5000, &s), 'still due after the deadline'
	empty := new_utp_sender(100, 100, 0)
	assert !p.due(110, &empty), 'an empty sender has no deadline'
}
