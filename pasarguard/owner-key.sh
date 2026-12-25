#!/usr/bin/env bash
set -Eeuo pipefail

readonly COMPOSE_PROJECT="pasarguard"
readonly PANEL_SERVICE="pasarguard"

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || echo "${BASH_SOURCE[0]:-$0}")"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
readonly SCRIPT_DIR
readonly COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"
COMPOSE_MODE=""

usage() {
  cat <<EOF
用法:
  bash $(basename "$SCRIPT_PATH")

说明:
  在 PasarGuard 面板容器内生成一次性临时密钥（5 分钟内有效，仅可使用一次）。
  打开面板登录页，在 Owner access 中输入该密钥并自行设置所有者用户名与密码。
  Compose 文件: ${COMPOSE_FILE}
EOF
}

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
ok()  { printf '[OK] %s\n' "$*"; }

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  usage
  exit 0
fi
[ "$#" -eq 0 ] || { usage >&2; die "参数错误：该脚本不接受参数"; }

command -v docker >/dev/null 2>&1 || die "未找到 docker 命令"
if docker compose version >/dev/null 2>&1; then
  COMPOSE_MODE="plugin"
elif command -v docker-compose >/dev/null 2>&1 && docker-compose version >/dev/null 2>&1; then
  COMPOSE_MODE="legacy"
else
  die "未找到 docker-compose 命令（docker compose / docker-compose）"
fi
docker info >/dev/null 2>&1 || die "Docker 服务未运行或不可用"
[ -f "$COMPOSE_FILE" ] || die "找不到 Compose 文件：${COMPOSE_FILE}"

compose() {
  if [ "$COMPOSE_MODE" = "plugin" ]; then
    docker compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" "$@"
  else
    docker-compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" "$@"
  fi
}

container_id="$(compose ps -q "$PANEL_SERVICE" 2>/dev/null || true)"
if [ -z "$container_id" ] || [ "$(docker inspect -f '{{.State.Running}}' "$container_id" 2>/dev/null || true)" != "true" ]; then
  die "PasarGuard 面板容器未运行，请先在 ${SCRIPT_DIR} 执行 bash install.sh"
fi

if ! compose exec -T "$PANEL_SERVICE" pasarguard-cli generate-temp-key < /dev/null; then
  die "生成临时密钥失败（容器可能尚未就绪，请稍后重试）"
fi

ok "临时密钥已生成，5 分钟内有效且仅可使用一次"
echo "下一步:"
echo "  1. 建立 SSH 隧道: ssh -N -L <面板端口>:127.0.0.1:<面板端口> root@<服务器IP>"
echo "  2. 浏览器打开 http://127.0.0.1:<面板端口>/dashboard/"
echo "  3. 在 Owner access 中输入上面的 Temp key，选择 Create owner 并设置用户名和密码"
