// utp_state.v - pure BEP 29 reliability state machines.
//
// Nothing in this file opens a socket or reads a clock. The sender works in
// abstract ticks supplied by the caller, and the receiver is driven by
// already-decoded packets, so every rule here is testable offline. UtpConn in
// utp.v is the only place these machines meet a real UDP socket.
module torrent

pub const utp_sack_kind = u8(1)
pub const utp_default_mtu = 1400
pub const utp_initial_cwnd_packets = 4
pub const utp_initial_ssthresh_packets = 64
pub const utp_default_rto_ticks = 1000
pub const utp_receive_buffer_limit = 64
pub const utp_max_retransmits = 8

// utp_seq_diff is RFC 1982 serial arithmetic: the signed distance from b to
// a, using the half-range rule so comparisons keep working across the 16-bit
// wrap. Both inputs are u16, but the intermediate is u32 so the subtraction
// cannot wrap before the mask is applied.
fn utp_seq_diff(a u16, b u16) i16 {
	return i16((u32(a) + u32(0x10000) - u32(b)) & u32(0xffff))
}

// utp_seq_add advances a sequence number with the wrap required by BEP 29.
pub fn utp_seq_add(a u16, n u16) u16 {
	return u16((u32(a) + u32(n)) & u32(0xffff))
}

pub fn utp_seq_lt(a u16, b u16) bool {
	return utp_seq_diff(a, b) < 0
}

pub struct UtpBufferedPacket {
pub:
	seq_nr  u16
	payload []u8
}

// UtpReceiver turns an out-of-order packet stream into an in-order byte
// stream. ack_nr is the cumulative acknowledgement: everything up to and
// including it has been handed to the reader. Packets after a gap are held in
// `buffered`, capped by `limit` so a hostile peer cannot grow memory without
// bound. `ready` holds contiguous payloads waiting for recv().
pub struct UtpReceiver {
pub:
	limit int
pub mut:
	ack_nr   u16
	ready    [][]u8
	buffered []UtpBufferedPacket
}

pub fn new_utp_receiver(initial_ack u16, limit int) UtpReceiver {
	cap_limit := if limit > 0 { limit } else { utp_receive_buffer_limit }
	return UtpReceiver{
		limit:  cap_limit
		ack_nr: initial_ack
	}
}

fn (r &UtpReceiver) find_buffered(seq_nr u16) int {
	for i, p in r.buffered {
		if p.seq_nr == seq_nr {
			return i
		}
	}
	return -1
}

fn (mut r UtpReceiver) drain() {
	mut next := utp_seq_add(r.ack_nr, u16(1))
	mut idx := r.find_buffered(next)
	for idx >= 0 {
		r.ready << r.buffered[idx].payload
		r.ack_nr = next
		r.buffered.delete(idx)
		next = utp_seq_add(r.ack_nr, u16(1))
		idx = r.find_buffered(next)
	}
}

// on_data accepts one ST_DATA payload. It returns true only when the packet
// advanced the in-order stream; duplicates and packets past the buffer limit
// are dropped without moving ack_nr.
pub fn (mut r UtpReceiver) on_data(seq_nr u16, payload []u8) bool {
	if utp_seq_diff(seq_nr, r.ack_nr) <= 0 {
		return false
	}
	if r.find_buffered(seq_nr) >= 0 {
		return false
	}
	if seq_nr == utp_seq_add(r.ack_nr, u16(1)) {
		r.ack_nr = seq_nr
		r.ready << payload.clone()
		r.drain()
		return true
	}
	if r.buffered.len >= r.limit {
		return false
	}
	mut at := r.buffered.len
	for i, p in r.buffered {
		if utp_seq_lt(seq_nr, p.seq_nr) {
			at = i
			break
		}
	}
	r.buffered.insert(at, UtpBufferedPacket{ seq_nr: seq_nr, payload: payload.clone() })
	return false
}

pub fn (mut r UtpReceiver) pop_ready() ?[]u8 {
	if r.ready.len == 0 {
		return none
	}
	out := r.ready[0]
	r.ready.delete(0)
	return out
}

pub fn (r &UtpReceiver) remaining_bytes() int {
	return (r.limit - r.buffered.len) * utp_default_mtu
}

// utp_build_sack produces the v1 selective-ACK extension for the packets held
// after a gap. BEP 29 bit 0 of byte 0 is ack_nr + 2, and the extension length
// must be a multiple of four bytes.
pub fn utp_build_sack(ack_nr u16, buffered []UtpBufferedPacket) ?UtpExtension {
	mut top := -1
	for p in buffered {
		idx := int(utp_seq_diff(p.seq_nr, ack_nr)) - 2
		if idx > top {
			top = idx
		}
	}
	if top < 0 {
		return none
	}
	needed := (top + 1 + 7) / 8
	nbytes := ((needed + 3) / 4) * 4
	mut bits := []u8{len: nbytes}
	for p in buffered {
		idx := int(utp_seq_diff(p.seq_nr, ack_nr)) - 2
		if idx < 0 || idx / 8 >= nbytes {
			continue
		}
		bits[idx / 8] = bits[idx / 8] | u8(1 << (idx % 8))
	}
	return UtpExtension{ kind: utp_sack_kind, data: bits }
}

pub fn (r &UtpReceiver) sack_extension() ?UtpExtension {
	return utp_build_sack(r.ack_nr, r.buffered)
}

pub fn utp_sack_bitfield(packet &UtpPacket) []u8 {
	for ext in packet.extensions {
		if ext.kind == utp_sack_kind {
			return ext.data
		}
	}
	return []u8{}
}

// utp_is_sacked reports whether seq_nr is marked in a selective ACK whose
// cumulative field is ack_nr.
pub fn utp_is_sacked(ack_nr u16, bitfield []u8, seq_nr u16) bool {
	idx := int(utp_seq_diff(seq_nr, ack_nr)) - 2
	if idx < 0 || idx / 8 >= bitfield.len {
		return false
	}
	return (bitfield[idx / 8] & u8(1 << (idx % 8))) != 0
}

pub struct UtpSentPacket {
pub:
	seq_nr  u16
	payload []u8
pub mut:
	sent_tick   u64
	retransmits int
}

// UtpSender is a byte-based congestion window with TCP-style slow start and
// congestion avoidance. cwnd and ssthresh are in bytes; time is measured in
// caller-supplied ticks (UtpConn supplies milliseconds).
pub struct UtpSender {
pub:
	mtu       int
	rto_ticks u64
pub mut:
	cwnd          int
	ssthresh      int
	inflight      []UtpSentPacket
	highest_acked u16
	dup_acks      int
	backoff       int
	sent_count    int
	retrans_count int
	// LEDBAT window lives alongside cwnd; the sender uses the smaller of the
	// two. It is disabled until enable_delay_control() is called.
	delay_ctl UtpDelayController
}

pub fn new_utp_sender(mtu int, rto_ticks u64, initial_ack u16) UtpSender {
	unit := if mtu > 0 { mtu } else { utp_default_mtu }
	rto := if rto_ticks > 0 { rto_ticks } else { utp_default_rto_ticks }
	return UtpSender{
		mtu:           unit
		rto_ticks:     rto
		cwnd:          utp_initial_cwnd_packets * unit
		ssthresh:      utp_initial_ssthresh_packets * unit
		highest_acked: initial_ack
		delay_ctl:     new_utp_delay_controller(unit, 0, false)
	}
}

pub fn (s &UtpSender) in_flight_bytes() int {
	mut total := 0
	for p in s.inflight {
		total += if p.payload.len > 0 { p.payload.len } else { 1 }
	}
	return total
}

pub fn (s &UtpSender) can_send() bool {
	return s.in_flight_bytes() < s.effective_cwnd()
}

// effective_cwnd is the window both controllers agree on: the delay-based
// cap only applies once it is explicitly enabled.
pub fn (s &UtpSender) effective_cwnd() int {
	return s.delay_ctl.effective_cwnd(s.cwnd)
}

pub fn (mut s UtpSender) enable_delay_control() {
	s.delay_ctl.enabled = true
}

pub fn (mut s UtpSender) on_delay_sample(measured_ms u64) UtpDelayDecision {
	return s.delay_ctl.on_delay_sample(measured_ms)
}

// rtt_for_ack reads the send tick of the oldest packet covered by an ACK.
// It must be called before on_ack removes that packet from inflight.
pub fn (s &UtpSender) rtt_for_ack(ack_nr u16, now_tick u64) ?u64 {
	for p in s.inflight {
		if utp_seq_diff(p.seq_nr, ack_nr) <= 0 {
			if now_tick < p.sent_tick {
				return none
			}
			return now_tick - p.sent_tick
		}
	}
	return none
}

pub fn (mut s UtpSender) on_send(seq_nr u16, payload []u8, tick u64) {
	s.inflight << UtpSentPacket{
		seq_nr:    seq_nr
		payload:   payload.clone()
		sent_tick: tick
	}
	s.sent_count++
}

fn (mut s UtpSender) grow_window() {
	if s.cwnd < s.ssthresh {
		s.cwnd += s.mtu
	} else {
		s.cwnd += (s.mtu * s.mtu) / s.cwnd
	}
}

// on_ack consumes a cumulative ACK plus its optional SACK bitfield and returns
// the number of packets that were newly acknowledged. Duplicate ACKs do not
// grow the window.
pub fn (mut s UtpSender) on_ack(ack_nr u16, bitfield []u8) int {
	mut newly := 0
	mut i := 0
	for i < s.inflight.len {
		p := s.inflight[i]
		acked := utp_seq_diff(p.seq_nr, ack_nr) <= 0 || utp_is_sacked(ack_nr, bitfield, p.seq_nr)
		if acked {
			s.inflight.delete(i)
			newly++
			s.grow_window()
			continue
		}
		i++
	}
	if newly == 0 {
		s.dup_acks++
	} else {
		s.dup_acks = 0
		if utp_seq_diff(ack_nr, s.highest_acked) > 0 {
			s.highest_acked = ack_nr
		}
	}
	return newly
}

pub fn (s &UtpSender) effective_rto() u64 {
	mut shift := u32(s.backoff)
	if shift > 20 {
		shift = 20
	}
	return s.rto_ticks * (u64(1) << shift)
}

// due returns copies of the unacknowledged packets whose timer has expired at
// `tick`, using the current (backed-off) RTO.
pub fn (s &UtpSender) due(tick u64) []UtpSentPacket {
	rto := s.effective_rto()
	mut out := []UtpSentPacket{}
	for p in s.inflight {
		if tick >= p.sent_tick + rto {
			out << p
		}
	}
	return out
}

// next_timeout is the earliest absolute tick at which any outstanding packet
// becomes due. No inflight packets means no deadline.
pub fn (s &UtpSender) next_timeout() ?u64 {
	if s.inflight.len == 0 {
		return none
	}
	rto := s.effective_rto()
	mut earliest := s.inflight[0].sent_tick + rto
	for p in s.inflight {
		at := p.sent_tick + rto
		if at < earliest {
			earliest = at
		}
	}
	return earliest
}

// due_time is the pure timer calculation used by the pump: milliseconds
// remaining until the next retransmission, zero when one is due now or when
// nothing is outstanding.
pub fn (s &UtpSender) due_time(now u64) u64 {
	next := s.next_timeout() or { return 0 }
	if now >= next {
		return 0
	}
	return next - now
}

// on_timeout retransmits the oldest unacknowledged packet, halves ssthresh,
// resets cwnd to one packet and doubles the RTO. After utp_max_retransmits the
// packet is dropped so a dead peer cannot keep the window pinned forever.
pub fn (mut s UtpSender) on_timeout(tick u64) []UtpSentPacket {
	mut out := []UtpSentPacket{}
	if s.inflight.len == 0 {
		return out
	}
	if s.cwnd / 2 > s.mtu {
		s.ssthresh = s.cwnd / 2
	} else {
		s.ssthresh = s.mtu
	}
	s.cwnd = s.mtu
	if s.backoff < utp_max_retransmits {
		s.backoff++
	}
	mut p := s.inflight[0]
	if p.retransmits >= utp_max_retransmits {
		s.inflight.delete(0)
		return out
	}
	p.sent_tick = tick
	p.retransmits++
	s.inflight[0] = p
	s.retrans_count++
	out << p
	return out
}
