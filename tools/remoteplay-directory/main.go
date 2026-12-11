package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	onlineWindowSeconds      = 45
	minAccountLen            = 3
	maxAccountLen            = 32
	minPasswordLen           = 6
	maxLoginFailuresPerIP    = 5
	maxLoginFailuresGlobal   = 10
	loginLockoutWindowSec    = 600
)

type failBucket struct {
	Count       int
	WindowStart int64
	LockedUntil int64
}

type DeviceRecord struct {
	ID       string `json:"id"`
	Hostname string `json:"hostname"`
	Platform string `json:"platform"`
	LastSeen int64  `json:"last_seen"`
}

type AccountRecord struct {
	DisplayName  string                   `json:"display_name"`
	PasswordSalt string                   `json:"password_salt"`
	PasswordHash string                   `json:"password_hash"`
	Devices      map[string]*DeviceRecord `json:"devices"`
}

type PersistedState struct {
	Accounts map[string]*AccountRecord `json:"accounts"`
	Tokens   map[string]string         `json:"tokens"`
}

type DirectoryServer struct {
	mu           sync.RWMutex
	dataFile     string
	state        PersistedState
	nowFunc      func() int64
	pg           *PGStore
	lastOnline   map[string]bool
	ipFailures   map[string]*failBucket
	acctFailures map[string]*failBucket
	relayQueue   *RelayQueueManager
	watchdog     *WatchdogStore
	power        *PowerStore
}

func NewDirectoryServer(dataFile string) *DirectoryServer {
	nowFn := func() int64 { return time.Now().Unix() }
	qCfgFile := ""
	if dataFile != "" {
		qCfgFile = filepath.Join(filepath.Dir(dataFile), "relay_queue.json")
	}
	s := &DirectoryServer{
		dataFile: dataFile,
		state: PersistedState{
			Accounts: map[string]*AccountRecord{},
			Tokens:   map[string]string{},
		},
		nowFunc:      nowFn,
		lastOnline:   map[string]bool{},
		ipFailures:   map[string]*failBucket{},
		acctFailures: map[string]*failBucket{},
		relayQueue:   NewRelayQueueManager(qCfgFile, os.Getenv("ZEROFRAME_ADMIN_SECRET"), nowFn),
		watchdog:     NewWatchdogStore(nowFn),
		power:        NewPowerStore(nowFn),
	}
	s.load()
	return s
}

func (s *DirectoryServer) AttachPG(pg *PGStore) {
	s.pg = pg
	if pg != nil {
		s.syncAllToPG()
		s.startOnlineReconciler()
	}
}

func (s *DirectoryServer) load() {
	if s.dataFile == "" {
		return
	}
	raw, err := os.ReadFile(s.dataFile)
	if err != nil {
		return
	}
	var loaded PersistedState
	if err := json.Unmarshal(raw, &loaded); err != nil {
		log.Printf("warn: failed to parse %s: %v", s.dataFile, err)
		return
	}
	if loaded.Accounts == nil {
		loaded.Accounts = map[string]*AccountRecord{}
	}
	if loaded.Tokens == nil {
		loaded.Tokens = map[string]string{}
	}
	for _, acc := range loaded.Accounts {
		if acc.Devices == nil {
			acc.Devices = map[string]*DeviceRecord{}
		}
	}
	s.state = loaded
}

func (s *DirectoryServer) saveLocked() {
	if s.dataFile == "" {
		return
	}
	raw, err := json.MarshalIndent(s.state, "", "  ")
	if err != nil {
		log.Printf("warn: marshal state failed: %v", err)
		return
	}
	dir := filepath.Dir(s.dataFile)
	_ = os.MkdirAll(dir, 0o755)
	tmp := s.dataFile + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		log.Printf("warn: write temp state failed: %v", err)
		return
	}
	_ = os.Rename(tmp, s.dataFile)
}

func randomHex(nBytes int) string {
	buf := make([]byte, nBytes)
	_, _ = rand.Read(buf)
	return hex.EncodeToString(buf)
}

func hashPassword(salt, password string) string {
	sum := sha256.Sum256([]byte("rp-dir-v1:" + salt + ":" + password))
	return hex.EncodeToString(sum[:])
}

func normalizeAccount(raw string) string {
	return strings.ToLower(strings.TrimSpace(raw))
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type")
	w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func (s *DirectoryServer) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "db": s.pg != nil})
	})
	mux.HandleFunc("/api/rp/register", s.handleRegister)
	mux.HandleFunc("/api/rp/check-account", s.handleCheckAccount)
	mux.HandleFunc("/api/rp/login", s.handleLogin)
	mux.HandleFunc("/api/rp/heartbeat", s.handleHeartbeat)
	mux.HandleFunc("/api/rp/logout", s.handleLogout)
	mux.HandleFunc("/api/rp/device/delete", s.handleDeleteDevice)
	mux.HandleFunc("/api/rp/device/power", s.handleDevicePower)
	mux.HandleFunc("/api/rp/device/power/poll", s.handleDevicePowerPoll)
	mux.HandleFunc("/api/rp/config", s.handleConfig)
	mux.HandleFunc("/api/rp/session", s.handleSession)
	mux.HandleFunc("/api/rp/stats", s.handleStats)
	mux.HandleFunc("/api/rp/relay/acquire", s.handleRelayAcquire)
	mux.HandleFunc("/api/rp/relay/heartbeat", s.handleRelayHeartbeat)
	mux.HandleFunc("/api/rp/relay/release", s.handleRelayRelease)
	mux.HandleFunc("/api/rp/relay/status", s.handleRelayStatus)
	mux.HandleFunc("/api/rp/relay/admin/state", s.handleRelayAdminState)
	mux.HandleFunc("/api/rp/relay/admin/config", s.handleRelayAdminConfig)
	mux.HandleFunc("/api/rp/relay/admin/kick", s.handleRelayAdminKick)
	mux.HandleFunc("/api/rp/watchdog/task", s.handleWatchdogTask)
	mux.HandleFunc("/api/rp/watchdog/tasks", s.handleWatchdogTasks)
	mux.HandleFunc("/api/rp/watchdog/alert", s.handleWatchdogAlert)
	mux.HandleFunc("/api/rp/watchdog/alerts", s.handleWatchdogAlerts)
	mux.HandleFunc("/api/rp/watchdog/windows", s.handleWatchdogWindows)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodOptions {
			writeJSON(w, http.StatusNoContent, nil)
			return
		}
		mux.ServeHTTP(w, r)
	})
}

type loginReq struct {
	Account  string `json:"account"`
	Password string `json:"password"`
	DeviceID string `json:"device_id"`
	Hostname string `json:"hostname"`
	Platform string `json:"platform"`
}

func validateAccountName(raw string) (string, string, string) {
	trimmed := strings.TrimSpace(raw)
	n := utf8.RuneCountInString(trimmed)
	if n < minAccountLen || n > maxAccountLen {
		return "", "", fmt.Sprintf("账号名长度需在 %d~%d 个字符之间", minAccountLen, maxAccountLen)
	}
	for _, r := range trimmed {
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			return "", "", "账号名不能包含空格或控制字符"
		}
	}
	return normalizeAccount(trimmed), trimmed, ""
}

func validateNewPassword(accKey, raw string) (string, string) {
	pw := strings.TrimSpace(raw)
	if utf8.RuneCountInString(pw) < minPasswordLen {
		return "", fmt.Sprintf("密码长度至少为 %d 位", minPasswordLen)
	}
	if strings.EqualFold(pw, accKey) {
		return "", "密码不能与账号名相同，请设置更安全的密码"
	}
	return pw, ""
}

func clientIP(r *http.Request) string {
	if xff := strings.TrimSpace(r.Header.Get("X-Forwarded-For")); xff != "" {
		if parts := strings.Split(xff, ","); len(parts) > 0 {
			if ip := strings.TrimSpace(parts[0]); ip != "" {
				return ip
			}
		}
	}
	if xri := strings.TrimSpace(r.Header.Get("X-Real-IP")); xri != "" {
		return xri
	}
	host, _, err := net.SplitHostPort(strings.TrimSpace(r.RemoteAddr))
	if err == nil && host != "" {
		return host
	}
	return strings.TrimSpace(r.RemoteAddr)
}

func checkLocked(b *failBucket, now int64) int64 {
	if b == nil {
		return 0
	}
	if b.LockedUntil > now {
		return b.LockedUntil - now
	}
	return 0
}

func recordFailure(m map[string]*failBucket, key string, maxAttempts int, now int64) (remaining int, lockedSec int64) {
	b, ok := m[key]
	if !ok || now-b.WindowStart > loginLockoutWindowSec || (b.LockedUntil > 0 && now >= b.LockedUntil) {
		b = &failBucket{WindowStart: now}
		m[key] = b
	}
	b.Count++
	if b.Count >= maxAttempts {
		b.LockedUntil = now + loginLockoutWindowSec
		return 0, loginLockoutWindowSec
	}
	return maxAttempts - b.Count, 0
}

func (s *DirectoryServer) accountExistsLocked(accKey string) bool {
	if _, exists := s.state.Accounts[accKey]; exists {
		return true
	}
	if s.pg != nil {
		if exists, err := s.pg.UserExists(accKey); err == nil && exists {
			return true
		}
	}
	return false
}

func (s *DirectoryServer) handleCheckAccount(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	accKey, _, errMsg := validateAccountName(r.URL.Query().Get("account"))
	if errMsg != "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "available": false, "error": errMsg})
		return
	}
	s.mu.RLock()
	exists := s.accountExistsLocked(accKey)
	s.mu.RUnlock()
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"account":   accKey,
		"available": !exists,
	})
}

func (s *DirectoryServer) handleRegister(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req loginReq
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	accKey, displayName, errMsg := validateAccountName(req.Account)
	if errMsg != "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": errMsg, "code": "invalid_account"})
		return
	}
	password, pwErr := validateNewPassword(accKey, req.Password)
	if pwErr != "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": pwErr, "code": "weak_password"})
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if s.accountExistsLocked(accKey) {
		writeJSON(w, http.StatusConflict, map[string]any{
			"error": "该账号名已被注册，请更换其他账号名",
			"code":  "account_exists",
		})
		return
	}

	salt := randomHex(16)
	acc := &AccountRecord{
		DisplayName:  displayName,
		PasswordSalt: salt,
		PasswordHash: hashPassword(salt, password),
		Devices:      map[string]*DeviceRecord{},
	}
	s.state.Accounts[accKey] = acc
	log.Printf("registered account: %s", accKey)

	s.completeAuthLocked(w, accKey, acc, req, "REGISTER", "注册新账号并绑定设备上线")
}

func (s *DirectoryServer) handleLogin(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req loginReq
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	accKey := normalizeAccount(req.Account)
	password := strings.TrimSpace(req.Password)
	if accKey == "" || password == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "账号和密码不能为空"})
		return
	}

	ip := clientIP(r)
	ipKey := ip + "|" + accKey

	s.mu.Lock()
	defer s.mu.Unlock()

	now := s.nowFunc()
	if wait := checkLocked(s.ipFailures[ipKey], now); wait > 0 {
		mins := (wait + 59) / 60
		writeJSON(w, http.StatusTooManyRequests, map[string]any{
			"error":           fmt.Sprintf("密码错误次数过多，请 %d 分钟后再试", mins),
			"code":            "rate_limited",
			"retry_after_sec": wait,
		})
		return
	}
	if wait := checkLocked(s.acctFailures[accKey], now); wait > 0 {
		mins := (wait + 59) / 60
		writeJSON(w, http.StatusTooManyRequests, map[string]any{
			"error":           fmt.Sprintf("该账号异常尝试过多，已临时保护锁定，请 %d 分钟后再试", mins),
			"code":            "rate_limited",
			"retry_after_sec": wait,
		})
		return
	}

	acc, exists := s.state.Accounts[accKey]
	if !exists {
		writeJSON(w, http.StatusUnauthorized, map[string]any{
			"error": "该账号不存在，请先点击「注册新账号」",
			"code":  "account_not_found",
		})
		return
	}

	candidate := hashPassword(acc.PasswordSalt, password)
	if subtle.ConstantTimeCompare([]byte(candidate), []byte(acc.PasswordHash)) != 1 {
		remIP, lockIP := recordFailure(s.ipFailures, ipKey, maxLoginFailuresPerIP, now)
		_, lockGlobal := recordFailure(s.acctFailures, accKey, maxLoginFailuresGlobal, now)
		if lockIP > 0 || lockGlobal > 0 {
			wait := lockIP
			if lockGlobal > wait {
				wait = lockGlobal
			}
			mins := (wait + 59) / 60
			writeJSON(w, http.StatusTooManyRequests, map[string]any{
				"error":           fmt.Sprintf("密码连续错误过多，账号已锁定 %d 分钟以防未授权访问", mins),
				"code":            "rate_limited",
				"retry_after_sec": wait,
			})
			return
		}
		writeJSON(w, http.StatusUnauthorized, map[string]any{
			"error": fmt.Sprintf("密码错误（还可尝试 %d 次）", remIP),
			"code":  "wrong_password",
		})
		return
	}

	delete(s.ipFailures, ipKey)
	s.completeAuthLocked(w, accKey, acc, req, "LOGIN", "账号登录并绑定设备上线")
}

func (s *DirectoryServer) completeAuthLocked(w http.ResponseWriter, accKey string, acc *AccountRecord, req loginReq, eventType, eventPrefix string) {
	now := s.nowFunc()
	deviceID := strings.TrimSpace(req.DeviceID)
	if deviceID != "" {
		acc.Devices[deviceID] = &DeviceRecord{
			ID:       deviceID,
			Hostname: strings.TrimSpace(req.Hostname),
			Platform: strings.TrimSpace(req.Platform),
			LastSeen: now,
		}
	}

	token := randomHex(32)
	s.state.Tokens[token] = accKey
	if deviceID != "" {
		s.lastOnline[deviceID] = true
	}
	s.saveLocked()
	accHash := acc.PasswordHash
	accDisplay := acc.DisplayName
	hostname := strings.TrimSpace(req.Hostname)
	platform := strings.TrimSpace(req.Platform)
	devicesOut := s.listDevicesLocked(acc, deviceID, now)

	if s.pg != nil {
		go func() {
			uid, err := s.pg.EnsureUser(accKey, accHash, accDisplay)
			if err != nil {
				log.Printf("pg %s EnsureUser failed: %v", eventType, err)
				return
			}
			if deviceID != "" {
				if err := s.pg.UpsertDevice(uid, deviceID, hostname, platform, true); err != nil {
					log.Printf("pg %s UpsertDevice failed: %v", eventType, err)
				}
				_ = s.pg.InsertLog(uid, deviceID, eventType, eventPrefix+" ("+platform+")")
			}
		}()
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"account":      accKey,
		"display_name": accDisplay,
		"token":        token,
		"devices":      devicesOut,
	})
}

type heartbeatReq struct {
	DeviceID string `json:"device_id"`
	Hostname string `json:"hostname"`
	Platform string `json:"platform"`
}

type deviceOut struct {
	ID       string `json:"id"`
	Hostname string `json:"hostname"`
	Platform string `json:"platform"`
	Online   bool   `json:"online"`
	LastSeen int64  `json:"last_seen"`
}

func (s *DirectoryServer) bearerAccountLocked(r *http.Request) (string, *AccountRecord, string, bool) {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	token := strings.TrimSpace(strings.TrimPrefix(auth, "Bearer "))
	if token == "" || token == auth {
		return "", nil, "", false
	}
	accKey, ok := s.state.Tokens[token]
	if !ok {
		return "", nil, "", false
	}
	acc, ok := s.state.Accounts[accKey]
	if !ok {
		return "", nil, "", false
	}
	return accKey, acc, token, true
}

func (s *DirectoryServer) listDevicesLocked(acc *AccountRecord, excludeID string, now int64) []deviceOut {
	out := make([]deviceOut, 0, len(acc.Devices))
	for id, dev := range acc.Devices {
		if id == "" || id == excludeID {
			continue
		}
		online := now-dev.LastSeen <= onlineWindowSeconds
		out = append(out, deviceOut{
			ID:       dev.ID,
			Hostname: dev.Hostname,
			Platform: dev.Platform,
			Online:   online,
			LastSeen: dev.LastSeen,
		})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Online != out[j].Online {
			return out[i].Online
		}
		if out[i].LastSeen != out[j].LastSeen {
			return out[i].LastSeen > out[j].LastSeen
		}
		return out[i].ID < out[j].ID
	})
	return out
}

func (s *DirectoryServer) handleHeartbeat(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req heartbeatReq
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	accKey, acc, _, ok := s.bearerAccountLocked(r)
	if !ok {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "登录状态已失效，请重新登录"})
		return
	}

	now := s.nowFunc()
	deviceID := strings.TrimSpace(req.DeviceID)
	hostname := strings.TrimSpace(req.Hostname)
	platform := strings.TrimSpace(req.Platform)
	becameOnline := false
	if deviceID != "" {
		if !s.lastOnline[deviceID] {
			becameOnline = true
		}
		s.lastOnline[deviceID] = true
		acc.Devices[deviceID] = &DeviceRecord{
			ID:       deviceID,
			Hostname: hostname,
			Platform: platform,
			LastSeen: now,
		}
		s.saveLocked()
	}
	accHash := acc.PasswordHash
	accDisplay := acc.DisplayName
	devicesOut := s.listDevicesLocked(acc, deviceID, now)

	if s.pg != nil && deviceID != "" {
		go func() {
			uid, err := s.pg.EnsureUser(accKey, accHash, accDisplay)
			if err != nil {
				return
			}
			_ = s.pg.UpsertDevice(uid, deviceID, hostname, platform, true)
			if becameOnline {
				_ = s.pg.InsertLog(uid, deviceID, "ONLINE", "设备心跳恢复在线 ("+platform+")")
			}
		}()
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"devices": devicesOut,
	})
}

type logoutReq struct {
	DeviceID string `json:"device_id"`
}

func (s *DirectoryServer) handleLogout(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req logoutReq
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req)

	s.mu.Lock()
	defer s.mu.Unlock()

	accKey, acc, token, ok := s.bearerAccountLocked(r)
	if ok {
		delete(s.state.Tokens, token)
		devID := strings.TrimSpace(req.DeviceID)
		if dev, exists := acc.Devices[devID]; exists {
			dev.LastSeen = 0
		}
		if devID != "" {
			s.lastOnline[devID] = false
		}
		s.saveLocked()
		if s.pg != nil && devID != "" {
			accHash, accDisplay := acc.PasswordHash, acc.DisplayName
			go func() {
				_ = s.pg.SetDeviceOffline(devID)
				if uid, err := s.pg.EnsureUser(accKey, accHash, accDisplay); err == nil {
					_ = s.pg.InsertLog(uid, devID, "LOGOUT", "账号退出登录并标记设备离线")
				}
			}()
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

type deleteDeviceReq struct {
	DeviceID   string `json:"device_id"`
	MyDeviceID string `json:"my_device_id"`
}

func (s *DirectoryServer) handleDeleteDevice(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req deleteDeviceReq
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Invalid JSON"})
		return
	}
	targetID := strings.TrimSpace(req.DeviceID)
	if targetID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Missing device_id"})
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	accKey, acc, _, ok := s.bearerAccountLocked(r)
	if !ok {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "Unauthorized"})
		return
	}
	delete(acc.Devices, targetID)
	delete(s.lastOnline, targetID)
	s.saveLocked()
	myID := strings.TrimSpace(req.MyDeviceID)
	if s.pg != nil {
		accHash, accDisplay := acc.PasswordHash, acc.DisplayName
		go func() {
			uid, _ := s.pg.EnsureUser(accKey, accHash, accDisplay)
			_ = s.pg.DeleteDevice(uid, myID, targetID)
		}()
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"devices": s.listDevicesLocked(acc, myID, time.Now().Unix()),
	})
}

type configReq struct {
	DeviceID     string `json:"device_id"`
	AccessMode   string `json:"access_mode"`
	DefaultFPS   int    `json:"default_fps"`
	DefaultCodec string `json:"default_codec"`
}

func (s *DirectoryServer) handleConfig(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req configReq
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Invalid JSON"})
		return
	}
	s.mu.RLock()
	accKey, acc, _, ok := s.bearerAccountLocked(r)
	var accHash, accDisplay string
	if ok {
		accHash = acc.PasswordHash
		accDisplay = acc.DisplayName
	}
	s.mu.RUnlock()
	if !ok {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "Unauthorized"})
		return
	}
	if s.pg != nil && strings.TrimSpace(req.DeviceID) != "" {
		uid, err := s.pg.EnsureUser(accKey, accHash, accDisplay)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "db user error"})
			return
		}
		if err := s.pg.UpsertDeviceConfig(uid, req.DeviceID, req.AccessMode, req.DefaultFPS, req.DefaultCodec); err != nil {
			log.Printf("pg config upsert failed: %v", err)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "db config error"})
			return
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

type sessionReq struct {
	ControllerID string `json:"controller_id"`
	ControlledID string `json:"controlled_id"`
	ConnType     string `json:"conn_type"`
	Event        string `json:"event"`
}

func (s *DirectoryServer) handleSession(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req sessionReq
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Invalid JSON"})
		return
	}
	s.mu.RLock()
	accKey, acc, _, ok := s.bearerAccountLocked(r)
	var accHash, accDisplay string
	if ok {
		accHash = acc.PasswordHash
		accDisplay = acc.DisplayName
	}
	s.mu.RUnlock()
	if !ok {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "Unauthorized"})
		return
	}
	if s.pg != nil {
		uid, err := s.pg.EnsureUser(accKey, accHash, accDisplay)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "db user error"})
			return
		}
		if err := s.pg.RecordSession(uid, req.ControllerID, req.ControlledID, req.ConnType, req.Event); err != nil {
			log.Printf("pg session record failed: %v", err)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "db session error"})
			return
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *DirectoryServer) handleStats(w http.ResponseWriter, r *http.Request) {
	if s.pg == nil {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "db_connected": false})
		return
	}
	stats, err := s.pg.TableStats()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"db_connected": true,
		"tables":       stats,
	})
}

func main() {
	addr := flag.String("addr", ":21114", "HTTP listen address")
	dataFile := flag.String("data", "./remoteplay-directory-data.json", "path to JSON data file")
	pgDSN := flag.String("pg-dsn", os.Getenv("ZEROFRAME_PG_DSN"), "PostgreSQL DSN for zeroframe_db")
	flag.Parse()

	srv := NewDirectoryServer(*dataFile)
	if strings.TrimSpace(*pgDSN) != "" {
		pg, err := OpenPGStore(*pgDSN)
		if err != nil {
			log.Printf("warn: failed to connect to zeroframe_db: %v (continuing with JSON store)", err)
		} else {
			defer pg.Close()
			srv.AttachPG(pg)
			log.Printf("connected to zeroframe_db PostgreSQL store")
		}
	}
	log.Printf("RemotePlay directory server listening on %s (data=%s)", *addr, *dataFile)
	if err := http.ListenAndServe(*addr, srv.Handler()); err != nil {
		log.Fatalf("server failed: %v", err)
	}
}
