package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
)

func TestRelayQueue15SlotsIdleAndFIFO(t *testing.T) {
	dataPath := filepath.Join(t.TempDir(), "state.json")
	srv := NewDirectoryServer(dataPath)
	now := int64(10000)
	srv.nowFunc = func() int64 { return now }
	srv.relayQueue.nowFunc = func() int64 { return now }
	srv.relayQueue.adminSecret = "test-secret"
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	post := func(path string, headers map[string]string, body any) (*http.Response, map[string]any) {
		raw, _ := json.Marshal(body)
		req, _ := http.NewRequest(http.MethodPost, ts.URL+path, bytes.NewReader(raw))
		req.Header.Set("Content-Type", "application/json")
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("post %s: %v", path, err)
		}
		var out map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&out)
		resp.Body.Close()
		return resp, out
	}

	// Fill all 15 default concurrent slots
	leases := make([]string, 0, 15)
	for i := 1; i <= 15; i++ {
		resp, out := post("/api/rp/relay/acquire", nil, map[string]any{
			"controller_id": fmt.Sprintf("100000%02d", i),
			"controlled_id": fmt.Sprintf("200000%02d", i),
			"platform":      "Windows",
		})
		if resp.StatusCode != 200 || out["status"] != "granted" {
			t.Fatalf("slot %d expected granted, got %v", i, out)
		}
		if int(out["max_mbps"].(float64)) != 10 {
			t.Fatalf("expected 10 Mbps default cap, got %v", out["max_mbps"])
		}
		leases = append(leases, out["lease_id"].(string))
	}

	// 16th device must be queued at position 1
	_, q1 := post("/api/rp/relay/acquire", nil, map[string]any{
		"controller_id": "10000016",
		"controlled_id": "20000016",
	})
	if q1["status"] != "queued" || int(q1["position"].(float64)) != 1 {
		t.Fatalf("16th expected queued pos 1, got %v", q1)
	}
	ticket16 := q1["ticket_id"].(string)

	// 17th device must be queued at position 2
	_, q2 := post("/api/rp/relay/acquire", nil, map[string]any{
		"controller_id": "10000017",
		"controlled_id": "20000017",
	})
	if q2["status"] != "queued" || int(q2["position"].(float64)) != 2 {
		t.Fatalf("17th expected queued pos 2, got %v", q2)
	}
	ticket17 := q2["ticket_id"].(string)

	// Slot 1 releases -> 16th (FIFO head) gets granted, 17th stays queued at pos 1
	post("/api/rp/relay/release", nil, map[string]any{"lease_id": leases[0]})

	// Even if 17th polls first, FIFO protects 16th!
	_, q17Still := post("/api/rp/relay/acquire", nil, map[string]any{
		"ticket_id":     ticket17,
		"controller_id": "10000017",
		"controlled_id": "20000017",
	})
	if q17Still["status"] != "queued" || int(q17Still["position"].(float64)) != 2 {
		t.Fatalf("17th should NOT jump ahead of 16th, got %v", q17Still)
	}

	// 16th polls -> immediately promoted to granted!
	_, g16 := post("/api/rp/relay/acquire", nil, map[string]any{
		"ticket_id":     ticket16,
		"controller_id": "10000016",
		"controlled_id": "20000016",
	})
	if g16["status"] != "granted" {
		t.Fatalf("16th expected granted after slot 1 release, got %v", g16)
	}

	// Test 30-minute (1800s) idle auto-reclaim on slot 2 -> promotes 17th!
	_, hb := post("/api/rp/relay/heartbeat", nil, map[string]any{
		"lease_id": leases[1],
		"idle_sec": 1800,
	})
	if hb["revoked"] != true || hb["reason"] != "idle_timeout" {
		t.Fatalf("expected idle_timeout revoke at 1800s, got %v", hb)
	}

	_, g17 := post("/api/rp/relay/acquire", nil, map[string]any{
		"ticket_id":     ticket17,
		"controller_id": "10000017",
		"controlled_id": "20000017",
	})
	if g17["status"] != "granted" {
		t.Fatalf("17th expected granted after slot 2 idle timeout, got %v", g17)
	}
}
