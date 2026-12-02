package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/netip"
	"os"
	"strings"
	"time"

	"github.com/quic-go/quic-go"
)

const alpn = "zeroframe-relay/1"
const preface = "ZF-R1"

func relayCertificate(keyPath string) (tls.Certificate, error) {
	contents, err := os.ReadFile(keyPath)
	if err != nil {
		return tls.Certificate{}, err
	}
	key, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(contents)))
	if err != nil || len(key) != ed25519.PrivateKeySize {
		return tls.Certificate{}, fmt.Errorf("invalid rendezvous signing key")
	}
	private := ed25519.PrivateKey(key)
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return tls.Certificate{}, err
	}
	now := time.Now()
	template := &x509.Certificate{
		SerialNumber: serial,
		NotBefore:    now.Add(-time.Minute), NotAfter: now.AddDate(1, 0, 0),
		DNSNames:    []string{"zeroframe-relay"},
		KeyUsage:    x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, private.Public(), private)
	if err != nil {
		return tls.Certificate{}, err
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: private}, nil
}

// tokenBucketReader enforces a smooth per-session bandwidth cap (bytes/sec).
type tokenBucketReader struct {
	r          io.Reader
	bytesPerNs float64
	burst      float64
	tokens     float64
	last       time.Time
}

func newRateLimitedReader(r io.Reader, mbps int) io.Reader {
	if mbps <= 0 {
		return r
	}
	bps := float64(mbps) * 1000000.0 / 8.0 // Mbps -> bytes/sec
	burst := bps * 0.25                    // 250ms burst buffer for keyframes
	if burst < 64*1024 {
		burst = 64 * 1024
	}
	return &tokenBucketReader{
		r:          r,
		bytesPerNs: bps / 1e9,
		burst:      burst,
		tokens:     burst,
		last:       time.Now(),
	}
}

func (tb *tokenBucketReader) Read(p []byte) (int, error) {
	n, err := tb.r.Read(p)
	if n > 0 {
		now := time.Now()
		elapsed := float64(now.Sub(tb.last).Nanoseconds())
		if elapsed > 0 {
			tb.tokens += elapsed * tb.bytesPerNs
			if tb.tokens > tb.burst {
				tb.tokens = tb.burst
			}
			tb.last = now
		}
		tb.tokens -= float64(n)
		if tb.tokens < 0 {
			waitNs := -tb.tokens / tb.bytesPerNs
			time.Sleep(time.Duration(waitNs))
			tb.last = time.Now()
			tb.tokens = 0
		}
	}
	return n, err
}

func forward(ctx context.Context, conn *quic.Conn, relay string, maxMbps ...int) error {
	limitMbps := 0
	if len(maxMbps) > 0 {
		limitMbps = maxMbps[0]
	}
	defer conn.CloseWithError(0, "")
	setup, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	s, err := conn.AcceptStream(setup)
	if err != nil {
		return err
	}
	if err = s.SetDeadline(time.Now().Add(4 * time.Second)); err != nil {
		return err
	}
	var header [len(preface)]byte
	if _, err = io.ReadFull(s, header[:]); err != nil || string(header[:]) != preface {
		return fmt.Errorf("invalid relay preface")
	}
	upstream, err := (&net.Dialer{}).DialContext(setup, "tcp", relay)
	if err != nil {
		return err
	}
	if tcpConn, ok := upstream.(*net.TCPConn); ok {
		_ = tcpConn.SetNoDelay(true)
		_ = tcpConn.SetReadBuffer(128 * 1024)
		_ = tcpConn.SetWriteBuffer(128 * 1024)
	}
	defer upstream.Close()
	if _, err = io.WriteString(s, preface); err != nil {
		return err
	}
	if err = s.SetDeadline(time.Time{}); err != nil {
		return err
	}
	finished := make(chan error, 2)
	go func() {
		_, err := io.Copy(upstream, newRateLimitedReader(s, limitMbps))
		finished <- err
	}()
	go func() {
		_, err := io.Copy(s, newRateLimitedReader(upstream, limitMbps))
		finished <- err
	}()
	return <-finished
}

func main() {
	listen := flag.String("listen", "0.0.0.0:21117", "UDP listen address")
	keyPath := flag.String("key", "id_ed25519", "existing rendezvous Ed25519 signing key")
	upstream := flag.String("upstream", "", "existing relay on a non-loopback address of this server")
	maxMbps := flag.Int("max-mbps", 10, "per-session relay bandwidth cap in Mbps (0 = unlimited)")
	flag.Parse()
	if !localRelayAddress(*upstream) {
		log.Fatal("upstream must be the relay on a local, non-loopback address")
	}
	cert, err := relayCertificate(*keyPath)
	if err != nil {
		log.Fatal(err)
	}
	tlsConfig := &tls.Config{Certificates: []tls.Certificate{cert}, NextProtos: []string{alpn}, MinVersion: tls.VersionTLS13}
	packet, err := net.ListenPacket("udp", *listen)
	if err != nil {
		log.Fatal(err)
	}
	defer packet.Close()
	transport := &quic.Transport{Conn: packet}
	defer transport.Close()
	listener, err := transport.Listen(tlsConfig, &quic.Config{
		MaxIncomingStreams:             1,
		MaxIncomingUniStreams:          -1,
		KeepAlivePeriod:                3 * time.Second,
		MaxIdleTimeout:                 30 * time.Second,
		InitialStreamReceiveWindow:     256 * 1024,
		MaxStreamReceiveWindow:         512 * 1024,
		InitialConnectionReceiveWindow: 512 * 1024,
		MaxConnectionReceiveWindow:     1024 * 1024,
	})
	if err != nil {
		log.Fatal(err)
	}
	defer listener.Close()
	log.Printf("UDP relay listening on %s", listener.Addr())
	ctx := context.Background()
	go func() {
		log.Printf("UDP address exchange stopped: %v", servePunch(ctx, transport))
	}()
	slots := make(chan struct{}, 512)
	for {
		conn, err := listener.Accept(ctx)
		if err != nil {
			log.Fatal(err)
		}
		select {
		case slots <- struct{}{}:
			go func() {
				defer func() { <-slots }()
				_ = forward(ctx, conn, *upstream, *maxMbps)
			}()
		default:
			_ = conn.CloseWithError(1, "relay busy")
		}
	}
}

func localRelayAddress(upstream string) bool {
	address, err := netip.ParseAddrPort(upstream)
	if err != nil || address.Port() != 21117 || address.Addr().IsLoopback() {
		return false
	}
	interfaces, err := net.InterfaceAddrs()
	if err != nil {
		return false
	}
	// hbbr handles TCP connections from loopback as administrative commands.
	for _, iface := range interfaces {
		if prefix, err := netip.ParsePrefix(iface.String()); err == nil && prefix.Addr() == address.Addr() {
			return true
		}
	}
	return false
}
