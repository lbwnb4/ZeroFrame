use crate::kcp_fec::{
    derive_fast_input_key, open_fast_input, seal_fast_input, FastInputEvent,
};
use hbb_common::{
    anyhow,
    bytes::{Bytes, BytesMut},
    bytes_codec::BytesCodec,
    config, log,
    sodiumoxide::crypto::secretbox,
    tcp::{DynTcpStream, FramedStream},
    tokio::{self, net::UdpSocket, sync::mpsc, sync::oneshot},
    tokio_util, ResultType, Stream,
};
use kcp_sys::{
    endpoint::{ConnId, KcpEndpoint},
    packet_def::{KcpPacket, KcpPacketHeader},
    stream,
};
use std::{
    net::SocketAddr,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

const FAST_INPUT_REL_TAIL_DELAY: Duration = Duration::from_millis(4);

#[derive(Clone)]
pub struct KcpFastInputHandle {
    key: Arc<Mutex<Option<secretbox::Key>>>,
    rx_in: Arc<Mutex<Option<mpsc::UnboundedReceiver<FastInputEvent>>>>,
}

impl KcpFastInputHandle {
    pub fn set_key(&self, session_key: &[u8; 32]) {
        if let Ok(mut guard) = self.key.lock() {
            *guard = Some(derive_fast_input_key(session_key));
        }
    }

    pub fn take_receiver(&self) -> Option<mpsc::UnboundedReceiver<FastInputEvent>> {
        self.rx_in.lock().ok().and_then(|mut guard| guard.take())
    }
}

pub struct KcpStream {
    endpoint: KcpEndpoint,
    conn_id: ConnId,
    stop_sender: Option<oneshot::Sender<()>>,
    fast_input_key: Arc<Mutex<Option<secretbox::Key>>>,
    fast_input_peer_capable: Arc<AtomicBool>,
    fast_input_tx: mpsc::UnboundedSender<FastInputEvent>,
    fast_input_handle: KcpFastInputHandle,
}

const KCP_UDP_BUF_SIZE: i32 = 2 * 1024 * 1024;
const KCP_TURBO_SNDWND: i32 = 128;
const KCP_TURBO_RCVWND: i32 = 256;
const KCP_IO_ERR_LOG_INTERVAL: std::time::Duration = std::time::Duration::from_secs(5);
static KCP_SEND_ERR_LOG: hbb_common::log_throttle::LogThrottle =
    hbb_common::log_throttle::LogThrottle::new(KCP_IO_ERR_LOG_INTERVAL);
static KCP_RECV_ERR_LOG: hbb_common::log_throttle::LogThrottle =
    hbb_common::log_throttle::LogThrottle::new(KCP_IO_ERR_LOG_INTERVAL);

#[cfg(unix)]
fn tune_udp_buffers(socket: &UdpSocket) {
    use hbb_common::libc::{
        c_int, c_void, getsockopt, setsockopt, socklen_t, SOL_SOCKET, SO_RCVBUF, SO_SNDBUF,
    };
    use std::os::unix::io::AsRawFd;

    let fd = socket.as_raw_fd();
    let req: c_int = KCP_UDP_BUF_SIZE;
    let size = std::mem::size_of::<c_int>() as socklen_t;
    unsafe {
        let _ = setsockopt(
            fd,
            SOL_SOCKET,
            SO_RCVBUF,
            (&req as *const c_int).cast::<c_void>(),
            size,
        );
        let _ = setsockopt(
            fd,
            SOL_SOCKET,
            SO_SNDBUF,
            (&req as *const c_int).cast::<c_void>(),
            size,
        );
        let (mut rcv, mut snd): (c_int, c_int) = (0, 0);
        let (mut rlen, mut slen) = (size, size);
        let _ = getsockopt(
            fd,
            SOL_SOCKET,
            SO_RCVBUF,
            (&mut rcv as *mut c_int).cast::<c_void>(),
            &mut rlen,
        );
        let _ = getsockopt(
            fd,
            SOL_SOCKET,
            SO_SNDBUF,
            (&mut snd as *mut c_int).cast::<c_void>(),
            &mut slen,
        );
        log::info!(
            "KCP UDP socket buffers tuned: req={} rcvbuf={} sndbuf={}",
            req,
            rcv,
            snd
        );
    }
}

#[cfg(windows)]
fn tune_udp_buffers(socket: &UdpSocket) {
    use std::os::windows::io::AsRawSocket;
    use windows::Win32::Networking::WinSock::{
        setsockopt, SOCKET, SOL_SOCKET, SO_RCVBUF, SO_SNDBUF,
    };

    let raw = SOCKET(socket.as_raw_socket() as usize);
    let req = KCP_UDP_BUF_SIZE.to_ne_bytes();
    unsafe {
        let rcv_rc = setsockopt(raw, SOL_SOCKET, SO_RCVBUF, Some(&req));
        let snd_rc = setsockopt(raw, SOL_SOCKET, SO_SNDBUF, Some(&req));
        log::info!(
            "KCP UDP socket buffers tuned: req={} rcv_rc={} snd_rc={}",
            KCP_UDP_BUF_SIZE,
            rcv_rc,
            snd_rc
        );
    }
}

#[cfg(not(any(unix, windows)))]
fn tune_udp_buffers(_socket: &UdpSocket) {}

impl KcpStream {
    pub async fn accept_from(
        socket: UdpSocket,
        timeout: std::time::Duration,
        allowed: impl Fn(SocketAddr) -> bool,
    ) -> ResultType<(Self, Stream, SocketAddr)> {
        tokio::time::timeout(timeout, async {
            let mut buffer = [0; 1500];
            loop {
                let (len, peer) = socket.recv_from(&mut buffer).await?;
                if len < std::mem::size_of::<KcpPacketHeader>() || !allowed(peer) {
                    continue;
                }
                let first = BytesMut::from(&buffer[..len]);
                let packet: KcpPacket = first.clone().into();
                if !packet.header().is_syn() || packet.header().is_ack() {
                    continue;
                }
                socket.connect(peer).await?;
                let (kcp, stream) = Self::accept(Arc::new(socket), timeout, Some(first)).await?;
                return Ok((kcp, stream, peer));
            }
        })
        .await?
    }

    // Opt in to KCP's built-in congestion window (nc=0) instead of the pure turbo profile
    // (nc=1) that has always shipped; see `get_kcp_cc_enabled` for why this is not the default.
    // Sender-side only, so no wire negotiation is needed and either peer may run either profile.
    // Requires kcp-sys from the `rustdesk-patches` branch, which wires the config factory into
    // connection setup (on older revs the factory was stored but never consulted).
    fn apply_kcp_config(endpoint: &mut KcpEndpoint) {
        let cc_enabled = crate::get_kcp_cc_enabled();
        endpoint.set_kcp_config_factory(Box::new(move |conv| {
            let mut config = kcp_sys::ffi_safe::KcpConfig::new_turbo(conv);
            config.interval = Some(2);
            config.sndwnd = Some(KCP_TURBO_SNDWND);
            config.rcvwnd = Some(KCP_TURBO_RCVWND);
            if cc_enabled {
                config.nc = Some(0);
            }
            config
        }));
    }

    pub fn set_fast_input_key(&self, session_key: &[u8; 32]) {
        if let Ok(mut guard) = self.fast_input_key.lock() {
            *guard = Some(derive_fast_input_key(session_key));
        }
    }

    pub fn fast_input_ready(&self) -> bool {
        self.fast_input_peer_capable.load(Ordering::Acquire)
            && self
                .fast_input_key
                .lock()
                .map(|guard| guard.is_some())
                .unwrap_or(false)
    }

    pub fn try_send_fast_input(&self, event: FastInputEvent) -> bool {
        if !self.fast_input_ready() {
            return false;
        }
        self.fast_input_tx.send(event).is_ok()
    }

    pub fn fast_input_handle(&self) -> KcpFastInputHandle {
        self.fast_input_handle.clone()
    }

    /// How long since a valid packet was last received from the peer, or `None` once the
    /// connection is gone. Answered by the KCP endpoint's own tasks, not by the session's read
    /// loop, so it stays meaningful while that loop is busy sending a large message; and the
    /// endpoint pings an idle peer often enough that silence here means the peer, not quiet.
    pub fn peer_silent_for(&self) -> Option<std::time::Duration> {
        self.endpoint.peer_silent_for(&self.conn_id)
    }

    fn create_framed(stream: stream::KcpStream, local_addr: Option<SocketAddr>) -> Stream {
        Stream::Tcp(FramedStream(
            tokio_util::codec::Framed::new(DynTcpStream(Box::new(stream)), BytesCodec::new()),
            local_addr.unwrap_or(config::Config::get_any_listen_addr(true)),
            None,
            0,
        ))
    }

    pub async fn accept(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
        init_packet: Option<BytesMut>,
    ) -> ResultType<(Self, Stream)> {
        tune_udp_buffers(&udp_socket);
        let mut endpoint = KcpEndpoint::new();
        Self::apply_kcp_config(&mut endpoint);
        endpoint.run().await;

        let (input, output) = (
            endpoint.input_sender(),
            endpoint
                .output_receiver()
                .ok_or_else(|| anyhow::anyhow!("Failed to get output receiver"))?,
        );
        let (stop_sender, stop_receiver) = oneshot::channel();
        let fast_input_key = Arc::new(Mutex::new(None));
        let fast_input_peer_capable = Arc::new(AtomicBool::new(false));
        let (fast_input_tx, fast_input_rx) = mpsc::unbounded_channel();
        let (fast_input_in_tx, fast_input_in_rx) = mpsc::unbounded_channel();
        let fast_input_handle = KcpFastInputHandle {
            key: fast_input_key.clone(),
            rx_in: Arc::new(Mutex::new(Some(fast_input_in_rx))),
        };
        if let Some(packet) = init_packet {
            if packet.len() >= std::mem::size_of::<KcpPacketHeader>() {
                input.send(packet.into()).await?;
            }
        }
        Self::kcp_io(
            udp_socket.clone(),
            input,
            output,
            stop_receiver,
            fast_input_key.clone(),
            fast_input_peer_capable.clone(),
            fast_input_rx,
            fast_input_in_tx,
        )
        .await;

        let conn_id = tokio::time::timeout(timeout, endpoint.accept()).await??;
        if let Some(stream) = stream::KcpStream::new(&endpoint, conn_id) {
            Ok((
                Self {
                    endpoint,
                    conn_id,
                    stop_sender: Some(stop_sender),
                    fast_input_key,
                    fast_input_peer_capable,
                    fast_input_tx,
                    fast_input_handle,
                },
                Self::create_framed(stream, udp_socket.local_addr().ok()),
            ))
        } else {
            Err(anyhow::anyhow!("Failed to create KcpStream"))
        }
    }

    pub async fn connect(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
    ) -> ResultType<(Self, Stream)> {
        tune_udp_buffers(&udp_socket);
        let mut endpoint = KcpEndpoint::new();
        Self::apply_kcp_config(&mut endpoint);
        endpoint.run().await;

        let (input, output) = (
            endpoint.input_sender(),
            endpoint
                .output_receiver()
                .ok_or_else(|| anyhow::anyhow!("Failed to get output receiver"))?,
        );
        let (stop_sender, stop_receiver) = oneshot::channel();
        let fast_input_key = Arc::new(Mutex::new(None));
        let fast_input_peer_capable = Arc::new(AtomicBool::new(false));
        let (fast_input_tx, fast_input_rx) = mpsc::unbounded_channel();
        let (fast_input_in_tx, fast_input_in_rx) = mpsc::unbounded_channel();
        let fast_input_handle = KcpFastInputHandle {
            key: fast_input_key.clone(),
            rx_in: Arc::new(Mutex::new(Some(fast_input_in_rx))),
        };
        Self::kcp_io(
            udp_socket.clone(),
            input,
            output,
            stop_receiver,
            fast_input_key.clone(),
            fast_input_peer_capable.clone(),
            fast_input_rx,
            fast_input_in_tx,
        )
        .await;

        let conn_id = endpoint.connect(timeout, 0, 0, Bytes::new()).await?;
        if let Some(stream) = stream::KcpStream::new(&endpoint, conn_id) {
            Ok((
                Self {
                    endpoint,
                    conn_id,
                    stop_sender: Some(stop_sender),
                    fast_input_key,
                    fast_input_peer_capable,
                    fast_input_tx,
                    fast_input_handle,
                },
                Self::create_framed(stream, udp_socket.local_addr().ok()),
            ))
        } else {
            Err(anyhow::anyhow!("Failed to create KcpStream"))
        }
    }

    async fn kcp_io(
        udp_socket: Arc<UdpSocket>,
        input: mpsc::Sender<KcpPacket>,
        mut output: mpsc::Receiver<KcpPacket>,
        mut stop_receiver: oneshot::Receiver<()>,
        fast_input_key: Arc<Mutex<Option<secretbox::Key>>>,
        fast_input_peer_capable: Arc<AtomicBool>,
        mut fast_input_rx: mpsc::UnboundedReceiver<FastInputEvent>,
        fast_input_in_tx: mpsc::UnboundedSender<FastInputEvent>,
    ) {
        let udp = udp_socket.clone();
        tokio::spawn(async move {
            let mut buf = vec![0; 1600];
            let mut shaper = crate::kcp_fec::KcpLinkShaper::default();
            let mut fast_tx_seq = 0u64;
            let mut fast_rx_seq = 0u64;
            let mut rel_tail: Option<(Instant, FastInputEvent)> = None;
            // Socket errors are ICMP unreachable on a connected UDP socket — advisory, and
            // routine while a hole forms — so treat them as loss and let KCP's pong timeout reap
            // a link that is really dead. One throttle PER DIRECTION: the error is reported once
            // and cleared, so send-ok/recv-err alternates and a shared counter never fires.
            loop {
                let mut deadline = shaper.next_timer();
                if let Some((tail_at, _)) = rel_tail {
                    deadline = deadline.min(tail_at);
                }
                let next_tick = tokio::time::Instant::from_std(deadline);
                tokio::select! {
                    biased;
                    _ = &mut stop_receiver => {
                        log::debug!("KCP io loop received stop signal");
                        break;
                    }
                    Some(first_evt) = fast_input_rx.recv() => {
                        let mut latest_abs: Option<FastInputEvent> = None;
                        let mut latest_rel: Option<FastInputEvent> = None;
                        let mut record = |evt: FastInputEvent| match evt {
                            FastInputEvent::AbsMove { .. } => latest_abs = Some(evt),
                            FastInputEvent::RelMove { .. } => latest_rel = Some(evt),
                        };
                        record(first_evt);
                        while let Ok(next_evt) = fast_input_rx.try_recv() {
                            record(next_evt);
                        }
                        let key = fast_input_key.lock().ok().and_then(|guard| guard.clone());
                        if let Some(key) = key {
                            for evt in [latest_abs, latest_rel].into_iter().flatten() {
                                fast_tx_seq = fast_tx_seq.wrapping_add(1).max(1);
                                let pkt = seal_fast_input(&key, fast_tx_seq, evt);
                                let _ = udp.send(&pkt).await;
                                if matches!(evt, FastInputEvent::RelMove { .. }) {
                                    rel_tail = Some((Instant::now() + FAST_INPUT_REL_TAIL_DELAY, evt));
                                }
                            }
                        }
                    }
                    Some(data) = output.recv() => {
                        let now = std::time::Instant::now();
                        for pkt in shaper.on_kcp_egress(data.inner().freeze(), now) {
                            if let Err(e) = udp.send(&pkt).await {
                                if let Some(n) = KCP_SEND_ERR_LOG.due() {
                                    log::debug!("KCP send error x{n} (treated as loss), last: {e}");
                                }
                                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                                break;
                            }
                        }
                    }
                    result = udp.recv_from(&mut buf) => {
                        match result {
                            Ok((size, _)) => {
                                let (kcp_pkts, ctrl_replies, fast_pkt) =
                                    shaper.on_udp_ingress_full(&buf[..size]);
                                if shaper.peer_fast_input_capable()
                                    && !fast_input_peer_capable.swap(true, Ordering::AcqRel)
                                {
                                    log::info!("KCP fast-input sideband active");
                                }
                                for reply in ctrl_replies {
                                    let _ = udp.send(&reply).await;
                                }
                                if let Some(raw_fast) = fast_pkt {
                                    let key = fast_input_key.lock().ok().and_then(|guard| guard.clone());
                                    if let Some(key) = key {
                                        if let Some(evt) = open_fast_input(&key, &raw_fast, &mut fast_rx_seq) {
                                            let _ = fast_input_in_tx.send(evt);
                                        }
                                    }
                                }
                                for pkt in kcp_pkts {
                                    if pkt.len() >= std::mem::size_of::<KcpPacketHeader>() {
                                        input.send(pkt.into()).await.ok();
                                    }
                                }
                            }
                            Err(e) => {
                                if let Some(n) = KCP_RECV_ERR_LOG.due() {
                                    log::debug!("KCP recv error x{n} (treated as loss), last: {e}");
                                }
                                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                            }
                        }
                    }
                    _ = tokio::time::sleep_until(next_tick) => {
                        let now = std::time::Instant::now();
                        if let Some((tail_at, evt)) = rel_tail {
                            if now >= tail_at {
                                rel_tail = None;
                                let key = fast_input_key.lock().ok().and_then(|guard| guard.clone());
                                if let Some(key) = key {
                                    fast_tx_seq = fast_tx_seq.wrapping_add(1).max(1);
                                    let pkt = seal_fast_input(&key, fast_tx_seq, evt);
                                    let _ = udp.send(&pkt).await;
                                }
                            }
                        }
                        for pkt in shaper.on_tick(now) {
                            if let Err(e) = udp.send(&pkt).await {
                                if let Some(n) = KCP_SEND_ERR_LOG.due() {
                                    log::debug!("KCP send error x{n} (treated as loss), last: {e}");
                                }
                                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                                break;
                            }
                        }
                    }
                    else => {
                        log::debug!("KCP endpoint input closed");
                        break;
                    }
                }
            }
        });
    }
}

impl Drop for KcpStream {
    fn drop(&mut self) {
        if let Some(sender) = self.stop_sender.take() {
            let _ = sender.send(());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[tokio::test]
    async fn lan_listener_accepts_kcp_on_the_advertised_udp_port() {
        let server = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let address = server.local_addr().unwrap();
        let client = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let client_address = client.local_addr().unwrap();
        client.connect(address).await.unwrap();
        client.send(b"not a KCP handshake").await.unwrap();
        let deadline = Duration::from_secs(2);
        let (accepted, connected) = tokio::join!(
            KcpStream::accept_from(server, deadline, |addr| addr == client_address),
            KcpStream::connect(Arc::new(client), deadline),
        );
        let (_server_kcp, mut server, accepted_address) = accepted.unwrap();
        let (_client_kcp, mut client) = connected.unwrap();
        assert_eq!(accepted_address, client_address);
        client.send_bytes(Bytes::from_static(b"LAN UDP")).await.unwrap();
        let payload = tokio::time::timeout(deadline, server.next()).await.unwrap();
        assert_eq!(&payload.unwrap().unwrap()[..], b"LAN UDP");
    }

    async fn connected_pair() -> (Arc<UdpSocket>, Arc<UdpSocket>) {
        let a = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let b = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        a.connect(b.local_addr().unwrap()).await.unwrap();
        b.connect(a.local_addr().unwrap()).await.unwrap();
        (Arc::new(a), Arc::new(b))
    }

    async fn establish() -> ((KcpStream, Stream), (KcpStream, Stream)) {
        let (a, b) = connected_pair().await;
        let (accept_res, connect_res) = tokio::join!(
            KcpStream::accept(b, Duration::from_secs(5), None),
            KcpStream::connect(a, Duration::from_secs(5))
        );
        (
            connect_res.expect("connect over loopback"),
            accept_res.expect("accept over loopback"),
        )
    }

    // The full client path over real loopback sockets: handshake through the kcp_io
    // pumps, framed data both ways, then a graceful close. The endpoint guard stays
    // alive across the stream drop so the FIN can go out, and the peer's framed
    // stream must end (BrokenPipe from the kcp reader) instead of hanging.
    #[tokio::test]
    async fn test_kcp_stream_loopback_roundtrip_and_close() {
        let ((_guard_a, mut stream_a), (_guard_b, mut stream_b)) = establish().await;

        stream_a
            .send_bytes(Bytes::from_static(b"ping"))
            .await
            .unwrap();
        let got = stream_b.next_timeout(5000).await.unwrap().unwrap();
        assert_eq!(&got[..], b"ping");

        stream_b
            .send_bytes(Bytes::from_static(b"pong"))
            .await
            .unwrap();
        let got = stream_a.next_timeout(5000).await.unwrap().unwrap();
        assert_eq!(&got[..], b"pong");

        drop(stream_a);
        match stream_b.next_timeout(10_000).await {
            None | Some(Err(_)) => {}
            Some(Ok(data)) => panic!("unexpected data after close: {:?}", data),
        }
    }

    // A writer that queues many frames and closes immediately must not cost the
    // reader any of them: every frame arrives intact, in order, before end-of-stream.
    // This is the client-side pin for the kcp-sys close-tail-drain semantics, through
    // the real BytesCodec framing rustdesk sessions use.
    #[tokio::test]
    async fn test_kcp_stream_close_delivers_all_frames() {
        let ((_guard_a, mut tx), (_guard_b, mut rx)) = establish().await;

        const N: usize = 50;
        let payload = vec![7u8; 32 * 1024];
        for _ in 0..N {
            tx.send_bytes(Bytes::from(payload.clone())).await.unwrap();
        }
        drop(tx);

        let mut got = 0usize;
        loop {
            match rx.next_timeout(10_000).await {
                Some(Ok(data)) => {
                    assert_eq!(data.len(), payload.len(), "frame boundary broken");
                    assert!(data.iter().all(|&b| b == 7), "frame content corrupted");
                    got += 1;
                }
                // BrokenPipe (kcp reader end) or timeout-None both end the stream.
                None | Some(Err(_)) => break,
            }
        }
        assert_eq!(got, N, "graceful close lost frames");
    }

    #[tokio::test]
    async fn test_kcp_stream_fast_input_sideband_roundtrip() {
        let ((client_kcp, _stream_a), (server_kcp, _stream_b)) = establish().await;
        let session_key = [0x5Au8; 32];
        client_kcp.set_fast_input_key(&session_key);
        let server_handle = server_kcp.fast_input_handle();
        server_handle.set_key(&session_key);
        let mut server_rx = server_handle.take_receiver().expect("fast input receiver");

        // Wait briefly for the 50ms ZFFI capability beacon exchange.
        let ready = tokio::time::timeout(Duration::from_secs(2), async {
            while !client_kcp.fast_input_ready() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await;
        assert!(ready.is_ok(), "fast input beacon should negotiate capability");

        assert!(client_kcp.try_send_fast_input(FastInputEvent::AbsMove {
            x: 640,
            y: 360,
            buttons: 1,
        }));
        let got = tokio::time::timeout(Duration::from_secs(2), server_rx.recv())
            .await
            .expect("recv abs move")
            .expect("event");
        assert_eq!(
            got,
            FastInputEvent::AbsMove {
                x: 640,
                y: 360,
                buttons: 1,
            }
        );

        assert!(client_kcp.try_send_fast_input(FastInputEvent::RelMove { cum_x: 15, cum_y: -8 }));
        let got_rel = tokio::time::timeout(Duration::from_secs(2), server_rx.recv())
            .await
            .expect("recv rel move")
            .expect("event");
        assert_eq!(got_rel, FastInputEvent::RelMove { cum_x: 15, cum_y: -8 });
    }
}
