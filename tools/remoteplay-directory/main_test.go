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

	// Unregistered account cannot silently register via /api/rp/login.
	resp, outMissing := post("/api/rp/login", "", map[string]any{
		"account":   "Alice",
		"password":  "secret123",
		"device_id": "111222333",
	})
	if resp.StatusCode != http.StatusUnauthorized || outMissing["code"] != "account_not_found" {
		t.Fatalf("expected 401 account_not_found for unregistered login, got %d: %v", resp.StatusCode, outMissing)
	}

	// Weak password rejected on register.
	resp, outWeak := post("/api/rp/register", "", map[string]any{
		"account":   "Alice",
		"password":  "123",
		"device_id": "111222333",
	})
	if resp.StatusCode != http.StatusBadRequest || outWeak["code"] != "weak_password" {
		t.Fatalf("expected 400 weak_password, got %d: %v", resp.StatusCode, outWeak)
	}

	// Device A registers via /api/rp/register.
	resp, outA := post("/api/rp/register", "", map[string]any{
		"account":   "Alice",
		"password":  "secret123",
		"device_id": "111222333",
		"hostname":  "Office-PC",
		"platform":  "Windows",
	})
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on register, got %d: %v", resp.StatusCode, outA)
	}
	tokenA, _ := outA["token"].(string)
	if tokenA == "" {
		t.Fatal("expected non-empty tokenA")
	}

	// Duplicate account name (case-insensitive) strictly rejected with 409 Conflict.
	resp, outDup := post("/api/rp/register", "", map[string]any{
		"account":   "alice",
		"password":  "anotherSecret999",
		"device_id": "999888777",
	})
	if resp.StatusCode != http.StatusConflict || outDup["code"] != "account_exists" {
		t.Fatalf("expected 409 account_exists for duplicate register, got %d: %v", resp.StatusCode, outDup)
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

	// Brute-force protection: 5 consecutive wrong passwords trigger 429 lockout.
	for i := 1; i <= maxLoginFailuresPerIP; i++ {
		resp, outFail := post("/api/rp/login", "", map[string]any{
			"account":   "alice",
			"password":  "badpass",
			"device_id": "777888999",
		})
		if i < maxLoginFailuresPerIP && resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("attempt %d: expected 401, got %d: %v", i, resp.StatusCode, outFail)
		}
		if i == maxLoginFailuresPerIP && (resp.StatusCode != http.StatusTooManyRequests || outFail["code"] != "rate_limited") {
			t.Fatalf("attempt %d: expected 429 rate_limited, got %d: %v", i, resp.StatusCode, outFail)
		}
	}
	// Even correct password is blocked during lockout window.
	resp, _ = post("/api/rp/login", "", map[string]any{
		"account":   "alice",
		"password":  "secret123",
		"device_id": "444555666",
	})
	if resp.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("expected 429 during lockout, got %d", resp.StatusCode)
	}
	// After lockout expires, valid login succeeds again.
	now += loginLockoutWindowSec + 1
	resp, _ = post("/api/rp/login", "", map[string]any{
		"account":   "alice",
		"password":  "secret123",
		"device_id": "444555666",
	})
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 after lockout expires, got %d", resp.StatusCode)
	}
}
