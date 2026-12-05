package main

import (
	"encoding/json"
	"net/http"
	"strings"
	"sync"
)

const (
	maxWatchdogTasksPerAccount  = 16
	maxWatchdogAlertsPerAccount = 60
	watchdogAlertTTLSeconds     = 24 * 3600
)

type WatchdogRegion struct {
	X float64 `json:"x"`
	Y float64 `json:"y"`
	W float64 `json:"w"`
	H float64 `json:"h"`
}

type WatchdogWindowInfo struct {
	Title string `json:"title"`
}

type WatchdogTask struct {
	TaskID          string         `json:"task_id"`
	DeviceID        string         `json:"device_id"`
	DeviceName      string         `json:"device_name"`
	Mode            string         `json:"mode"` // "screen_change" | "screen_idle" | "process_exit"
	Region          WatchdogRegion `json:"region"`
	WindowTitle     string         `json:"window_title"`
	Sensitivity     string         `json:"sensitivity"` // "standard" | "high"
	LearnBackground bool           `json:"learn_bg"`
	IdleSeconds     int            `json:"idle_seconds"`
	ProcessName     string         `json:"process_name"`
	Note            string         `json:"note"`
	Active          bool           `json:"active"`
	CreatedAt       int64          `json:"created_at"`
}

type WatchdogAlert struct {
	ID         int64  `json:"id"`
	TaskID     string `json:"task_id"`
	DeviceID   string `json:"device_id"`
	DeviceName string `json:"device_name"`
	Mode       string `json:"mode"`
	Title      string `json:"title"`
	Body       string `json:"body"`
	CreatedAt  int64  `json:"created_at"`
}

type WatchdogStore struct {
	mu      sync.Mutex
	nextID  int64
	tasks   map[string]map[string]*WatchdogTask       // account -> task_id -> task
	alerts  map[string][]WatchdogAlert                // account -> ring buffer
	windows map[string]map[string][]WatchdogWindowInfo // account -> device_id -> windows
	nowFunc func() int64
}

func NewWatchdogStore(nowFn func() int64) *WatchdogStore {
	return &WatchdogStore{
		nextID:  1,
		tasks:   map[string]map[string]*WatchdogTask{},
		alerts:  map[string][]WatchdogAlert{},
		windows: map[string]map[string][]WatchdogWindowInfo{},
		nowFunc: nowFn,
	}
}

func (w *WatchdogStore) SetDeviceWindows(accKey, deviceID string, list []WatchdogWindowInfo) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if deviceID == "" {
		return
	}
	byDev := w.windows[accKey]
	if byDev == nil {
		byDev = map[string][]WatchdogWindowInfo{}
		w.windows[accKey] = byDev
	}
	clean := make([]WatchdogWindowInfo, 0, len(list))
	seen := map[string]bool{}
	for _, item := range list {
		title := strings.TrimSpace(item.Title)
		if title == "" || seen[title] {
			continue
		}
		seen[title] = true
		clean = append(clean, WatchdogWindowInfo{Title: title})
		if len(clean) >= 24 {
			break
		}
	}
	byDev[deviceID] = clean
}

func (w *WatchdogStore) GetDeviceWindows(accKey, deviceID string) []WatchdogWindowInfo {
	w.mu.Lock()
	defer w.mu.Unlock()
	byDev := w.windows[accKey]
	if byDev == nil {
		return []WatchdogWindowInfo{}
	}
	src := byDev[deviceID]
	out := make([]WatchdogWindowInfo, len(src))
	copy(out, src)
	return out
}

func clamp01(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

func normalizeWatchdogRegion(r WatchdogRegion) WatchdogRegion {
	x := clamp01(r.X)
	y := clamp01(r.Y)
	w := clamp01(r.W)
	h := clamp01(r.H)
	if w <= 0.01 || h <= 0.01 {
		return WatchdogRegion{X: 0, Y: 0, W: 1, H: 1}
	}
	if x+w > 1 {
		w = 1 - x
	}
	if y+h > 1 {
		h = 1 - y
	}
	return WatchdogRegion{X: x, Y: y, W: w, H: h}
}

func (w *WatchdogStore) UpsertTask(accKey string, t WatchdogTask) WatchdogTask {
	w.mu.Lock()
	defer w.mu.Unlock()
	now := w.nowFunc()
	m := w.tasks[accKey]
	if m == nil {
		m = map[string]*WatchdogTask{}
		w.tasks[accKey] = m
	}
	if !t.Active {
		if t.TaskID != "" {
			delete(m, t.TaskID)
		} else if t.DeviceID != "" {
			for id, existing := range m {
				if existing.DeviceID == t.DeviceID {
					delete(m, id)
				}
			}
		}
		return t
	}

	if t.TaskID == "" {
		t.TaskID = "wd_" + randomHex(8)
	}
	t.Region = normalizeWatchdogRegion(t.Region)
	if strings.ToLower(strings.TrimSpace(t.Sensitivity)) == "high" {
		t.Sensitivity = "high"
	} else {
		t.Sensitivity = "standard"
	}
	if t.IdleSeconds < 15 {
		t.IdleSeconds = 15
	} else if t.IdleSeconds > 7200 {
		t.IdleSeconds = 7200
	}
	t.CreatedAt = now
	t.Active = true

	// Cap tasks per account by evicting oldest if needed.
	for len(m) >= maxWatchdogTasksPerAccount {
		var oldestID string
		var oldestAt int64 = 1<<62 - 1
		for id, cur := range m {
			if cur.CreatedAt < oldestAt {
				oldestAt = cur.CreatedAt
				oldestID = id
			}
		}
		if oldestID == "" {
			break
		}
		delete(m, oldestID)
	}
	cp := t
	m[t.TaskID] = &cp
	return cp
}

func (w *WatchdogStore) ListTasks(accKey, deviceID string) []WatchdogTask {
	w.mu.Lock()
	defer w.mu.Unlock()
	m := w.tasks[accKey]
	out := make([]WatchdogTask, 0, len(m))
	for _, t := range m {
		if !t.Active {
			continue
		}
		if deviceID != "" && t.DeviceID != deviceID {
			continue
		}
		out = append(out, *t)
	}
	return out
}

func (w *WatchdogStore) PushAlert(accKey string, a WatchdogAlert) WatchdogAlert {
	w.mu.Lock()
	defer w.mu.Unlock()
	now := w.nowFunc()
	if a.TaskID != "" {
		if m := w.tasks[accKey]; m != nil {
			delete(m, a.TaskID)
		}
	}
	a.ID = w.nextID
	w.nextID++
	a.CreatedAt = now

	list := w.pruneAlertsLocked(accKey, now)
	list = append(list, a)
	if len(list) > maxWatchdogAlertsPerAccount {
		list = list[len(list)-maxWatchdogAlertsPerAccount:]
	}
	w.alerts[accKey] = list
	return a
}

func (w *WatchdogStore) ListAlerts(accKey string, sinceID int64) (int64, []WatchdogAlert) {
	w.mu.Lock()
	defer w.mu.Unlock()
	now := w.nowFunc()
	list := w.pruneAlertsLocked(accKey, now)
	w.alerts[accKey] = list
	latestID := int64(0)
	if len(list) > 0 {
		latestID = list[len(list)-1].ID
	}
	if sinceID < 0 {
		return latestID, []WatchdogAlert{}
	}
	out := make([]WatchdogAlert, 0)
	for _, a := range list {
		if a.ID > sinceID {
			out = append(out, a)
		}
	}
	return latestID, out
}

func (w *WatchdogStore) pruneAlertsLocked(accKey string, now int64) []WatchdogAlert {
	src := w.alerts[accKey]
	if len(src) == 0 {
		return src
	}
	cutoff := now - watchdogAlertTTLSeconds
	out := src[:0]
	for _, a := range src {
		if a.CreatedAt >= cutoff {
			out = append(out, a)
		}
	}
	return out
}

func (s *DirectoryServer) handleWatchdogTask(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	s.mu.RLock()
	accKey, _, _, ok := s.bearerAccountLocked(r)
	s.mu.RUnlock()
	if !ok {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"ok": false, "error": "unauthorized"})
		return
	}
	var req WatchdogTask
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid json"})
		return
	}
	req.DeviceID = strings.TrimSpace(req.DeviceID)
	req.DeviceName = strings.TrimSpace(req.DeviceName)
	req.WindowTitle = strings.TrimSpace(req.WindowTitle)
	req.ProcessName = strings.TrimSpace(req.ProcessName)
	req.Note = strings.TrimSpace(req.Note)
	req.Mode = strings.TrimSpace(req.Mode)

	if req.Active {
		if req.DeviceID == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "device_id required"})
			return
		}
		switch req.Mode {
		case "screen_change", "screen_idle", "process_exit":
		default:
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid mode"})
			return
		}
		if req.Mode == "process_exit" && req.ProcessName == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "process_name required"})
			return
		}
	}

	saved := s.watchdog.UpsertTask(accKey, req)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":    true,
		"task":  saved,
		"tasks": s.watchdog.ListTasks(accKey, ""),
	})
}

func (s *DirectoryServer) handleWatchdogTasks(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	s.mu.RLock()
	accKey, _, _, ok := s.bearerAccountLocked(r)
	s.mu.RUnlock()
	if !ok {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"ok": false, "error": "unauthorized"})
		return
	}
	deviceID := strings.TrimSpace(r.URL.Query().Get("device_id"))
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":    true,
		"tasks": s.watchdog.ListTasks(accKey, deviceID),
	})
}

func (s *DirectoryServer) handleWatchdogAlert(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	s.mu.RLock()
	accKey, _, _, ok := s.bearerAccountLocked(r)
	s.mu.RUnlock()
	if !ok {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"ok": false, "error": "unauthorized"})
		return
	}
	var req WatchdogAlert
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 32<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid json"})
		return
	}
	req.Title = strings.TrimSpace(req.Title)
	req.Body = strings.TrimSpace(req.Body)
	if req.Title == "" {
		req.Title = "ZeroFrame 智能盯屏提醒"
	}
	if req.Body == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "body required"})
		return
	}
	pushed := s.watchdog.PushAlert(accKey, req)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":    true,
		"alert": pushed,
	})
}

func (s *DirectoryServer) handleWatchdogAlerts(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
		return
	}
	s.mu.RLock()
	accKey, _, _, ok := s.bearerAccountLocked(r)
	s.mu.RUnlock()
	if !ok {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"ok": false, "error": "unauthorized"})
		return
	}
	sinceID := int64(-1)
	if raw := strings.TrimSpace(r.URL.Query().Get("since_id")); raw != "" {
		var parsed int64
		if err := json.Unmarshal([]byte(raw), &parsed); err == nil {
			sinceID = parsed
		}
	}
	latestID, alerts := s.watchdog.ListAlerts(accKey, sinceID)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"latest_id": latestID,
		"alerts":    alerts,
	})
}

func (s *DirectoryServer) handleWatchdogWindows(w http.ResponseWriter, r *http.Request) {
	s.mu.RLock()
	accKey, _, _, ok := s.bearerAccountLocked(r)
	s.mu.RUnlock()
	if !ok {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"ok": false, "error": "unauthorized"})
		return
	}
	switch r.Method {
	case http.MethodPost:
		var req struct {
			DeviceID string               `json:"device_id"`
			Windows  []WatchdogWindowInfo `json:"windows"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 32<<10)).Decode(&req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid json"})
			return
		}
		devID := strings.TrimSpace(req.DeviceID)
		if devID == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "device_id required"})
			return
		}
		s.watchdog.SetDeviceWindows(accKey, devID, req.Windows)
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	case http.MethodGet:
		devID := strings.TrimSpace(r.URL.Query().Get("device_id"))
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":      true,
			"windows": s.watchdog.GetDeviceWindows(accKey, devID),
		})
	default:
		writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"ok": false, "error": "method not allowed"})
	}
}
