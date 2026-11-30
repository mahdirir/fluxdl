// utp_delay.v - pure LEDBAT-style delay controller and autonomous retransmit
// pump gate. Nothing here opens a socket, reads a clock or sleeps: every
// transition is driven by values the caller supplies, so the whole decision
// surface is covered by `v test` offline.
//
// Delay samples are milliseconds. When a peer puts a microsecond timestamp in
// the v1 header we convert the relative one-way delay to ms; when it sends
// zeros we derive a deterministic half-RTT proxy. Both paths feed the same
// on_delay_sample transition, which owns a window alongside the existing
// window-based controller (the effective window is their minimum).
module torrent

pub const utp_delay_target_ms = u64(100)
pub const utp_delay_noise_samples = 2
pub const utp_delay_max_cwnd_packets = 1024

pub enum UtpDelayDecision {
	increase
	decrease
	hold
}

pub struct UtpDelayController {
pub:
	mtu       int
	target_ms u64
pub mut:
	enabled      bool
	base_ms      u64
	cwnd         int
	above_target int
}

pub fn new_utp_delay_controller(mtu int, target_ms u64, enabled bool) UtpDelayController {
	unit := if mtu > 0 { mtu } else { utp_default_mtu }
	target := if target_ms > 0 { target_ms } else { utp_delay_target_ms }
	return UtpDelayController{
		mtu:       unit
		target_ms: target
		enabled:   enabled
		cwnd:      utp_initial_cwnd_packets * unit
	}
}

// utp_simulated_one_way_delay is the deterministic stand-in for a missing v1
// timestamp: half the observed RTT, in the same millisecond unit as the
// header-derived signal. It is deliberately simple so an offline test can
// predict it exactly.
pub fn utp_simulated_one_way_delay(rtt_ms u64) u64 {
	return rtt_ms / 2
}

// utp_delay_sample turns what recv() observed into one one-way-delay sample.
// A non-zero peer timestamp wins; zero timestamps fall back to the RTT proxy.
// A peer whose clock is ahead of ours saturates to the proxy rather than
// reporting a nonsense delay.
pub fn utp_delay_sample(now_us u64, peer_timestamp u32, rtt_ms u64) u64 {
	if peer_timestamp != 0 && now_us >= u64(peer_timestamp) {
		return (now_us - u64(peer_timestamp)) / 1000
	}
	return utp_simulated_one_way_delay(rtt_ms)
}

// on_delay_sample is the LEDBAT state transition. The base delay is the
// smallest sample seen; queuing delay is the sample minus that base, so an
// unknown clock offset cancels out. Below half the target the window grows by
// one MTU, above the target it halves after a short noise filter, and in
// between it holds. When disabled it always holds - the negative control.
pub fn (mut d UtpDelayController) on_delay_sample(measured_ms u64) UtpDelayDecision {
	if !d.enabled {
		return .hold
	}
	if d.base_ms == 0 || measured_ms < d.base_ms {
		d.base_ms = measured_ms
	}
	queued := measured_ms - d.base_ms
	if queued >= d.target_ms {
		d.above_target++
		if d.above_target >= utp_delay_noise_samples {
			d.above_target = 0
			if d.cwnd > d.mtu {
				d.cwnd /= 2
			} else {
				d.cwnd = d.mtu
			}
			return .decrease
		}
		return .hold
	}
	d.above_target = 0
	if queued <= d.target_ms / 2 {
		cap := utp_delay_max_cwnd_packets * d.mtu
		if d.cwnd < cap {
			d.cwnd += d.mtu
		}
		return .increase
	}
	return .hold
}

pub fn (d &UtpDelayController) effective_cwnd(window_cwnd int) int {
	if !d.enabled {
		return window_cwnd
	}
	if d.cwnd < window_cwnd {
		return d.cwnd
	}
	return window_cwnd
}

// UtpRetransmitPump is the gate for the autonomous retransmit loop. It is
// inert by default: only enable_auto_retransmit() flips `enabled`, so tests
// exercise the rules without ever starting a background timer.
pub struct UtpRetransmitPump {
pub mut:
	enabled bool
	rounds  int
}

pub fn new_utp_retransmit_pump() UtpRetransmitPump {
	return UtpRetransmitPump{}
}

// due is pure: with the pump disabled it is never due, however far the
// sender's deadline has passed. That is the negative control for the
// autonomous rule.
pub fn (p &UtpRetransmitPump) due(now u64, s &UtpSender) bool {
	if !p.enabled {
		return false
	}
	if s.inflight.len == 0 {
		return false
	}
	return s.due_time(now) == 0
}

// wait_ms is the sleep length the bounded loop should use. Disabled -> zero,
// so a disabled loop cannot delay shutdown either.
pub fn (p &UtpRetransmitPump) wait_ms(now u64, s &UtpSender) u64 {
	if !p.enabled {
		return 0
	}
	return s.due_time(now)
}

pub fn (mut p UtpRetransmitPump) record_round() {
	p.rounds++
}
