package main

import (
	"context"
	"database/sql"
	"fmt"
	"log"
	"strings"
	"time"

	_ "github.com/lib/pq"
)

type PGStore struct {
	db *sql.DB
}

func OpenPGStore(dsn string) (*PGStore, error) {
	dsn = strings.TrimSpace(dsn)
	if dsn == "" {
		return nil, nil
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(8)
	db.SetMaxIdleConns(4)
	db.SetConnMaxLifetime(10 * time.Minute)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	return &PGStore{db: db}, nil
}

func (p *PGStore) Close() {
	if p != nil && p.db != nil {
		_ = p.db.Close()
	}
}

func (p *PGStore) UserExists(username string) (bool, error) {
	if p == nil {
		return false, nil
	}
	username = normalizeAccount(username)
	if username == "" {
		return false, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	var exists bool
	err := p.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM users WHERE LOWER(username) = $1)`, username).Scan(&exists)
	return exists, err
}

func (p *PGStore) EnsureUser(username, passwordHash, nickname string) (int64, error) {
	if p == nil {
		return 0, nil
	}
	username = normalizeAccount(username)
	if username == "" {
		return 0, fmt.Errorf("empty username")
	}
	if strings.TrimSpace(nickname) == "" {
		nickname = username
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	var userID int64
	err := p.db.QueryRowContext(ctx, `
		INSERT INTO users (username, password_hash, nickname)
		VALUES ($1, $2, $3)
		ON CONFLICT (username) DO UPDATE
		SET nickname = EXCLUDED.nickname
		RETURNING user_id
	`, username, passwordHash, nickname).Scan(&userID)
	return userID, err
}

func (p *PGStore) UpsertDevice(userID int64, deviceID, deviceName, platform string, online bool) error {
	if p == nil || userID <= 0 {
		return nil
	}
	deviceID = strings.TrimSpace(deviceID)
	if deviceID == "" {
		return nil
	}
	deviceName = strings.TrimSpace(deviceName)
	if deviceName == "" {
		deviceName = deviceID
	}
	platform = strings.TrimSpace(platform)
	if platform == "" {
		platform = "Unknown"
	}
	status := int16(0)
	if online {
		status = 1
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if _, err := p.db.ExecContext(ctx, `
		INSERT INTO devices (device_id, user_id, device_name, platform, online_status)
		VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (device_id) DO UPDATE
		SET user_id = EXCLUDED.user_id,
		    device_name = CASE WHEN EXCLUDED.device_name <> '' THEN EXCLUDED.device_name ELSE devices.device_name END,
		    platform = CASE WHEN EXCLUDED.platform <> '' AND EXCLUDED.platform <> 'Unknown' THEN EXCLUDED.platform ELSE devices.platform END,
		    online_status = EXCLUDED.online_status
	`, deviceID, userID, deviceName, platform, status); err != nil {
		return err
	}
	_, err := p.db.ExecContext(ctx, `
		INSERT INTO device_configs (device_id, access_mode, default_fps, default_codec)
		VALUES ($1, 'account_direct', 120, 'auto')
		ON CONFLICT (device_id) DO NOTHING
	`, deviceID)
	return err
}

func (p *PGStore) UpsertDeviceConfig(userID int64, deviceID, accessMode string, defaultFps int, defaultCodec string) error {
	if p == nil || userID <= 0 {
		return nil
	}
	deviceID = strings.TrimSpace(deviceID)
	if deviceID == "" {
		return nil
	}
	if err := p.UpsertDevice(userID, deviceID, deviceID, "Unknown", true); err != nil {
		return err
	}
	accessMode = strings.TrimSpace(accessMode)
	if accessMode == "" {
		accessMode = "account_direct"
	}
	if defaultFps < 0 || defaultFps > 360 {
		defaultFps = 0
	}
	defaultCodec = strings.TrimSpace(defaultCodec)
	if defaultCodec == "" {
		defaultCodec = "auto"
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if _, err := p.db.ExecContext(ctx, `
		INSERT INTO device_configs (device_id, access_mode, default_fps, default_codec)
		VALUES ($1, $2, $3, $4)
		ON CONFLICT (device_id) DO UPDATE
		SET access_mode = EXCLUDED.access_mode,
		    default_fps = EXCLUDED.default_fps,
		    default_codec = EXCLUDED.default_codec
	`, deviceID, accessMode, defaultFps, defaultCodec); err != nil {
		return err
	}
	return p.InsertLog(userID, deviceID, "CONFIG_UPDATE",
		fmt.Sprintf("更新配置: access_mode=%s, default_fps=%d, default_codec=%s", accessMode, defaultFps, defaultCodec))
}

func (p *PGStore) SetDeviceOffline(deviceID string) error {
	if p == nil {
		return nil
	}
	deviceID = strings.TrimSpace(deviceID)
	if deviceID == "" {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_, err := p.db.ExecContext(ctx, `UPDATE devices SET online_status = 0 WHERE device_id = $1`, deviceID)
	return err
}

func (p *PGStore) DeleteDevice(userID int64, myDeviceID, targetID string) error {
	if p == nil {
		return nil
	}
	targetID = strings.TrimSpace(targetID)
	myDeviceID = strings.TrimSpace(myDeviceID)
	if targetID == "" {
		return nil
	}
	if myDeviceID != "" && myDeviceID != targetID && userID > 0 {
		_ = p.InsertLog(userID, myDeviceID, "DELETE_DEVICE", fmt.Sprintf("删除设备: %s", targetID))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_, err := p.db.ExecContext(ctx, `DELETE FROM devices WHERE device_id = $1`, targetID)
	return err
}

func (p *PGStore) RecordSession(userID int64, controllerID, controlledID, connType, event string) error {
	if p == nil || userID <= 0 {
		return nil
	}
	controllerID = strings.TrimSpace(controllerID)
	controlledID = strings.TrimSpace(controlledID)
	if controllerID == "" || controlledID == "" {
		return nil
	}
	connType = strings.TrimSpace(connType)
	if connType == "" {
		connType = "P2P_UDP"
	}
	event = strings.ToLower(strings.TrimSpace(event))
	if event == "" {
		event = "start"
	}
	// Ensure referenced device IDs exist so FK constraints always succeed.
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_, _ = p.db.ExecContext(ctx, `
		INSERT INTO devices (device_id, user_id, device_name, platform, online_status)
		VALUES ($1, $2, $1, 'Unknown', 1)
		ON CONFLICT (device_id) DO NOTHING
	`, controllerID, userID)
	_, _ = p.db.ExecContext(ctx, `
		INSERT INTO devices (device_id, user_id, device_name, platform, online_status)
		VALUES ($1, $2, $1, 'Unknown', 1)
		ON CONFLICT (device_id) DO NOTHING
	`, controlledID, userID)

	if event == "end" || event == "disconnect" {
		return p.InsertLog(userID, controlledID, "DISCONNECT",
			fmt.Sprintf("结束远控会话: %s -> %s (%s)", controllerID, controlledID, connType))
	}
	if _, err := p.db.ExecContext(ctx, `
		INSERT INTO remote_sessions (controller_id, controlled_id, conn_type, started_at)
		VALUES ($1, $2, $3, NOW())
	`, controllerID, controlledID, connType); err != nil {
		return err
	}
	return p.InsertLog(userID, controllerID, "CONNECT",
		fmt.Sprintf("发起远控会话: %s -> %s (%s)", controllerID, controlledID, connType))
}

func (p *PGStore) InsertLog(userID int64, deviceID, eventType, detail string) error {
	if p == nil || userID <= 0 {
		return nil
	}
	deviceID = strings.TrimSpace(deviceID)
	if deviceID == "" {
		return nil
	}
	if len(detail) > 250 {
		detail = detail[:250]
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_, err := p.db.ExecContext(ctx, `
		INSERT INTO device_logs (user_id, device_id, event_type, event_detail)
		VALUES ($1, $2, $3, $4)
	`, userID, deviceID, strings.TrimSpace(eventType), detail)
	return err
}

func (p *PGStore) TableStats() (map[string]int64, error) {
	if p == nil {
		return nil, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	rows, err := p.db.QueryContext(ctx, `
		SELECT 'users', COUNT(*) FROM users
		UNION ALL SELECT 'devices', COUNT(*) FROM devices
		UNION ALL SELECT 'device_configs', COUNT(*) FROM device_configs
		UNION ALL SELECT 'remote_sessions', COUNT(*) FROM remote_sessions
		UNION ALL SELECT 'device_logs', COUNT(*) FROM device_logs
	`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]int64{}
	for rows.Next() {
		var name string
		var cnt int64
		if err := rows.Scan(&name, &cnt); err != nil {
			return nil, err
		}
		out[name] = cnt
	}
	return out, rows.Err()
}

func (s *DirectoryServer) syncAllToPG() {
	if s.pg == nil {
		return
	}
	s.mu.RLock()
	now := s.nowFunc()
	type snapshotDev struct {
		id, hostname, platform string
		online                 bool
	}
	type snapshotAcc struct {
		username, hash, display string
		devices                 []snapshotDev
	}
	snaps := make([]snapshotAcc, 0, len(s.state.Accounts))
	for accKey, acc := range s.state.Accounts {
		sa := snapshotAcc{
			username: accKey,
			hash:     acc.PasswordHash,
			display:  acc.DisplayName,
		}
		for _, dev := range acc.Devices {
			if dev == nil || strings.TrimSpace(dev.ID) == "" {
				continue
			}
			sa.devices = append(sa.devices, snapshotDev{
				id:       dev.ID,
				hostname: dev.Hostname,
				platform: dev.Platform,
				online:   now-dev.LastSeen <= onlineWindowSeconds,
			})
		}
		snaps = append(snaps, sa)
	}
	s.mu.RUnlock()

	for _, acc := range snaps {
		uid, err := s.pg.EnsureUser(acc.username, acc.hash, acc.display)
		if err != nil {
			log.Printf("pg sync user %s failed: %v", acc.username, err)
			continue
		}
		for _, d := range acc.devices {
			if err := s.pg.UpsertDevice(uid, d.id, d.hostname, d.platform, d.online); err != nil {
				log.Printf("pg sync device %s failed: %v", d.id, err)
			}
		}
	}
}

func (s *DirectoryServer) startOnlineReconciler() {
	if s.pg == nil {
		return
	}
	go func() {
		ticker := time.NewTicker(15 * time.Second)
		defer ticker.Stop()
		for range ticker.C {
			s.reconcileOfflineDevices()
		}
	}()
}

func (s *DirectoryServer) reconcileOfflineDevices() {
	if s.pg == nil {
		return
	}
	type offlineItem struct {
		accKey, hash, display, deviceID string
	}
	var wentOffline []offlineItem

	s.mu.Lock()
	now := s.nowFunc()
	for accKey, acc := range s.state.Accounts {
		for _, dev := range acc.Devices {
			if dev == nil || dev.ID == "" {
				continue
			}
			isOnline := now-dev.LastSeen <= onlineWindowSeconds
			prevOnline := s.lastOnline[dev.ID]
			if !isOnline && prevOnline {
				s.lastOnline[dev.ID] = false
				wentOffline = append(wentOffline, offlineItem{
					accKey:   accKey,
					hash:     acc.PasswordHash,
					display:  acc.DisplayName,
					deviceID: dev.ID,
				})
			}
		}
	}
	s.mu.Unlock()

	for _, item := range wentOffline {
		_ = s.pg.SetDeviceOffline(item.deviceID)
		if uid, err := s.pg.EnsureUser(item.accKey, item.hash, item.display); err == nil {
			_ = s.pg.InsertLog(uid, item.deviceID, "OFFLINE", "设备心跳超时离线")
		}
	}
}
