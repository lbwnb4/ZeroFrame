package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/quic-go/quic-go"
)

type relayTestStream interface {
	io.ReadWriter
	SetDeadline(time.Time) error
}

func dialRelay(t *testing.T, address string, public ed25519.PublicKey) relayTestStream {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	config := &tls.Config{
		NextProtos:         []string{alpn},
		InsecureSkipVerify: true, // Replace PKI verification with the existing relay key pin.
		VerifyConnection: func(state tls.ConnectionState) error {
			if len(state.PeerCertificates) == 1 && state.PeerCertificates[0].PublicKeyAlgorithm == x509.Ed25519 && bytes.Equal(state.PeerCertificates[0].PublicKey.(ed25519.PublicKey), public) {
				return nil
			}
			return fmt.Errorf("relay signing key mismatch")
		},
	}
	conn, err := quic.DialAddr(ctx, address, config, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.CloseWithError(0, "") })
	stream, err := conn.OpenStreamSync(ctx)
	if err != nil {
		t.Fatal(err)
	}
	_ = stream.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.WriteString(stream, preface); err != nil {
		t.Fatal(err)
	}
	checkRead(t, stream, preface)
	_ = stream.SetDeadline(time.Time{})
	return stream
}

func checkRead(t *testing.T, reader io.Reader, want string) {
	t.Helper()
	got := make([]byte, len(want))
	if _, err := io.ReadFull(reader, got); err != nil || string(got) != want {
		t.Fatalf("read %q, expected %q: %v", got, want, err)
	}
}

func TestRelayBridge(t *testing.T) {
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "relay-key")
	if err := os.WriteFile(path, []byte(base64.StdEncoding.EncodeToString(private)), 0600); err != nil {
		t.Fatal(err)
	}
	cert, err := relayCertificate(path)
	if err != nil {
		t.Fatal(err)
	}
	upstream, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer upstream.Close()
	go func() {
		conn, err := upstream.Accept()
		if err == nil {
			defer conn.Close()
			_, _ = io.Copy(conn, conn)
		}
	}()
	listener, err := quic.ListenAddr("127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{cert}, NextProtos: []string{alpn}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		ctx := context.Background()
		conn, err := listener.Accept(ctx)
		if err == nil {
			_ = forward(ctx, conn, upstream.Addr().String())
		}
	}()
	stream := dialRelay(t, listener.Addr().String(), public)
	if _, err := io.WriteString(stream, "through existing TCP relay"); err != nil {
		t.Fatal(err)
	}
	checkRead(t, stream, "through existing TCP relay")
}

func TestDeployedRelay(t *testing.T) {
	addr, key := os.Getenv("ZEROFRAME_UDP_SMOKE_ADDR"), os.Getenv("ZEROFRAME_UDP_SMOKE_KEY")
	if addr == "" || key == "" {
		t.Skip("live relay test requires an explicit address and public key")
	}
	public, err := base64.StdEncoding.DecodeString(key)
	if err != nil || len(public) != ed25519.PublicKeySize {
		t.Fatal("invalid smoke-test public key")
	}
	for _, mixed := range []bool{false, true} {
		t.Run(fmt.Sprintf("mixed_TCP_%t", mixed), func(t *testing.T) {
			a := dialRelay(t, addr, public)
			var b relayTestStream
			if mixed {
				conn, err := net.DialTimeout("tcp", addr, 4*time.Second)
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { _ = conn.Close() })
				b = conn
			} else {
				b = dialRelay(t, addr, public)
			}
			var random [16]byte
			if _, err := rand.Read(random[:]); err != nil {
				t.Fatal(err)
			}
			uuid := hex.EncodeToString(random[:])
			uuid = uuid[:8] + "-" + uuid[8:12] + "-" + uuid[12:16] + "-" + uuid[16:20] + "-" + uuid[20:]
			inner := append([]byte{0x12, byte(len(uuid))}, uuid...)
			inner = append(append(inner, 0x32, byte(len(key))), key...)
			message := append([]byte{0x92, 0x01, byte(len(inner))}, inner...)
			header := uint16(len(message)<<2 | 1)
			request := append([]byte{byte(header), byte(header >> 8)}, message...)
			for _, writer := range []relayTestStream{a, b} {
				if err := writer.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
					t.Fatal(err)
				}
				if _, err := writer.Write(request); err != nil {
					t.Fatal(err)
				}
			}
			// Let hbbr switch from the framed pairing request to its raw session stream.
			time.Sleep(350 * time.Millisecond)
			for _, pair := range [][2]io.ReadWriter{{a, b}, {b, a}} {
				if _, err := io.WriteString(pair[0], "zeroframe probe"); err != nil {
					t.Fatal(err)
				}
				checkRead(t, pair[1], "zeroframe probe")
			}
		})
	}
}
