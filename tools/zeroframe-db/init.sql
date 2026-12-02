-- ZeroFrame (零帧远控) 独立数据库初始化脚本 (PostgreSQL 16)
-- 设计规范：运行在完全独立的容器 zeroframe-postgres (端口 5433)，不触碰原有业务数据库
-- 表结构：共 5 张表，每张表精确 5 个字段，符合第三范式 (3NF)

-- ============================================================
-- 1. 用户表 (users) - 5 个字段
-- ============================================================
CREATE TABLE IF NOT EXISTS users (
  user_id       BIGSERIAL    PRIMARY KEY,
  username      VARCHAR(64)  NOT NULL UNIQUE,
  password_hash VARCHAR(128) NOT NULL,
  nickname      VARCHAR(64)  NOT NULL,
  created_at    TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  users               IS '零帧远控用户表';
COMMENT ON COLUMN users.user_id       IS '用户唯一ID';
COMMENT ON COLUMN users.username      IS '登录账号名';
COMMENT ON COLUMN users.password_hash IS '密码哈希值';
COMMENT ON COLUMN users.nickname      IS '显示昵称';
COMMENT ON COLUMN users.created_at    IS '注册时间';

-- ============================================================
-- 2. 设备表 (devices) - 5 个字段
-- ============================================================
CREATE TABLE IF NOT EXISTS devices (
  device_id     VARCHAR(32)  PRIMARY KEY,
  user_id       BIGINT       NOT NULL REFERENCES users(user_id) ON DELETE CASCADE ON UPDATE CASCADE,
  device_name   VARCHAR(100) NOT NULL,
  platform      VARCHAR(32)  NOT NULL,
  online_status SMALLINT     NOT NULL DEFAULT 0 CHECK (online_status IN (0, 1))
);

CREATE INDEX IF NOT EXISTS idx_devices_user_id ON devices(user_id);

COMMENT ON TABLE  devices               IS '同账户绑定设备表';
COMMENT ON COLUMN devices.device_id     IS '8位远控设备ID';
COMMENT ON COLUMN devices.user_id       IS '所属用户ID';
COMMENT ON COLUMN devices.device_name   IS '设备主机名或备注名';
COMMENT ON COLUMN devices.platform      IS '系统平台(Windows/Android)';
COMMENT ON COLUMN devices.online_status IS '在线状态(1在线/0离线)';

-- ============================================================
-- 3. 设备配置表 (device_configs) - 5 个字段
-- ============================================================
CREATE TABLE IF NOT EXISTS device_configs (
  config_id     BIGSERIAL   PRIMARY KEY,
  device_id     VARCHAR(32) NOT NULL UNIQUE REFERENCES devices(device_id) ON DELETE CASCADE ON UPDATE CASCADE,
  access_mode   VARCHAR(32) NOT NULL DEFAULT 'account_direct',
  default_fps   INTEGER     NOT NULL DEFAULT 120,
  default_codec VARCHAR(16) NOT NULL DEFAULT 'auto'
);

COMMENT ON TABLE  device_configs               IS '设备远控策略与画质配置表';
COMMENT ON COLUMN device_configs.config_id     IS '配置记录ID';
COMMENT ON COLUMN device_configs.device_id     IS '关联设备ID';
COMMENT ON COLUMN device_configs.access_mode   IS '鉴权方式(account_direct/custom_password/host_consent)';
COMMENT ON COLUMN device_configs.default_fps   IS '默认目标帧率(FPS)';
COMMENT ON COLUMN device_configs.default_codec IS '默认视频编码(auto/h265/h264/vp9/av1)';

-- ============================================================
-- 4. 远程控制会话记录表 (remote_sessions) - 5 个字段
-- ============================================================
CREATE TABLE IF NOT EXISTS remote_sessions (
  session_id    BIGSERIAL   PRIMARY KEY,
  controller_id VARCHAR(32) NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE ON UPDATE CASCADE,
  controlled_id VARCHAR(32) NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE ON UPDATE CASCADE,
  conn_type     VARCHAR(16) NOT NULL DEFAULT 'P2P_UDP',
  started_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_sessions_controller ON remote_sessions(controller_id);
CREATE INDEX IF NOT EXISTS idx_sessions_controlled_time ON remote_sessions(controlled_id, started_at DESC);

COMMENT ON TABLE  remote_sessions               IS '远程控制会话历史表';
COMMENT ON COLUMN remote_sessions.session_id    IS '会话记录ID';
COMMENT ON COLUMN remote_sessions.controller_id IS '主控端设备ID';
COMMENT ON COLUMN remote_sessions.controlled_id IS '被控端设备ID';
COMMENT ON COLUMN remote_sessions.conn_type     IS '连接通路(P2P_UDP/RELAY_TCP/RELAY_UDP)';
COMMENT ON COLUMN remote_sessions.started_at    IS '会话开始时间';

-- ============================================================
-- 5. 操作与事件日志表 (device_logs) - 5 个字段
-- ============================================================
CREATE TABLE IF NOT EXISTS device_logs (
  log_id       BIGSERIAL    PRIMARY KEY,
  user_id      BIGINT       NOT NULL REFERENCES users(user_id) ON DELETE CASCADE ON UPDATE CASCADE,
  device_id    VARCHAR(32)  NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE ON UPDATE CASCADE,
  event_type   VARCHAR(32)  NOT NULL,
  event_detail VARCHAR(255) NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_logs_user_id ON device_logs(user_id);
CREATE INDEX IF NOT EXISTS idx_logs_device_id ON device_logs(device_id);

COMMENT ON TABLE  device_logs              IS '设备操作与连接审计日志表';
COMMENT ON COLUMN device_logs.log_id       IS '日志唯一ID';
COMMENT ON COLUMN device_logs.user_id      IS '关联用户ID';
COMMENT ON COLUMN device_logs.device_id    IS '关联设备ID';
COMMENT ON COLUMN device_logs.event_type   IS '事件类型(LOGIN/ONLINE/OFFLINE/CONNECT/DISCONNECT)';
COMMENT ON COLUMN device_logs.event_detail IS '事件详情描述';

-- ============================================================
-- 初始示例数据（方便部署后直接查表验证）
-- ============================================================
INSERT INTO users (username, password_hash, nickname)
VALUES ('demo', 'sha256:demo_hash_placeholder', '示例账号')
ON CONFLICT (username) DO NOTHING;

INSERT INTO devices (device_id, user_id, device_name, platform, online_status)
SELECT '10000001', user_id, 'Demo-Windows-PC', 'Windows', 1 FROM users WHERE username = 'demo'
ON CONFLICT (device_id) DO NOTHING;

INSERT INTO devices (device_id, user_id, device_name, platform, online_status)
SELECT '10000002', user_id, 'Demo-Android-Phone', 'Android', 1 FROM users WHERE username = 'demo'
ON CONFLICT (device_id) DO NOTHING;

INSERT INTO device_configs (device_id, access_mode, default_fps, default_codec)
VALUES
  ('10000001', 'account_direct', 120, 'h265'),
  ('10000002', 'account_direct', 60, 'auto')
ON CONFLICT (device_id) DO NOTHING;

INSERT INTO remote_sessions (controller_id, controlled_id, conn_type)
SELECT '10000002', '10000001', 'P2P_UDP'
WHERE NOT EXISTS (SELECT 1 FROM remote_sessions LIMIT 1);

INSERT INTO device_logs (user_id, device_id, event_type, event_detail)
SELECT user_id, '10000001', 'ONLINE', 'Windows 被控端上线并完成云端登记'
FROM users WHERE username = 'demo'
AND NOT EXISTS (SELECT 1 FROM device_logs LIMIT 1);
