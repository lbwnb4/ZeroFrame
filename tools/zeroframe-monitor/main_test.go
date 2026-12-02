package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestAdminAuthAndLockout(t *testing.T) {
	tm := NewTrafficManager("eth0", filepath.Join(t.TempDir(), "traffic.json"), "")
	ms := NewMonitorServer("TestAdmin#2026", tm, nil, nil)
	ts := httptest.NewServer(ms.Handler())
	defer ts.Close()

	// Unauthenticated overview rejected.
	resp, err := http.Get(ts.URL + "/api/overview")
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	// Wrong password rejected.
	badBody, _ := json.Marshal(map[string]string{"password": "wrong"})
	resp, err = http.Post(ts.URL+"/api/login", "application/json", bytes.NewReader(badBody))
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for wrong pw, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	// Correct password succeeds and returns session cookie.
	okBody, _ := json.Marshal(map[string]string{"password": "TestAdmin#2026"})
	resp, err = http.Post(ts.URL+"/api/login", "application/json", bytes.NewReader(okBody))
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for valid login, got %d", resp.StatusCode)
	}
	cookies := resp.Cookies()
	resp.Body.Close()
	if len(cookies) == 0 {
		t.Fatal("expected session cookie")
	}

	// Reject non-managed port like SSH 22.
	if err := tm.TogglePort("22/tcp", true); err == nil {
		t.Fatal("expected error when attempting to toggle non-ZeroFrame port 22/tcp")
	}
	// Reject loopback IP ban.
	if err := tm.BanIP("127.0.0.1", "test"); err == nil {
		t.Fatal("expected error when banning loopback IP")
	}
}

func TestDownloadLogParsing(t *testing.T) {
	logFile := filepath.Join(t.TempDir(), "access.log")
	content := `1.2.3.4 - - [02/Dec/2026:15:40:00 +0800] "GET /downloads/ZeroFrame-install.exe HTTP/1.1" 200 26434048 "-" "Mozilla/5.0"
5.6.7.8 - - [02/Dec/2026:15:41:00 +0800] "GET /downloads/ZeroFrame-android.apk HTTP/1.1" 200 32932869 "-" "Mozilla/5.0"
9.9.9.9 - - [02/Dec/2026:15:42:00 +0800] "HEAD /downloads/ZeroFrame-portable.exe HTTP/1.1" 200 0 "-" "curl"
`
	if err := os.WriteFile(logFile, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	tm := NewTrafficManager("eth0", "", logFile)
	st := tm.ReadDownloadStats()
	if st.InstallCount != 1 || st.AndroidCount != 1 || st.PortableCount != 0 || st.TotalCount != 2 {
		t.Fatalf("unexpected download stats: %+v", st)
	}
}

func TestParseIptablesNftCounters(t *testing.T) {
	sample := `Chain ZF_ACCT_IN (1 references)
    pkts      bytes target     prot opt in     out     source               destination
       0        0 RETURN     6    --  *      *       0.0.0.0/0            0.0.0.0/0            tcp dpt:21114
     377   396961 RETURN     6    --  *      *       0.0.0.0/0            0.0.0.0/0            tcp dpt:21117
      42    12345 RETURN     17   --  *      *       0.0.0.0/0            0.0.0.0/0            udp dpt:21117
`
	m := parseChainBytes(sample)
	if m["21117/tcp"] != 396961 || m["21117/udp"] != 12345 {
		t.Fatalf("unexpected parsed counters: %+v", m)
	}
}

func TestMergeGitHubDailyMap(t *testing.T) {
	dst := map[string]GitHubDailyPoint{
		"2026-11-18": {Date: "2026-11-18", Count: 5, Uniques: 2},
	}
	in := []struct {
		Timestamp string `json:"timestamp"`
		Count     int    `json:"count"`
		Uniques   int    `json:"uniques"`
	}{
		{Timestamp: "2026-12-01T00:00:00Z", Count: 12, Uniques: 7},
		{Timestamp: "2026-12-02T00:00:00Z", Count: 25, Uniques: 14},
	}
	pts := mergeDailyMap(dst, in)
	if len(pts) != 3 || pts[0].Date != "2026-11-18" || pts[2].Count != 25 {
		t.Fatalf("unexpected merged daily points: %+v", pts)
	}
}
