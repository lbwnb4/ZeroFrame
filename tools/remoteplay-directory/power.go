package main

import (
	"encoding/json"
	"net/http"
	"strings"
	"sync"
)

const powerCommandTTLSeconds = 60

type PowerCommand struct {
	ID        string `json:"id"`
	DeviceID  string `json:"device_id"`
	Action    string `json:"action"`
	IssuedBy  string `json:"issued_by"`
	CreatedAt int64  `json:"created_at"`
	ExpiresAt int64  `json:"expires_at"`
}

// PowerStore holds one-shot remote power commands in memory only so server
// restarts can never replay stale reboot/shutdown requests.
type PowerStore struct {
	mu       sync.Mutex
	nowFunc  func() int64
	commands map[string]*PowerCommand
}

func NewPowerStore(nowFunc func() int64) *PowerStore {
	return &PowerStore{
		nowFunc:  nowFunc,
		commands: map[string]*PowerCommand{},
	}
}

func normalizePowerAction(raw string) (string, bool) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "restart", "reboot":
		return "restart", true
	case "shutdown", "poweroff":
		return "shutdown", true
	default:
		return "", false
	}
}

func isMobilePlatform(platform string) bool {
	p := strings.ToLower(strings.TrimSpace(platform))
	return strings.Contains(p, "android") || strings.Contains(p, "ios")
}

func (p *PowerStore) Enqueue(deviceID, action, issuedBy string) *PowerCommand {
	p.mu.Lock()
	defer p.mu.Unlock()
	now := p.nowFunc()
	p.pruneExpiredLocked(now)
	cmd := &PowerCommand{
		ID:        randomHex(12),
		DeviceID:  deviceID,
		Action:    action,
		IssuedBy:  issuedBy,
		CreatedAt: now,
		ExpiresAt: now + powerCommandTTLSeconds,
	}
	p.commands[deviceID] = cmd
	return cmd
}

func (p *PowerStore) Consume(deviceID string) *PowerCommand {
	p.mu.Lock()
	defer p.mu.Unlock()
	now := p.nowFunc()
	p.pruneExpiredLocked(now)
	cmd, ok := p.commands[deviceID]
	if !ok {
		return nil
	}
	delete(p.commands, deviceID)
	return cmd
}

func (p *PowerStore) pruneExpiredLocked(now int64) {
	for id, cmd := range p.commands {
		if now > cmd.ExpiresAt {
			delete(p.commands, id)
		}
	}
}

type powerCommandReq struct {
	DeviceID   string `json:"device_id"`
	Action     string `json:"action"`
	MyDeviceID string `json:"my_device_id"`
}

type powerPollReq struct {
	DeviceID string `json:"device_id"`
}

func (s *DirectoryServer) handleDevicePower(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req powerCommandReq
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	action, validAction := normalizePowerAction(req.Action)
	if !validAction {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "不支持的电源操作类型"})
		return
	}
	targetID := strings.TrimSpace(req.DeviceID)
	callerID := strings.TrimSpace(req.MyDeviceID)
	if targetID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "目标设备 ID 不能为空"})
		return
	}
	if callerID != "" && callerID == targetID {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "不能对当前本机下发远程电源控制"})
		return
	}

	s.mu.RLock()
	accKey, acc, _, ok := s.bearerAccountLocked(r)
	if !ok {
		s.mu.RUnlock()
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "登录状态已失效，请重新登录"})
		return
	}
	dev, exists := acc.Devices[targetID]
	if !exists || dev == nil {
		s.mu.RUnlock()
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "目标设备不在当前账号设备列表中"})
		return
	}
	now := s.nowFunc()
	if isMobilePlatform(dev.Platform) {
		s.mu.RUnlock()
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "移动端设备暂不支持远程重启或关机"})
		return
	}
	if now-dev.LastSeen > onlineWindowSeconds {
		s.mu.RUnlock()
		writeJSON(w, http.StatusConflict, map[string]any{"error": "目标设备当前离线，无法执行远程电源操作"})
		return
	}
	accHash := acc.PasswordHash
	accDisplay := acc.DisplayName
	s.mu.RUnlock()

	cmd := s.power.Enqueue(targetID, action, callerID)

	if s.pg != nil {
		go func() {
			uid, err := s.pg.EnsureUser(accKey, accHash, accDisplay)
			if err != nil {
				return
			}
			eventType := "POWER_RESTART"
			detail := "远程下发设备重启指令"
			if action == "shutdown" {
				eventType = "POWER_SHUTDOWN"
				detail = "远程下发设备关机指令"
			}
			if callerID != "" {
				detail = detail + " (来源设备: " + callerID + ")"
			}
			_ = s.pg.InsertLog(uid, targetID, eventType, detail)
		}()
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":         true,
		"command_id": cmd.ID,
		"action":     cmd.Action,
		"expires_at": cmd.ExpiresAt,
	})
}

func (s *DirectoryServer) handleDevicePowerPoll(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req powerPollReq
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	deviceID := strings.TrimSpace(req.DeviceID)
	if deviceID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "设备 ID 不能为空"})
		return
	}

	s.mu.Lock()
	_, acc, _, ok := s.bearerAccountLocked(r)
	if !ok {
		s.mu.Unlock()
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "登录状态已失效，请重新登录"})
		return
	}
	dev, exists := acc.Devices[deviceID]
	if !exists || dev == nil {
		s.mu.Unlock()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "command": nil})
		return
	}
	cmd := s.power.Consume(deviceID)
	if cmd != nil {
		dev.LastSeen = 0
		s.lastOnline[deviceID] = false
		s.saveLocked()
	}
	s.mu.Unlock()

	if cmd != nil && s.pg != nil {
		go func() {
			_ = s.pg.SetDeviceOffline(deviceID)
		}()
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"command": cmd,
	})
}
