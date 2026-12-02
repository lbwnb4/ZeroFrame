package main

import (
	"context"
	"encoding/binary"
	"net"
	"net/netip"
	"time"

	"github.com/quic-go/quic-go"
)

const punchMarker = "\x19ZFP1"
const punchSize = 28

type punchPair struct {
	peers   [2]netip.AddrPort
	expires time.Time
}

// Only advertise addresses observed on this socket. Each request can elicit at
// most one response of the same size to its source address.
func exchangePunch(pairs map[[16]byte]punchPair, packet []byte, source netip.AddrPort, now time.Time) bool {
	if len(packet) != punchSize || string(packet[:5]) != punchMarker || packet[5] > 1 || !source.Addr().Unmap().Is4() || source.Port() == 0 {
		return false
	}
	var id [16]byte
	copy(id[:], packet[6:22])
	if id == ([16]byte{}) {
		return false
	}
	for key, pair := range pairs {
		if !now.Before(pair.expires) {
			delete(pairs, key)
		}
	}
	pair, exists := pairs[id]
	if !exists {
		if len(pairs) >= 512 {
			return false
		}
		pair.expires = now.Add(6 * time.Second)
	}
	role := packet[5]
	if pair.peers[role].IsValid() && pair.peers[role] != source {
		return false
	}
	pair.peers[role] = source
	pairs[id] = pair
	peer := pair.peers[role^1]
	if !peer.IsValid() || peer == source {
		return false
	}
	ip := peer.Addr().Unmap().As4()
	copy(packet[22:26], ip[:])
	binary.BigEndian.PutUint16(packet[26:28], peer.Port())
	return true
}

func servePunch(ctx context.Context, transport *quic.Transport) error {
	pairs := make(map[[16]byte]punchPair)
	var packet [punchSize + 1]byte
	for {
		n, addr, err := transport.ReadNonQUICPacket(ctx, packet[:])
		if err != nil {
			return err
		}
		udp, ok := addr.(*net.UDPAddr)
		if ok && exchangePunch(pairs, packet[:n], udp.AddrPort(), time.Now()) {
			_, _ = transport.WriteTo(packet[:n], addr)
		}
	}
}
