package main

import (
	"context"
	"database/sql"
	"strings"
	"time"

	_ "github.com/lib/pq"
)

type AnalyticsStore struct {
	db *sql.DB
}

type UserRow struct {
	UserID       int64  `json:"user_id"`
	Username     string `json:"username"`
	Nickname     string `json:"nickname"`
	CreatedAt    string `json:"created_at"`
	DeviceCount  int    `json:"device_count"`
	OnlineCount  int    `json:"online_count"`
	SessionCount int    `json:"session_count"`
}

type DeviceRow struct {
	DeviceID     string `json:"device_id"`
	UserID       int64  `json:"user_id"`
	Username     string `json:"username"`
	DeviceName   string `json:"device_name"`
	Platform     string `json:"platform"`
	OnlineStatus int    `json:"online_status"`
	AccessMode   string `json:"access_mode"`
	DefaultFPS   int    `json:"default_fps"`
	DefaultCodec string `json:"default_codec"`
}

type SessionRow struct {
	SessionID    int64  `json:"session_id"`
	ControllerID string `json:"controller_id"`
	ControlledID string `json:"controlled_id"`
	ConnType     string `json:"conn_type"`
	StartedAt    string `json:"started_at"`
}

type LogRow struct {
	LogID       int64  `json:"log_id"`
	UserID      int64  `json:"user_id"`
	Username    string `json:"username"`
	DeviceID    string `json:"device_id"`
	EventType   string `json:"event_type"`
	EventDetail string `json:"event_detail"`
}

type DBOverview struct {
	Connected       bool           `json:"connected"`
	TotalUsers      int            `json:"total_users"`
	TotalDevices    int            `json:"total_devices"`
	OnlineDevices   int            `json:"online_devices"`
	TotalSessions   int            `json:"total_sessions"`
	TodaySessions   int            `json:"today_sessions"`
	TotalLogs       int            `json:"total_logs"`
	PlatformCounts  map[string]int `json:"platform_counts"`
	ConnTypeCounts  map[string]int `json:"conn_type_counts"`
	Users           []UserRow      `json:"users"`
	Devices         []DeviceRow    `json:"devices"`
	RecentSessions  []SessionRow   `json:"recent_sessions"`
	RecentLogs      []LogRow       `json:"recent_logs"`
}

func OpenAnalyticsStore(dsn string) (*AnalyticsStore, error) {
	dsn = strings.TrimSpace(dsn)
	if dsn == "" {
		return nil, nil
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(6)
	db.SetMaxIdleConns(2)
	db.SetConnMaxLifetime(10 * time.Minute)
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	return &AnalyticsStore{db: db}, nil
}

func (s *AnalyticsStore) Close() {
	if s != nil && s.db != nil {
		_ = s.db.Close()
	}
}

func (s *AnalyticsStore) FetchOverview() DBOverview {
	out := DBOverview{
		PlatformCounts: map[string]int{},
		ConnTypeCounts: map[string]int{},
		Users:          []UserRow{},
		Devices:        []DeviceRow{},
		RecentSessions: []SessionRow{},
		RecentLogs:     []LogRow{},
	}
	if s == nil || s.db == nil {
		return out
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	if err := s.db.PingContext(ctx); err != nil {
		return out
	}
	out.Connected = true

	_ = s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM users`).Scan(&out.TotalUsers)
	_ = s.db.QueryRowContext(ctx, `SELECT COUNT(*), COALESCE(SUM(CASE WHEN online_status = 1 THEN 1 ELSE 0 END), 0) FROM devices`).Scan(&out.TotalDevices, &out.OnlineDevices)
	_ = s.db.QueryRowContext(ctx, `SELECT COUNT(*), COALESCE(SUM(CASE WHEN started_at >= date_trunc('day', NOW()) THEN 1 ELSE 0 END), 0) FROM remote_sessions`).Scan(&out.TotalSessions, &out.TodaySessions)
	_ = s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM device_logs`).Scan(&out.TotalLogs)

	if rows, err := s.db.QueryContext(ctx, `SELECT platform, COUNT(*) FROM devices GROUP BY platform`); err == nil {
		for rows.Next() {
			var p string
			var cnt int
			if rows.Scan(&p, &cnt) == nil {
				out.PlatformCounts[p] = cnt
			}
		}
		rows.Close()
	}

	if rows, err := s.db.QueryContext(ctx, `SELECT conn_type, COUNT(*) FROM remote_sessions GROUP BY conn_type`); err == nil {
		for rows.Next() {
			var ct string
			var cnt int
			if rows.Scan(&ct, &cnt) == nil {
				out.ConnTypeCounts[ct] = cnt
			}
		}
		rows.Close()
	}

	if rows, err := s.db.QueryContext(ctx, `
		SELECT u.user_id, u.username, u.nickname, to_char(u.created_at AT TIME ZONE 'Asia/Shanghai', 'YYYY-MM-DD HH24:MI'),
		       COUNT(DISTINCT d.device_id) AS dev_cnt,
		       COALESCE(SUM(CASE WHEN d.online_status = 1 THEN 1 ELSE 0 END), 0) AS on_cnt,
		       (SELECT COUNT(*) FROM remote_sessions rs
		        WHERE rs.controller_id IN (SELECT device_id FROM devices WHERE user_id = u.user_id)
		           OR rs.controlled_id IN (SELECT device_id FROM devices WHERE user_id = u.user_id)) AS sess_cnt
		FROM users u
		LEFT JOIN devices d ON d.user_id = u.user_id
		GROUP BY u.user_id, u.username, u.nickname, u.created_at
		ORDER BY u.user_id DESC
		LIMIT 200
	`); err == nil {
		for rows.Next() {
			var r UserRow
			if rows.Scan(&r.UserID, &r.Username, &r.Nickname, &r.CreatedAt, &r.DeviceCount, &r.OnlineCount, &r.SessionCount) == nil {
				out.Users = append(out.Users, r)
			}
		}
		rows.Close()
	}

	if rows, err := s.db.QueryContext(ctx, `
		SELECT d.device_id, d.user_id, COALESCE(u.username, ''), d.device_name, d.platform, d.online_status,
		       COALESCE(c.access_mode, 'account_direct'), COALESCE(c.default_fps, 120), COALESCE(c.default_codec, 'auto')
		FROM devices d
		LEFT JOIN users u ON u.user_id = d.user_id
		LEFT JOIN device_configs c ON c.device_id = d.device_id
		ORDER BY d.online_status DESC, d.device_id ASC
		LIMIT 300
	`); err == nil {
		for rows.Next() {
			var r DeviceRow
			if rows.Scan(&r.DeviceID, &r.UserID, &r.Username, &r.DeviceName, &r.Platform, &r.OnlineStatus, &r.AccessMode, &r.DefaultFPS, &r.DefaultCodec) == nil {
				out.Devices = append(out.Devices, r)
			}
		}
		rows.Close()
	}

	if rows, err := s.db.QueryContext(ctx, `
		SELECT session_id, controller_id, controlled_id, conn_type,
		       to_char(started_at AT TIME ZONE 'Asia/Shanghai', 'YYYY-MM-DD HH24:MI:SS')
		FROM remote_sessions
		ORDER BY session_id DESC
		LIMIT 80
	`); err == nil {
		for rows.Next() {
			var r SessionRow
			if rows.Scan(&r.SessionID, &r.ControllerID, &r.ControlledID, &r.ConnType, &r.StartedAt) == nil {
				out.RecentSessions = append(out.RecentSessions, r)
			}
		}
		rows.Close()
	}

	if rows, err := s.db.QueryContext(ctx, `
		SELECT l.log_id, l.user_id, COALESCE(u.username, ''), l.device_id, l.event_type, l.event_detail
		FROM device_logs l
		LEFT JOIN users u ON u.user_id = l.user_id
		ORDER BY l.log_id DESC
		LIMIT 100
	`); err == nil {
		for rows.Next() {
			var r LogRow
			if rows.Scan(&r.LogID, &r.UserID, &r.Username, &r.DeviceID, &r.EventType, &r.EventDetail) == nil {
				out.RecentLogs = append(out.RecentLogs, r)
			}
		}
		rows.Close()
	}

	return out
}
