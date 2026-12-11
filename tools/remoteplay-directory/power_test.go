package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
)

func doAuthedJSON(t *testing.T, handler http.Handler, path, token string, body any) *httptest.ResponseRecorder {
	t.Helper()
	raw, err := json.Marshal(body)
	if err != nil {
		t.Fatalf("marshal body: %v", err)
	}
	req := httptest.NewRequest(http.MethodPost, path, bytes.NewReader(raw))
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	return rec
}

func TestDevicePowerEnqueueAndOneShotConsume(t *testing.T) {
	srv := NewDirectoryServer(filepath.Join(t.TempDir(), "state.json"))
	now := int64(1_700_000_000)
	srv.nowFunc = func() int64 { return now }
	srv.power = NewPowerStore(srv.nowFunc)
	h := srv.Handler()

	// Register user with a Windows target device
	reg := doAuthedJSON(t, h, "/api/rp/register", "", map[string]any{
		"account":   "alice",
		"password":  "secret123",
		"device_id": "10000001",
		"hostname":  "WinHost",
		"platform":  "Windows",
	})
	if reg.Code != http.StatusOK {
		t.Fatalf("register status=%d body=%s", reg.Code, reg.Body.String())
	}
	var regResp struct {
		Token string `json:"token"`
	}
	if err := json.Unmarshal(reg.Body.Bytes(), &regResp); err != nil {
		t.Fatalf("unmarshal register: %v", err)
	}

	// Send shutdown command from phone device 20000002
	rec := doAuthedJSON(t, h, "/api/rp/device/power", regResp.Token, map[string]any{
		"device_id":    "10000001",
		"action":       "shutdown",
		"my_device_id": "20000002",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("power enqueue status=%d body=%s", rec.Code, rec.Body.String())
	}

	// First poll consumes the command once
	poll1 := doAuthedJSON(t, h, "/api/rp/device/power/poll", regResp.Token, map[string]any{
		"device_id": "10000001",
	})
	if poll1.Code != http.StatusOK {
		t.Fatalf("poll1 status=%d body=%s", poll1.Code, poll1.Body.String())
	}
	var p1 struct {
		OK      bool          `json:"ok"`
		Command *PowerCommand `json:"command"`
	}
	if err := json.Unmarshal(poll1.Body.Bytes(), &p1); err != nil {
		t.Fatalf("unmarshal poll1: %v", err)
	}
	if p1.Command == nil || p1.Command.Action != "shutdown" {
		t.Fatalf("expected shutdown command, got %+v", p1.Command)
	}

	// Second poll must return nil (prevents reboot/shutdown loops)
	poll2 := doAuthedJSON(t, h, "/api/rp/device/power/poll", regResp.Token, map[string]any{
		"device_id": "10000001",
	})
	var p2 struct {
		OK      bool          `json:"ok"`
		Command *PowerCommand `json:"command"`
	}
	if err := json.Unmarshal(poll2.Body.Bytes(), &p2); err != nil {
		t.Fatalf("unmarshal poll2: %v", err)
	}
	if p2.Command != nil {
		t.Fatalf("expected nil command on second poll, got %+v", p2.Command)
	}
}

func TestDevicePowerRejectsCrossAccountOfflineAndMobile(t *testing.T) {
	srv := NewDirectoryServer(filepath.Join(t.TempDir(), "state.json"))
	now := int64(1_700_000_000)
	srv.nowFunc = func() int64 { return now }
	srv.power = NewPowerStore(srv.nowFunc)
	h := srv.Handler()

	// Alice has a Windows device + an Android device
	regA := doAuthedJSON(t, h, "/api/rp/register", "", map[string]any{
		"account":   "alice",
		"password":  "secret123",
		"device_id": "10000001",
		"hostname":  "WinHost",
		"platform":  "Windows",
	})
	var aResp struct{ Token string `json:"token"` }
	_ = json.Unmarshal(regA.Body.Bytes(), &aResp)

	_ = doAuthedJSON(t, h, "/api/rp/heartbeat", aResp.Token, map[string]any{
		"device_id": "10000002",
		"hostname":  "Pixel",
		"platform":  "Android",
	})

	// Bob registers separate account
	regB := doAuthedJSON(t, h, "/api/rp/register", "", map[string]any{
		"account":   "bob",
		"password":  "secret456",
		"device_id": "30000001",
		"hostname":  "BobPC",
		"platform":  "Windows",
	})
	var bResp struct{ Token string `json:"token"` }
	_ = json.Unmarshal(regB.Body.Bytes(), &bResp)

	// Cross-account must fail with 404
	if rec := doAuthedJSON(t, h, "/api/rp/device/power", bResp.Token, map[string]any{
		"device_id": "10000001",
		"action":    "restart",
	}); rec.Code != http.StatusNotFound {
		t.Fatalf("expected 404 for cross-account, got %d: %s", rec.Code, rec.Body.String())
	}

	// Mobile target must fail with 400
	if rec := doAuthedJSON(t, h, "/api/rp/device/power", aResp.Token, map[string]any{
		"device_id": "10000002",
		"action":    "restart",
	}); rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for mobile target, got %d: %s", rec.Code, rec.Body.String())
	}

	// Offline target must fail with 409
	now += onlineWindowSeconds + 10
	if rec := doAuthedJSON(t, h, "/api/rp/device/power", aResp.Token, map[string]any{
		"device_id": "10000001",
		"action":    "restart",
	}); rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 for offline target, got %d: %s", rec.Code, rec.Body.String())
	}
}

func TestDevicePowerCommandExpiresAfterTTL(t *testing.T) {
	srv := NewDirectoryServer(filepath.Join(t.TempDir(), "state.json"))
	now := int64(1_700_000_000)
	srv.nowFunc = func() int64 { return now }
	srv.power = NewPowerStore(srv.nowFunc)
	h := srv.Handler()

	reg := doAuthedJSON(t, h, "/api/rp/register", "", map[string]any{
		"account":   "alice",
		"password":  "secret123",
		"device_id": "10000001",
		"hostname":  "WinHost",
		"platform":  "Windows",
	})
	var regResp struct{ Token string `json:"token"` }
	_ = json.Unmarshal(reg.Body.Bytes(), &regResp)

	rec := doAuthedJSON(t, h, "/api/rp/device/power", regResp.Token, map[string]any{
		"device_id": "10000001",
		"action":    "restart",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("enqueue status=%d", rec.Code)
	}

	now += powerCommandTTLSeconds + 1
	poll := doAuthedJSON(t, h, "/api/rp/device/power/poll", regResp.Token, map[string]any{
		"device_id": "10000001",
	})
	var p struct {
		Command *PowerCommand `json:"command"`
	}
	_ = json.Unmarshal(poll.Body.Bytes(), &p)
	if p.Command != nil {
		t.Fatalf("expected expired command to be pruned, got %+v", p.Command)
	}
}
