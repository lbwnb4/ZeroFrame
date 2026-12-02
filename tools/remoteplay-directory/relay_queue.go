package main

import (
	"crypto/subtle"
	"encoding/json"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	defaultMaxConcurrent       = 15
	defaultMaxMbpsPerSession   = 10
	defaultIdleTimeoutSec      = 1800 // 30 minutes
	defaultHeartbeatTimeoutSec = 90   // 90s lost heartbeat auto-reclaim
	defaultQueuePollTimeoutSec = 25   // 25s stale queue entry auto-evict
)

type RelayQueueConfig struct {
	MaxConcurrent       int      `json:"max_concurrent"`
	MaxMbpsPerSession   int      `json:"max_mbps_per_session"`
	IdleTimeoutSec      int64    `json:"idle_timeout_sec"`
	HeartbeatTimeoutSec int64    `json:"heartbeat_timeout_sec"`
	QueuePollTimeoutSec int64    `json:"queue_poll_timeout_sec"`
	VIPAccounts         []string `json:"vip_accounts"`
}

type RelayLease struct {
	LeaseID         string `json:"lease_id"`
	Account         string `json:"account"`
	ControllerID    string `json:"controller_id"`
	ControlledID    string `json:"controlled_id"`
	Hostname        string `json:"hostname"`
	Platform        string `json:"platform"`
	GrantedAt       int64  `json:"granted_at"`
	LastHeartbeatAt int64  `json:"last_heartbeat_at"`
	LastActiveAt    int64  `json:"last_active_at"`
	IdleSec         int64  `json:"idle_sec"`
	MaxMbps         int    `json:"max_mbps"`
	IsVIP           bool   `json:"is_vip"`
}

type QueueEntry struct {
	TicketID     string `json:"ticket_id"`
	Account      string `json:"account"`
	ControllerID string `json:"controller_id"`
	ControlledID string `json:"controlled_id"`
	Hostname     string `json:"hostname"`
	Platform     string `json:"platform"`
	EnqueuedAt   int64  `json:"enqueued_at"`
	LastPollAt   int64  `json:"last_poll_at"`
}

type RelayQueueManager struct {
	mu          sync.Mutex
	configFile  string
	adminSecret string
	nowFunc     func() int64

	cfg        RelayQueueConfig
	active     map[string]*RelayLease // lease_id -> lease
	queue      []*QueueEntry          // FIFO order
	revokedWhy map[string]string      // lease_id -> reason ("kicked" / "idle_timeout")
}

func NewRelayQueueManager(configFile, adminSecret string, nowFunc func() int64) *RelayQueueManager {
	if nowFunc == nil {
		nowFunc = func() int64 { return time.Now().Unix() }
	}
	rq := &RelayQueueManager{
		configFile:  configFile,
		adminSecret: strings.TrimSpace(adminSecret),
		nowFunc:     nowFunc,
		cfg: RelayQueueConfig{
			MaxConcurrent:       defaultMaxConcurrent,
			MaxMbpsPerSession:   defaultMaxMbpsPerSession,
			IdleTimeoutSec:      defaultIdleTimeoutSec,
			HeartbeatTimeoutSec: defaultHeartbeatTimeoutSec,
			QueuePollTimeoutSec: defaultQueuePollTimeoutSec,
			VIPAccounts:         []string{},
		},
		active:     map[string]*RelayLease{},
		queue:      []*QueueEntry{},
		revokedWhy: map[string]string{},
	}
	rq.loadConfig()
	return rq
}

func (rq *RelayQueueManager) loadConfig() {
	if rq.configFile == "" {
		return
	}
	raw, err := os.ReadFile(rq.configFile)
	if err != nil {
		return
	}
	var c RelayQueueConfig
	if json.Unmarshal(raw, &c) != nil {
		return
	}
	if c.MaxConcurrent > 0 {
		rq.cfg.MaxConcurrent = c.MaxConcurrent
	}
	if c.MaxMbpsPerSession > 0 {
		rq.cfg.MaxMbpsPerSession = c.MaxMbpsPerSession
	}
	if c.IdleTimeoutSec >= 60 {
		rq.cfg.IdleTimeoutSec = c.IdleTimeoutSec
	}
	if c.HeartbeatTimeoutSec >= 20 {
		rq.cfg.HeartbeatTimeoutSec = c.HeartbeatTimeoutSec
	}
	if c.QueuePollTimeoutSec >= 10 {
		rq.cfg.QueuePollTimeoutSec = c.QueuePollTimeoutSec
	}
	if c.VIPAccounts != nil {
		rq.cfg.VIPAccounts = normalizeVIPList(c.VIPAccounts)
	}
}

func (rq *RelayQueueManager) saveConfigLocked() {
	if rq.configFile == "" {
		return
	}
	_ = os.MkdirAll(filepath.Dir(rq.configFile), 0o755)
	raw, err := json.MarshalIndent(rq.cfg, "", "  ")
	if err != nil {
		return
	}
	tmp := rq.configFile + ".tmp"
	if os.WriteFile(tmp, raw, 0o600) == nil {
		_ = os.Rename(tmp, rq.configFile)
	}
}

func normalizeVIPList(in []string) []string {
	seen := map[string]bool{}
	out := make([]string, 0, len(in))
	for _, s := range in {
		k := normalizeAccount(s)
		if k != "" && !seen[k] {
			seen[k] = true
			out = append(out, k)
		}
	}
	sort.Strings(out)
	return out
}

func (rq *RelayQueueManager) isVIPLocked(account string) bool {
	acc := normalizeAccount(account)
	if acc == "" {
		return false
	}
	for _, v := range rq.cfg.VIPAccounts {
		if v == acc {
			return true
		}
	}
	return false
}

func (rq *RelayQueueManager) activeNonVIPCountLocked() int {
	n := 0
	for _, l := range rq.active {
		if !l.IsVIP {
			n++
		}
	}
	return n
}

// sweepLocked reclaims expired/idle leases and stale queue entries.
func (rq *RelayQueueManager) sweepLocked(now int64) {
	for id, l := range rq.active {
		hbAge := now - l.LastHeartbeatAt
		idleAge := now - l.LastActiveAt
		if l.IdleSec > idleAge {
			idleAge = l.IdleSec
		}
		if hbAge > rq.cfg.HeartbeatTimeoutSec {
			log.Printf("relay queue: reclaimed stale lease %s (%s->%s, hb_age=%ds)", id, l.ControllerID, l.ControlledID, hbAge)
			delete(rq.active, id)
			rq.revokedWhy[id] = "heartbeat_timeout"
		} else if !l.IsVIP && idleAge >= rq.cfg.IdleTimeoutSec {
			log.Printf("relay queue: reclaimed idle lease %s (%s->%s, idle=%ds)", id, l.ControllerID, l.ControlledID, idleAge)
			delete(rq.active, id)
			rq.revokedWhy[id] = "idle_timeout"
		}
	}

	// Keep only active polling queue entries
	kept := rq.queue[:0]
	for _, q := range rq.queue {
		if now-q.LastPollAt <= rq.cfg.QueuePollTimeoutSec {
			kept = append(kept, q)
		}
	}
	rq.queue = kept

	// Keep revoked map bounded
	if len(rq.revokedWhy) > 256 {
		rq.revokedWhy = map[string]string{}
	}
}

func (rq *RelayQueueManager) findExistingLeaseLocked(controllerID, controlledID string) *RelayLease {
	if controllerID == "" || controlledID == "" {
		return nil
	}
	for _, l := range rq.active {
		if l.ControllerID == controllerID && l.ControlledID == controlledID {
			return l
		}
	}
	return nil
}

func (rq *RelayQueueManager) findQueueIndexLocked(ticketID, controllerID, controlledID string) int {
	for i, q := range rq.queue {
		if (ticketID != "" && q.TicketID == ticketID) ||
			(controllerID != "" && controlledID != "" && q.ControllerID == controllerID && q.ControlledID == controlledID) {
			return i
		}
	}
	return -1
}

func (rq *RelayQueueManager) estimateWaitSecLocked(position int) int64 {
	if position <= 0 {
		return 0
	}
	// Estimate based on earliest idle/oldest active lease remaining time
	if len(rq.active) == 0 {
		return 10
	}
	now := rq.nowFunc()
	var minRem int64 = rq.cfg.IdleTimeoutSec
	for _, l := range rq.active {
		if l.IsVIP {
			continue
		}
		idle := now - l.LastActiveAt
		if l.IdleSec > idle {
			idle = l.IdleSec
		}
		rem := rq.cfg.IdleTimeoutSec - idle
		if rem < 30 {
			rem = 30
		}
		if rem < minRem {
			minRem = rem
		}
	}
	est := minRem * int64(position) / int64(maxInt(1, rq.cfg.MaxConcurrent/3))
	if est < 15 {
		est = 15
	}
	if est > rq.cfg.IdleTimeoutSec {
		est = rq.cfg.IdleTimeoutSec
	}
	return est
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}

type relayAcquireReq struct {
	TicketID     string `json:"ticket_id"`
	ControllerID string `json:"controller_id"`
	ControlledID string `json:"controlled_id"`
	Hostname     string `json:"hostname"`
	Platform     string `json:"platform"`
}

func (s *DirectoryServer) handleRelayAcquire(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req relayAcquireReq
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	ctrlID := strings.TrimSpace(req.ControllerID)
	peerID := strings.TrimSpace(req.ControlledID)
	if ctrlID == "" || peerID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "缺少设备标识"})
		return
	}

	// Optional bearer token to identify account for VIP whitelist
	var account string
	s.mu.RLock()
	if accKey, _, _, ok := s.bearerAccountLocked(r); ok {
		account = accKey
	}
	s.mu.RUnlock()

	rq := s.relayQueue
	rq.mu.Lock()
	defer rq.mu.Unlock()

	now := rq.nowFunc()
	rq.sweepLocked(now)

	// 1. Reuse existing active lease for same pair
	if existing := rq.findExistingLeaseLocked(ctrlID, peerID); existing != nil {
		existing.LastHeartbeatAt = now
		existing.LastActiveAt = now
		existing.IdleSec = 0
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":               true,
			"status":           "granted",
			"lease_id":         existing.LeaseID,
			"max_mbps":         existing.MaxMbps,
			"max_bitrate_kbps": existing.MaxMbps * 1000,
			"idle_timeout_sec": rq.cfg.IdleTimeoutSec,
			"is_vip":           existing.IsVIP,
			"active_count":     len(rq.active),
			"max_concurrent":   rq.cfg.MaxConcurrent,
			"queue_length":     len(rq.queue),
		})
		return
	}

	isVIP := rq.isVIPLocked(account)
	qIdx := rq.findQueueIndexLocked(strings.TrimSpace(req.TicketID), ctrlID, peerID)
	usedSlots := rq.activeNonVIPCountLocked()
	freeSlots := rq.cfg.MaxConcurrent - usedSlots

	canGrant := isVIP || (freeSlots > 0 && (len(rq.queue) == 0 || (qIdx >= 0 && qIdx < freeSlots)))
	if canGrant {
		if qIdx >= 0 {
			rq.queue = append(rq.queue[:qIdx], rq.queue[qIdx+1:]...)
		}
		leaseID := "rl_" + randomHex(12)
		lease := &RelayLease{
			LeaseID:         leaseID,
			Account:         account,
			ControllerID:    ctrlID,
			ControlledID:    peerID,
			Hostname:        strings.TrimSpace(req.Hostname),
			Platform:        strings.TrimSpace(req.Platform),
			GrantedAt:       now,
			LastHeartbeatAt: now,
			LastActiveAt:    now,
			IdleSec:         0,
			MaxMbps:         rq.cfg.MaxMbpsPerSession,
			IsVIP:           isVIP,
		}
		rq.active[leaseID] = lease
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":               true,
			"status":           "granted",
			"lease_id":         leaseID,
			"max_mbps":         lease.MaxMbps,
			"max_bitrate_kbps": lease.MaxMbps * 1000,
			"idle_timeout_sec": rq.cfg.IdleTimeoutSec,
			"is_vip":           isVIP,
			"active_count":     len(rq.active),
			"max_concurrent":   rq.cfg.MaxConcurrent,
			"queue_length":     len(rq.queue),
		})
		return
	}

	// Enqueue or refresh existing queue ticket
	var entry *QueueEntry
	if qIdx >= 0 {
		entry = rq.queue[qIdx]
		entry.LastPollAt = now
		if account != "" {
			entry.Account = account
		}
	} else {
		entry = &QueueEntry{
			TicketID:     "qt_" + randomHex(10),
			Account:      account,
			ControllerID: ctrlID,
			ControlledID: peerID,
			Hostname:     strings.TrimSpace(req.Hostname),
			Platform:     strings.TrimSpace(req.Platform),
			EnqueuedAt:   now,
			LastPollAt:   now,
		}
		rq.queue = append(rq.queue, entry)
		qIdx = len(rq.queue) - 1
	}

	pos := qIdx + 1
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":               true,
		"status":           "queued",
		"ticket_id":        entry.TicketID,
		"position":         pos,
		"ahead":            pos - 1,
		"queue_length":     len(rq.queue),
		"active_count":     len(rq.active),
		"max_concurrent":   rq.cfg.MaxConcurrent,
		"max_mbps":         rq.cfg.MaxMbpsPerSession,
		"idle_timeout_sec": rq.cfg.IdleTimeoutSec,
		"est_wait_sec":     rq.estimateWaitSecLocked(pos),
	})
}

func (s *DirectoryServer) handleRelayHeartbeat(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req struct {
		LeaseID string `json:"lease_id"`
		IdleSec int64  `json:"idle_sec"`
		Active  bool   `json:"active"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	leaseID := strings.TrimSpace(req.LeaseID)
	if leaseID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "缺少 lease_id"})
		return
	}

	rq := s.relayQueue
	rq.mu.Lock()
	defer rq.mu.Unlock()

	now := rq.nowFunc()
	rq.sweepLocked(now)

	lease, ok := rq.active[leaseID]
	if !ok {
		reason := rq.revokedWhy[leaseID]
		if reason == "" {
			reason = "expired"
		}
		msg := "中继席位已过期，请重新连接"
		if reason == "idle_timeout" {
			msg = "已连续 30 分钟无操作，系统已自动断开并释放中继名额给下一位用户"
		} else if reason == "kicked" {
			msg = "管理员已释放当前中继席位"
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":      true,
			"revoked": true,
			"reason":  reason,
			"message": msg,
		})
		return
	}

	lease.LastHeartbeatAt = now
	if req.Active || req.IdleSec < lease.IdleSec {
		lease.LastActiveAt = now
		lease.IdleSec = req.IdleSec
	} else {
		if req.IdleSec > lease.IdleSec {
			lease.IdleSec = req.IdleSec
		}
		if elapsed := now - lease.LastActiveAt; elapsed > lease.IdleSec {
			lease.IdleSec = elapsed
		}
	}

	if !lease.IsVIP && lease.IdleSec >= rq.cfg.IdleTimeoutSec {
		delete(rq.active, leaseID)
		rq.revokedWhy[leaseID] = "idle_timeout"
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":      true,
			"revoked": true,
			"reason":  "idle_timeout",
			"message": "已连续 30 分钟无操作，系统已自动断开并释放中继名额给下一位用户",
		})
		return
	}

	rem := rq.cfg.IdleTimeoutSec - lease.IdleSec
	if rem < 0 {
		rem = 0
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":                 true,
		"revoked":            false,
		"max_mbps":           lease.MaxMbps,
		"idle_timeout_sec":   rq.cfg.IdleTimeoutSec,
		"remaining_idle_sec": rem,
		"active_count":       len(rq.active),
		"queue_length":       len(rq.queue),
	})
}

func (s *DirectoryServer) handleRelayRelease(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req struct {
		LeaseID  string `json:"lease_id"`
		TicketID string `json:"ticket_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	rq := s.relayQueue
	rq.mu.Lock()
	defer rq.mu.Unlock()

	now := rq.nowFunc()
	rq.sweepLocked(now)

	if id := strings.TrimSpace(req.LeaseID); id != "" {
		delete(rq.active, id)
	}
	if tid := strings.TrimSpace(req.TicketID); tid != "" {
		for i, q := range rq.queue {
			if q.TicketID == tid {
				rq.queue = append(rq.queue[:i], rq.queue[i+1:]...)
				break
			}
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"active_count": len(rq.active),
		"queue_length": len(rq.queue),
	})
}

func (s *DirectoryServer) handleRelayStatus(w http.ResponseWriter, r *http.Request) {
	rq := s.relayQueue
	rq.mu.Lock()
	now := rq.nowFunc()
	rq.sweepLocked(now)
	resp := map[string]any{
		"ok":               true,
		"active_count":     len(rq.active),
		"max_concurrent":   rq.cfg.MaxConcurrent,
		"queue_length":     len(rq.queue),
		"max_mbps":         rq.cfg.MaxMbpsPerSession,
		"idle_timeout_sec": rq.cfg.IdleTimeoutSec,
	}
	rq.mu.Unlock()
	writeJSON(w, http.StatusOK, resp)
}

func (s *DirectoryServer) checkRelayAdminAuth(r *http.Request) bool {
	secret := s.relayQueue.adminSecret
	if secret == "" {
		return false
	}
	provided := strings.TrimSpace(r.Header.Get("X-Admin-Secret"))
	return subtle.ConstantTimeCompare([]byte(provided), []byte(secret)) == 1
}

func (s *DirectoryServer) handleRelayAdminState(w http.ResponseWriter, r *http.Request) {
	if !s.checkRelayAdminAuth(r) {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "Unauthorized"})
		return
	}
	rq := s.relayQueue
	rq.mu.Lock()
	defer rq.mu.Unlock()
	now := rq.nowFunc()
	rq.sweepLocked(now)

	leases := make([]RelayLease, 0, len(rq.active))
	for _, l := range rq.active {
		cp := *l
		if elapsed := now - cp.LastActiveAt; elapsed > cp.IdleSec {
			cp.IdleSec = elapsed
		}
		leases = append(leases, cp)
	}
	sort.Slice(leases, func(i, j int) bool { return leases[i].GrantedAt < leases[j].GrantedAt })

	queued := make([]QueueEntry, 0, len(rq.queue))
	for _, q := range rq.queue {
		queued = append(queued, *q)
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":             true,
		"config":         rq.cfg,
		"active_count":   len(leases),
		"max_concurrent": rq.cfg.MaxConcurrent,
		"queue_length":   len(queued),
		"active_leases":  leases,
		"queue":          queued,
		"now":            now,
	})
}

func (s *DirectoryServer) handleRelayAdminConfig(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	if !s.checkRelayAdminAuth(r) {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "Unauthorized"})
		return
	}
	var req struct {
		MaxConcurrent     *int     `json:"max_concurrent"`
		MaxMbpsPerSession *int     `json:"max_mbps_per_session"`
		IdleTimeoutMin    *int     `json:"idle_timeout_min"`
		VIPAccounts       []string `json:"vip_accounts"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}

	rq := s.relayQueue
	rq.mu.Lock()
	defer rq.mu.Unlock()
	if req.MaxConcurrent != nil {
		if *req.MaxConcurrent < 1 || *req.MaxConcurrent > 500 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "并发名额需在 1~500 之间"})
			return
		}
		rq.cfg.MaxConcurrent = *req.MaxConcurrent
	}
	if req.MaxMbpsPerSession != nil {
		if *req.MaxMbpsPerSession < 1 || *req.MaxMbpsPerSession > 200 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "单路限速需在 1~200 Mbps 之间"})
			return
		}
		rq.cfg.MaxMbpsPerSession = *req.MaxMbpsPerSession
	}
	if req.IdleTimeoutMin != nil {
		if *req.IdleTimeoutMin < 1 || *req.IdleTimeoutMin > 240 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "闲置超时需在 1~240 分钟之间"})
			return
		}
		rq.cfg.IdleTimeoutSec = int64(*req.IdleTimeoutMin) * 60
	}
	if req.VIPAccounts != nil {
		rq.cfg.VIPAccounts = normalizeVIPList(req.VIPAccounts)
	}
	rq.saveConfigLocked()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "config": rq.cfg})
}

func (s *DirectoryServer) handleRelayAdminKick(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	if !s.checkRelayAdminAuth(r) {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "Unauthorized"})
		return
	}
	var req struct {
		LeaseID string `json:"lease_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	id := strings.TrimSpace(req.LeaseID)
	rq := s.relayQueue
	rq.mu.Lock()
	defer rq.mu.Unlock()
	if _, ok := rq.active[id]; ok {
		delete(rq.active, id)
		rq.revokedWhy[id] = "kicked"
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "active_count": len(rq.active)})
}
