package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
)

func TestLoginHeartbeatAndCrossDeviceDiscovery(t *testing.T) {
	dataPath := filepath.Join(t.TempDir(), "state.json")
	srv := NewDirectoryServer(dataPath)
	now := int64(1000)
	srv.nowFunc = func() int64 { return now }
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	post := func(path, token string, body any) (*http.Response, map[string]any) {
		raw, _ := json.Marshal(body)
		req, _ := http.NewRequest(http.MethodPost, ts.URL+path, bytes.NewReader(raw))
		req.Header.Set("Content-Type", "application/json")
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("request %s failed: %v", path, err)
		}
		var out map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&out)
		resp.Body.Close()
		return resp, out
	}

	// Device A registers & logs in.
	resp, outA := post("/api/rp/login", "", map[string]any{
		"account":   "Alice",
		"password":  "secret123",
		"device_id": "111222333",
		"hostname":  "Office-PC",
		"platform":  "Windows",
	})
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d: %v", resp.StatusCode, outA)
	}
	tokenA, _ := outA["token"].(string)
	if tokenA == "" {
		t.Fatal("expected non-empty tokenA")
	}

	// Wrong password rejected.
	resp, _ = post("/api/rp/login", "", map[string]any{
		"account":   "alice",
		"password":  "wrong",
		"device_id": "444555666",
	})
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for wrong password, got %d", resp.StatusCode)
	}

	// Device B logs in with same account -> immediately discovers Device A.
	resp, outB := post("/api/rp/login", "", map[string]any{
		"account":   "alice",
		"password":  "secret123",
		"device_id": "444555666",
		"hostname":  "Phone-Android",
		"platform":  "Android",
	})
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for device B, got %d", resp.StatusCode)
	}
	devicesB, _ := outB["devices"].([]any)
	if len(devicesB) != 1 {
		t.Fatalf("expected 1 peer for device B, got %v", devicesB)
	}

	// Device A heartbeats -> discovers Device B online.
	now = 1010
	resp, hbA := post("/api/rp/heartbeat", tokenA, map[string]any{
		"device_id": "111222333",
		"hostname":  "Office-PC",
		"platform":  "Windows",
	})
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for heartbeat A, got %d", resp.StatusCode)
	}
	devicesA, _ := hbA["devices"].([]any)
	if len(devicesA) != 1 {
		t.Fatalf("expected 1 peer for device A, got %v", devicesA)
	}
	dev0 := devicesA[0].(map[string]any)
	if dev0["id"] != "444555666" || dev0["online"] != true {
		t.Fatalf("unexpected device A view: %v", dev0)
	}
}
