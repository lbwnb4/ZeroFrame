# 零帧远控（ZeroFrame）独立数据库部署说明

本目录为**完全独立的 PostgreSQL 16（`postgres:16-alpine`）数据库部署包**，使用独立容器 `zeroframe-postgres`、独立数据目录 `./pgdata` 与独立端口 `127.0.0.1:5433`，避免与宿主机已有数据库服务冲突。

## 表结构清单（数据库：`zeroframe_db`，共 5 表 × 5 字段）

1. `users`（用户表）：`user_id`, `username`, `password_hash`, `nickname`, `created_at`
2. `devices`（设备表）：`device_id`, `user_id`, `device_name`, `platform`, `online_status`
3. `device_configs`（设备配置表）：`config_id`, `device_id`, `access_mode`, `default_fps`, `default_codec`
4. `remote_sessions`（远控会话表）：`session_id`, `controller_id`, `controlled_id`, `conn_type`, `started_at`
5. `device_logs`（操作日志表）：`log_id`, `user_id`, `device_id`, `event_type`, `event_detail`

## 连接方式（Navicat / DBeaver）
- **SSH 隧道**：主机 `<your-server-ip>`，端口 `22`，用户 `<your-ssh-user>`
- **PostgreSQL**：主机 `127.0.0.1`，端口 `5433`，数据库 `zeroframe_db`，用户名 `zeroframe`（密码见服务器 `/opt/zeroframe-db/.env`）

## 卸载 / 清理
```bash
cd /opt/zeroframe-db && docker compose down
```
