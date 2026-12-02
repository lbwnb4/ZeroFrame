package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

type PortSpec struct {
	Key         string `json:"key"`
	Port        int    `json:"port"`
	Proto       string `json:"proto"` // tcp or udp
	Name        string `json:"name"`
	ServiceName string `json:"service_name"`
}

var ManagedPorts = []PortSpec{
	{Key: "21114/tcp", Port: 21114, Proto: "tcp", Name: "账号与设备目录服务", ServiceName: "remoteplay-directory"},
	{Key: "21115/tcp", Port: 21115, Proto: "tcp", Name: "NAT 类型探测", ServiceName: "rustdesk-hbbs.service"},
	{Key: "21116/tcp", Port: 21116, Proto: "tcp", Name: "ID 注册与信令 (TCP)", ServiceName: "rustdesk-hbbs.service"},
	{Key: "21116/udp", Port: 21116, Proto: "udp", Name: "ID 注册与心跳 (UDP)", ServiceName: "rustdesk-hbbs.service"},
	{Key: "21117/tcp", Port: 21117, Proto: "tcp", Name: "TCP 中继转发", ServiceName: "rustdesk-hbbr.service"},
	{Key: "21117/udp", Port: 21117, Proto: "udp", Name: "QUIC/UDP 中继转发", ServiceName: "zeroframe-udp-relay.service"},
}

var ManagedServices = []struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Kind string `json:"kind"` // systemd or docker
}{
	{ID: "rustdesk-hbbs.service", Name: "ID / 信令服务 (hbbs)", Kind: "systemd"},
	{ID: "rustdesk-hbbr.service", Name: "TCP 中继服务 (hbbr)", Kind: "systemd"},
	{ID: "zeroframe-udp-relay.service", Name: "QUIC/UDP 中继服务", Kind: "systemd"},
	{ID: "remoteplay-directory", Name: "在线目录服务 (Docker)", Kind: "docker"},
	{ID: "zeroframe-postgres", Name: "PostgreSQL 数据库 (Docker)", Kind: "docker"},
}

type PortCounters struct {
	RxBytes     uint64 `json:"rx_bytes"`
	TxBytes     uint64 `json:"tx_bytes"`
	TodayRx     uint64 `json:"today_rx"`
	TodayTx     uint64 `json:"today_tx"`
	RxRateBps   uint64 `json:"rx_rate_bps"`
	TxRateBps   uint64 `json:"tx_rate_bps"`
	ActiveConns int    `json:"active_conns"`
	Blocked     bool   `json:"blocked"`
}

type TrafficSample struct {
	Ts      int64  `json:"ts"`
	Label   string `json:"label"`
	RxBps   uint64 `json:"rx_bps"`
	TxBps   uint64 `json:"tx_bps"`
	RxBytes uint64 `json:"rx_bytes"`
	TxBytes uint64 `json:"tx_bytes"`
}

type ActiveConn struct {
	Proto      string `json:"proto"`
	LocalPort  int    `json:"local_port"`
	RemoteIP   string `json:"remote_ip"`
	RemotePort string `json:"remote_port"`
	State      string `json:"state"`
}

type BannedIP struct {
	IP       string `json:"ip"`
	Reason   string `json:"reason"`
	BannedAt string `json:"banned_at"`
}

type ServiceStatus struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	Kind   string `json:"kind"`
	Active bool   `json:"active"`
	Status string `json:"status"`
}

type DownloadStats struct {
	InstallCount  int    `json:"install_count"`
	PortableCount int    `json:"portable_count"`
	AndroidCount  int    `json:"android_count"`
	TotalCount    int    `json:"total_count"`
	TotalBytes    uint64 `json:"total_bytes"`
}

type PersistedTraffic struct {
	DayKey           string                   `json:"day_key"`
	Ports            map[string]*PortCounters `json:"ports"`
	BlockedPorts     map[string]bool          `json:"blocked_ports"`
	BannedIPs        map[string]*BannedIP     `json:"banned_ips"`
	RelayRateLimitMB int                      `json:"relay_rate_limit_mbps"` // 0 = unlimited
	History          []TrafficSample          `json:"history"`               // up to 720 points (1h @5s or downsampled)
	HourlyHistory    []TrafficSample          `json:"hourly_history"`        // up to 24 points
}

type TrafficManager struct {
	mu           sync.RWMutex
	iface        string
	stateFile    string
	nginxLogPath string
	state        PersistedTraffic
	lastRawIn    map[string]uint64
	lastRawOut   map[string]uint64
	lastSampleAt time.Time
	lastHourKey  string
	hourRxAccum  uint64
	hourTxAccum  uint64
}

func NewTrafficManager(iface, stateFile, nginxLogPath string) *TrafficManager {
	if iface == "" {
		iface = detectDefaultIface()
	}
	tm := &TrafficManager{
		iface:        iface,
		stateFile:    stateFile,
		nginxLogPath: nginxLogPath,
		state: PersistedTraffic{
			DayKey:       todayKey(),
			Ports:        map[string]*PortCounters{},
			BlockedPorts: map[string]bool{},
			BannedIPs:    map[string]*BannedIP{},
			History:      []TrafficSample{},
			HourlyHistory: []TrafficSample{},
		},
		lastRawIn:  map[string]uint64{},
		lastRawOut: map[string]uint64{},
	}
	for _, p := range ManagedPorts {
		tm.state.Ports[p.Key] = &PortCounters{}
	}
	tm.load()
	return tm
}

func todayKey() string {
	loc, err := time.LoadLocation("Asia/Shanghai")
	if err != nil {
		return time.Now().Format("2006-01-02")
	}
	return time.Now().In(loc).Format("2006-01-02")
}

func nowCST() time.Time {
	loc, err := time.LoadLocation("Asia/Shanghai")
	if err != nil {
		return time.Now()
	}
	return time.Now().In(loc)
}

func detectDefaultIface() string {
	out, err := exec.Command("ip", "route", "show", "default").Output()
	if err == nil {
		fields := strings.Fields(string(out))
		for i := 0; i < len(fields)-1; i++ {
			if fields[i] == "dev" {
				return fields[i+1]
			}
		}
	}
	return "eth0"
}

func (tm *TrafficManager) load() {
	if tm.stateFile == "" {
		return
	}
	raw, err := os.ReadFile(tm.stateFile)
	if err != nil {
		return
	}
	var loaded PersistedTraffic
	if err := json.Unmarshal(raw, &loaded); err != nil {
		log.Printf("warn: failed to load traffic state: %v", err)
		return
	}
	if loaded.Ports == nil {
		loaded.Ports = map[string]*PortCounters{}
	}
	for _, p := range ManagedPorts {
		if loaded.Ports[p.Key] == nil {
			loaded.Ports[p.Key] = &PortCounters{}
		}
	}
	if loaded.BlockedPorts == nil {
		loaded.BlockedPorts = map[string]bool{}
	}
	if loaded.BannedIPs == nil {
		loaded.BannedIPs = map[string]*BannedIP{}
	}
	tm.state = loaded
}

func (tm *TrafficManager) saveLocked() {
	if tm.stateFile == "" {
		return
	}
	_ = os.MkdirAll(filepath.Dir(tm.stateFile), 0o755)
	raw, err := json.MarshalIndent(tm.state, "", "  ")
	if err != nil {
		return
	}
	tmp := tm.stateFile + ".tmp"
	if os.WriteFile(tmp, raw, 0o600) == nil {
		_ = os.Rename(tmp, tm.stateFile)
	}
}

func runCmd(name string, args ...string) (string, error) {
	out, err := exec.Command(name, args...).CombinedOutput()
	return string(out), err
}

// SetupIptables installs dedicated ZeroFrame accounting & guard chains without touching any other rules.
func (tm *TrafficManager) SetupIptables() {
	// Ensure accounting chains exist
	_, _ = runCmd("iptables", "-N", "ZF_ACCT_IN")
	_, _ = runCmd("iptables", "-N", "ZF_ACCT_OUT")
	_, _ = runCmd("iptables", "-N", "ZF_GUARD_IN")

	// Jump INPUT -> ZF_GUARD_IN and ZF_ACCT_IN (if not already present)
	if _, err := runCmd("iptables", "-C", "INPUT", "-j", "ZF_GUARD_IN"); err != nil {
		_, _ = runCmd("iptables", "-I", "INPUT", "1", "-j", "ZF_GUARD_IN")
	}
	if _, err := runCmd("iptables", "-C", "INPUT", "-j", "ZF_ACCT_IN"); err != nil {
		_, _ = runCmd("iptables", "-I", "INPUT", "2", "-j", "ZF_ACCT_IN")
	}
	if _, err := runCmd("iptables", "-C", "OUTPUT", "-j", "ZF_ACCT_OUT"); err != nil {
		_, _ = runCmd("iptables", "-I", "OUTPUT", "1", "-j", "ZF_ACCT_OUT")
	}

	// Ensure per-port accounting rules exist (only add missing ones so existing counters are preserved)
	for _, p := range ManagedPorts {
		ps := strconv.Itoa(p.Port)
		if _, err := runCmd("iptables", "-C", "ZF_ACCT_IN", "-p", p.Proto, "--dport", ps, "-j", "RETURN"); err != nil {
			_, _ = runCmd("iptables", "-A", "ZF_ACCT_IN", "-p", p.Proto, "--dport", ps, "-j", "RETURN")
		}
		if _, err := runCmd("iptables", "-C", "ZF_ACCT_OUT", "-p", p.Proto, "--sport", ps, "-j", "RETURN"); err != nil {
			_, _ = runCmd("iptables", "-A", "ZF_ACCT_OUT", "-p", p.Proto, "--sport", ps, "-j", "RETURN")
		}
	}

	// Re-apply persisted guard rules & relay rate limit
	tm.mu.Lock()
	tm.rebuildGuardLocked()
	limit := tm.state.RelayRateLimitMB
	tm.mu.Unlock()
	if limit > 0 {
		_ = tm.applyRelayRateLimit(limit)
	}
}

func (tm *TrafficManager) rebuildGuardLocked() {
	_, _ = runCmd("iptables", "-F", "ZF_GUARD_IN")
	// Always allow loopback inside guard chain
	_, _ = runCmd("iptables", "-A", "ZF_GUARD_IN", "-i", "lo", "-j", "RETURN")

	// Apply per-IP bans (strictly scoped to ZeroFrame ports 21114:21119 so SSH/HTTP/other services are NEVER affected!)
	for ip := range tm.state.BannedIPs {
		_, _ = runCmd("iptables", "-A", "ZF_GUARD_IN", "-s", ip, "-p", "tcp", "-m", "multiport", "--dports", "21114:21119", "-j", "DROP")
		_, _ = runCmd("iptables", "-A", "ZF_GUARD_IN", "-s", ip, "-p", "udp", "-m", "multiport", "--dports", "21114:21119", "-j", "DROP")
	}

	// Apply per-port blocks
	for _, p := range ManagedPorts {
		if tm.state.BlockedPorts[p.Key] {
			_, _ = runCmd("iptables", "-A", "ZF_GUARD_IN", "-p", p.Proto, "--dport", strconv.Itoa(p.Port), "-j", "DROP")
		}
		if pc := tm.state.Ports[p.Key]; pc != nil {
			pc.Blocked = tm.state.BlockedPorts[p.Key]
		}
	}
}

var iptPortRe = regexp.MustCompile(`^\s*(\d+)\s+(\d+)\s+RETURN\s+\S+.*\b(tcp|udp)\s+(?:dpt|spt):(\d+)`)

func parseChainBytes(out string) map[string]uint64 {
	res := map[string]uint64{}
	for _, line := range strings.Split(out, "\n") {
		m := iptPortRe.FindStringSubmatch(line)
		if len(m) == 5 {
			bytesVal, _ := strconv.ParseUint(m[2], 10, 64)
			key := m[4] + "/" + strings.ToLower(m[3])
			res[key] = bytesVal
		}
	}
	return res
}

func readChainBytes(chain string) map[string]uint64 {
	out, err := runCmd("iptables", "-L", chain, "-vxn")
	if err != nil {
		return map[string]uint64{}
	}
	return parseChainBytes(out)
}

func (tm *TrafficManager) SampleOnce() {
	inMap := readChainBytes("ZF_ACCT_IN")
	outMap := readChainBytes("ZF_ACCT_OUT")
	conns := tm.listActiveConns()
	connCounts := map[string]int{}
	for _, c := range conns {
		k := fmt.Sprintf("%d/%s", c.LocalPort, c.Proto)
		connCounts[k]++
	}

	now := time.Now()
	cst := nowCST()
	day := cst.Format("2006-01-02")
	hourKey := cst.Format("2006-01-02 15")

	tm.mu.Lock()
	defer tm.mu.Unlock()

	if tm.state.DayKey != day {
		tm.state.DayKey = day
		for _, pc := range tm.state.Ports {
			pc.TodayRx = 0
			pc.TodayTx = 0
		}
	}

	dt := now.Sub(tm.lastSampleAt).Seconds()
	if tm.lastSampleAt.IsZero() || dt <= 0.2 {
		dt = 0
	}

	var totalDeltaRx, totalDeltaTx uint64
	var totalRxBps, totalTxBps uint64

	for _, p := range ManagedPorts {
		pc := tm.state.Ports[p.Key]
		if pc == nil {
			pc = &PortCounters{}
			tm.state.Ports[p.Key] = pc
		}
		curIn := inMap[p.Key]
		curOut := outMap[p.Key]

		var dIn, dOut uint64
		if prevIn, ok := tm.lastRawIn[p.Key]; ok && curIn >= prevIn {
			dIn = curIn - prevIn
		}
		if prevOut, ok := tm.lastRawOut[p.Key]; ok && curOut >= prevOut {
			dOut = curOut - prevOut
		}
		tm.lastRawIn[p.Key] = curIn
		tm.lastRawOut[p.Key] = curOut

		pc.RxBytes += dIn
		pc.TxBytes += dOut
		pc.TodayRx += dIn
		pc.TodayTx += dOut
		pc.ActiveConns = connCounts[p.Key]
		pc.Blocked = tm.state.BlockedPorts[p.Key]

		if dt > 0 {
			pc.RxRateBps = uint64(float64(dIn) / dt)
			pc.TxRateBps = uint64(float64(dOut) / dt)
		}
		totalDeltaRx += dIn
		totalDeltaTx += dOut
		totalRxBps += pc.RxRateBps
		totalTxBps += pc.TxRateBps
	}

	if !tm.lastSampleAt.IsZero() {
		tm.state.History = append(tm.state.History, TrafficSample{
			Ts:      cst.Unix(),
			Label:   cst.Format("15:04:05"),
			RxBps:   totalRxBps,
			TxBps:   totalTxBps,
			RxBytes: totalDeltaRx,
			TxBytes: totalDeltaTx,
		})
		if len(tm.state.History) > 120 { // ~10 minutes @ 5s resolution
			tm.state.History = tm.state.History[len(tm.state.History)-120:]
		}

		// Hourly aggregation (24h trend)
		if tm.lastHourKey == "" {
			tm.lastHourKey = hourKey
		}
		if hourKey != tm.lastHourKey {
			tm.state.HourlyHistory = append(tm.state.HourlyHistory, TrafficSample{
				Ts:      cst.Unix(),
				Label:   tm.lastHourKey[11:] + ":00",
				RxBytes: tm.hourRxAccum,
				TxBytes: tm.hourTxAccum,
			})
			if len(tm.state.HourlyHistory) > 24 {
				tm.state.HourlyHistory = tm.state.HourlyHistory[len(tm.state.HourlyHistory)-24:]
			}
			tm.lastHourKey = hourKey
			tm.hourRxAccum = 0
			tm.hourTxAccum = 0
		}
		tm.hourRxAccum += totalDeltaRx
		tm.hourTxAccum += totalDeltaTx
	}

	tm.lastSampleAt = now
	tm.saveLocked()
}

func (tm *TrafficManager) StartSampler() {
	tm.SetupIptables()
	tm.SampleOnce()
	go func() {
		ticker := time.NewTicker(5 * time.Second)
		defer ticker.Stop()
		for range ticker.C {
			tm.SampleOnce()
		}
	}()
}

func (tm *TrafficManager) TogglePort(portKey string, block bool) error {
	valid := false
	for _, p := range ManagedPorts {
		if p.Key == portKey {
			valid = true
			break
		}
	}
	if !valid {
		return fmt.Errorf("不允许管控该端口: %s", portKey)
	}
	tm.mu.Lock()
	defer tm.mu.Unlock()
	if block {
		tm.state.BlockedPorts[portKey] = true
	} else {
		delete(tm.state.BlockedPorts, portKey)
	}
	tm.rebuildGuardLocked()
	tm.saveLocked()
	return nil
}

func (tm *TrafficManager) BanIP(rawIP, reason string) error {
	ip := strings.TrimSpace(rawIP)
	parsed := net.ParseIP(ip)
	if parsed == nil || parsed.IsLoopback() {
		return fmt.Errorf("无效或受保护的 IP 地址: %s", rawIP)
	}
	if parsed.To4() == nil {
		return fmt.Errorf("当前仅支持 IPv4 地址封禁")
	}
	if reason == "" {
		reason = "管理员手动封禁"
	}
	tm.mu.Lock()
	defer tm.mu.Unlock()
	tm.state.BannedIPs[ip] = &BannedIP{
		IP:       ip,
		Reason:   reason,
		BannedAt: nowCST().Format("2006-01-02 15:04:05"),
	}
	tm.rebuildGuardLocked()
	tm.saveLocked()
	return nil
}

func (tm *TrafficManager) UnbanIP(rawIP string) error {
	ip := strings.TrimSpace(rawIP)
	tm.mu.Lock()
	defer tm.mu.Unlock()
	delete(tm.state.BannedIPs, ip)
	tm.rebuildGuardLocked()
	tm.saveLocked()
	return nil
}

func (tm *TrafficManager) SetRelayRateLimit(mbps int) error {
	if mbps < 0 || mbps > 1000 {
		return fmt.Errorf("限速范围需在 0~1000 Mbps（0 表示不限速）")
	}
	if err := tm.applyRelayRateLimit(mbps); err != nil {
		return err
	}
	tm.mu.Lock()
	tm.state.RelayRateLimitMB = mbps
	tm.saveLocked()
	return nil
}

// applyRelayRateLimit caps outbound traffic on port 21117 (TCP & UDP relay) via Linux tc HTB on eth0.
func (tm *TrafficManager) applyRelayRateLimit(mbps int) error {
	// Always clear our root qdisc cleanly first
	_, _ = runCmd("tc", "qdisc", "del", "dev", tm.iface, "root")
	if mbps == 0 {
		return nil
	}
	// Create HTB root with default class 1:10 (unthrottled 1000mbit for SSH/HTTP/other services) and class 1:20 (throttled for relay 21117)
	cmds := [][]string{
		{"qdisc", "add", "dev", tm.iface, "root", "handle", "1:", "htb", "default", "10"},
		{"class", "add", "dev", tm.iface, "parent", "1:", "classid", "1:1", "htb", "rate", "1000mbit"},
		{"class", "add", "dev", tm.iface, "parent", "1:1", "classid", "1:10", "htb", "rate", "1000mbit", "ceil", "1000mbit"},
		{"class", "add", "dev", tm.iface, "parent", "1:1", "classid", "1:20", "htb", "rate", fmt.Sprintf("%dmbit", mbps), "ceil", fmt.Sprintf("%dmbit", mbps)},
		{"qdisc", "add", "dev", tm.iface, "parent", "1:20", "handle", "20:", "fq_codel"},
		{"filter", "add", "dev", tm.iface, "protocol", "ip", "parent", "1:0", "prio", "1", "u32", "match", "ip", "sport", "21117", "0xffff", "flowid", "1:20"},
	}
	for _, args := range cmds {
		if out, err := runCmd("tc", args...); err != nil {
			_, _ = runCmd("tc", "qdisc", "del", "dev", tm.iface, "root")
			return fmt.Errorf("tc 配置失败 (%v): %s", err, strings.TrimSpace(out))
		}
	}
	return nil
}

func (tm *TrafficManager) listActiveConns() []ActiveConn {
	out, err := runCmd("ss", "-ntuH")
	if err != nil {
		return nil
	}
	allowed := map[int]bool{21114: true, 21115: true, 21116: true, 21117: true, 21118: true, 21119: true}
	var res []ActiveConn
	for _, line := range strings.Split(out, "\n") {
		f := strings.Fields(line)
		if len(f) < 6 {
			continue
		}
		proto := strings.ToLower(f[0])
		if proto != "tcp" && proto != "udp" {
			continue
		}
		state := f[1]
		local := f[4]
		remote := f[5]
		_, lpStr, err1 := splitHostPortLoose(local)
		rip, rport, err2 := splitHostPortLoose(remote)
		if err1 != nil || err2 != nil {
			continue
		}
		lp, _ := strconv.Atoi(lpStr)
		if !allowed[lp] {
			continue
		}
		rip = strings.TrimPrefix(rip, "::ffff:")
		if rip == "0.0.0.0" || rip == "*" || rip == "::" || rip == "" {
			continue
		}
		res = append(res, ActiveConn{
			Proto:      proto,
			LocalPort:  lp,
			RemoteIP:   rip,
			RemotePort: rport,
			State:      state,
		})
	}
	sort.Slice(res, func(i, j int) bool {
		if res[i].LocalPort != res[j].LocalPort {
			return res[i].LocalPort < res[j].LocalPort
		}
		return res[i].RemoteIP < res[j].RemoteIP
	})
	return res
}

func splitHostPortLoose(addr string) (string, string, error) {
	idx := strings.LastIndex(addr, ":")
	if idx < 0 {
		return "", "", fmt.Errorf("invalid addr")
	}
	host := strings.Trim(addr[:idx], "[]")
	port := addr[idx+1:]
	return host, port, nil
}

func (tm *TrafficManager) GetServices() []ServiceStatus {
	var out []ServiceStatus
	for _, svc := range ManagedServices {
		st := ServiceStatus{ID: svc.ID, Name: svc.Name, Kind: svc.Kind}
		if svc.Kind == "systemd" {
			s, err := runCmd("systemctl", "is-active", svc.ID)
			s = strings.TrimSpace(s)
			st.Status = s
			st.Active = err == nil && s == "active"
		} else {
			s, err := runCmd("docker", "inspect", "-f", "{{.State.Status}}", svc.ID)
			s = strings.TrimSpace(s)
			st.Status = s
			st.Active = err == nil && s == "running"
		}
		out = append(out, st)
	}
	return out
}

func (tm *TrafficManager) RestartService(id string) error {
	for _, svc := range ManagedServices {
		if svc.ID == id {
			if svc.Kind == "systemd" {
				out, err := runCmd("systemctl", "restart", svc.ID)
				if err != nil {
					return fmt.Errorf("%v: %s", err, strings.TrimSpace(out))
				}
				return nil
			}
			out, err := runCmd("docker", "restart", svc.ID)
			if err != nil {
				return fmt.Errorf("%v: %s", err, strings.TrimSpace(out))
			}
			return nil
		}
	}
	return fmt.Errorf("未知或不允许重启的服务: %s", id)
}

var dlLineRe = regexp.MustCompile(`"GET\s+/downloads/(ZeroFrame-[a-zA-Z0-9._-]+)\s+HTTP/[^"]+"\s+(200|206)\s+(\d+)`)

func (tm *TrafficManager) ReadDownloadStats() DownloadStats {
	var st DownloadStats
	if tm.nginxLogPath == "" {
		return st
	}
	f, err := os.Open(tm.nginxLogPath)
	if err != nil {
		return st
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		line := sc.Text()
		if !strings.Contains(line, "/downloads/ZeroFrame-") {
			continue
		}
		m := dlLineRe.FindStringSubmatch(line)
		if len(m) != 4 {
			continue
		}
		fname := m[1]
		bytesVal, _ := strconv.ParseUint(m[3], 10, 64)
		// Count completed/substantial downloads (> 1 MB) or full 200 responses
		if m[2] == "200" || bytesVal >= 1024*1024 {
			st.TotalBytes += bytesVal
			switch fname {
			case "ZeroFrame-install.exe":
				st.InstallCount++
				st.TotalCount++
			case "ZeroFrame-portable.exe":
				st.PortableCount++
				st.TotalCount++
			case "ZeroFrame-android.apk":
				st.AndroidCount++
				st.TotalCount++
			}
		}
	}
	return st
}

type TrafficSnapshot struct {
	Interface        string                  `json:"interface"`
	DayKey           string                  `json:"day_key"`
	TotalRxBytes     uint64                  `json:"total_rx_bytes"`
	TotalTxBytes     uint64                  `json:"total_tx_bytes"`
	TodayRxBytes     uint64                  `json:"today_rx_bytes"`
	TodayTxBytes     uint64                  `json:"today_tx_bytes"`
	LiveRxBps        uint64                  `json:"live_rx_bps"`
	LiveTxBps        uint64                  `json:"live_tx_bps"`
	RelayRateLimitMB int                     `json:"relay_rate_limit_mbps"`
	Ports            []PortSnapshotRow       `json:"ports"`
	ActiveConns      []ActiveConn            `json:"active_conns"`
	BannedIPs        []BannedIP              `json:"banned_ips"`
	History          []TrafficSample         `json:"history"`
	HourlyHistory    []TrafficSample         `json:"hourly_history"`
	Services         []ServiceStatus         `json:"services"`
	Downloads        DownloadStats           `json:"downloads"`
}

type PortSnapshotRow struct {
	PortSpec
	PortCounters
}

func (tm *TrafficManager) Snapshot() TrafficSnapshot {
	conns := tm.listActiveConns()
	services := tm.GetServices()
	downloads := tm.ReadDownloadStats()

	tm.mu.RLock()
	defer tm.mu.RUnlock()

	snap := TrafficSnapshot{
		Interface:        tm.iface,
		DayKey:           tm.state.DayKey,
		RelayRateLimitMB: tm.state.RelayRateLimitMB,
		Ports:            make([]PortSnapshotRow, 0, len(ManagedPorts)),
		ActiveConns:      conns,
		BannedIPs:        make([]BannedIP, 0, len(tm.state.BannedIPs)),
		History:          append([]TrafficSample(nil), tm.state.History...),
		HourlyHistory:    append([]TrafficSample(nil), tm.state.HourlyHistory...),
		Services:         services,
		Downloads:        downloads,
	}
	// Include current in-progress hour in HourlyHistory for immediate chart visibility
	if tm.lastHourKey != "" {
		snap.HourlyHistory = append(snap.HourlyHistory, TrafficSample{
			Ts:      nowCST().Unix(),
			Label:   tm.lastHourKey[11:] + ":00",
			RxBytes: tm.hourRxAccum,
			TxBytes: tm.hourTxAccum,
		})
	}

	for _, p := range ManagedPorts {
		pc := tm.state.Ports[p.Key]
		if pc == nil {
			pc = &PortCounters{}
		}
		snap.TotalRxBytes += pc.RxBytes
		snap.TotalTxBytes += pc.TxBytes
		snap.TodayRxBytes += pc.TodayRx
		snap.TodayTxBytes += pc.TodayTx
		snap.LiveRxBps += pc.RxRateBps
		snap.LiveTxBps += pc.TxRateBps
		snap.Ports = append(snap.Ports, PortSnapshotRow{
			PortSpec:     p,
			PortCounters: *pc,
		})
	}
	for _, b := range tm.state.BannedIPs {
		snap.BannedIPs = append(snap.BannedIPs, *b)
	}
	sort.Slice(snap.BannedIPs, func(i, j int) bool {
		return snap.BannedIPs[i].BannedAt > snap.BannedIPs[j].BannedAt
	})
	return snap
}
