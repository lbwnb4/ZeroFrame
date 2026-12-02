package main

import (
	"bytes"
	"crypto/rand"
	"crypto/subtle"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"flag"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

//go:embed web/index.html
var dashboardHTML []byte

const (
	sessionCookieName = "zf_admin_sess"
	sessionTTL        = 24 * time.Hour
	maxAdminFailures  = 5
	adminLockoutSec   = 600
)

type failInfo struct {
	Count       int
	LockedUntil int64
}

type MonitorServer struct {
	adminPassword string
	tm            *TrafficManager
	store         *AnalyticsStore
	gh            *GitHubMonitor
	dirURL        string
	dirSecret     string
	httpClient    *http.Client

	mu       sync.RWMutex
	sessions map[string]time.Time
	failures map[string]*failInfo
}

func NewMonitorServer(adminPassword string, tm *TrafficManager, store *AnalyticsStore, gh *GitHubMonitor) *MonitorServer {
	dirURL := strings.TrimRight(strings.TrimSpace(os.Getenv("ZEROFRAME_DIR_URL")), "/")
	if dirURL == "" {
		dirURL = "http://127.0.0.1:21114"
	}
	return &MonitorServer{
		adminPassword: strings.TrimSpace(adminPassword),
		tm:            tm,
		store:         store,
		gh:            gh,
		dirURL:        dirURL,
		dirSecret:     strings.TrimSpace(os.Getenv("ZEROFRAME_ADMIN_SECRET")),
		httpClient:    &http.Client{Timeout: 4 * time.Second},
		sessions:      map[string]time.Time{},
		failures:      map[string]*failInfo{},
	}
}

func (ms *MonitorServer) fetchRelayQueueState() map[string]any {
	if ms.dirSecret == "" {
		return map[string]any{"enabled": false}
	}
	req, err := http.NewRequest(http.MethodGet, ms.dirURL+"/api/rp/relay/admin/state", nil)
	if err != nil {
		return map[string]any{"enabled": false}
	}
	req.Header.Set("X-Admin-Secret", ms.dirSecret)
	resp, err := ms.httpClient.Do(req)
	if err != nil {
		return map[string]any{"enabled": false, "error": err.Error()}
	}
	defer resp.Body.Close()
	var out map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return map[string]any{"enabled": false}
	}
	out["enabled"] = true
	return out
}

func (ms *MonitorServer) proxyRelayAdminPost(w http.ResponseWriter, r *http.Request, subpath string) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, 8<<10))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求体读取失败"})
		return
	}
	req, err := http.NewRequest(http.MethodPost, ms.dirURL+subpath, bytes.NewReader(body))
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Admin-Secret", ms.dirSecret)
	resp, err := ms.httpClient.Do(req)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": "目录服务通信失败: " + err.Error()})
		return
	}
	defer resp.Body.Close()
	respBody, _ := io.ReadAll(io.LimitReader(resp.Body, 16<<10))
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(resp.StatusCode)
	_, _ = w.Write(respBody)
}

func randomToken(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func reqIP(r *http.Request) string {
	if xff := strings.TrimSpace(r.Header.Get("X-Forwarded-For")); xff != "" {
		if p := strings.Split(xff, ","); len(p) > 0 && strings.TrimSpace(p[0]) != "" {
			return strings.TrimSpace(p[0])
		}
	}
	if xri := strings.TrimSpace(r.Header.Get("X-Real-IP")); xri != "" {
		return xri
	}
	if h, _, err := net.SplitHostPort(r.RemoteAddr); err == nil {
		return h
	}
	return r.RemoteAddr
}

func (ms *MonitorServer) isAuthed(r *http.Request) bool {
	var tok string
	if c, err := r.Cookie(sessionCookieName); err == nil {
		tok = strings.TrimSpace(c.Value)
	}
	if tok == "" {
		auth := strings.TrimSpace(r.Header.Get("Authorization"))
		if strings.HasPrefix(auth, "Bearer ") {
			tok = strings.TrimSpace(strings.TrimPrefix(auth, "Bearer "))
		}
	}
	if tok == "" {
		return false
	}
	ms.mu.RLock()
	exp, ok := ms.sessions[tok]
	ms.mu.RUnlock()
	if !ok || time.Now().After(exp) {
		return false
	}
	return true
}

func (ms *MonitorServer) requireAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !ms.isAuthed(r) {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"ok": false, "error": "请先登录管理员后台"})
			return
		}
		next(w, r)
	}
}

func (ms *MonitorServer) handleLogin(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req struct {
		Password string `json:"password"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	ip := reqIP(r)
	now := time.Now().Unix()

	ms.mu.Lock()
	if f := ms.failures[ip]; f != nil && f.LockedUntil > now {
		wait := (f.LockedUntil - now + 59) / 60
		ms.mu.Unlock()
		writeJSON(w, http.StatusTooManyRequests, map[string]any{"error": "登录错误次数过多，请稍后再试", "retry_minutes": wait})
		return
	}
	pw := strings.TrimSpace(req.Password)
	matched := ms.adminPassword != "" && subtle.ConstantTimeCompare([]byte(pw), []byte(ms.adminPassword)) == 1
	if !matched {
		f := ms.failures[ip]
		if f == nil || f.LockedUntil <= now && f.Count >= maxAdminFailures {
			f = &failInfo{}
			ms.failures[ip] = f
		}
		f.Count++
		if f.Count >= maxAdminFailures {
			f.LockedUntil = now + adminLockoutSec
		}
		rem := maxAdminFailures - f.Count
		ms.mu.Unlock()
		if rem <= 0 {
			writeJSON(w, http.StatusTooManyRequests, map[string]any{"error": "密码错误次数过多，已锁定 10 分钟"})
		} else {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "管理员密码错误"})
		}
		return
	}
	delete(ms.failures, ip)
	tok := randomToken(32)
	ms.sessions[tok] = time.Now().Add(sessionTTL)
	ms.mu.Unlock()

	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookieName,
		Value:    tok,
		Path:     "/",
		HttpOnly: true,
		Secure:   r.Header.Get("X-Forwarded-Proto") == "https",
		SameSite: http.SameSiteStrictMode,
		MaxAge:   int(sessionTTL.Seconds()),
	})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (ms *MonitorServer) handleLogout(w http.ResponseWriter, r *http.Request) {
	if c, err := r.Cookie(sessionCookieName); err == nil {
		ms.mu.Lock()
		delete(ms.sessions, strings.TrimSpace(c.Value))
		ms.mu.Unlock()
	}
	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookieName,
		Value:    "",
		Path:     "/",
		HttpOnly: true,
		MaxAge:   -1,
	})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (ms *MonitorServer) handleOverview(w http.ResponseWriter, r *http.Request) {
	traffic := ms.tm.Snapshot()
	dbData := ms.store.FetchOverview()
	var ghSnap GitHubSnapshot
	if ms.gh != nil {
		ghSnap = ms.gh.Snapshot()
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"server_time": nowCST().Format("2006-01-02 15:04:05"),
		"traffic":     traffic,
		"db":          dbData,
		"github":      ghSnap,
		"relay_queue": ms.fetchRelayQueueState(),
	})
}

func (ms *MonitorServer) handleGitHubRefresh(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	if ms.gh == nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "未配置 GitHub 监控仓库"})
		return
	}
	err := ms.gh.Refresh()
	snap := ms.gh.Snapshot()
	if err != nil {
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "error": err.Error(), "github": snap})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "github": snap})
}

func (ms *MonitorServer) handlePortToggle(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req struct {
		PortKey string `json:"port_key"`
		Block   bool   `json:"block"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	if err := ms.tm.TogglePort(req.PortKey, req.Block); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "port_key": req.PortKey, "blocked": req.Block})
}

func (ms *MonitorServer) handleRateLimit(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req struct {
		Mbps int `json:"mbps"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	if err := ms.tm.SetRelayRateLimit(req.Mbps); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "mbps": req.Mbps})
}

func (ms *MonitorServer) handleIPBan(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req struct {
		IP     string `json:"ip"`
		Reason string `json:"reason"`
		Action string `json:"action"` // ban or unban
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	var err error
	if req.Action == "unban" {
		err = ms.tm.UnbanIP(req.IP)
	} else {
		err = ms.tm.BanIP(req.IP, req.Reason)
	}
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (ms *MonitorServer) handleServiceRestart(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "Method not allowed"})
		return
	}
	var req struct {
		ID string `json:"id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "请求格式错误"})
		return
	}
	if err := ms.tm.RestartService(req.ID); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (ms *MonitorServer) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	})
	mux.HandleFunc("/api/login", ms.handleLogin)
	mux.HandleFunc("/api/logout", ms.handleLogout)
	mux.HandleFunc("/api/overview", ms.requireAuth(ms.handleOverview))
	mux.HandleFunc("/api/port/toggle", ms.requireAuth(ms.handlePortToggle))
	mux.HandleFunc("/api/ratelimit", ms.requireAuth(ms.handleRateLimit))
	mux.HandleFunc("/api/ip", ms.requireAuth(ms.handleIPBan))
	mux.HandleFunc("/api/service/restart", ms.requireAuth(ms.handleServiceRestart))
	mux.HandleFunc("/api/github/refresh", ms.requireAuth(ms.handleGitHubRefresh))
	mux.HandleFunc("/api/relay/config", ms.requireAuth(func(w http.ResponseWriter, r *http.Request) {
		ms.proxyRelayAdminPost(w, r, "/api/rp/relay/admin/config")
	}))
	mux.HandleFunc("/api/relay/kick", ms.requireAuth(func(w http.ResponseWriter, r *http.Request) {
		ms.proxyRelayAdminPost(w, r, "/api/rp/relay/admin/kick")
	}))
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		_, _ = w.Write(dashboardHTML)
	})
	return mux
}

func main() {
	addr := flag.String("addr", "127.0.0.1:21120", "HTTP listen address")
	iface := flag.String("iface", "", "Network interface for tc rate limiting (auto-detect if empty)")
	stateFile := flag.String("state", "/var/lib/zeroframe-monitor/traffic.json", "Traffic persistence file")
	nginxLog := flag.String("nginx-log", "/var/log/nginx/access.log", "Nginx access log for download counts")
	pgDSN := flag.String("pg-dsn", "", "PostgreSQL DSN (or ZEROFRAME_PG_DSN env)")
	ghStateFile := flag.String("gh-state", "/var/lib/zeroframe-monitor/github.json", "GitHub stats persistence file")
	flag.Parse()

	adminPw := strings.TrimSpace(os.Getenv("ZEROFRAME_ADMIN_PASSWORD"))
	if adminPw == "" {
		log.Fatal("ZEROFRAME_ADMIN_PASSWORD must be set")
	}
	dsn := strings.TrimSpace(*pgDSN)
	if dsn == "" {
		dsn = strings.TrimSpace(os.Getenv("ZEROFRAME_PG_DSN"))
	}

	var store *AnalyticsStore
	if dsn != "" {
		var err error
		store, err = OpenAnalyticsStore(dsn)
		if err != nil {
			log.Printf("warn: postgres unavailable at startup (%v), will run without DB analytics", err)
		} else {
			log.Printf("connected to PostgreSQL zeroframe_db")
			defer store.Close()
		}
	}

	tm := NewTrafficManager(*iface, *stateFile, *nginxLog)
	tm.StartSampler()

	ghRepo := strings.TrimSpace(os.Getenv("ZEROFRAME_GITHUB_REPO"))
	ghToken := strings.TrimSpace(os.Getenv("ZEROFRAME_GITHUB_TOKEN"))
	gh := NewGitHubMonitor(ghRepo, ghToken, *ghStateFile)
	gh.StartPoller()

	srv := NewMonitorServer(adminPw, tm, store, gh)
	log.Printf("zeroframe-monitor listening on %s (iface=%s)", *addr, tm.iface)
	if err := http.ListenAndServe(*addr, srv.Handler()); err != nil {
		log.Fatalf("server failed: %v", err)
	}
}
