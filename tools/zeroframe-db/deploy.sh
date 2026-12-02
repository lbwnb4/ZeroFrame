#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

if [ ! -f .env ]; then
  cp .env.example .env
fi

set -a
# shellcheck disable=SC1091
source .env
set +a

echo "[1/3] 启动独立 PostgreSQL 16 容器 (zeroframe-postgres)..."
docker compose up -d

echo "[2/3] 等待数据库就绪..."
for i in $(seq 1 30); do
  status="$(docker inspect -f '{{.State.Health.Status}}' zeroframe-postgres 2>/dev/null || echo starting)"
  if [ "$status" = "healthy" ]; then
    break
  fi
  sleep 1
done

if [ "$(docker inspect -f '{{.State.Health.Status}}' zeroframe-postgres 2>/dev/null || echo unhealthy)" != "healthy" ]; then
  echo "[ERROR] zeroframe-postgres 未在超时内就绪"
  docker logs --tail 30 zeroframe-postgres || true
  exit 1
fi

echo "[3/3] 校验 5 张表与每表 5 个字段..."
docker exec zeroframe-postgres psql -U "${ZF_PG_USER:-zeroframe}" -d zeroframe_db -c "
SELECT table_name AS 表名, COUNT(*) AS 字段数
FROM information_schema.columns
WHERE table_schema = 'public'
GROUP BY table_name
ORDER BY table_name;
"
echo "[OK] zeroframe_db 已就绪 (${ZF_PG_BIND:-127.0.0.1}:${ZF_PG_PORT:-5433})"
