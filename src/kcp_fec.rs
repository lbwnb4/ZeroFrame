use hbb_common::{
    bytes::{BufMut, Bytes, BytesMut},
    sodiumoxide::crypto::{hash::sha256, secretbox},
};
use kcp_sys::packet_def::KcpPacketHeader;
use std::{
    collections::{HashMap, VecDeque},
    sync::atomic::{AtomicBool, AtomicU32, Ordering},
    time::{Duration, Instant},
};

const MAGIC_CTRL: [u8; 4] = *b"ZFFC";
const MAGIC_DATA: [u8; 4] = *b"ZFFD";
const MAGIC_PARITY: [u8; 4] = *b"ZFFP";
const MAGIC_FAST_INPUT: [u8; 4] = *b"ZFFI";

pub const FEC_CTRL_LEN: usize = 12;
const FEC_HEADER_LEN: usize = 12;
const FEC_VERSION: u8 = 2;

const FAST_INPUT_VERSION: u8 = 1;
pub const FAST_INPUT_BEACON_LEN: usize = 8;
const FAST_INPUT_PLAINTEXT_LEN: usize = 10;
const FAST_INPUT_WIRE_LEN: usize = 4 + 8 + FAST_INPUT_PLAINTEXT_LEN + secretbox::MACBYTES;
const FAST_INPUT_KIND_ABS_MOVE: u8 = 1;
const FAST_INPUT_KIND_REL_MOVE: u8 = 2;
const FAST_INPUT_DIR_C2S: u8 = 1;

const CTRL_KIND_HELLO: u8 = 1;
const CTRL_KIND_STATS: u8 = 2;

const IKCP_CMD_PUSH: u8 = 81;
const IKCP_HEADER_LEN: usize = 24;

// Pacing spreads large bursty frames (e.g. 60-128KB keyframes) into ~14KB / 1ms sub-bursts
// without adding any delay to normal <= 14KB P-frames or limiting steady throughput.
const PACING_BURST_PACKETS: usize = 12;
const PACING_STEP: Duration = Duration::from_millis(1);
const PACING_MAX_QUEUE: usize = 512;

const FEC_MIN_SHARDS: u8 = 2;
const FEC_MAX_SHARDS: u8 = 12;
const FEC_LIGHT_SHARDS: u8 = 6; // ~16.7% parity
const FEC_MEDIUM_SHARDS: u8 = 5; // 20% parity
const FEC_HIGH_SHARDS: u8 = 4; // 25% parity under >=7% heavy loss
const FEC_PARTIAL_FLUSH_DELAY: Duration = Duration::from_millis(3);
const FEC_MAX_DECODE_GROUPS: usize = 48;
const FEC_CTRL_INTERVAL: Duration = Duration::from_secs(1);
const FEC_CLEAN_DECAY_SECS: u32 = 10;

// Small KCP DATA packets (KeyEvent, MouseDown/Up, TestDelay) on low-rate/non-FEC
// streams have no following packets to trigger KCP fast-retransmit when lost on Wi-Fi.
// Sending 1-2 spaced duplicate UDP copies (deduplicated natively by KCP sn) avoids
// 100-1000ms RTO head-of-line stalls with negligible bandwidth overhead.
const SMALL_INPUT_DUP_MAX_BYTES: usize = 300;
const SMALL_INPUT_DUP_DELAY_1: Duration = Duration::from_millis(4);
const SMALL_INPUT_DUP_DELAY_2: Duration = Duration::from_millis(10);
const SMALL_INPUT_DUP_MAX_QUEUE: usize = 32;

const NO_LOSS_SENTINEL: u32 = u32::MAX;

static TRANSPORT_CONGESTED: AtomicBool = AtomicBool::new(false);
static ACTIVE_FEC_OVERHEAD_PERMILLE: AtomicU32 = AtomicU32::new(0);
static LATEST_PACKET_LOSS_PERMILLE: AtomicU32 = AtomicU32::new(NO_LOSS_SENTINEL);

pub fn set_transport_congested(congested: bool) {
    TRANSPORT_CONGESTED.store(congested, Ordering::Relaxed);
}

pub fn is_transport_congested() -> bool {
    TRANSPORT_CONGESTED.load(Ordering::Relaxed)
}

pub fn active_fec_overhead_permille() -> u32 {
    ACTIVE_FEC_OVERHEAD_PERMILLE.load(Ordering::Relaxed)
}

fn set_active_fec_overhead_permille(permille: u32) {
    ACTIVE_FEC_OVERHEAD_PERMILLE.store(permille, Ordering::Relaxed);
}

pub fn clear_active_fec_overhead() {
    ACTIVE_FEC_OVERHEAD_PERMILLE.store(0, Ordering::Relaxed);
}

pub fn latest_packet_loss_permille() -> Option<u32> {
    let v = LATEST_PACKET_LOSS_PERMILLE.load(Ordering::Relaxed);
    (v != NO_LOSS_SENTINEL).then_some(v)
}

fn set_latest_packet_loss_permille(permille: Option<u32>) {
    LATEST_PACKET_LOSS_PERMILLE.store(permille.unwrap_or(NO_LOSS_SENTINEL), Ordering::Relaxed);
}

fn for_each_kcp_push_sn(raw: &[u8], mut f: impl FnMut(u32)) {
    let hdr_len = std::mem::size_of::<KcpPacketHeader>();
    if raw.len() < hdr_len + IKCP_HEADER_LEN {
        return;
    }
    // Byte 12 is KcpPacketHeader::flag; bit 3 (0x08) is KcpPacketHeaderFlags::DATA.
    if (raw[12] & 0b0000_1000) == 0 {
        return;
    }
    let mut off = hdr_len;
    while off + IKCP_HEADER_LEN <= raw.len() {
        let cmd = raw[off + 4];
        let seg_len = u32::from_le_bytes([
            raw[off + 20],
            raw[off + 21],
            raw[off + 22],
            raw[off + 23],
        ]) as usize;
        let Some(next) = off
            .checked_add(IKCP_HEADER_LEN)
            .and_then(|v| v.checked_add(seg_len))
        else {
            break;
        };
        if next > raw.len() {
            break;
        }
        if cmd == IKCP_CMD_PUSH {
            let sn = u32::from_le_bytes([
                raw[off + 12],
                raw[off + 13],
                raw[off + 14],
                raw[off + 15],
            ]);
            f(sn);
        }
        off = next;
    }
}

pub fn is_fast_path_kcp_packet(raw: &[u8]) -> bool {
    // Only packets with NO KCP PUSH segments (SYN/FIN/PING/PONG or pure KCP ACK)
    // may bypass the FIFO pacer. Allowing small PUSH tail-fragments to overtake
    // queued data packets would reorder KCP sequence numbers and trigger spurious
    // fast-retransmits.
    let mut has_push = false;
    for_each_kcp_push_sn(raw, |_| has_push = true);
    !has_push
}

pub fn build_ctrl_packet(
    kind: u8,
    peer_rx_loss_permille: Option<u16>,
    tx_udp_total: u32,
) -> Bytes {
    let mut buf = BytesMut::with_capacity(FEC_CTRL_LEN);
    buf.put_slice(&MAGIC_CTRL);
    buf.put_u8(kind);
    buf.put_u8(FEC_VERSION);
    buf.put_u16_le(peer_rx_loss_permille.unwrap_or(u16::MAX));
    buf.put_u32_le(tx_udp_total);
    buf.freeze()
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FastInputEvent {
    AbsMove { x: i32, y: i32, buttons: u8 },
    RelMove { cum_x: i32, cum_y: i32 },
}

#[derive(Default, Debug)]
pub struct RelativeDeltaTracker {
    last_cum: (i32, i32),
}

impl RelativeDeltaTracker {
    pub fn apply(&mut self, cum_x: i32, cum_y: i32) -> (i32, i32) {
        let dx = cum_x.wrapping_sub(self.last_cum.0);
        let dy = cum_y.wrapping_sub(self.last_cum.1);
        self.last_cum = (cum_x, cum_y);
        (dx, dy)
    }
}

pub fn derive_fast_input_key(session_key: &[u8; 32]) -> secretbox::Key {
    let mut material = [0u8; 22 + 32];
    material[..22].copy_from_slice(b"ZeroFrame-FastInput-v1");
    material[22..].copy_from_slice(session_key);
    let digest = sha256::hash(&material);
    secretbox::Key(digest.0)
}

fn fast_input_nonce(seq: u64) -> secretbox::Nonce {
    let mut nonce = [0u8; secretbox::NONCEBYTES];
    nonce[..4].copy_from_slice(&MAGIC_FAST_INPUT);
    nonce[4] = FAST_INPUT_DIR_C2S;
    nonce[16..24].copy_from_slice(&seq.to_le_bytes());
    secretbox::Nonce(nonce)
}

pub fn build_fast_input_beacon() -> Bytes {
    let mut buf = BytesMut::with_capacity(FAST_INPUT_BEACON_LEN);
    buf.put_slice(&MAGIC_FAST_INPUT);
    buf.put_u8(FAST_INPUT_VERSION);
    buf.put_u8(0);
    buf.put_u16_le(0);
    buf.freeze()
}

pub fn seal_fast_input(key: &secretbox::Key, seq: u64, event: FastInputEvent) -> Bytes {
    let mut pt = [0u8; FAST_INPUT_PLAINTEXT_LEN];
    match event {
        FastInputEvent::AbsMove { x, y, buttons } => {
            pt[0] = FAST_INPUT_KIND_ABS_MOVE;
            pt[1] = buttons;
            pt[2..6].copy_from_slice(&x.to_le_bytes());
            pt[6..10].copy_from_slice(&y.to_le_bytes());
        }
        FastInputEvent::RelMove { cum_x, cum_y } => {
            pt[0] = FAST_INPUT_KIND_REL_MOVE;
            pt[2..6].copy_from_slice(&cum_x.to_le_bytes());
            pt[6..10].copy_from_slice(&cum_y.to_le_bytes());
        }
    }
    let ct = secretbox::seal(&pt, &fast_input_nonce(seq), key);
    let mut pkt = BytesMut::with_capacity(FAST_INPUT_WIRE_LEN);
    pkt.put_slice(&MAGIC_FAST_INPUT);
    pkt.put_u64_le(seq);
    pkt.put_slice(&ct);
    pkt.freeze()
}

pub fn open_fast_input(
    key: &secretbox::Key,
    packet: &[u8],
    last_rx_seq: &mut u64,
) -> Option<FastInputEvent> {
    if packet.len() != FAST_INPUT_WIRE_LEN || packet[..4] != MAGIC_FAST_INPUT {
        return None;
    }
    let seq = u64::from_le_bytes(packet[4..12].try_into().ok()?);
    if seq == 0 || seq <= *last_rx_seq {
        return None;
    }
    let pt = secretbox::open(&packet[12..], &fast_input_nonce(seq), key).ok()?;
    if pt.len() != FAST_INPUT_PLAINTEXT_LEN {
        return None;
    }
    let a = i32::from_le_bytes(pt[2..6].try_into().ok()?);
    let b = i32::from_le_bytes(pt[6..10].try_into().ok()?);
    let evt = match pt[0] {
        FAST_INPUT_KIND_ABS_MOVE => FastInputEvent::AbsMove {
            x: a,
            y: b,
            buttons: pt[1],
        },
        FAST_INPUT_KIND_REL_MOVE => FastInputEvent::RelMove { cum_x: a, cum_y: b },
        _ => return None,
    };
    *last_rx_seq = seq;
    Some(evt)
}

pub enum DecodedIngress {
    Ctrl {
        kind: u8,
        peer_rx_loss_permille: Option<u16>,
        remote_tx_udp_total: u32,
    },
    FastInputBeacon,
    FastInput(Bytes),
    Kcp(Vec<BytesMut>),
    Ignore,
}

#[derive(Default)]
struct FecGroup {
    data_shards: u8,
    received_data: HashMap<u8, BytesMut>,
    parity: Option<(u16, Vec<u8>)>,
    recovered: bool,
}

impl FecGroup {
    fn try_recover(&mut self) -> Option<BytesMut> {
        if self.recovered || self.data_shards < FEC_MIN_SHARDS {
            return None;
        }
        let expected = self.data_shards as usize;
        if self.received_data.len() + 1 != expected {
            return None;
        }
        let (xor_len, parity_bytes) = self.parity.as_ref()?;
        let mut recovered_len = *xor_len;
        let mut out = parity_bytes.clone();
        for shard in self.received_data.values() {
            recovered_len ^= shard.len() as u16;
            if out.len() < shard.len() {
                out.resize(shard.len(), 0);
            }
            for (dst, src) in out.iter_mut().zip(shard.iter()) {
                *dst ^= *src;
            }
        }
        let len = recovered_len as usize;
        if len < std::mem::size_of::<KcpPacketHeader>() || len > out.len() {
            return None;
        }
        self.recovered = true;
        Some(BytesMut::from(&out[..len]))
    }
}

pub struct FecDecoder {
    groups: HashMap<u32, FecGroup>,
    order: VecDeque<u32>,
    peer_capable: bool,
    peer_fast_input_capable: bool,
    recovered_since_report: u16,
}

impl Default for FecDecoder {
    fn default() -> Self {
        Self {
            groups: HashMap::new(),
            order: VecDeque::new(),
            peer_capable: false,
            peer_fast_input_capable: false,
            recovered_since_report: 0,
        }
    }
}

impl FecDecoder {
    pub fn peer_capable(&self) -> bool {
        self.peer_capable
    }

    pub fn peer_fast_input_capable(&self) -> bool {
        self.peer_fast_input_capable
    }

    pub fn take_recovered_count(&mut self) -> u16 {
        std::mem::take(&mut self.recovered_since_report)
    }

    fn group_mut(&mut self, group_id: u32, data_shards: u8) -> &mut FecGroup {
        if !self.groups.contains_key(&group_id) {
            self.order.push_back(group_id);
            while self.order.len() > FEC_MAX_DECODE_GROUPS {
                if let Some(old) = self.order.pop_front() {
                    self.groups.remove(&old);
                }
            }
        }
        let entry = self.groups.entry(group_id).or_default();
        if data_shards >= FEC_MIN_SHARDS && data_shards <= FEC_MAX_SHARDS {
            if entry.data_shards == 0 || data_shards < entry.data_shards {
                entry.data_shards = data_shards;
            }
        }
        entry
    }

    pub fn decode(&mut self, buf: &[u8]) -> DecodedIngress {
        if buf.len() == FAST_INPUT_BEACON_LEN
            && buf[..4] == MAGIC_FAST_INPUT
            && buf[4] == FAST_INPUT_VERSION
        {
            self.peer_fast_input_capable = true;
            return DecodedIngress::FastInputBeacon;
        }

        if buf.len() == FAST_INPUT_WIRE_LEN && buf[..4] == MAGIC_FAST_INPUT {
            self.peer_fast_input_capable = true;
            return DecodedIngress::FastInput(Bytes::copy_from_slice(buf));
        }

        if buf.len() == FEC_CTRL_LEN && buf[..4] == MAGIC_CTRL && buf[5] == FEC_VERSION {
            self.peer_capable = true;
            let kind = buf[4];
            let raw_loss = u16::from_le_bytes([buf[6], buf[7]]);
            let peer_rx_loss_permille = (raw_loss <= 1000).then_some(raw_loss);
            let remote_tx_udp_total = u32::from_le_bytes([buf[8], buf[9], buf[10], buf[11]]);
            return DecodedIngress::Ctrl {
                kind,
                peer_rx_loss_permille,
                remote_tx_udp_total,
            };
        }

        if buf.len() >= FEC_HEADER_LEN && buf[..4] == MAGIC_DATA {
            let group_id = u32::from_le_bytes([buf[4], buf[5], buf[6], buf[7]]);
            let shard_idx = buf[8];
            let data_shards = buf[9];
            let payload_len = u16::from_le_bytes([buf[10], buf[11]]) as usize;
            if data_shards >= FEC_MIN_SHARDS
                && data_shards <= FEC_MAX_SHARDS
                && shard_idx < data_shards
                && payload_len == buf.len() - FEC_HEADER_LEN
                && payload_len >= std::mem::size_of::<KcpPacketHeader>()
            {
                self.peer_capable = true;
                let payload = BytesMut::from(&buf[FEC_HEADER_LEN..]);
                let mut out = Vec::with_capacity(2);
                out.push(payload.clone());
                let group = self.group_mut(group_id, data_shards);
                group.received_data.entry(shard_idx).or_insert(payload);
                if let Some(recovered) = group.try_recover() {
                    self.recovered_since_report = self.recovered_since_report.saturating_add(1);
                    out.push(recovered);
                }
                return DecodedIngress::Kcp(out);
            }
        }

        if buf.len() >= FEC_HEADER_LEN && buf[..4] == MAGIC_PARITY {
            let group_id = u32::from_le_bytes([buf[4], buf[5], buf[6], buf[7]]);
            let data_shards = buf[8];
            let xor_len = u16::from_le_bytes([buf[10], buf[11]]);
            if data_shards >= FEC_MIN_SHARDS && data_shards <= FEC_MAX_SHARDS {
                self.peer_capable = true;
                let group = self.group_mut(group_id, data_shards);
                group.parity = Some((xor_len, buf[FEC_HEADER_LEN..].to_vec()));
                if let Some(recovered) = group.try_recover() {
                    self.recovered_since_report = self.recovered_since_report.saturating_add(1);
                    return DecodedIngress::Kcp(vec![recovered]);
                }
                return DecodedIngress::Ignore;
            }
        }

        if buf.len() < std::mem::size_of::<KcpPacketHeader>() {
            return DecodedIngress::Ignore;
        }
        DecodedIngress::Kcp(vec![BytesMut::from(buf)])
    }
}

pub struct FecEncoder {
    group_id: u32,
    shard_idx: u8,
    target_shards: u8,
    xor_len: u16,
    xor_buf: Vec<u8>,
    last_shard_at: Option<Instant>,
}

impl Default for FecEncoder {
    fn default() -> Self {
        Self {
            group_id: 1,
            shard_idx: 0,
            target_shards: 0,
            xor_len: 0,
            xor_buf: Vec::with_capacity(1400),
            last_shard_at: None,
        }
    }
}

impl FecEncoder {
    pub fn set_target_shards(&mut self, shards: u8) {
        let clamped = if shards == 0 {
            0
        } else {
            shards.clamp(FEC_MIN_SHARDS, FEC_MAX_SHARDS)
        };
        if self.target_shards != clamped {
            self.reset_group();
            self.target_shards = clamped;
        }
    }

    fn reset_group(&mut self) {
        self.group_id = self.group_id.wrapping_add(1).max(1);
        self.shard_idx = 0;
        self.xor_len = 0;
        self.xor_buf.clear();
        self.last_shard_at = None;
    }

    pub fn encode(&mut self, raw: Bytes, now: Instant) -> Vec<Bytes> {
        if self.target_shards < FEC_MIN_SHARDS || is_fast_path_kcp_packet(&raw) {
            return vec![raw];
        }
        let Ok(payload_len) = u16::try_from(raw.len()) else {
            return vec![raw];
        };
        let shard_idx = self.shard_idx;
        let data_shards = self.target_shards;
        let group_id = self.group_id;

        let mut data_pkt = BytesMut::with_capacity(FEC_HEADER_LEN + raw.len());
        data_pkt.put_slice(&MAGIC_DATA);
        data_pkt.put_u32_le(group_id);
        data_pkt.put_u8(shard_idx);
        data_pkt.put_u8(data_shards);
        data_pkt.put_u16_le(payload_len);
        data_pkt.put_slice(&raw);

        self.xor_len ^= payload_len;
        if self.xor_buf.len() < raw.len() {
            self.xor_buf.resize(raw.len(), 0);
        }
        for (dst, src) in self.xor_buf.iter_mut().zip(raw.iter()) {
            *dst ^= *src;
        }
        self.shard_idx += 1;
        self.last_shard_at = Some(now);

        let mut out = Vec::with_capacity(2);
        out.push(data_pkt.freeze());
        if self.shard_idx >= data_shards {
            out.push(self.emit_parity(group_id, data_shards));
            self.reset_group();
        }
        out
    }

    pub fn flush_deadline(&self) -> Option<Instant> {
        if self.shard_idx >= FEC_MIN_SHARDS {
            self.last_shard_at.map(|t| t + FEC_PARTIAL_FLUSH_DELAY)
        } else {
            None
        }
    }

    pub fn flush_if_due(&mut self, now: Instant) -> Option<Bytes> {
        let deadline = self.flush_deadline()?;
        if now < deadline {
            return None;
        }
        let pkt = self.emit_parity(self.group_id, self.shard_idx);
        self.reset_group();
        Some(pkt)
    }

    fn emit_parity(&self, group_id: u32, actual_shards: u8) -> Bytes {
        let mut pkt = BytesMut::with_capacity(FEC_HEADER_LEN + self.xor_buf.len());
        pkt.put_slice(&MAGIC_PARITY);
        pkt.put_u32_le(group_id);
        pkt.put_u8(actual_shards);
        pkt.put_u8(0);
        pkt.put_u16_le(self.xor_len);
        pkt.put_slice(&self.xor_buf);
        pkt.freeze()
    }
}

pub struct AdaptiveFecController {
    window_tx_packets: u32,
    peer_reported_wire_loss_permille: Option<(u16, Instant)>,
    clean_windows: u32,
    active_shards: u8,
    last_eval: Instant,
    owns_global_overhead: bool,
}

impl Default for AdaptiveFecController {
    fn default() -> Self {
        Self {
            window_tx_packets: 0,
            peer_reported_wire_loss_permille: None,
            clean_windows: 0,
            active_shards: 0,
            last_eval: Instant::now(),
            owns_global_overhead: false,
        }
    }
}

impl AdaptiveFecController {
    pub fn observe_outgoing_udp(&mut self, count: u32) {
        self.window_tx_packets = self.window_tx_packets.saturating_add(count);
    }

    pub fn observe_peer_wire_loss(&mut self, loss_permille: u16, now: Instant) {
        self.peer_reported_wire_loss_permille = Some((loss_permille.min(1000), now));
    }

    pub fn evaluate(
        &mut self,
        now: Instant,
        peer_capable: bool,
        congested: bool,
    ) -> Option<u8> {
        if congested && self.active_shards > 0 {
            self.active_shards = 0;
            self.clean_windows = 0;
            if self.owns_global_overhead {
                set_active_fec_overhead_permille(0);
            }
            return Some(0);
        }
        if now.saturating_duration_since(self.last_eval) < FEC_CTRL_INTERVAL {
            return None;
        }
        self.last_eval = now;
        let tx_pkts = std::mem::take(&mut self.window_tx_packets);
        let wire_loss_permille = self
            .peer_reported_wire_loss_permille
            .filter(|(_, at)| now.saturating_duration_since(*at) <= Duration::from_secs(3))
            .map(|(loss, _)| loss as u32)
            .unwrap_or(0);

        let next_shards = if !peer_capable || congested {
            self.clean_windows = 0;
            0
        } else if tx_pkts < 10 {
            if self.active_shards > 0 {
                self.clean_windows += 1;
                if self.clean_windows >= FEC_CLEAN_DECAY_SECS {
                    self.clean_windows = 0;
                    0
                } else {
                    self.active_shards
                }
            } else {
                0
            }
        } else if wire_loss_permille >= 70 {
            self.clean_windows = 0;
            FEC_HIGH_SHARDS
        } else if wire_loss_permille >= 40 {
            self.clean_windows = 0;
            FEC_MEDIUM_SHARDS
        } else if wire_loss_permille >= 10 {
            self.clean_windows = 0;
            FEC_LIGHT_SHARDS
        } else if self.active_shards > 0 {
            self.clean_windows += 1;
            if self.clean_windows >= FEC_CLEAN_DECAY_SECS {
                self.clean_windows = 0;
                0
            } else {
                self.active_shards
            }
        } else {
            0
        };

        if tx_pkts >= 10 {
            self.owns_global_overhead = true;
            let permille = if next_shards >= FEC_MIN_SHARDS {
                1000 / (next_shards as u32)
            } else {
                0
            };
            set_active_fec_overhead_permille(permille);
        }

        if next_shards != self.active_shards {
            self.active_shards = next_shards;
            Some(next_shards)
        } else {
            None
        }
    }
}

impl Drop for AdaptiveFecController {
    fn drop(&mut self) {
        if self.owns_global_overhead {
            set_active_fec_overhead_permille(0);
        }
    }
}

pub struct BurstPacer {
    queue: VecDeque<Bytes>,
    burst_sent: usize,
    window_start: Instant,
    next_send_at: Option<Instant>,
}

impl Default for BurstPacer {
    fn default() -> Self {
        Self {
            queue: VecDeque::new(),
            burst_sent: 0,
            window_start: Instant::now(),
            next_send_at: None,
        }
    }
}

impl BurstPacer {
    pub fn push(&mut self, pkt: Bytes, now: Instant) -> Option<Bytes> {
        if self.queue.is_empty() && self.can_send_now(now) {
            self.record_sent(now);
            return Some(pkt);
        }
        if self.queue.len() >= PACING_MAX_QUEUE {
            // Keep egress queue bounded; KCP retransmits if needed.
            self.queue.pop_front();
        }
        self.queue.push_back(pkt);
        self.ensure_deadline(now);
        None
    }

    pub fn next_deadline(&self) -> Option<Instant> {
        if self.queue.is_empty() {
            None
        } else {
            self.next_send_at
        }
    }

    pub fn pop_ready(&mut self, now: Instant) -> Vec<Bytes> {
        let mut out = Vec::new();
        while !self.queue.is_empty() && self.can_send_now(now) {
            if let Some(pkt) = self.queue.pop_front() {
                self.record_sent(now);
                out.push(pkt);
            }
        }
        if self.queue.is_empty() {
            self.next_send_at = None;
        } else {
            self.ensure_deadline(now);
        }
        out
    }

    fn can_send_now(&mut self, now: Instant) -> bool {
        if now.saturating_duration_since(self.window_start) >= PACING_STEP {
            self.window_start = now;
            self.burst_sent = 0;
        }
        self.burst_sent < PACING_BURST_PACKETS
    }

    fn record_sent(&mut self, now: Instant) {
        if self.burst_sent == 0 {
            self.window_start = now;
        }
        self.burst_sent += 1;
    }

    fn ensure_deadline(&mut self, now: Instant) {
        let target = self.window_start + PACING_STEP;
        self.next_send_at = Some(if target > now { target } else { now });
    }
}

pub struct KcpLinkShaper {
    pub encoder: FecEncoder,
    pub decoder: FecDecoder,
    pub controller: AdaptiveFecController,
    pub pacer: BurstPacer,
    dup_queue: VecDeque<(Instant, Bytes)>,
    tx_udp_total: u32,
    rx_udp_total: u32,
    rx_wire_samples: VecDeque<(u32, u32)>,
    rx_loss_history: VecDeque<u16>,
    my_rx_wire_loss_permille: Option<u16>,
    owns_global_loss: bool,
    replied_fast_input_beacon: bool,
    next_ctrl_at: Instant,
}

impl Default for KcpLinkShaper {
    fn default() -> Self {
        Self {
            encoder: FecEncoder::default(),
            decoder: FecDecoder::default(),
            controller: AdaptiveFecController::default(),
            pacer: BurstPacer::default(),
            dup_queue: VecDeque::with_capacity(SMALL_INPUT_DUP_MAX_QUEUE),
            tx_udp_total: 0,
            rx_udp_total: 0,
            rx_wire_samples: VecDeque::with_capacity(6),
            rx_loss_history: VecDeque::with_capacity(3),
            my_rx_wire_loss_permille: None,
            owns_global_loss: false,
            replied_fast_input_beacon: false,
            next_ctrl_at: Instant::now() + Duration::from_millis(50),
        }
    }
}

impl Drop for KcpLinkShaper {
    fn drop(&mut self) {
        if self.owns_global_loss {
            set_latest_packet_loss_permille(None);
        }
    }
}

impl KcpLinkShaper {
    fn record_tx_udp(&mut self, count: usize) {
        let c = count as u32;
        self.tx_udp_total = self.tx_udp_total.wrapping_add(c);
        self.controller.observe_outgoing_udp(c);
    }

    fn record_remote_tx_sample(&mut self, remote_tx_total: u32) {
        let rx_now = self.rx_udp_total;
        self.rx_wire_samples.push_back((remote_tx_total, rx_now));
        // 5-second sliding window (6 1Hz samples) dilutes transient in-flight / keyframe
        // burst skew when a 12-byte ZFFC packet arrives ahead of queued video datagrams.
        while self.rx_wire_samples.len() > 6 {
            self.rx_wire_samples.pop_front();
        }
        let Some(&(tx_old, rx_old)) = self.rx_wire_samples.front() else {
            return;
        };
        if self.rx_wire_samples.len() < 2 {
            return;
        }
        let tx_delta = remote_tx_total.wrapping_sub(tx_old);
        let rx_delta = rx_now.wrapping_sub(rx_old);
        if tx_delta >= 30 {
            let lost = tx_delta.saturating_sub(rx_delta);
            let raw_permille = (lost.saturating_mul(1000) / tx_delta).min(1000) as u16;
            self.rx_loss_history.push_back(raw_permille);
            while self.rx_loss_history.len() > 3 {
                self.rx_loss_history.pop_front();
            }
            // Median-of-3 suppresses single-second cellular RTT / in-flight spikes
            // without biasing real sustained wire loss.
            let filtered = match self.rx_loss_history.len() {
                1 => self.rx_loss_history[0],
                2 => self.rx_loss_history[0].min(self.rx_loss_history[1]),
                _ => {
                    let mut arr = [
                        self.rx_loss_history[0],
                        self.rx_loss_history[1],
                        self.rx_loss_history[2],
                    ];
                    arr.sort_unstable();
                    arr[1]
                }
            };
            self.my_rx_wire_loss_permille = Some(filtered);
            self.owns_global_loss = true;
            set_latest_packet_loss_permille(Some(filtered as u32));
        } else {
            self.my_rx_wire_loss_permille = None;
        }
    }

    fn schedule_small_input_dups(&mut self, pkt: Bytes, now: Instant) {
        let high_loss = self
            .my_rx_wire_loss_permille
            .unwrap_or(0)
            .max(
                self.controller
                    .peer_reported_wire_loss_permille
                    .filter(|(_, at)| now.saturating_duration_since(*at) <= Duration::from_secs(3))
                    .map(|(l, _)| l)
                    .unwrap_or(0),
            )
            >= 30;
        let delays: &[Duration] = if high_loss {
            &[SMALL_INPUT_DUP_DELAY_1, SMALL_INPUT_DUP_DELAY_2]
        } else {
            &[SMALL_INPUT_DUP_DELAY_1]
        };
        for &delay in delays {
            while self.dup_queue.len() >= SMALL_INPUT_DUP_MAX_QUEUE {
                self.dup_queue.pop_front();
            }
            let due = now + delay;
            let pos = self
                .dup_queue
                .iter()
                .position(|(t, _)| *t > due)
                .unwrap_or(self.dup_queue.len());
            self.dup_queue.insert(pos, (due, pkt.clone()));
        }
    }

    pub fn on_kcp_egress(&mut self, raw: Bytes, now: Instant) -> Vec<Bytes> {
        if is_fast_path_kcp_packet(&raw) {
            self.record_tx_udp(1);
            return vec![raw];
        }
        let dup_candidate = self.encoder.target_shards < FEC_MIN_SHARDS
            && self.pacer.queue.is_empty()
            && raw.len() <= SMALL_INPUT_DUP_MAX_BYTES;
        let encoded = self.encoder.encode(raw, now);
        let mut immediate = Vec::new();
        for pkt in encoded {
            if let Some(ready) = self.pacer.push(pkt, now) {
                if dup_candidate && immediate.is_empty() {
                    self.schedule_small_input_dups(ready.clone(), now);
                }
                immediate.push(ready);
            }
        }
        self.record_tx_udp(immediate.len());
        immediate
    }

    pub fn peer_fast_input_capable(&self) -> bool {
        self.decoder.peer_fast_input_capable()
    }

    pub fn on_udp_ingress(&mut self, buf: &[u8]) -> (Vec<BytesMut>, Option<Bytes>) {
        let (kcp, mut replies, _) = self.on_udp_ingress_full(buf);
        (kcp, replies.pop())
    }

    pub fn on_udp_ingress_full(&mut self, buf: &[u8]) -> (Vec<BytesMut>, Vec<Bytes>, Option<Bytes>) {
        match self.decoder.decode(buf) {
            DecodedIngress::Ctrl {
                kind,
                peer_rx_loss_permille,
                remote_tx_udp_total,
            } => {
                let now = Instant::now();
                if let Some(loss) = peer_rx_loss_permille {
                    self.controller.observe_peer_wire_loss(loss, now);
                }
                self.record_remote_tx_sample(remote_tx_udp_total);
                let mut replies = Vec::new();
                if kind == CTRL_KIND_HELLO {
                    replies.push(build_ctrl_packet(
                        CTRL_KIND_STATS,
                        self.my_rx_wire_loss_permille,
                        self.tx_udp_total,
                    ));
                }
                (Vec::new(), replies, None)
            }
            DecodedIngress::FastInputBeacon => {
                let mut replies = Vec::new();
                if !self.replied_fast_input_beacon {
                    self.replied_fast_input_beacon = true;
                    replies.push(build_fast_input_beacon());
                }
                (Vec::new(), replies, None)
            }
            DecodedIngress::FastInput(pkt) => (Vec::new(), Vec::new(), Some(pkt)),
            DecodedIngress::Kcp(pkts) => {
                // Count actual wire datagrams received (1 per UDP recv), not FEC-reconstructed copies.
                self.rx_udp_total = self.rx_udp_total.wrapping_add(1);
                (pkts, Vec::new(), None)
            }
            DecodedIngress::Ignore => {
                // Parity packets that did not trigger recovery still arrived on the wire.
                if buf.len() >= FEC_HEADER_LEN && buf[..4] == MAGIC_PARITY {
                    self.rx_udp_total = self.rx_udp_total.wrapping_add(1);
                }
                (Vec::new(), Vec::new(), None)
            }
        }
    }

    pub fn next_timer(&self) -> Instant {
        let mut next = self.next_ctrl_at;
        if let Some(pace) = self.pacer.next_deadline() {
            next = next.min(pace);
        }
        if let Some(flush) = self.encoder.flush_deadline() {
            next = next.min(flush);
        }
        if let Some((dup_at, _)) = self.dup_queue.front() {
            next = next.min(*dup_at);
        }
        next
    }

    pub fn on_tick(&mut self, now: Instant) -> Vec<Bytes> {
        let mut to_send = Vec::new();

        while let Some(&(due, _)) = self.dup_queue.front() {
            if due <= now {
                if let Some((_, pkt)) = self.dup_queue.pop_front() {
                    to_send.push(pkt);
                }
            } else {
                break;
            }
        }

        if let Some(parity) = self.encoder.flush_if_due(now) {
            if let Some(ready) = self.pacer.push(parity, now) {
                to_send.push(ready);
            }
        }

        to_send.extend(self.pacer.pop_ready(now));
        self.record_tx_udp(to_send.len());

        if let Some(shards) =
            self.controller
                .evaluate(now, self.decoder.peer_capable(), is_transport_congested())
        {
            self.encoder.set_target_shards(shards);
            hbb_common::log::debug!(
                "KCP adaptive FEC shards -> {} (overhead={}%, peer_wire_loss={:?} permille)",
                shards,
                if shards > 0 { 100 / shards } else { 0 },
                self.controller
                    .peer_reported_wire_loss_permille
                    .map(|(l, _)| l),
            );
        }

        if now >= self.next_ctrl_at {
            self.next_ctrl_at = now + FEC_CTRL_INTERVAL;
            let _ = self.decoder.take_recovered_count();
            let kind = if self.decoder.peer_capable() {
                CTRL_KIND_STATS
            } else {
                CTRL_KIND_HELLO
            };
            to_send.push(build_ctrl_packet(
                kind,
                self.my_rx_wire_loss_permille,
                self.tx_udp_total,
            ));
            if !self.decoder.peer_fast_input_capable() {
                to_send.push(build_fast_input_beacon());
            }
        }

        to_send
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use kcp_sys::packet_def::KcpPacket;

    fn fake_kcp_data_packet(sn: u32, payload_len: usize) -> Bytes {
        let mut pkt = KcpPacket::new(IKCP_HEADER_LEN + payload_len);
        pkt.mut_header().set_conv(1).set_data(true);
        let mut raw: BytesMut = pkt.into();
        let hdr = std::mem::size_of::<KcpPacketHeader>();
        raw[hdr + 4] = IKCP_CMD_PUSH;
        raw[hdr + 12..hdr + 16].copy_from_slice(&sn.to_le_bytes());
        raw[hdr + 20..hdr + 24].copy_from_slice(&(payload_len as u32).to_le_bytes());
        for (i, b) in raw[hdr + IKCP_HEADER_LEN..].iter_mut().enumerate() {
            *b = ((sn as usize + i) & 0xff) as u8;
        }
        raw.freeze()
    }

    #[test]
    fn xor_fec_recovers_any_single_lost_data_packet() {
        let now = Instant::now();
        let mut enc = FecEncoder::default();
        enc.set_target_shards(5);

        let originals: Vec<Bytes> = (0..5)
            .map(|i| fake_kcp_data_packet(100 + i, 200 + (i as usize) * 37))
            .collect();
        let mut wire = Vec::new();
        for pkt in &originals {
            wire.extend(enc.encode(pkt.clone(), now));
        }
        assert_eq!(wire.len(), 6, "5 data shards + 1 parity shard");

        for drop_idx in 0..5 {
            let mut dec = FecDecoder::default();
            let mut received = Vec::new();
            for (i, pkt) in wire.iter().enumerate() {
                if i == drop_idx {
                    continue;
                }
                if let DecodedIngress::Kcp(pkts) = dec.decode(pkt) {
                    received.extend(pkts);
                }
            }
            assert_eq!(received.len(), 5, "drop_idx={drop_idx}");
            assert!(
                received.iter().any(|p| p.as_ref() == originals[drop_idx].as_ref()),
                "lost shard {drop_idx} must be reconstructed byte-for-byte"
            );
            assert_eq!(dec.take_recovered_count(), 1);
        }
    }

    #[test]
    fn partial_group_flushes_parity_and_recovers_lost_packet() {
        let t0 = Instant::now();
        let mut enc = FecEncoder::default();
        enc.set_target_shards(6);

        let p0 = fake_kcp_data_packet(1, 300);
        let p1 = fake_kcp_data_packet(2, 420);
        let p2 = fake_kcp_data_packet(3, 260);
        let mut wire = Vec::new();
        wire.extend(enc.encode(p0.clone(), t0));
        wire.extend(enc.encode(p1.clone(), t0));
        wire.extend(enc.encode(p2.clone(), t0));
        assert_eq!(wire.len(), 3);

        let parity = enc
            .flush_if_due(t0 + FEC_PARTIAL_FLUSH_DELAY)
            .expect("partial group parity");
        wire.push(parity);

        let mut dec = FecDecoder::default();
        let mut got = Vec::new();
        for (i, pkt) in wire.iter().enumerate() {
            if i == 1 {
                continue; // drop p1
            }
            if let DecodedIngress::Kcp(pkts) = dec.decode(pkt) {
                got.extend(pkts);
            }
        }
        assert!(got.iter().any(|p| p.as_ref() == p1.as_ref()));
    }

    #[test]
    fn adaptive_fec_enables_on_random_loss_and_shuts_off_on_congestion() {
        let mut ctrl = AdaptiveFecController::default();
        let t0 = Instant::now();
        ctrl.observe_outgoing_udp(50);
        ctrl.observe_peer_wire_loss(20, t0 + FEC_CTRL_INTERVAL);

        // Without peer capability, stays off.
        assert_eq!(ctrl.evaluate(t0 + FEC_CTRL_INTERVAL, false, false), None);

        // With peer capability and 2% true wire loss without congestion, enables FEC.
        ctrl.observe_outgoing_udp(50);
        ctrl.observe_peer_wire_loss(20, t0 + FEC_CTRL_INTERVAL * 2);
        assert_eq!(
            ctrl.evaluate(t0 + FEC_CTRL_INTERVAL * 2, true, false),
            Some(FEC_LIGHT_SHARDS)
        );

        // Congestion immediately shuts off FEC so we never add bandwidth to a congested link.
        assert_eq!(
            ctrl.evaluate(
                t0 + FEC_CTRL_INTERVAL * 2 + Duration::from_millis(50),
                true,
                true
            ),
            Some(0)
        );
    }

    #[test]
    fn pacer_spreads_large_bursts_without_delaying_small_bursts() {
        let t0 = Instant::now();
        let mut pacer = BurstPacer::default();
        for i in 0..PACING_BURST_PACKETS {
            assert!(
                pacer.push(Bytes::from(vec![i as u8; 1000]), t0).is_some(),
                "packets within burst budget must send immediately"
            );
        }
        // Next packet queues for the next 1ms pacing slot.
        assert!(pacer.push(Bytes::from(vec![99u8; 1000]), t0).is_none());
        assert!(pacer.next_deadline().is_some());
        assert!(pacer.pop_ready(t0).is_empty());
        assert_eq!(pacer.pop_ready(t0 + PACING_STEP).len(), 1);
    }

    #[test]
    fn shaper_measures_true_wire_udp_loss_and_clears_on_drop() {
        set_latest_packet_loss_permille(None);
        let mut shaper = KcpLinkShaper::default();
        // Initial sync sample at tx=100, rx=0.
        let _ = shaper.on_udp_ingress(&build_ctrl_packet(CTRL_KIND_STATS, None, 100));
        assert_eq!(latest_packet_loss_permille(), None);

        // Deliver 98 of 100 packets (2% true wire loss), even if some were KCP retransmits.
        for sn in 1..=98u32 {
            let pkt = fake_kcp_data_packet(sn, 200);
            let _ = shaper.on_udp_ingress(&pkt);
        }
        let _ = shaper.on_udp_ingress(&build_ctrl_packet(CTRL_KIND_STATS, None, 200));
        assert_eq!(latest_packet_loss_permille(), Some(20));

        drop(shaper);
        assert_eq!(latest_packet_loss_permille(), None);
    }

    #[test]
    fn small_kcp_push_packet_preserves_fifo_order_in_pacer() {
        let t0 = Instant::now();
        let mut shaper = KcpLinkShaper::default();
        for sn in 1..=(PACING_BURST_PACKETS as u32) {
            let out = shaper.on_kcp_egress(fake_kcp_data_packet(sn, 1000), t0);
            assert_eq!(out.len(), 1);
        }
        // Next large packet queues in pacer.
        let p_large = fake_kcp_data_packet(100, 1000);
        assert!(shaper.on_kcp_egress(p_large.clone(), t0).is_empty());
        // Small tail PUSH packet (<= 128B) must NOT overtake queued PUSH packets.
        let p_small = fake_kcp_data_packet(101, 20);
        assert!(shaper.on_kcp_egress(p_small.clone(), t0).is_empty());

        // Pure ACK packet (no PUSH segment) still bypasses immediately.
        let mut ack = KcpPacket::new(IKCP_HEADER_LEN);
        ack.mut_header().set_conv(1).set_data(true).set_ack(true);
        let mut ack_raw: BytesMut = ack.into();
        let hdr = std::mem::size_of::<KcpPacketHeader>();
        ack_raw[hdr + 4] = 82; // IKCP_CMD_ACK
        assert_eq!(shaper.on_kcp_egress(ack_raw.freeze(), t0).len(), 1);

        let drained = shaper.pacer.pop_ready(t0 + PACING_STEP);
        assert_eq!(drained.len(), 2);
        assert_eq!(drained[0], p_large);
        assert_eq!(drained[1], p_small);
    }

    #[test]
    fn wire_loss_filter_suppresses_single_inflight_spike_and_tracks_real_loss() {
        set_latest_packet_loss_permille(None);
        let mut shaper = KcpLinkShaper::default();
        // Initial sync at tx=100, rx=0.
        let _ = shaper.on_udp_ingress(&build_ctrl_packet(CTRL_KIND_STATS, None, 100));

        // Tick 1: 100 sent, 100 received -> 0% loss.
        for sn in 1..=100u32 {
            let _ = shaper.on_udp_ingress(&fake_kcp_data_packet(sn, 200));
        }
        let _ = shaper.on_udp_ingress(&build_ctrl_packet(CTRL_KIND_STATS, None, 200));
        assert_eq!(latest_packet_loss_permille(), Some(0));

        // Tick 2: 100 sent, only 50 arrived before ZFFC (50 still in flight -> 25% raw spike).
        for sn in 101..=150u32 {
            let _ = shaper.on_udp_ingress(&fake_kcp_data_packet(sn, 200));
        }
        let _ = shaper.on_udp_ingress(&build_ctrl_packet(CTRL_KIND_STATS, None, 300));
        assert_eq!(latest_packet_loss_permille(), Some(0));

        // Tick 3: the 50 delayed packets + 100 new packets all arrive -> still 0% loss.
        for sn in 151..=300u32 {
            let _ = shaper.on_udp_ingress(&fake_kcp_data_packet(sn, 200));
        }
        let _ = shaper.on_udp_ingress(&build_ctrl_packet(CTRL_KIND_STATS, None, 400));
        assert_eq!(latest_packet_loss_permille(), Some(0));

        // Sustained 10% real loss across subsequent windows must be reported accurately.
        for tick in 1..=6u32 {
            for sn in 1..=90u32 {
                let _ = shaper.on_udp_ingress(&fake_kcp_data_packet(tick * 1000 + sn, 200));
            }
            let _ = shaper.on_udp_ingress(&build_ctrl_packet(
                CTRL_KIND_STATS,
                None,
                400 + tick * 100,
            ));
        }
        let reported = latest_packet_loss_permille().unwrap_or(0);
        assert!(
            (95..=105).contains(&reported),
            "expected sustained ~10% loss (95..=105 permille), got {reported}"
        );
    }

    #[test]
    fn fast_input_seal_open_rejects_replay_and_heals_lost_relative_delta() {
        let key = derive_fast_input_key(&[0x42; 32]);
        let wrong_key = derive_fast_input_key(&[0x99; 32]);
        let mut last_seq = 0u64;

        let p1 = seal_fast_input(
            &key,
            1,
            FastInputEvent::AbsMove {
                x: 120,
                y: 340,
                buttons: 1,
            },
        );
        assert_eq!(open_fast_input(&wrong_key, &p1, &mut last_seq), None);
        assert_eq!(last_seq, 0, "forged packet must not advance replay counter");

        assert_eq!(
            open_fast_input(&key, &p1, &mut last_seq),
            Some(FastInputEvent::AbsMove {
                x: 120,
                y: 340,
                buttons: 1,
            })
        );
        assert_eq!(last_seq, 1);
        assert_eq!(
            open_fast_input(&key, &p1, &mut last_seq),
            None,
            "replayed packet must be rejected"
        );

        // Simulate 3 relative moves where packet #2 is dropped on Wi-Fi:
        // #2: (+5, -3) -> cum=(5, -3) [LOST]
        // #3: (+7, +2) -> cum=(12, -1) [RECEIVED]
        let mut tracker = RelativeDeltaTracker::default();
        let _lost = seal_fast_input(&key, 2, FastInputEvent::RelMove { cum_x: 5, cum_y: -3 });
        let p3 = seal_fast_input(&key, 3, FastInputEvent::RelMove { cum_x: 12, cum_y: -1 });
        let evt = open_fast_input(&key, &p3, &mut last_seq).expect("open p3");
        assert_eq!(evt, FastInputEvent::RelMove { cum_x: 12, cum_y: -1 });
        assert_eq!(tracker.apply(12, -1), (12, -1));

        // Tail redundancy packet repeats same cumulative delta -> zero extra movement.
        let p4 = seal_fast_input(&key, 4, FastInputEvent::RelMove { cum_x: 12, cum_y: -1 });
        let evt4 = open_fast_input(&key, &p4, &mut last_seq).expect("open p4");
        assert_eq!(evt4, FastInputEvent::RelMove { cum_x: 12, cum_y: -1 });
        assert_eq!(tracker.apply(12, -1), (0, 0));
    }

    #[test]
    fn small_kcp_input_packet_schedules_spaced_redundant_copies() {
        let t0 = Instant::now();
        let mut shaper = KcpLinkShaper::default();
        let key_pkt = fake_kcp_data_packet(7, 80);

        let immediate = shaper.on_kcp_egress(key_pkt.clone(), t0);
        assert_eq!(immediate.len(), 1);
        assert_eq!(immediate[0], key_pkt);
        assert!(shaper.next_timer() <= t0 + SMALL_INPUT_DUP_DELAY_1);

        // Before 4ms, no duplicate emitted yet.
        assert!(shaper.on_tick(t0 + Duration::from_millis(2)).is_empty());
        // At +4ms, 1 redundant copy is emitted.
        let dup1 = shaper.on_tick(t0 + SMALL_INPUT_DUP_DELAY_1);
        assert_eq!(dup1.len(), 1);
        assert_eq!(dup1[0], key_pkt);

        // Under >=3% wire loss, two spaced copies (+4ms and +10ms) are scheduled.
        shaper.my_rx_wire_loss_permille = Some(50);
        let click_pkt = fake_kcp_data_packet(8, 90);
        assert_eq!(shaper.on_kcp_egress(click_pkt.clone(), t0).len(), 1);
        assert_eq!(shaper.on_tick(t0 + SMALL_INPUT_DUP_DELAY_1).len(), 1);
        let dup2 = shaper.on_tick(t0 + SMALL_INPUT_DUP_DELAY_2);
        assert_eq!(dup2.len(), 1);
        assert_eq!(dup2[0], click_pkt);
    }
}
