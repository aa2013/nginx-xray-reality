#!/usr/bin/env bash
set -Eeuo pipefail

readonly COMPOSE_PROJECT="pasarguard"
readonly PANEL_SERVICE="pasarguard"
readonly XRAY_LISTEN_ADDR="127.0.0.1"
readonly LISTEN_PORT=443
readonly NODE_PROTOCOL="grpc"
readonly NODE_NAME="local"
readonly HOST_REMARK="Reality"
readonly GROUP_NAME="Reality"
readonly INBOUND_TAG="VLESS TCP REALITY"

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || echo "${BASH_SOURCE[0]:-$0}")"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
readonly SCRIPT_DIR
readonly COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"
readonly NODE_CERT="${SCRIPT_DIR}/data/node/certs/ssl_cert.pem"
readonly CRED_FILE="/root/pasarguard-reality/credentials.env"
SERVER_ADDR="${SERVER_ADDR:-}"
COMPOSE_MODE=""
PANEL_PORT=""
NODE_PORT=""
API=""
TOKEN=""
TMP_DIR=""

log()  { printf '[*] %s\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

cleanup_tmp() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
  return 0
}

trap cleanup_tmp EXIT

usage() {
  cat <<EOF
用法:
  bash $(basename "$SCRIPT_PATH") <用户名> <密码>

说明:
  用你指定的用户名和密码创建面板所有者账号（已存在则直接登录），然后通过面板接口
  登记 node、新建 Host（端口 ${LISTEN_PORT}）与分组 ${GROUP_NAME}。
  密码只用于本次登录，不会写入磁盘；含特殊字符时请用单引号包裹。
  密码要求：至少 12 位，含至少 2 个大写字母、2 个小写字母、2 个数字和 1 个特殊字符，
  且不能包含用户名或双引号。

可选环境变量:
  SERVER_ADDR    写入 Host 的服务器公网 IPv4（默认自动探测）

完成后:
  面板 Users -> 新增用户 -> 分组选 ${GROUP_NAME} -> 导入该用户的订阅链接
EOF
}

compose() {
  if [ "$COMPOSE_MODE" = "plugin" ]; then
    docker compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" "$@"
  else
    docker-compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" "$@"
  fi
}

detect_compose() {
  command -v docker >/dev/null 2>&1 || die "未找到 docker 命令"
  if docker compose version >/dev/null 2>&1; then
    COMPOSE_MODE="plugin"
  elif command -v docker-compose >/dev/null 2>&1 && docker-compose version >/dev/null 2>&1; then
    COMPOSE_MODE="legacy"
  else
    die "未找到 docker-compose 命令（docker compose / docker-compose）"
  fi
  docker info >/dev/null 2>&1 || die "Docker 服务未运行或不可用"
}

compose_env() {
  sed -n "s/^[[:space:]]*$1:[[:space:]]*\"\{0,1\}\([0-9]\{1,5\}\)\"\{0,1\}[[:space:]]*\$/\1/p" "$COMPOSE_FILE"
}

panel_http_code() {
  curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${API}/dashboard/" 2>/dev/null || true
}

json_eval() {
  python3 -c 'import json, sys; d = json.load(open(sys.argv[1], encoding="utf-8")); print(eval(sys.argv[2], {}, {"d": d}))' "$@"
}

api() {
  local method="$1" path="$2" out="$3" body="${4:-}"
  local args=(-s -o "$out" -w '%{http_code}' --max-time 30 -X "$method")
  if [ -n "$TOKEN" ]; then
    args+=(-H "Authorization: Bearer $TOKEN")
  fi
  if [ -n "$body" ]; then
    args+=(-H 'Content-Type: application/json' --data-binary "@${body}")
  fi
  curl "${args[@]}" "${API}${path}"
}

api_detail() {
  head -c 300 "$1" 2>/dev/null | tr -d '\n'
}

detect_server_addr() {
  local url
  for url in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
    SERVER_ADDR="$(curl -4 -s --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$SERVER_ADDR" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      return 0
    fi
    SERVER_ADDR=""
  done
  return 1
}

ensure_owner() {
  local key code
  key="$(compose exec -T "$PANEL_SERVICE" pasarguard-cli generate-temp-key < /dev/null | sed -n 's/.*Temp key: *\([0-9a-f-]*\).*/\1/p')"
  [ -n "$key" ] || die "生成临时密钥失败（面板可能尚未就绪，请稍后重试）"
  OWNER_KEY="$key" OWNER_USER="$username" OWNER_PASS="$password" python3 -c \
    'import json, os; print(json.dumps({"key": os.environ["OWNER_KEY"], "username": os.environ["OWNER_USER"], "password": os.environ["OWNER_PASS"]}))' \
    > "$TMP_DIR/owner.json"
  chmod 600 "$TMP_DIR/owner.json"
  code="$(api POST /api/setup/owner "$TMP_DIR/owner.out" "$TMP_DIR/owner.json")"
  rm -f "$TMP_DIR/owner.json"
  case "$code" in
    201) ok "所有者账号 ${username} 已创建" ;;
    409) log "所有者账号已存在，改用提供的账号密码登录" ;;
    *)
      printf '[ERROR] 创建所有者失败（HTTP %s）：%s\n' "$code" "$(api_detail "$TMP_DIR/owner.out")" >&2
      die "请检查用户名与密码是否符合面板要求（密码至少 12 位，含至少 2 个大写字母、2 个小写字母、2 个数字和 1 个特殊字符，且不能包含用户名或双引号）"
      ;;
  esac
}

login() {
  local code
  code="$(curl -s -o "$TMP_DIR/token.json" -w '%{http_code}' --max-time 30 -X POST "$API/api/admin/token" \
    --data-urlencode "username=${username}" --data-urlencode "password=${password}")"
  [ "$code" = 200 ] || die "登录失败（HTTP ${code}）：所有者已存在，且与提供的用户名或密码不匹配"
  TOKEN="$(json_eval "$TMP_DIR/token.json" 'd["access_token"]')"
  [ -n "$TOKEN" ] || die "登录响应异常"
  rm -f "$TMP_DIR/token.json"
}

ensure_node() {
  local code node_id status i
  code="$(api GET /api/nodes "$TMP_DIR/nodes.json")"
  [ "$code" = 200 ] || die "读取 node 列表失败（HTTP ${code}）：$(api_detail "$TMP_DIR/nodes.json")"
  node_id="$(json_eval "$TMP_DIR/nodes.json" "next((n[\"id\"] for n in d.get(\"nodes\", []) if n.get(\"name\") == \"$NODE_NAME\"), \"\")")"
  if [ -z "$node_id" ]; then
    local node_key
    node_key="$(sed -n "s/^PG_NODE_API_KEY='\(.*\)'$/\1/p" "$CRED_FILE")"
    if [ -z "$node_key" ] || [ ! -s "$NODE_CERT" ]; then
      die "找不到 node API Key 或证书，请先执行 bash install.sh"
    fi
    NODE_KEY="$node_key" NODE_CERT_PATH="$NODE_CERT" NODE_PORT_V="$NODE_PORT" NODE_PROTOCOL_V="$NODE_PROTOCOL" \
      NODE_NAME_V="$NODE_NAME" python3 -c \
      'import json, os
env = os.environ
print(json.dumps({"name": env["NODE_NAME_V"], "address": "127.0.0.1", "port": int(env["NODE_PORT_V"]), "api_port": 62051,
                  "usage_coefficient": 1, "connection_type": env["NODE_PROTOCOL_V"],
                  "server_ca": open(env["NODE_CERT_PATH"], encoding="utf-8").read().strip(),
                  "keep_alive": 60, "core_config_id": 1, "api_key": env["NODE_KEY"]}))' \
      > "$TMP_DIR/node.json"
    chmod 600 "$TMP_DIR/node.json"
    code="$(api POST /api/node "$TMP_DIR/node.out" "$TMP_DIR/node.json")"
    rm -f "$TMP_DIR/node.json"
    [ "$code" = 201 ] || die "登记 node 失败（HTTP ${code}）：$(api_detail "$TMP_DIR/node.out")"
    node_id="$(json_eval "$TMP_DIR/node.out" 'd["id"]')"
    ok "node 已登记：${XRAY_LISTEN_ADDR}:${NODE_PORT}（${NODE_PROTOCOL}）"
  else
    log "node ${NODE_NAME} 已登记，跳过"
  fi

  status=""
  for i in $(seq 1 60); do
    code="$(api GET "/api/node/${node_id}" "$TMP_DIR/node.out")"
    status="$(json_eval "$TMP_DIR/node.out" 'd.get("status", "")')"
    if [ "$status" = connected ]; then
      break
    fi
    sleep 1
  done
  if [ "$status" != connected ]; then
    die "node 未连接（状态 ${status:-未知}）：$(json_eval "$TMP_DIR/node.out" 'd.get("message", "")')"
  fi
  ok "node 已连接：Xray $(json_eval "$TMP_DIR/node.out" 'd.get("xray_version", "")')"
}

ensure_host() {
  local code
  code="$(api GET /api/hosts "$TMP_DIR/hosts.json")"
  [ "$code" = 200 ] || die "读取 Host 列表失败（HTTP ${code}）：$(api_detail "$TMP_DIR/hosts.json")"
  if [ -n "$(json_eval "$TMP_DIR/hosts.json" "next((1 for h in d if h.get(\"inbound_tag\") == \"$INBOUND_TAG\" and not h.get(\"is_disabled\")), \"\")")" ]; then
    log "已有可用的 ${INBOUND_TAG} Host，跳过"
    return 0
  fi
  HOST_REMARK_V="$HOST_REMARK" HOST_ADDR="$SERVER_ADDR" INBOUND_TAG_V="$INBOUND_TAG" LISTEN_PORT_V="$LISTEN_PORT" python3 -c \
    'import json, os
print(json.dumps({"remark": os.environ["HOST_REMARK_V"], "address": [os.environ["HOST_ADDR"]],
                  "inbound_tag": os.environ["INBOUND_TAG_V"], "port": int(os.environ["LISTEN_PORT_V"]), "priority": 1}))' \
    > "$TMP_DIR/host.json"
  code="$(api POST /api/host/ "$TMP_DIR/host.out" "$TMP_DIR/host.json")"
  [ "$code" = 201 ] || die "新建 Host 失败（HTTP ${code}）：$(api_detail "$TMP_DIR/host.out")"
  ok "Host 已新建：${SERVER_ADDR}:${LISTEN_PORT}（${INBOUND_TAG}）"
}

ensure_group() {
  local code
  code="$(api GET /api/groups "$TMP_DIR/groups.json")"
  [ "$code" = 200 ] || die "读取分组列表失败（HTTP ${code}）：$(api_detail "$TMP_DIR/groups.json")"
  if [ -n "$(json_eval "$TMP_DIR/groups.json" "next((1 for g in d.get(\"groups\", []) if \"$INBOUND_TAG\" in (g.get(\"inbound_tags\") or [])), \"\")")" ]; then
    log "已有包含 ${INBOUND_TAG} 的分组，跳过"
    return 0
  fi
  GROUP_NAME_V="$GROUP_NAME" INBOUND_TAG_V="$INBOUND_TAG" python3 -c \
    'import json, os
print(json.dumps({"name": os.environ["GROUP_NAME_V"], "inbound_tags": [os.environ["INBOUND_TAG_V"]]}))' \
    > "$TMP_DIR/group.json"
  code="$(api POST /api/group "$TMP_DIR/group.out" "$TMP_DIR/group.json")"
  [ "$code" = 201 ] || die "新建分组失败（HTTP ${code}）：$(api_detail "$TMP_DIR/group.out")"
  ok "分组已新建：${GROUP_NAME}（${INBOUND_TAG}）"
}

main() {
  local username password code i
  if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    usage
    exit 0
  fi
  if [ "$#" -ne 2 ]; then
    usage >&2
    die "参数错误：需要用户名和密码两个参数"
  fi
  username="$1"
  password="$2"
  [ -n "$username" ] || die "用户名不能为空"
  [ -n "$password" ] || die "密码不能为空"
  [[ "$password" != *$'\n'* ]] || die "密码不能包含换行符"

  local c
  for c in curl python3 sed; do
    command -v "$c" >/dev/null 2>&1 || die "缺少必需命令：${c}"
  done
  detect_compose
  [ -f "$COMPOSE_FILE" ] || die "找不到 Compose 文件：${COMPOSE_FILE}，请先执行 bash install.sh"
  [ -f "$CRED_FILE" ] || die "找不到凭据文件：${CRED_FILE}，请先执行 bash install.sh"

  PANEL_PORT="$(compose_env UVICORN_PORT)"
  NODE_PORT="$(compose_env SERVICE_PORT)"
  if [ -z "$PANEL_PORT" ] || [ -z "$NODE_PORT" ]; then
    die "无法从 ${COMPOSE_FILE} 读取面板或 node 端口"
  fi
  API="http://127.0.0.1:${PANEL_PORT}"

  code=""
  for i in $(seq 1 60); do
    code="$(panel_http_code)"
    case "$code" in 200|301|302|307|308) break ;; esac
    sleep 1
  done
  case "$code" in
    200|301|302|307|308) ;;
    *) die "面板未就绪（HTTP ${code:-无响应}），请确认容器运行正常后再试" ;;
  esac

  if [ -z "$SERVER_ADDR" ]; then
    detect_server_addr || die "无法自动探测服务器公网 IPv4，请通过环境变量 SERVER_ADDR 指定后重试"
    ok "服务器公网地址：${SERVER_ADDR}（可用 SERVER_ADDR 覆盖）"
  fi

  TMP_DIR="$(mktemp -d)"
  chmod 700 "$TMP_DIR"

  ensure_owner
  login
  ensure_node
  ensure_host
  ensure_group

  echo
  echo "==================== 面板初始化完成 ===================="
  echo "所有者账号 : ${username}"
  echo "node       : 已连接（${XRAY_LISTEN_ADDR}:${NODE_PORT}）"
  echo "Host       : ${SERVER_ADDR}:${LISTEN_PORT}"
  echo "分组       : ${GROUP_NAME}"
  echo "下一步     : SSH 隧道进入面板 -> Users 新增用户 -> 分组选 ${GROUP_NAME} -> 导入该用户的订阅链接"
  echo "========================================================"
}

main "$@"
