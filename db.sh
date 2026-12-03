#!/usr/bin/env bash
# 开发和实库测试用的数据库（WSL Debian 的 Docker 里）：PostgreSQL 17、MySQL 8.4。
# 首次运行在 .local/（不提交）生成密码和连接串，之后把参数原样转给 docker compose。
# 项目名和端口都和 easy-query-ts-dev（35432 / 33306）错开，可以同时开。镜像和 easy-query-ts 的一样（同一摘要，本机已有不用再拉）。
#
# 用法（Windows 下前面加 `wsl -d Debian --cd C:\code\basalt -e`；用 -e 不经过 WSL 的 shell，参数里的 $ 不会被提前展开）：
#   bash db.sh up -d --wait     # 启动并等健康检查通过
#   bash db.sh ps | stop | down
#   bash db.sh exec postgres psql -U postgres basalt
#   bash db.sh exec mysql sh -c 'MYSQL_PWD=$MYSQL_ROOT_PASSWORD mysql -uroot basalt'
set -euo pipefail

root=$(cd "$(dirname "$0")" && pwd)
env_file="$root/.local/db.env"

if [[ ! -f $env_file ]]; then
  mkdir -p "$root/.local"
  random() { od -An -N9 -tx1 /dev/urandom | tr -d ' \n'; }
  pg_password="basalt$(random)"
  mysql_password="basalt$(random)"
  cat >"$env_file" <<EOF
BASALT_DEV_PG_PASSWORD=$pg_password
BASALT_DEV_MYSQL_PASSWORD=$mysql_password
# 实库测试读这两个
BASALT_PG_URL=postgres://postgres:$pg_password@127.0.0.1:45432/basalt
BASALT_MYSQL_URL=mysql://root:$mysql_password@127.0.0.1:43306/basalt
EOF
  echo "created $env_file"
fi

exec docker compose -p basalt-dev --env-file "$env_file" -f - "$@" <<'EOF'
services:
  postgres:
    image: postgres:17.11-bookworm@sha256:66aafa11cf15800a3c94763f7e11d1e7b2e37e5e84bc4ce027cb6e1e4bfaf4df
    restart: unless-stopped
    mem_limit: 1g
    environment:
      POSTGRES_USER: postgres
      POSTGRES_PASSWORD: ${BASALT_DEV_PG_PASSWORD}
      POSTGRES_DB: basalt
      TZ: Asia/Shanghai
    ports: ['45432:5432']
    volumes: [postgres-data:/var/lib/postgresql/data]
    healthcheck:
      test: [CMD, pg_isready, -h, 127.0.0.1, -U, postgres]
      interval: 3s
      timeout: 3s
      retries: 20

  mysql:
    image: mysql:8.4.11@sha256:1f8411cc085d2f2f92060fca926746cbf97f87b76c3008e9741ad62e604c4ffa
    restart: unless-stopped
    mem_limit: 1g
    environment:
      MYSQL_ROOT_PASSWORD: ${BASALT_DEV_MYSQL_PASSWORD}
      MYSQL_DATABASE: basalt
      TZ: Asia/Shanghai
    # 自己写协议时先支持 caching_sha2_password（8.4 的默认），不开 mysql_native_password
    command: [--character-set-server=utf8mb4]
    ports: ['43306:3306']
    volumes: [mysql-data:/var/lib/mysql]
    healthcheck:
      test: [CMD-SHELL, 'MYSQL_PWD=$$MYSQL_ROOT_PASSWORD mysql --protocol=TCP -h 127.0.0.1 -u root -e "SELECT 1" >/dev/null']
      interval: 3s
      timeout: 3s
      retries: 40
      start_period: 20s

volumes:
  postgres-data:
  mysql-data:
EOF
