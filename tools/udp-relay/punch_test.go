package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/quic-go/quic-go"
)

func TestPunchAddressExchange(t *testing.T) {
	packet, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer packet.Close()
	tunnel := &quic.Transport{Conn: packet}
	defer tunnel.Close()
	listener, err := tunnel.Listen(&tls.Config{NextProtos: []string{alpn}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() { _ = servePunch(ctx, tunnel) }()

	var clients [2]*net.UDPConn
	for i := range clients {
		socket, err := net.DialUDP("udp4", nil, packet.LocalAddr().(*net.UDPAddr))
		if err != nil {
			t.Fatal(err)
		}
		defer socket.Close()
		clients[i] = socket
	}
	var request [punchSize]byte
	copy(request[:], punchMarker)
	request[6] = 1
	for _, role := range []byte{0, 1} {
		socket := clients[role]
		request[5] = role
		_ = socket.SetDeadline(time.Now().Add(time.Second))
		for {
			if _, err := socket.Write(request[:]); err != nil {
				t.Fatal(err)
			}
			if role == 0 {
				break
			}
			var response [punchSize]byte
			_ = socket.SetReadDeadline(time.Now().Add(100 * time.Millisecond))
			if n, err := socket.Read(response[:]); err == nil {
				if n != punchSize || !bytes.Equal(response[:22], request[:22]) || binary.BigEndian.Uint16(response[26:]) != uint16(clients[0].LocalAddr().(*net.UDPAddr).Port) {
					t.Fatalf("wrong observed address: %v", response)
				}
				break
			}
			// The reader can start after the first datagram. Refresh both roles.
			request[5] = 0
			_, _ = clients[0].Write(request[:])
			request[5] = role
		}
	}
}

func TestPunchRoleCannotBeReplaced(t *testing.T) {
	var request [punchSize]byte
	copy(request[:], punchMarker)
	request[6] = 1
	pairs := make(map[[16]byte]punchPair)
	now := time.Now()
	controller := netip.MustParseAddrPort("192.0.2.10:1234")
	replacement := netip.MustParseAddrPort("192.0.2.20:2345")
	host := netip.MustParseAddrPort("192.0.2.30:3456")
	if exchangePunch(pairs, request[:], controller, now) || exchangePunch(pairs, request[:], replacement, now) {
		t.Fatal("unpaired or different socket got a response")
	}
	request[5] = 1
	if !exchangePunch(pairs, request[:], host, now) || !bytes.Equal(request[22:26], controller.Addr().AsSlice()) || binary.BigEndian.Uint16(request[26:]) != controller.Port() {
		t.Fatal("pairing did not report the original observed controller")
	}
}
