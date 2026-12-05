package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
)

func TestWatchdogTaskAndAlertFlow(t *testing.T) {
	srv := NewDirectoryServer(filepath.Join(t.TempDir(), "state.json"))
	handler := srv.Handler()

	doReq := func(method, path, token string, body any) (*httptest.ResponseRecorder, map[string]any) {
		var buf bytes.Buffer
		if body != nil {
			_ = json.NewEncoder(&buf).Encode(body)
		}
		req := httptest.NewRequest(method, path, &buf)
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		var out map[string]any
		_ = json.Unmarshal(rec.Body.Bytes(), &out)
		return rec, out
	}

	// Register account and get token.
	rec, reg := doReq(http.MethodPost, "/api/rp/register", "", map[string]any{
		"account":   "wd_tester",
		"password":  "Secret123!",
		"device_id": "100001",
		"hostname":  "Dorm-PC",
		"platform":  "Windows",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("register failed: %d %v", rec.Code, reg)
	}
	token := reg["token"].(string)

	// Initial alert poll with since_id=-1 returns empty list and latest_id=0.
	rec, initAlerts := doReq(http.MethodGet, "/api/rp/watchdog/alerts?since_id=-1", token, nil)
	if rec.Code != http.StatusOK || len(initAlerts["alerts"].([]any)) != 0 {
		t.Fatalf("unexpected initial alerts: %d %v", rec.Code, initAlerts)
	}

	// Create a process_exit watchdog task for Dorm-PC.
	rec, taskResp := doReq(http.MethodPost, "/api/rp/watchdog/task", token, map[string]any{
		"device_id":    "100001",
		"device_name":  "Dorm-PC",
		"mode":         "process_exit",
		"process_name": "python.exe",
		"note":         "跑训练",
		"active":       true,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("create task failed: %d %v", rec.Code, taskResp)
	}
	taskObj := taskResp["task"].(map[string]any)
	taskID := taskObj["task_id"].(string)
	if taskID == "" {
		t.Fatalf("expected non-empty task_id")
	}

	// Host polls its tasks.
	rec, listResp := doReq(http.MethodGet, "/api/rp/watchdog/tasks?device_id=100001", token, nil)
	if rec.Code != http.StatusOK || len(listResp["tasks"].([]any)) != 1 {
		t.Fatalf("expected 1 task for device 100001: %v", listResp)
	}

	// Host pushes alert when python.exe exits.
	rec, alertResp := doReq(http.MethodPost, "/api/rp/watchdog/alert", token, map[string]any{
		"task_id":     taskID,
		"device_id":   "100001",
		"device_name": "Dorm-PC",
		"mode":        "process_exit",
		"title":       "Dorm-PC 进程已结束",
		"body":        "python.exe 已退出（跑训练）",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("push alert failed: %d %v", rec.Code, alertResp)
	}

	// One-shot task should now be auto-cleared.
	_, listAfter := doReq(http.MethodGet, "/api/rp/watchdog/tasks?device_id=100001", token, nil)
	if len(listAfter["tasks"].([]any)) != 0 {
		t.Fatalf("expected one-shot task cleared after alert, got %v", listAfter)
	}

	// Phone / other PC polls alerts with since_id=0 and receives the alert.
	rec, pollResp := doReq(http.MethodGet, "/api/rp/watchdog/alerts?since_id=0", token, nil)
	alerts := pollResp["alerts"].([]any)
	if rec.Code != http.StatusOK || len(alerts) != 1 {
		t.Fatalf("expected 1 alert, got %d %v", rec.Code, pollResp)
	}
	latestID := int64(pollResp["latest_id"].(float64))

	// Polling again with since_id=latestID returns empty list.
	_, pollResp2 := doReq(http.MethodGet, "/api/rp/watchdog/alerts?since_id="+json.Number("1").String(), token, nil)
	if latestID != 1 || len(pollResp2["alerts"].([]any)) != 0 {
		t.Fatalf("expected 0 new alerts after cursor advance, got latest=%d %v", latestID, pollResp2)
	}

	// Host reports open windows and client queries them.
	rec, _ = doReq(http.MethodPost, "/api/rp/watchdog/windows", token, map[string]any{
		"device_id": "100001",
		"windows": []map[string]any{
			{"title": "Windows PowerShell"},
			{"title": "Visual Studio Code"},
			{"title": "Windows PowerShell"},
		},
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("post windows failed: %d", rec.Code)
	}
	rec, winResp := doReq(http.MethodGet, "/api/rp/watchdog/windows?device_id=100001", token, nil)
	wins := winResp["windows"].([]any)
	if rec.Code != http.StatusOK || len(wins) != 2 {
		t.Fatalf("expected 2 deduplicated windows, got %d %v", rec.Code, winResp)
	}
}
