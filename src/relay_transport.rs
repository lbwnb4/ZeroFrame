use hbb_common::{
    anyhow::{anyhow, bail},
    bytes_codec::BytesCodec,
    log,
    tcp::{DynTcpStream, FramedStream},
    tokio,
    tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, ReadBuf},
    tokio_util::codec::Framed,
    udp::FramedSocket,
    ResultType, Stream, TargetAddr,
};
use rustls::{
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    pki_types::{CertificateDer, ServerName, UnixTime},
    DigitallySignedStruct, SignatureScheme,
};
use std::{
    io,
    net::{Ipv4Addr, SocketAddr},
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
    time::Duration,
};

const ALPN: &[u8] = b"zeroframe-relay/1";
const PREFACE: &[u8; 5] = b"ZF-R1";
const UDP_TIMEOUT: Duration = Duration::from_millis(1500);
#[cfg(target_os = "android")]
pub(crate) const CELLULAR_QUIC_TIMEOUT: Duration = Duration::from_secs(4);
const UDP_KEEP_ALIVE: Duration = Duration::from_secs(3);
const UDP_MAX_IDLE_TIMEOUT: Duration = Duration::from_secs(30);
const UDP_SEND_WINDOW: u64 = 512 * 1024;
const UDP_STREAM_RECEIVE_WINDOW: u32 = 512 * 1024;
const UDP_RECEIVE_WINDOW: u32 = 1024 * 1024;
pub const OPTION_RELAY_TRANSPORT: &str = "remoteplay-relay-transport";
const PUNCH_MARKER: &[u8; 5] = b"\x19ZFP1";

pub(crate) fn prefer_udp_relay() -> bool {
    let v = hbb_common::config::LocalConfig::get_option_from_file(OPTION_RELAY_TRANSPORT);
    let v = if v.is_empty() {
        hbb_common::config::LocalConfig::get_option(OPTION_RELAY_TRANSPORT)
    } else {
        v
    };
    v.trim().eq_ignore_ascii_case("udp")
}
pub const DIRECT_WINDOW: Duration = Duration::from_millis(1200);

pub async fn exchange_udp_address(
    uuid: &str,
    controlled: bool,
) -> ResultType<(Arc<tokio::net::UdpSocket>, SocketAddr)> {
    let id = uuid::Uuid::parse_str(uuid)?;
    let (socket, target) =
        crate::connection_policy::new_udp_for(crate::connection_policy::BUILTIN_RELAY_SERVER, 1000)
            .await?;
    let (FramedSocket::Direct(socket), TargetAddr::Ip(target)) = (socket, target) else {
        bail!("UDP address exchange requires a physical socket");
    };
    let socket = socket.into_inner();
    let mut request = [0; 28];
    request[..5].copy_from_slice(PUNCH_MARKER);
    request[5] = controlled.into();
    request[6..22].copy_from_slice(id.as_bytes());
    let mut response = [0; 29];
    let mut retry = tokio::time::interval(Duration::from_millis(75));
    loop {
        tokio::select! {
            _ = retry.tick() => { socket.send_to(&request, target).await?; }
            received = socket.recv_from(&mut response) => {
                let (size, source) = received?;
                if source != target || size != request.len() || response[..22] != request[..22] {
                    continue;
                }
                let ip = Ipv4Addr::new(response[22], response[23], response[24], response[25]);
                let port = u16::from_be_bytes([response[26], response[27]]);
                if port == 0 || ip.is_unspecified() || ip.is_loopback() || ip.is_multicast() || ip.is_broadcast() {
                    bail!("Invalid observed UDP peer address");
                }
                log::debug!("Public UDP address exchange completed (controlled={controlled})");
                return Ok((Arc::new(socket), SocketAddr::new(ip.into(), port)));
            }
        }
    }
}

pub async fn connect(
    relay: String,
    ipv4: bool,
    timeout: u64,
) -> ResultType<(Stream, &'static str)> {
    if crate::connection_policy::LAN_OR_RELAY
        && crate::connection_policy::is_builtin_relay_server(&relay)
        && prefer_udp_relay()
    {
        let budget = UDP_TIMEOUT;
        #[cfg(target_os = "android")]
        let budget = if crate::connection_policy::android_local_route().is_some() {
            budget
        } else {
            CELLULAR_QUIC_TIMEOUT
        };
        match connect_quic(&relay, budget).await {
            Ok(stream) => return Ok((stream, "RelayUDP")),
            Err(err) => log::debug!("UDP relay unavailable, using TCP: {err}"),
        }
    }
    let use_ws = hbb_common::config::use_ws();
    let proxy = hbb_common::config::Config::is_proxy()
        && hbb_common::websocket::is_ws_endpoint(&hbb_common::websocket::check_ws(&relay));
    let target = hbb_common::socket_client::ipv4_to_ipv6(relay, ipv4 || proxy);
    let stream = crate::connection_policy::connect_tcp(target, timeout).await?;
    Ok((
        stream,
        if !crate::connection_policy::LAN_OR_RELAY && use_ws {
            "WebSocket"
        } else {
            "Relay"
        },
    ))
}

pub(crate) async fn connect_quic(relay: &str, budget: Duration) -> ResultType<Stream> {
    let deadline = tokio::time::Instant::now() + budget;
    let key = crate::get_rs_pk(crate::connection_policy::BUILTIN_SERVER_KEY)
        .ok_or_else(|| anyhow!("Missing UDP relay identity"))?;
    let (socket, target) = tokio::time::timeout_at(
        deadline, crate::connection_policy::new_udp_for(relay, 1000),
    ).await.map_err(|_| anyhow!("UDP socket setup timed out"))??;
    let (FramedSocket::Direct(socket), TargetAddr::Ip(target)) = (socket, target) else {
        bail!("UDP relay requires a physical socket");
    };
    let socket = socket.into_inner();
    let addr = socket.local_addr()?;
    let mut endpoint = quinn::Endpoint::new(
        quinn::EndpointConfig::default(),
        None,
        socket.into_std()?,
        Arc::new(quinn::TokioRuntime),
    )?;
    let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()?
    .dangerous()
    .with_custom_certificate_verifier(Arc::new(PinnedKey(key.0)))
    .with_no_client_auth();
    tls.alpn_protocols = vec![ALPN.to_vec()];
    let mut client_config = quinn::ClientConfig::new(Arc::new(
        quinn::crypto::rustls::QuicClientConfig::try_from(tls)?,
    ));
    let mut transport_config = quinn::TransportConfig::default();
    #[cfg(target_os = "android")]
    if crate::connection_policy::android_local_route().is_none() {
        transport_config.initial_rtt(Duration::from_millis(150));
    }
    // Keep the client leg active when a network path stops delivering relay traffic.
    transport_config.keep_alive_interval(Some(UDP_KEEP_ALIVE));
    if let Ok(idle) = quinn::IdleTimeout::try_from(UDP_MAX_IDLE_TIMEOUT) {
        transport_config.max_idle_timeout(Some(idle));
    }
    transport_config.congestion_controller_factory(Arc::new(
        quinn::congestion::BbrConfig::default(),
    ));
    transport_config.send_window(UDP_SEND_WINDOW);
    transport_config.stream_receive_window(quinn::VarInt::from_u32(UDP_STREAM_RECEIVE_WINDOW));
    transport_config.receive_window(quinn::VarInt::from_u32(UDP_RECEIVE_WINDOW));
    client_config.transport_config(Arc::new(transport_config));
    endpoint.set_default_client_config(client_config);
    let conn = tokio::time::timeout_at(deadline, endpoint.connect(target, "zeroframe-relay")?)
        .await.map_err(|_| anyhow!("QUIC handshake timed out"))??;
    log::debug!("UDP relay QUIC handshake completed");
    let (send, recv) = tokio::time::timeout_at(deadline, async {
        let (mut send, mut recv) = conn.open_bi().await?;
        send.write_all(PREFACE).await?;
        let mut response = [0; PREFACE.len()];
        AsyncReadExt::read_exact(&mut recv, &mut response).await?;
        if &response != PREFACE {
            bail!("UDP relay did not acknowledge the protocol");
        }
        Ok::<_, hbb_common::anyhow::Error>((send, recv))
    }).await.map_err(|_| anyhow!("QUIC relay confirmation timed out"))??;
    log::debug!(
        "UDP relay established with keepalive interval {:?}",
        UDP_KEEP_ALIVE
    );
    let stream = QuicStream {
        send,
        recv,
        _conn: conn,
        _endpoint: endpoint,
    };
    Ok(Stream::Tcp(FramedStream(
        Framed::new(DynTcpStream(Box::new(stream)), BytesCodec::new()),
        addr,
        None,
        0,
    )))
}

struct QuicStream {
    send: quinn::SendStream,
    recv: quinn::RecvStream,
    _conn: quinn::Connection,
    _endpoint: quinn::Endpoint,
}

impl AsyncRead for QuicStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        AsyncRead::poll_read(Pin::new(&mut self.recv), cx, buf)
    }
}

impl AsyncWrite for QuicStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        AsyncWrite::poll_write(Pin::new(&mut self.send), cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        AsyncWrite::poll_flush(Pin::new(&mut self.send), cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        AsyncWrite::poll_shutdown(Pin::new(&mut self.send), cx)
    }
}

#[derive(Debug)]
struct PinnedKey([u8; 32]);

impl ServerCertVerifier for PinnedKey {
    fn verify_server_cert(
        &self,
        cert: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let (rest, cert) = x509_parser::parse_x509_certificate(cert.as_ref()).map_err(|_| {
            rustls::Error::InvalidCertificate(rustls::CertificateError::BadEncoding)
        })?;
        let key = cert.public_key();
        if rest.is_empty()
            && key.algorithm.algorithm.to_id_string() == "1.3.101.112"
            && key.subject_public_key.data.as_ref() == self.0
        {
            return Ok(ServerCertVerified::assertion());
        }
        Err(rustls::Error::InvalidCertificate(
            rustls::CertificateError::UnknownIssuer,
        ))
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Err(rustls::Error::General("UDP relay requires TLS 1.3".into()))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            signature,
            &rustls::crypto::ring::default_provider().signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ED25519]
    }
}
