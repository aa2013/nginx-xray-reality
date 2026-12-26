#!/usr/bin/env bash
set -Eeuo pipefail

readonly LISTEN_PORT=443
readonly XRAY_PORT=1443
readonly FALLBACK_PORT=8443
readonly RELAY_PORT=8444
readonly XRAY_LISTEN_ADDR="127.0.0.1"
readonly DEFAULT_SNI="www.microsoft.com"
readonly DEFAULT_PANEL_PORT="8888"
readonly DEFAULT_NODE_PORT="62050"
readonly DEFAULT_PANEL_IMAGE="pasarguard/panel:v5.6.0"
readonly DEFAULT_NODE_IMAGE="pasarguard/node:v0.5.7"
readonly STREAM_CONF_NAME="reality-sni.conf"
readonly COMPOSE_PROJECT="pasarguard"
readonly PANEL_SERVICE="pasarguard"
readonly NODE_SERVICE="node"
readonly INBOUND_TAG="VLESS TCP REALITY"
readonly VLESS_FLOW="xtls-rprx-vision"
readonly NODE_PROTOCOL="grpc"

readonly STATE_DIR="/root/pasarguard-reality"
readonly BACKUP_DIR="${STATE_DIR}/backup"
readonly BACKUP_FILES="${BACKUP_DIR}/files"
readonly MANIFEST="${BACKUP_DIR}/manifest.tsv"
readonly CRED_FILE="${STATE_DIR}/credentials.env"

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || echo "${BASH_SOURCE[0]:-$0}")"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
readonly SCRIPT_DIR
readonly COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"
readonly PANEL_DATA_DIR="${SCRIPT_DIR}/data/panel"
readonly NODE_DATA_DIR="${SCRIPT_DIR}/data/node"
readonly XRAY_CONFIG="${PANEL_DATA_DIR}/xray_config.json"
readonly PANEL_DB="${PANEL_DATA_DIR}/db.sqlite3"
readonly NODE_CERT_DIR="${NODE_DATA_DIR}/certs"
readonly NODE_CERT="${NODE_CERT_DIR}/ssl_cert.pem"
readonly NODE_KEY="${NODE_CERT_DIR}/ssl_key.pem"

REALITY_SNI="${REALITY_SNI:-}"
REALITY_DEST=""
PANEL_PORT="${PANEL_PORT:-$DEFAULT_PANEL_PORT}"
NODE_PORT="${NODE_PORT:-$DEFAULT_NODE_PORT}"
PANEL_IMAGE="${PANEL_IMAGE:-$DEFAULT_PANEL_IMAGE}"
NODE_IMAGE="${NODE_IMAGE:-$DEFAULT_NODE_IMAGE}"
COMPOSE_MODE=""
NGINX_BIN=""
NGINX_CONF=""
STREAM_DIR=""
STREAM_CONF=""
NGINX_REALIP=0
PRIVATE_KEY=""
SHORT_ID=""
NODE_API_KEY=""
CURRENT_STAGE="初始化"
TMP_DIRS=()
MIGRATED_FILES=()
MIGRATED_INFO=()
MIGRATED_LISTEN_COUNT=0
QUIC_LISTEN_COUNT=0
NGINX_CONF_CHANGED=0
XRAY_READY=0
DB_FRESH=0
RUN_MODE="install"
UNDO_DIR=""
UNDO_SLOTS=()
NGINX_APPLIED=0

log()  { printf '[*] %s\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

cleanup_tmp() {
  local d
  if [ "${#TMP_DIRS[@]}" -gt 0 ]; then
    for d in "${TMP_DIRS[@]}"; do
      if [ -n "$d" ]; then
        rm -rf "$d"
      fi
    done
  fi
  return 0
}

on_err() {
  local rc=$?
  printf '\n[ERROR] %s（第 %s 行）有命令失败，退出码 %s，阶段：%s\n' "${FUNCNAME[1]:-main}" "${BASH_LINENO[0]:-?}" "$rc" "$CURRENT_STAGE" >&2
  if [ "$RUN_MODE" = "migrate" ]; then
    if undo_site_migration; then
      printf '[ERROR] 已还原本次迁移前的 Nginx 配置，修正上述问题后可重新执行：bash %s --migrate\n' "$SCRIPT_PATH" >&2
    else
      printf '[ERROR] 修正上述问题后可重新执行：bash %s --migrate\n' "$SCRIPT_PATH" >&2
    fi
  else
    printf '[ERROR] 如需恢复到安装前状态：bash %s --rollback\n' "$SCRIPT_PATH" >&2
  fi
}

trap 'on_err' ERR
trap cleanup_tmp EXIT

usage() {
  cat <<EOF
用法:
  bash $(basename "$SCRIPT_PATH")               部署 / 幂等重跑（Nginx stream + PasarGuard）
  bash $(basename "$SCRIPT_PATH") --migrate     只迁移 / 修正 Nginx 站点（需已部署，不改动 PasarGuard 与 Xray，不需要 Docker）
  bash $(basename "$SCRIPT_PATH") --rollback    回滚到首次运行前的状态
  bash $(basename "$SCRIPT_PATH") --help        显示本帮助

--migrate 用于部署之后：面板新建了 HTTPS 站点、重新保存站点设置把 listen 443 或按端口判断 HTTPS 的写法写回、
或 nginx.conf 丢了 stream include 时执行。只补回 stream include、迁移站点并校验生效；失败时只还原本次改动。

可选环境变量:
  REALITY_SNI    伪装域名（默认 ${DEFAULT_SNI}）
  PANEL_PORT     面板本地端口（默认 ${DEFAULT_PANEL_PORT}）
  NODE_PORT      node 本地管理端口（默认 ${DEFAULT_NODE_PORT}）
  PANEL_IMAGE    面板镜像（默认 ${DEFAULT_PANEL_IMAGE}）
  NODE_IMAGE     node 镜像（默认 ${DEFAULT_NODE_IMAGE}）

初始化面板:
  bash setup-panel.sh <用户名> <密码>   用你指定的账号创建所有者，并自动登记 node、Host 与分组
  bash owner-key.sh                    或者：生成一次性临时密钥，在面板登录页手动创建所有者

依赖:
  - root 权限
  - docker 与 docker compose（或 docker-compose）命令
  - 已安装 Nginx，且带 --with-stream 与 --with-stream_ssl_preread_module

部署结果:
  - PasarGuard 面板（Docker Compose，network_mode: host，SQLite）与 node（运行 Xray）
  - 面板仅监听 ${XRAY_LISTEN_ADDR}:${PANEL_PORT}，node 管理接口仅监听 ${XRAY_LISTEN_ADDR}:${NODE_PORT}
  - Xray VLESS+Reality 监听 ${XRAY_LISTEN_ADDR}:${XRAY_PORT}（仅回环，在面板注册 node 后启动）
  - Nginx stream 监听 :${LISTEN_PORT}：SNI=${REALITY_SNI:-$DEFAULT_SNI} -> Xray；其余 SNI/无 SNI -> 127.0.0.1:${FALLBACK_PORT}
  - 原 HTTPS 站点 listen 443 迁移为 listen 127.0.0.1:${FALLBACK_PORT}（经 PROXY protocol 保留访客真实 IP），QUIC(HTTP/3) 监听保持 ${LISTEN_PORT}/udp 直连
  - 站点内按端口 ${LISTEN_PORT} 判断 HTTPS、X-Forwarded-Port 与自动跳转带端口的写法随监听迁移同步修正
  - Xray 配置: ${XRAY_CONFIG}
  - 备份目录: ${BACKUP_DIR}
EOF
}

manifest_action() {
  [ -f "$MANIFEST" ] || return 0
  awk -F'\t' -v p="$1" '$2 == p { print $1; exit }' "$MANIFEST"
}

manifest_has() {
  [ -n "$(manifest_action "$1")" ]
}

backup_path() {
  local path="$1"
  manifest_has "$path" && return 0
  mkdir -p "$BACKUP_FILES"
  if [ -e "$path" ] || [ -L "$path" ]; then
    local dest="${BACKUP_FILES}${path}"
    mkdir -p "$(dirname "$dest")"
    cp -a "$path" "$dest"
    printf 'MODIFIED\t%s\n' "$path" >> "$MANIFEST"
  else
    printf 'CREATED\t%s\n' "$path" >> "$MANIFEST"
  fi
}

compose() {
  if [ "$COMPOSE_MODE" = "plugin" ]; then
    docker compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" "$@"
  elif [ "$COMPOSE_MODE" = "legacy" ]; then
    docker-compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" "$@"
  else
    die "Docker Compose 不可用"
  fi
}

service_running() {
  local id
  id="$(compose ps -q "$1" 2>/dev/null || true)"
  if [ -n "$id" ] && [ "$(docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null || true)" = "true" ]; then
    return 0
  fi
  return 1
}

detect_compose() {
  CURRENT_STAGE="检查 Docker Compose"
  command -v docker >/dev/null 2>&1 || die "未找到 docker 命令，请先安装 Docker"
  if docker compose version >/dev/null 2>&1; then
    COMPOSE_MODE="plugin"
  elif command -v docker-compose >/dev/null 2>&1 && docker-compose version >/dev/null 2>&1; then
    COMPOSE_MODE="legacy"
  else
    die "未找到 docker-compose 命令（docker compose / docker-compose），请先安装 Docker Compose 后重试"
  fi
  if ! docker info >/dev/null 2>&1; then
    die "Docker 服务未运行或当前用户无权访问 Docker"
  fi
  if [ "$COMPOSE_MODE" = "plugin" ]; then
    ok "Docker Compose 就绪（docker compose）"
  else
    ok "Docker Compose 就绪（docker-compose）"
  fi
}

detect_compose_optional() {
  COMPOSE_MODE=""
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    if docker compose version >/dev/null 2>&1; then
      COMPOSE_MODE="plugin"
    elif command -v docker-compose >/dev/null 2>&1 && docker-compose version >/dev/null 2>&1; then
      COMPOSE_MODE="legacy"
    fi
  fi
}

nginx_reload() {
  if systemctl is-active --quiet nginx 2>/dev/null; then
    systemctl reload nginx
  elif [ -x /etc/init.d/nginx ]; then
    /etc/init.d/nginx reload >/dev/null 2>&1 || /etc/init.d/nginx start
  elif pgrep -x nginx >/dev/null 2>&1; then
    "$NGINX_BIN" -s reload
  else
    "$NGINX_BIN"
  fi
}

nginx_restart() {
  if command -v systemctl >/dev/null 2>&1 && systemctl cat nginx >/dev/null 2>&1; then
    systemctl restart nginx
  elif [ -x /etc/init.d/nginx ]; then
    /etc/init.d/nginx restart
  elif pgrep -x nginx >/dev/null 2>&1; then
    "$NGINX_BIN" -s stop || true
    sleep 1
    "$NGINX_BIN"
  else
    "$NGINX_BIN"
  fi
}

do_rollback() {
  CURRENT_STAGE="回滚"
  [ -f "$MANIFEST" ] || die "找不到备份清单 ${MANIFEST}，没有可回滚的记录"
  log "开始回滚到首次安装前状态 ..."

  if [ -n "$COMPOSE_MODE" ] && [ -f "$COMPOSE_FILE" ]; then
    compose down --remove-orphans >/dev/null 2>&1 || warn "停止 PasarGuard 容器失败，请手工检查"
  fi

  local action path
  while IFS=$'\t' read -r action path; do
    [ -n "$path" ] || continue
    case "$action" in
      MODIFIED)
        if [ -e "${BACKUP_FILES}${path}" ] || [ -L "${BACKUP_FILES}${path}" ]; then
          mkdir -p "$(dirname "$path")"
          cp -a "${BACKUP_FILES}${path}" "$path"
          log "恢复 ${path}"
        else
          warn "备份文件缺失，跳过恢复 ${path}"
        fi
        ;;
      CREATED)
        if [ -e "$path" ] || [ -L "$path" ]; then
          rm -f "$path"
          log "删除 ${path}"
        fi
        ;;
    esac
  done < <(tac "$MANIFEST")

  if [ -f "${STATE_DIR}/db_created" ]; then
    rm -f "${PANEL_DATA_DIR}"/db.sqlite3* 2>/dev/null || true
    rm -f "${STATE_DIR}/db_created"
    log "已清理本次生成的 SQLite 数据库"
  fi

  if [ -f "${STATE_DIR}/ufw_added" ]; then
    ufw delete allow "${LISTEN_PORT}/tcp" >/dev/null 2>&1 || true
    rm -f "${STATE_DIR}/ufw_added"
  fi

  rm -f "$CRED_FILE"
  if [ -n "$STREAM_DIR" ]; then
    rmdir "$STREAM_DIR" 2>/dev/null || true
  fi

  if "$NGINX_BIN" -t >/dev/null 2>&1; then
    if nginx_restart; then
      ok "回滚完成：Nginx 已恢复原配置并重启，PasarGuard 容器已停止并移除"
    else
      warn "Nginx 配置已恢复，但重启失败，请手工检查"
    fi
  else
    "$NGINX_BIN" -t || true
    warn "回滚后 Nginx 配置检查未通过，请手工排查；原始备份仍在 ${BACKUP_FILES}"
  fi
  log "备份清单保留在 ${MANIFEST}，可再次运行安装脚本重新部署"
}

snapshot_for_undo() {
  local path="$1" real entry snap
  [ "$RUN_MODE" = "migrate" ] || return 0
  real="$(readlink -f "$path")"
  if [ "${#UNDO_SLOTS[@]}" -gt 0 ]; then
    for entry in "${UNDO_SLOTS[@]}"; do
      [ "${entry%%$'\t'*}" != "$real" ] || return 0
    done
  fi
  snap="$(mktemp "${UNDO_DIR}/XXXXXX")"
  cat "$path" > "$snap"
  UNDO_SLOTS+=("${real}"$'\t'"${snap}")
}

undo_site_migration() {
  local i=0 entry
  [ "${#UNDO_SLOTS[@]}" -gt 0 ] || return 1
  while [ "$i" -lt "${#UNDO_SLOTS[@]}" ]; do
    entry="${UNDO_SLOTS[$i]}"
    i=$((i + 1))
    cat "${entry#*$'\t'}" > "${entry%%$'\t'*}" || true
    log "已还原 ${entry%%$'\t'*}"
  done
  UNDO_SLOTS=()
  if [ "$NGINX_APPLIED" = 1 ]; then
    NGINX_APPLIED=0
    if "$NGINX_BIN" -t >/dev/null 2>&1; then
      nginx_reload || warn "还原配置后 Nginx 重载失败，请手工重载"
    else
      warn "还原配置后 nginx -t 未通过，请手工检查"
    fi
  fi
  return 0
}

rollback_nginx_changes() {
  if [ "$RUN_MODE" = "migrate" ]; then
    undo_site_migration || true
  else
    do_rollback || true
  fi
}

detect_nginx() {
  NGINX_BIN="$(command -v nginx 2>/dev/null || true)"
  if [ -z "$NGINX_BIN" ]; then
    local cand
    for cand in /www/server/nginx/sbin/nginx /usr/sbin/nginx /usr/local/nginx/sbin/nginx; do
      if [ -x "$cand" ]; then NGINX_BIN="$cand"; break; fi
    done
  fi
  [ -n "$NGINX_BIN" ] && [ -x "$NGINX_BIN" ] || die "未找到 nginx 可执行文件"

  local t_out
  t_out="$("$NGINX_BIN" -T 2>&1 >/dev/null || true)"
  NGINX_CONF="$(printf '%s\n' "$t_out" | sed -n 's/^nginx: the configuration file \(.*\) syntax is ok$/\1/p' | head -n1)"
  if [ -z "$NGINX_CONF" ]; then
    local v_out prefix
    v_out="$("$NGINX_BIN" -V 2>&1)"
    NGINX_CONF="$(printf '%s\n' "$v_out" | tr ' ' '\n' | sed -n 's/^--conf-path=//p' | head -n1)"
    if [ -z "$NGINX_CONF" ]; then
      prefix="$(printf '%s\n' "$v_out" | tr ' ' '\n' | sed -n 's/^--prefix=//p' | head -n1)"
      local cand
      for cand in /etc/nginx/nginx.conf ${prefix:+${prefix}/conf/nginx.conf} /www/server/nginx/conf/nginx.conf; do
        [ -n "$cand" ] && [ -f "$cand" ] && NGINX_CONF="$cand" && break
      done
    fi
  fi
  [ -f "$NGINX_CONF" ] || die "无法定位 nginx 主配置文件（nginx -T 未给出有效路径）"
  STREAM_DIR="$(dirname "$NGINX_CONF")/stream.d"
  STREAM_CONF="${STREAM_DIR}/${STREAM_CONF_NAME}"
}

check_nginx_stream() {
  local v
  v="$("$NGINX_BIN" -V 2>&1)"
  if printf '%s' "$v" | grep -q -- '--with-http_realip_module'; then
    NGINX_REALIP=1
  fi
  if printf '%s' "$v" | grep -q -- '--with-stream' && printf '%s' "$v" | grep -q -- '--with-stream_ssl_preread_module'; then
    local nver
    nver="$("$NGINX_BIN" -v 2>&1 | sed 's/^nginx version: //')"
    ok "Nginx 已内置 stream + stream_ssl_preread 模块（${nver}）"
    return 0
  fi

  local moddir has_stream=0 has_preread=0
  for moddir in /usr/lib/nginx/modules /usr/share/nginx/modules /etc/nginx/modules; do
    [ -d "$moddir" ] || continue
    if compgen -G "${moddir}/*stream*.so" >/dev/null 2>&1; then has_stream=1; fi
    if compgen -G "${moddir}/*preread*.so" >/dev/null 2>&1; then has_preread=1; fi
  done
  if [ "$has_stream" = 1 ] && [ "$has_preread" = 1 ]; then
    warn "Nginx 以动态模块提供 stream / ssl_preread，依赖现有 load_module 配置"
    return 0
  fi

  if command -v apt-get >/dev/null 2>&1 && [[ "$NGINX_CONF" == /etc/nginx/* ]]; then
    warn "当前 Nginx 缺少 stream / ssl_preread，尝试安装 libnginx-mod-stream ..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq libnginx-mod-stream >/dev/null 2>&1 || true
    if compgen -G "/usr/lib/nginx/modules/*stream*.so" >/dev/null 2>&1; then
      warn "已安装 stream 动态模块；如 nginx.conf 未自动加载，请手工 load_module 后重跑"
      return 0
    fi
  fi
  die "当前 Nginx 不带 stream 或 stream_ssl_preread 模块（nginx -V 检查），请安装带 stream 的 Nginx 包后重试"
}

port_lines() {
  ss -H -l"${2:-t}"np 2>/dev/null | awk -v p=":$1" 'length($4) >= length(p) && substr($4, length($4) - length(p) + 1) == p'
}

port_addrs() {
  port_lines "$1" | awk '{print $4}' | sort -u | paste -sd' ' -
}

check_port_owner() {
  local port="$1" owner="$2" lines
  lines="$(port_lines "$port")"
  [ -n "$lines" ] || return 0
  if printf '%s\n' "$lines" | grep -vq "\"${owner}\""; then
    printf '%s\n' "$lines" >&2
    die "端口 ${port} 已被其他进程占用（仅允许 ${owner}），请先处理"
  fi
}

check_service_port() {
  local port="$1" service="$2" lines
  lines="$(port_lines "$port")"
  [ -n "$lines" ] || return 0
  if service_running "$service"; then
    return 0
  fi
  printf '%s\n' "$lines" >&2
  die "端口 ${port} 已被其他进程占用，请先处理"
}

check_xray_port() {
  local lines
  lines="$(port_lines "$XRAY_PORT")"
  [ -n "$lines" ] || return 0
  if service_running "$NODE_SERVICE" && printf '%s\n' "$lines" | grep -q '"xray"'; then
    return 0
  fi
  printf '%s\n' "$lines" >&2
  die "端口 ${XRAY_PORT} 已被占用（应仅由 PasarGuard node 内的 Xray 使用），请先处理"
}

preflight_nginx() {
  local c
  for c in python3 ss awk sed grep; do
    command -v "$c" >/dev/null 2>&1 || die "缺少必需命令：${c}"
  done

  "$NGINX_BIN" -t >/dev/null 2>&1 || { "$NGINX_BIN" -t || true; die "当前 Nginx 配置未通过 nginx -t，请先修复后再运行"; }
  ok "当前 Nginx 配置检查通过（${NGINX_CONF}）"

  check_port_owner "$LISTEN_PORT" "nginx"
  check_port_owner "$FALLBACK_PORT" "nginx"
  check_port_owner "$RELAY_PORT" "nginx"
}

report_realip() {
  if [ "$NGINX_REALIP" = 1 ]; then
    ok "Nginx 带 http_realip_module，HTTPS 站点日志可记录访客真实 IP"
  else
    warn "Nginx 未编译 http_realip_module：HTTPS 站点的 \$remote_addr 将是 127.0.0.1，可用 \$proxy_protocol_addr 获取访客真实 IP"
  fi
}

preflight() {
  CURRENT_STAGE="预检"
  [ "$(id -u)" -eq 0 ] || die "请以 root 身份运行"
  local c p
  for c in curl openssl python3 systemctl ss awk sed grep timeout; do
    command -v "$c" >/dev/null 2>&1 || die "缺少必需命令：${c}"
  done
  [ -w "$SCRIPT_DIR" ] || die "脚本目录不可写：${SCRIPT_DIR}"

  for p in "$PANEL_PORT" "$NODE_PORT"; do
    if ! [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$p" -gt 65535 ]; then
      die "端口不合法（应为 1-65535 的整数）：${p}"
    fi
  done
  if [ "$PANEL_PORT" = "$NODE_PORT" ]; then
    die "PANEL_PORT 与 NODE_PORT 不能相同"
  fi
  for p in "$LISTEN_PORT" "$XRAY_PORT" "$FALLBACK_PORT" "$RELAY_PORT"; do
    if [ "$PANEL_PORT" = "$p" ] || [ "$NODE_PORT" = "$p" ]; then
      die "PANEL_PORT / NODE_PORT 不能与 ${p} 相同"
    fi
  done

  preflight_nginx
  check_xray_port
  check_service_port "$PANEL_PORT" "$PANEL_SERVICE"
  check_service_port "$NODE_PORT" "$NODE_SERVICE"
  ok "端口占用检查通过（${LISTEN_PORT}/${FALLBACK_PORT}/${RELAY_PORT} 仅允许 nginx，${XRAY_PORT} 留给 node 内的 Xray，${PANEL_PORT} 用于面板，${NODE_PORT} 用于 node）"

  local real_sni
  real_sni="$(printf '%s' "${REALITY_SNI:-$DEFAULT_SNI}" | tr -d '[:space:]')"
  [[ "$real_sni" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "$real_sni" == *.* ]] \
    || die "REALITY_SNI 格式不合法：${real_sni:-<empty>}"
  ok "Nginx stream 与 Xray 将使用 SNI：${real_sni}"
  report_realip
}

prepare_credentials() {
  CURRENT_STAGE="准备凭据"
  local env_sni="${REALITY_SNI:-}" saved_sni="" db_exists=0

  if [ -f "$PANEL_DB" ]; then
    db_exists=1
  fi

  if [ -f "$CRED_FILE" ]; then
    source "$CRED_FILE"
    PRIVATE_KEY="${RP_PRIVATE_KEY:-}"
    SHORT_ID="${RP_SHORT_ID:-}"
    saved_sni="${RP_REALITY_SNI:-}"
    NODE_API_KEY="${PG_NODE_API_KEY:-}"
  fi

  if [ -z "$PRIVATE_KEY" ] && [ -f "$XRAY_CONFIG" ]; then
    local parsed
    mapfile -t parsed < <(python3 - "$XRAY_CONFIG" <<'PY'
import json, sys
vals = ["", "", ""]
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        cfg = json.load(f)
    inb = cfg["inbounds"][0]
    rs = inb["streamSettings"]["realitySettings"]
    key = rs.get("privateKey", "")
    if "{{" not in key:
        vals[0] = key
    sids = rs.get("shortIds") or []
    sid = sids[0] if sids else ""
    if "{{" not in sid:
        vals[1] = sid
    sns = rs.get("serverNames") or []
    sni = sns[0] if sns else ""
    if "{{" not in sni:
        vals[2] = sni
except Exception:
    pass
for v in vals:
    print(v)
PY
)
    if [ "${#parsed[@]}" -ge 3 ]; then
      PRIVATE_KEY="${parsed[0]}"
      SHORT_ID="${parsed[1]}"
      saved_sni="${parsed[2]:-$saved_sni}"
    fi
  fi

  if [ -z "$NODE_API_KEY" ] && [ -f "$COMPOSE_FILE" ]; then
    NODE_API_KEY="$(sed -n 's/^[[:space:]]*API_KEY:[[:space:]]*"\{0,1\}\([0-9a-fA-F-]\{36\}\)"\{0,1\}[[:space:]]*$/\1/p' "$COMPOSE_FILE" | head -n1 | tr -d '\r')"
  fi

  if [ "$db_exists" = 1 ] && [ -z "$PRIVATE_KEY" ]; then
    die "面板数据库已存在但找不到 Reality 凭据，请先执行 bash ${SCRIPT_PATH} --rollback 后重新部署"
  fi
  if [ "$db_exists" = 1 ] && [ -n "$saved_sni" ] && [ -n "$env_sni" ] && [ "$env_sni" != "$saved_sni" ]; then
    die "面板数据库已存在，重跑无法更换 Core 配置中的 SNI（当前 ${saved_sni}）；如需更换 REALITY_SNI，请先执行 --rollback"
  fi

  REALITY_SNI="$(printf '%s' "${env_sni:-${saved_sni:-$DEFAULT_SNI}}" | tr -d '[:space:]')"
  [[ "$REALITY_SNI" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "$REALITY_SNI" == *.* ]] \
    || die "REALITY_SNI 格式不合法：${REALITY_SNI:-<empty>}"
  REALITY_DEST="${REALITY_SNI}:${LISTEN_PORT}"

  if [ -z "$PRIVATE_KEY" ]; then
    local tmp
    tmp="$(mktemp -d)"
    TMP_DIRS+=("$tmp")
    openssl genpkey -algorithm X25519 -out "${tmp}/key.pem" >/dev/null 2>&1 \
      || die "无法通过 openssl 生成 X25519 密钥（请确认 openssl 版本支持 X25519）"
    PRIVATE_KEY="$(openssl pkey -in "${tmp}/key.pem" -outform DER 2>/dev/null | tail -c 32 | base64 | tr '+/' '-_' | tr -d '=\r\n')"
  fi
  [ -n "$SHORT_ID" ] || SHORT_ID="$(openssl rand -hex 8 | tr -d '\r\n')"

  [[ "$PRIVATE_KEY" =~ ^[A-Za-z0-9_-]{43}$ ]] || die "Reality 私钥格式异常"
  if ! [[ "$SHORT_ID" =~ ^[0-9a-fA-F]{2,32}$ ]] || [ $(( ${#SHORT_ID} % 2 )) -ne 0 ]; then
    die "shortId 格式异常：${SHORT_ID}"
  fi

  if [ -z "$NODE_API_KEY" ]; then
    NODE_API_KEY="$(python3 -c 'import uuid; print(uuid.uuid4())' | tr -d '\r\n')"
  fi
  [[ "$NODE_API_KEY" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
    || die "node API Key 格式异常：${NODE_API_KEY}"

  cat > "$CRED_FILE" <<EOF
RP_PRIVATE_KEY='${PRIVATE_KEY}'
RP_SHORT_ID='${SHORT_ID}'
RP_REALITY_SNI='${REALITY_SNI}'
PG_NODE_API_KEY='${NODE_API_KEY}'
EOF
  chmod 600 "$CRED_FILE"
  ok "凭据已准备（重跑自动复用，保存于 ${CRED_FILE}）"
}

write_compose_file() {
  CURRENT_STAGE="写入 docker-compose.yml"
  backup_path "$COMPOSE_FILE"
  cat > "$COMPOSE_FILE" <<EOF
services:
  ${PANEL_SERVICE}:
    image: "${PANEL_IMAGE}"
    restart: always
    network_mode: host
    environment:
      UVICORN_HOST: "${XRAY_LISTEN_ADDR}"
      UVICORN_PORT: "${PANEL_PORT}"
      SQLALCHEMY_DATABASE_URL: "sqlite+aiosqlite:////var/lib/pasarguard/db.sqlite3"
      XRAY_JSON: "/var/lib/pasarguard/xray_config.json"
    volumes:
      - ./data/panel:/var/lib/pasarguard
  ${NODE_SERVICE}:
    image: "${NODE_IMAGE}"
    restart: always
    network_mode: host
    environment:
      SERVICE_PORT: "${NODE_PORT}"
      NODE_HOST: "${XRAY_LISTEN_ADDR}"
      SERVICE_PROTOCOL: "${NODE_PROTOCOL}"
      API_KEY: "${NODE_API_KEY}"
      SSL_CERT_FILE: "/var/lib/pg-node/certs/ssl_cert.pem"
      SSL_KEY_FILE: "/var/lib/pg-node/certs/ssl_key.pem"
      PG_NODE_WG_HOST_ROUTING: "0"
    volumes:
      - ./data/node:/var/lib/pg-node
EOF
  chmod 600 "$COMPOSE_FILE"
  ok "docker-compose.yml 已就绪（面板 ${PANEL_IMAGE}，node ${NODE_IMAGE}）"
}

write_xray_config() {
  CURRENT_STAGE="写入 Xray Core 配置"
  mkdir -p "$PANEL_DATA_DIR"
  backup_path "$XRAY_CONFIG"
  RP_PRIVATE_KEY="$PRIVATE_KEY" RP_SHORT_ID="$SHORT_ID" RP_REALITY_SNI="$REALITY_SNI" RP_VLESS_FLOW="$VLESS_FLOW" \
  RP_REALITY_DEST="$REALITY_DEST" RP_XRAY_LISTEN="$XRAY_LISTEN_ADDR" RP_XRAY_PORT="$XRAY_PORT" \
  python3 - "$XRAY_CONFIG" <<'PY'
import json, os, sys
env = os.environ
cfg = {
    "log": {"loglevel": "warning"},
    "routing": {
        "rules": [
            {
                "ip": ["geoip:private"],
                "outboundTag": "BLOCK",
                "type": "field",
            }
        ]
    },
    "inbounds": [
        {
            "tag": "VLESS TCP REALITY",
            "listen": env["RP_XRAY_LISTEN"],
            "port": int(env["RP_XRAY_PORT"]),
            "protocol": "vless",
            "settings": {
                "clients": [],
                "decryption": "none",
                "flow": env["RP_VLESS_FLOW"],
            },
            "streamSettings": {
                "network": "tcp",
                "security": "reality",
                "realitySettings": {
                    "show": False,
                    "dest": env["RP_REALITY_DEST"],
                    "xver": 0,
                    "serverNames": [env["RP_REALITY_SNI"]],
                    "privateKey": env["RP_PRIVATE_KEY"],
                    "shortIds": [env["RP_SHORT_ID"]],
                },
            },
            "sniffing": {
                "enabled": True,
                "destOverride": ["http", "tls", "quic"],
            },
        }
    ],
    "outbounds": [
        {
            "protocol": "freedom",
            "tag": "DIRECT",
        },
        {
            "protocol": "blackhole",
            "tag": "BLOCK",
        },
    ],
}
with open(sys.argv[1], "w", encoding="utf-8", newline="\n") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write("\n")
PY
  chmod 600 "$XRAY_CONFIG"
  python3 - "$XRAY_CONFIG" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    cfg = json.load(f)
inb = cfg["inbounds"][0]
assert inb["protocol"] == "vless"
assert inb["streamSettings"]["security"] == "reality"
PY
  ok "Xray Core 配置已写入（VLESS Reality + ${VLESS_FLOW}，${XRAY_LISTEN_ADDR}:${XRAY_PORT}）"
}

ensure_node_cert() {
  CURRENT_STAGE="准备 node 证书"
  mkdir -p "$NODE_CERT_DIR"
  chmod 700 "$NODE_CERT_DIR"
  if [ -s "$NODE_CERT" ] && [ -s "$NODE_KEY" ]; then
    log "复用已有 node 证书：${NODE_CERT}"
    return 0
  fi
  backup_path "$NODE_CERT"
  backup_path "$NODE_KEY"
  if openssl req -help 2>&1 | grep -q -- '-addext'; then
    if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -keyout "$NODE_KEY" -out "$NODE_CERT" \
        -days 3650 -nodes -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1; then
      die "生成 node 自签名证书失败"
    fi
  else
    local tmp
    tmp="$(mktemp -d)"
    TMP_DIRS+=("$tmp")
    cat > "${tmp}/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_req
prompt = no
[dn]
CN = localhost
[v3_req]
subjectAltName = DNS:localhost,IP:127.0.0.1
EOF
    if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -keyout "$NODE_KEY" -out "$NODE_CERT" \
        -days 3650 -nodes -config "${tmp}/openssl.cnf" >/dev/null 2>&1; then
      die "生成 node 自签名证书失败"
    fi
  fi
  chmod 600 "$NODE_KEY"
  chmod 644 "$NODE_CERT"
  openssl x509 -in "$NODE_CERT" -noout >/dev/null 2>&1 || die "node 证书文件无效：${NODE_CERT}"
  openssl pkey -in "$NODE_KEY" -noout >/dev/null 2>&1 || die "node 私钥文件无效：${NODE_KEY}"
  ok "node 自签名证书已生成：${NODE_CERT}"
}

write_stream_conf() {
  CURRENT_STAGE="写入 Nginx stream 分流配置"
  mkdir -p "$STREAM_DIR"
  backup_path "$STREAM_CONF"
  local ipv6_line=""
  if [ -f /proc/net/if_inet6 ]; then
    ipv6_line="    listen [::]:${LISTEN_PORT};"
  fi
  cat > "$STREAM_CONF" <<EOF
map \$ssl_preread_server_name \$rp_backend {
    hostnames;
    ${REALITY_SNI}   rp_xray_reality;
    default          rp_local_https;
}

upstream rp_xray_reality {
    server 127.0.0.1:${RELAY_PORT};
}

upstream rp_local_https {
    server 127.0.0.1:${FALLBACK_PORT};
}

server {
    listen 127.0.0.1:${RELAY_PORT} proxy_protocol;
    proxy_connect_timeout 5s;
    proxy_timeout 10m;
    proxy_pass 127.0.0.1:${XRAY_PORT};
}

server {
    listen ${LISTEN_PORT};
${ipv6_line}
    ssl_preread on;
    proxy_protocol on;
    proxy_connect_timeout 5s;
    proxy_timeout 10m;
    proxy_pass \$rp_backend;
}
EOF
  chmod 644 "$STREAM_CONF"
  ok "已写入 ${STREAM_CONF}（Xray 中继 127.0.0.1:${RELAY_PORT}，PROXY protocol）"
}

migrate_nginx_https_sites() {
  CURRENT_STAGE="迁移 Nginx 443 站点到 127.0.0.1:${FALLBACK_PORT}"
  local effective
  effective="$("$NGINX_BIN" -T 2>/dev/null | sed -n 's/^# configuration file \(.*\):$/\1/p' | awk '!seen[$0]++')"
  [ -n "$effective" ] || die "无法从 nginx -T 获取生效配置文件列表"

  local stage_dir eff_file
  stage_dir="$(mktemp -d)"
  TMP_DIRS+=("$stage_dir")
  eff_file="${stage_dir}/effective-files.txt"
  printf '%s\n' "$effective" > "$eff_file"

  local stage_out
  if ! stage_out="$(python3 - "$NGINX_CONF" "$STREAM_CONF" "$FALLBACK_PORT" "$NGINX_REALIP" "$stage_dir" "$eff_file" "$LISTEN_PORT" <<'PY'
import fnmatch, os, re, sys

nginx_conf, stream_conf, fallback_port, realip, stage_dir, eff_file, listen_port = sys.argv[1:8]
listen_re = re.compile(r'^([ \t]*)listen[ \t]+([^;]+);([ \t]*(?:#[^\r\n]*)?)(\r?\n)?$')
realip_re = re.compile(r'^[ \t]*real_ip_header[ \t]+proxy_protocol[ \t]*;')
port_redirect_re = re.compile(r'^[ \t]*port_in_redirect[ \t]')
if_re = re.compile(r'^[ \t]*if[ \t]*\(')
force_https_re = re.compile(r'\$server_port[ \t]*(!~\*?|!=|==|=|~\*?)[ \t]*["\']?443(?![0-9])["\']?')
forwarded_port_re = re.compile(r'^([ \t]*proxy_set_header[ \t]+[Xx]-[Ff]orwarded-[Pp]ort[ \t]+)\$server_port([ \t]*;)')
fallback_listen = '127.0.0.1:%s' % fallback_port


def strip_code(line):
    out, i, n = [], 0, len(line)
    while i < n:
        c = line[i]
        if c == '#':
            break
        if c in '"\'':
            quote = c
            i += 1
            while i < n and line[i] != quote:
                i += 2 if line[i] == '\\' else 1
            i += 1
            continue
        out.append(c)
        i += 1
    return ''.join(out)


def brace_delta(line):
    code = strip_code(line)
    return code.count('{') - code.count('}')


def block_span(lines, idx):
    depth, lo, hi = 0, idx, idx + 1
    while lo > 0:
        lo -= 1
        depth += brace_delta(lines[lo])
        if depth > 0:
            break
    depth = 0
    while hi < len(lines):
        depth += brace_delta(lines[hi])
        if depth < 0:
            break
        hi += 1
    return lo, hi


def direct_lines(lines, lo, hi):
    depth, out = 0, []
    for j in range(lo, hi):
        if depth == 1:
            out.append(j)
        depth += brace_delta(lines[j])
    return out


def rewrite_port_checks(line):
    code = strip_code(line)
    if not code.strip():
        return line
    new = line
    if if_re.match(code):
        new = force_https_re.sub(
            lambda m: '$scheme %s "https"' % ('!=' if m.group(1).startswith('!') else '='), new, count=1)
    return forwarded_port_re.sub(lambda m: '%s%s%s' % (m.group(1), listen_port, m.group(2)), new, count=1)


def find_stream_block(text):
    depth, i, n = 0, 0, len(text)
    while i < n:
        c = text[i]
        if c == '#':
            j = text.find('\n', i)
            i = n if j < 0 else j + 1
            continue
        if c in '"\'':
            quote = c
            i += 1
            while i < n:
                if text[i] == '\\':
                    i += 2
                    continue
                if text[i] == quote:
                    i += 1
                    break
                i += 1
            continue
        if c == '{':
            depth += 1
            i += 1
            continue
        if c == '}':
            depth -= 1
            i += 1
            continue
        if depth == 0 and (c.isalpha() or c == '_'):
            j = i
            while j < n and (text[j].isalnum() or text[j] == '_'):
                j += 1
            if text[i:j] == 'stream':
                k = j
                while k < n and text[k] in ' \t\r\n':
                    k += 1
                if k < n and text[k] == '{':
                    local_depth, p = 0, k
                    while p < n:
                        ch = text[p]
                        if ch == '#':
                            q = text.find('\n', p)
                            p = n if q < 0 else q + 1
                            continue
                        if ch in '"\'':
                            qch = ch
                            p += 1
                            while p < n:
                                if text[p] == '\\':
                                    p += 2
                                    continue
                                if text[p] == qch:
                                    p += 1
                                    break
                                p += 1
                            continue
                        if ch == '{':
                            local_depth += 1
                        elif ch == '}':
                            local_depth -= 1
                            if local_depth == 0:
                                return k, p, text[k + 1:p]
                        p += 1
                    return k, None, text[k + 1:]
            i = j
            continue
        i += 1
    return None, None, None


def is_port_443(spec):
    return spec == '443' or spec.endswith(':443')


with open(nginx_conf, encoding='utf-8', errors='surrogateescape') as f:
    nc_text = f.read()
_, _, block_text = find_stream_block(nc_text)

stream_globs = []
if block_text is not None:
    for m in re.finditer(r'(?m)^[ \t]*include[ \t]+([^;]+);', block_text):
        g = m.group(1).strip().strip('"\'')
        if not os.path.isabs(g):
            g = os.path.join(os.path.dirname(os.path.abspath(nginx_conf)), g)
        stream_globs.append(g)
    for ln in block_text.splitlines():
        mm = listen_re.match(ln)
        if mm:
            spec = mm.group(2).strip().split()[0]
            if is_port_443(spec):
                sys.stderr.write('[ERROR] nginx.conf 的 stream 块内已存在 443 监听，请先人工处理：%s\n' % ln.strip())
                sys.exit(2)

stream_conf_real = os.path.realpath(stream_conf) if os.path.exists(stream_conf) else os.path.abspath(stream_conf)


def is_stream_file(path):
    if os.path.realpath(path) == stream_conf_real:
        return True
    for g in stream_globs:
        if fnmatch.fnmatch(path, g):
            return True
    return False


effective, seen = [], set()
with open(eff_file, encoding='utf-8') as f:
    for line in f:
        p = line.strip()
        if not p:
            continue
        rp = os.path.realpath(p) if os.path.exists(p) else p
        if rp in seen:
            continue
        seen.add(rp)
        effective.append((p, rp))

os.makedirs(stage_dir, exist_ok=True)
idx, quic_total = 0, 0
for orig, real in effective:
    if real == stream_conf_real:
        continue
    if is_stream_file(orig) or is_stream_file(real):
        try:
            with open(real, encoding='utf-8', errors='surrogateescape') as f:
                for ln in f:
                    mm = listen_re.match(ln)
                    if mm:
                        spec = mm.group(2).strip().split()[0]
                        if is_port_443(spec):
                            sys.stderr.write('[ERROR] stream 配置 %s 中已存在 443 监听，与 SNI 分流冲突：%s\n' % (real, ln.strip()))
                            sys.exit(2)
        except OSError:
            pass
        continue

    try:
        with open(real, encoding='utf-8', errors='surrogateescape', newline='') as f:
            lines = f.readlines()
    except OSError as e:
        sys.stderr.write('[WARN] 无法读取 %s: %s\n' % (real, e))
        continue

    blocks = set()
    for i, ln in enumerate(lines):
        mm = listen_re.match(ln)
        if not mm:
            continue
        parts = mm.group(2).strip().split()
        if parts and 'quic' not in parts[1:] and (is_port_443(parts[0]) or parts[0] == fallback_listen):
            blocks.add(block_span(lines, i))
    inside = bytearray(len(lines))
    for lo, hi in blocks:
        for j in range(lo, hi):
            inside[j] = 1

    moved, touched, quic, out, done = 0, 0, 0, [], set()
    for i, ln in enumerate(lines):
        mm = listen_re.match(ln)
        if not mm:
            if inside[i]:
                new = rewrite_port_checks(ln)
                if new != ln:
                    touched += 1
                ln = new
            out.append(ln)
            continue
        indent, args, trailing, nl = mm.group(1), mm.group(2).strip(), mm.group(3), mm.group(4) or ''
        parts = args.split()
        if not parts:
            out.append(ln)
            continue
        spec, flags = parts[0], parts[1:]
        if 'quic' in flags:
            if is_port_443(spec):
                quic += 1
            out.append(ln)
            continue
        if spec.startswith('[') and is_port_443(spec):
            out.append('%s# %s' % (indent, ln.lstrip()))
            moved += 1
            continue
        if not is_port_443(spec) and spec != fallback_listen:
            out.append(ln)
            continue
        flags = [flag for flag in flags if flag != 'proxy_protocol']
        flags.append('proxy_protocol')
        new = '%slisten %s%s;%s%s' % (indent, fallback_listen, ''.join(' %s' % flag for flag in flags), trailing, nl or '\n')
        if new != ln:
            if is_port_443(spec):
                moved += 1
            else:
                touched += 1
        out.append(new)
        lo, hi = block_span(lines, i)
        if (lo, hi) in done:
            continue
        done.add((lo, hi))
        if realip == '1' and not any(realip_re.match(other) for other in lines[lo:hi]):
            out.append('%sset_real_ip_from 127.0.0.1;%s' % (indent, nl or '\n'))
            out.append('%sreal_ip_header proxy_protocol;%s' % (indent, nl or '\n'))
            touched += 1
        direct = direct_lines(lines, lo, hi)
        if not any(port_redirect_re.match(lines[j]) for j in direct):
            out.append('%sport_in_redirect off;%s' % (indent, nl or '\n'))
            touched += 1
    quic_total += quic
    if moved or touched:
        staged = os.path.join(stage_dir, '%d.conf' % idx)
        idx += 1
        with open(staged, 'w', encoding='utf-8', errors='surrogateescape', newline='') as f:
            f.writelines(out)
        print('MIGRATE\t%s\t%s\t%d\t%d' % (real, staged, moved, touched))

if quic_total:
    print('QUIC\t%d' % quic_total)
PY
)"; then
    die "Nginx 443 迁移预检失败（请查看上方错误信息）"
  fi

  local tag path staged moved touched
  while IFS=$'\t' read -r tag path staged moved touched; do
    [ "$tag" = "MIGRATE" ] || continue
    backup_path "$path"
    snapshot_for_undo "$path"
    cat "$staged" > "$path"
    MIGRATED_FILES+=("$path")
    MIGRATED_LISTEN_COUNT=$((MIGRATED_LISTEN_COUNT + moved))
    if [ "$moved" -gt 0 ]; then
      MIGRATED_INFO+=("listen 443 -> 127.0.0.1:${FALLBACK_PORT}，PROXY protocol")
      log "已迁移 ${path} 中的 ${moved} 条 443 监听 -> 127.0.0.1:${FALLBACK_PORT}（站点内按端口判断 HTTPS 与跳转端口的写法已同步修正）"
    else
      MIGRATED_INFO+=("127.0.0.1:${FALLBACK_PORT} 站点补齐配套指令")
      log "已为 ${path} 的 127.0.0.1:${FALLBACK_PORT} 站点补齐配套指令（PROXY protocol、HTTPS 判断、跳转端口）"
    fi
  done <<< "$stage_out"
  quic="$(awk -F '\t' '$1 == "QUIC" { s += $2 } END { print s + 0 }' <<< "$stage_out")"
  if [ "$quic" -gt 0 ]; then
    QUIC_LISTEN_COUNT="$quic"
    log "另有 ${quic} 条 QUIC(HTTP/3) 监听保持 ${LISTEN_PORT}/udp 直连（不经过 stream 分流）"
  fi

  if [ "$MIGRATED_LISTEN_COUNT" -eq 0 ]; then
    log "未发现需要迁移的 443 HTTPS 站点（仅 stream 使用 443）"
  else
    ok "共迁移 ${MIGRATED_LISTEN_COUNT} 条 443 监听（${#MIGRATED_FILES[@]} 个文件）"
  fi
}

ensure_nginx_stream_include() {
  CURRENT_STAGE="配置 Nginx stream include"
  local include_stmt="include ${STREAM_DIR}/*.conf;"
  if grep -Fq "$include_stmt" "$NGINX_CONF"; then
    log "nginx.conf 已包含 stream include，跳过"
    return 0
  fi
  backup_path "$NGINX_CONF"
  snapshot_for_undo "$NGINX_CONF"
  local res
  if ! res="$(python3 - "$NGINX_CONF" "$STREAM_DIR" <<'PY'
import sys

conf, stream_dir = sys.argv[1:3]
include_stmt = 'include %s/*.conf;' % stream_dir

with open(conf, encoding='utf-8', errors='surrogateescape') as f:
    text = f.read()

if include_stmt in text:
    print('ALREADY')
    sys.exit(0)


def find_stream_block(t):
    depth, i, n = 0, 0, len(t)
    while i < n:
        c = t[i]
        if c == '#':
            j = t.find('\n', i)
            i = n if j < 0 else j + 1
            continue
        if c in '"\'':
            q = c
            i += 1
            while i < n:
                if t[i] == '\\':
                    i += 2
                    continue
                if t[i] == q:
                    i += 1
                    break
                i += 1
            continue
        if c == '{':
            depth += 1
            i += 1
            continue
        if c == '}':
            depth -= 1
            i += 1
            continue
        if depth == 0 and (c.isalpha() or c == '_'):
            j = i
            while j < n and (t[j].isalnum() or t[j] == '_'):
                j += 1
            if t[i:j] == 'stream':
                k = j
                while k < n and t[k] in ' \t\r\n':
                    k += 1
                if k < n and t[k] == '{':
                    local_depth, p = 0, k
                    while p < n:
                        ch = t[p]
                        if ch == '#':
                            q = t.find('\n', p)
                            p = n if q < 0 else q + 1
                            continue
                        if ch in '"\'':
                            qch = ch
                            p += 1
                            while p < n:
                                if t[p] == '\\':
                                    p += 2
                                    continue
                                if t[p] == qch:
                                    p += 1
                                    break
                                p += 1
                            continue
                        if ch == '{':
                            local_depth += 1
                        elif ch == '}':
                            local_depth -= 1
                            if local_depth == 0:
                                return k, p
                        p += 1
                    return k, None
            i = j
            continue
        i += 1
    return None, None


def brace_depth_ok(t):
    depth, i, n = 0, 0, len(t)
    while i < n:
        c = t[i]
        if c == '#':
            j = t.find('\n', i)
            i = n if j < 0 else j + 1
            continue
        if c in '"\'':
            q = c
            i += 1
            while i < n:
                if t[i] == '\\':
                    i += 2
                    continue
                if t[i] == q:
                    i += 1
                    break
                i += 1
            continue
        if c == '{':
            depth += 1
        elif c == '}':
            depth -= 1
            if depth < 0:
                return False
        i += 1
    return depth == 0


open_idx, close_idx = find_stream_block(text)
if open_idx is not None:
    insert = '\n    %s\n' % include_stmt
    text = text[:open_idx + 1] + insert + text[open_idx + 1:]
    mode = 'INSERTED'
else:
    if not brace_depth_ok(text):
        sys.stderr.write('[ERROR] nginx.conf 花括号不平衡，拒绝追加 stream 块\n')
        sys.exit(2)
    if text and not text.endswith('\n'):
        text += '\n'
    text += '\nstream {\n    %s\n}\n' % include_stmt
    mode = 'APPENDED'

with open(conf, 'w', encoding='utf-8', errors='surrogateescape') as f:
    f.write(text)
print(mode)
PY
)"; then
    die "向 nginx.conf 写入 stream include 失败"
  fi
  NGINX_CONF_CHANGED=1
  ok "已将 stream include 写入 ${NGINX_CONF}（${res:-done}）"
}

wait_port_loopback() {
  local port="$1" i
  for i in $(seq 1 60); do
    if [ "$(port_addrs "$port")" = "${XRAY_LISTEN_ADDR}:${port}" ]; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

panel_restart_count() {
  local id
  id="$(compose ps -q "$PANEL_SERVICE" 2>/dev/null || true)"
  if [ -n "$id" ]; then
    docker inspect -f '{{.RestartCount}}' "$id" 2>/dev/null || echo 0
  else
    echo 0
  fi
}

wait_panel_http() {
  local i code waited=0
  for i in $(seq 1 600); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${PANEL_PORT}/dashboard/" 2>/dev/null || true)"
    case "$code" in 200|301|302|307|308) return 0 ;; esac
    if [ "$(panel_restart_count)" -ge 3 ]; then
      return 1
    fi
    sleep 0.5
    waited=$((waited + 1))
    if [ $((waited % 40)) -eq 0 ]; then
      log "等待面板就绪（首次启动需初始化数据库，可能需要一两分钟）：已等待 $((waited / 2)) 秒"
    fi
  done
  return 1
}

xray_is_ready() {
  [ "$(port_addrs "$XRAY_PORT")" = "${XRAY_LISTEN_ADDR}:${XRAY_PORT}" ] && port_lines "$XRAY_PORT" | grep -q '"xray"'
}

verify_core_config() {
  CURRENT_STAGE="校验面板 Core 配置"
  if python3 - "$PANEL_DB" "$INBOUND_TAG" "$XRAY_PORT" "$XRAY_LISTEN_ADDR" <<'PY'
import json, sqlite3, sys

db_path, tag, port, listen = sys.argv[1:5]
conn = sqlite3.connect("file:%s?mode=ro" % db_path, uri=True, timeout=10)
try:
    rows = conn.execute("select config from core_configs order by id").fetchall()
finally:
    conn.close()
for (config,) in rows:
    if isinstance(config, bytes):
        config = config.decode("utf-8")
    for inbound in json.loads(config).get("inbounds", []):
        if inbound.get("tag") == tag and inbound.get("port") == int(port) and inbound.get("listen") == listen:
            sys.exit(0)
sys.exit(1)
PY
  then
    ok "面板 Core 配置已包含 ${INBOUND_TAG}（${XRAY_LISTEN_ADDR}:${XRAY_PORT}）"
    return 0
  fi
  return 1
}

seed_core_config() {
  python3 - "$PANEL_DB" "$XRAY_CONFIG" <<'PY'
import json, sqlite3, sys

db_path, cfg_path = sys.argv[1:3]
with open(cfg_path, encoding="utf-8") as f:
    cfg = json.load(f)
tags = [inbound["tag"] for inbound in cfg.get("inbounds", []) if inbound.get("tag")]

conn = sqlite3.connect(db_path, timeout=30)
try:
    with conn:
        cur = conn.execute("update core_configs set config = ? where id = 1", (json.dumps(cfg),))
        if cur.rowcount != 1:
            sys.exit(1)
        if tags:
            placeholders = ",".join("?" for _ in tags)
            conn.execute("delete from inbounds where tag not in (%s)" % placeholders, tags)
finally:
    conn.close()
PY
}

clash_template() {
  python3 - "$1" "$PANEL_DB" <<'PY'
import sqlite3, sys

action, db_path = sys.argv[1:3]
template_name = "Mihomo Reality"
proxies_marker = '{{ conf | except("proxy-groups", "port", "mode", "rules") | yaml }}'
proxies_patch = (
    "{% for p in conf.proxies %}\n"
    "{% if p.type == \"vless\" and p[\"reality-opts\"] is mapping %}\n"
    "{% set _ = p[\"reality-opts\"].update({\"support-x25519mlkem768\": true}) %}\n"
    "{% endif %}\n"
    "{% endfor %}\n"
    + proxies_marker
)
rules_marker = "rules:\n  - MATCH,PROXY"
direct_rules = (
    "DOMAIN-SUFFIX,local",
    "DOMAIN-SUFFIX,lan",
    "DOMAIN-SUFFIX,home.arpa",
    "GEOSITE,private",
    "GEOSITE,cn",
    "GEOSITE,apple",
    "GEOSITE,google-cn",
    "GEOSITE,steam@cn",
    "GEOSITE,category-games@cn",
    "GEOSITE,win-update",
)
proxy_rules = ("GEOSITE,github", "GEOSITE,onedrive")
private_cidrs = ("127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")
rules_patch = (
    "rules:\n"
    "{% set seen = namespace(servers=[]) %}\n"
    "{% for p in conf.proxies %}\n"
    "{% if p.get(\"server\") is string and p.server.count(\".\") == 3"
    " and p.server.replace(\".\", \"\").isdigit() and p.server not in seen.servers %}\n"
    "{% set _ = seen.servers.append(p.server) %}\n"
    "  - IP-CIDR,{{ p.server }}/32,DIRECT,no-resolve\n"
    "{% endif %}\n"
    "{% endfor %}\n"
    + "".join("  - %s,DIRECT\n" % rule for rule in direct_rules)
    + "".join("  - %s,PROXY\n" % rule for rule in proxy_rules)
    + "  - GEOSITE,microsoft,DIRECT\n"
    + "  - GEOSITE,gfw,PROXY\n"
    + "".join("  - IP-CIDR,%s,DIRECT\n" % cidr for cidr in private_cidrs)
    + "  - GEOIP,CN,DIRECT\n"
    + "  - MATCH,PROXY"
)

if action == "check":
    conn = sqlite3.connect("file:%s?mode=ro" % db_path, uri=True, timeout=10)
else:
    conn = sqlite3.connect(db_path, timeout=30)
try:
    row = conn.execute(
        "select content from client_templates where template_type = 'clash_subscription' and is_system = 1 "
        "order by id limit 1"
    ).fetchone()
    content = row[0] if row else ""
    if isinstance(content, bytes):
        content = content.decode("utf-8")
    if proxies_marker not in content or rules_marker not in content:
        sys.exit(3)
    desired = content.replace(proxies_marker, proxies_patch, 1).replace(rules_marker, rules_patch, 1)
    if action == "check":
        row = conn.execute(
            "select content from client_templates where template_type = 'clash_subscription' and name = ?",
            (template_name,),
        ).fetchone()
        current = row[0] if row else None
        if isinstance(current, bytes):
            current = current.decode("utf-8")
        sys.exit(0 if current == desired else 1)
    with conn:
        exists = conn.execute(
            "select 1 from client_templates where template_type = 'clash_subscription' and name = ?",
            (template_name,),
        ).fetchone()
        if exists:
            conn.execute(
                "update client_templates set content = ? where template_type = 'clash_subscription' and name = ?",
                (desired, template_name),
            )
        else:
            conn.execute("update client_templates set is_default = 0 where template_type = 'clash_subscription'")
            conn.execute(
                "insert into client_templates (name, template_type, content, is_default, is_system) "
                "values (?, 'clash_subscription', ?, 1, 0)",
                (template_name, desired),
            )
finally:
    conn.close()
PY
}

seed_panel_db() {
  CURRENT_STAGE="写入面板 Core 配置与订阅模板"
  local what="$1" rc=0
  if ! compose stop "$PANEL_SERVICE" >/dev/null 2>&1; then
    return 1
  fi
  case "$what" in
    all) seed_core_config && clash_template write || rc=$? ;;
    template) clash_template write || rc=$? ;;
  esac
  if [ "$rc" -ne 0 ]; then
    compose start "$PANEL_SERVICE" >/dev/null 2>&1 || true
    return "$rc"
  fi
  compose start "$PANEL_SERVICE" >/dev/null 2>&1
}

verify_clash_template() {
  CURRENT_STAGE="校验面板 Clash 订阅模板"
  if python3 - "$PANEL_DB" <<'PY'
import sqlite3, sys

conn = sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True, timeout=10)
try:
    row = conn.execute(
        "select content from client_templates where template_type = 'clash_subscription' and is_default = 1 "
        "order by id limit 1"
    ).fetchone()
finally:
    conn.close()
content = row[0] if row else ""
if isinstance(content, bytes):
    content = content.decode("utf-8")
sys.exit(0 if "support-x25519mlkem768" in content and "GEOSITE,cn,DIRECT" in content else 1)
PY
  then
    ok "面板默认 Clash 订阅模板已包含 Mihomo 连接选项与分流规则"
    return 0
  fi
  return 1
}

start_pasarguard() {
  CURRENT_STAGE="启动 PasarGuard 容器"
  if ! compose up -d; then
    compose logs --tail=100 >&2 || true
    warn "PasarGuard 容器启动失败，自动回滚本次部署 ..."
    do_rollback || true
    die "PasarGuard 容器启动失败，已自动回滚"
  fi

  if ! wait_port_loopback "$NODE_PORT"; then
    compose logs --tail=100 "$NODE_SERVICE" >&2 || true
    warn "node 管理接口未在预期时间内监听 ${XRAY_LISTEN_ADDR}:${NODE_PORT}，自动回滚本次部署 ..."
    do_rollback || true
    die "node 启动失败，已自动回滚"
  fi
  ok "node 管理接口仅监听 ${XRAY_LISTEN_ADDR}:${NODE_PORT}"

  if ! wait_panel_http; then
    compose logs --tail=100 "$PANEL_SERVICE" >&2 || true
    warn "面板未在预期时间内就绪，自动回滚本次部署 ..."
    do_rollback || true
    die "面板启动失败，已自动回滚"
  fi
  ok "面板已就绪：http://127.0.0.1:${PANEL_PORT}/dashboard/"

  if [ "$DB_FRESH" = 1 ]; then
    log "首次初始化：面板数据库就绪后写入 Xray Core 配置与 Clash 订阅模板，并重启面板 ..."
    if ! seed_panel_db all || ! wait_panel_http || ! verify_core_config || ! verify_clash_template; then
      compose logs --tail=100 "$PANEL_SERVICE" >&2 || true
      warn "面板数据库初始化异常，自动回滚本次部署 ..."
      do_rollback || true
      die "面板数据库初始化失败，已自动回滚"
    fi
  else
    if ! verify_core_config; then
      warn "面板 Core 配置与脚本生成的不一致（如已在面板 Cores 页修改，可忽略）"
    fi
    local rc=0
    clash_template check || rc=$?
    if [ "$rc" -eq 1 ]; then
      log "面板 Clash 订阅模板（Mihomo Reality）与脚本版本不一致，更新并重启面板 ..."
      if seed_panel_db template && wait_panel_http && clash_template check; then
        ok "面板 Clash 订阅模板已更新"
      else
        compose up -d >/dev/null 2>&1 || true
        wait_panel_http || warn "面板未恢复运行，请在脚本目录执行 docker compose up -d"
        warn "面板 Clash 订阅模板更新失败（不影响现有部署）"
      fi
    elif [ "$rc" -ne 0 ]; then
      warn "无法识别面板默认 Clash 订阅模板格式，未生成 Mihomo Reality 订阅模板"
    fi
    if ! verify_clash_template; then
      warn "面板默认 Clash 订阅模板不是 Mihomo Reality：Mihomo 系客户端可能无法连接，且没有分流规则（可在面板 Client Templates 页把 Mihomo Reality 设为默认）"
    fi
  fi

  if xray_is_ready; then
    XRAY_READY=1
    ok "node 内的 Xray 已监听 ${XRAY_LISTEN_ADDR}:${XRAY_PORT}"
  else
    log "Xray 尚未监听 ${XRAY_LISTEN_ADDR}:${XRAY_PORT}（需在面板注册 node 后由 node 启动）"
  fi
}

stream_router_live() {
  local lines addrs addr
  lines="$(port_lines "$LISTEN_PORT")"
  [ -n "$lines" ] || return 1
  printf '%s\n' "$lines" | grep -q '"nginx"' || return 1
  addrs="$(printf '%s\n' "$lines" | awk '{print $4}' | sort -u)"
  while IFS= read -r addr; do
    case "$addr" in
      "0.0.0.0:${LISTEN_PORT}"|"[::]:${LISTEN_PORT}"|"*:${LISTEN_PORT}") ;;
      *) return 1 ;;
    esac
  done <<< "$addrs"
  lines="$(port_lines "$RELAY_PORT")"
  [ -n "$lines" ] && printf '%s\n' "$lines" | grep -q '"nginx"'
}

check_nginx_listeners() {
  local lines
  stream_router_live || return 1
  if [ "$MIGRATED_LISTEN_COUNT" -gt 0 ]; then
    lines="$(port_lines "$FALLBACK_PORT")"
    [ -n "$lines" ] && printf '%s\n' "$lines" | grep -q '"nginx"' || return 1
  fi
  return 0
}

apply_nginx_changes() {
  CURRENT_STAGE="校验并重载 Nginx"
  local out
  if ! out="$("$NGINX_BIN" -t 2>&1)"; then
    printf '%s\n' "$out" >&2
    warn "nginx -t 未通过，自动回滚 ..."
    rollback_nginx_changes
    die "Nginx 配置校验失败，已自动回滚"
  fi
  ok "nginx -t 通过"
  local handover=0
  if [ "$MIGRATED_LISTEN_COUNT" -gt 0 ] && ! stream_router_live; then
    handover=1
  fi
  NGINX_APPLIED=1
  if ! nginx_reload; then
    warn "Nginx reload 失败，自动回滚 ..."
    rollback_nginx_changes
    die "Nginx reload 失败，已自动回滚"
  fi
  sleep 1
  if ! check_nginx_listeners && [ "$handover" = 1 ]; then
    log "reload 后 stream 仍未接管 ${LISTEN_PORT}（原由站点占用），重启 Nginx 完成交接，预计中断 <1 秒 ..."
    if ! nginx_restart; then
      warn "Nginx 重启失败，自动回滚 ..."
      rollback_nginx_changes
      die "Nginx 重启失败，已自动回滚"
    fi
    sleep 1
  fi
  if ! check_nginx_listeners; then
    warn "监听校验失败，当前相关监听："
    ss -lntp 2>/dev/null | awk -v p1=":${LISTEN_PORT}" -v p2=":${FALLBACK_PORT}" -v p3=":${RELAY_PORT}" 'index($4,p1)||index($4,p2)||index($4,p3)' >&2 || true
    warn "自动回滚 ..."
    rollback_nginx_changes
    die "Nginx stream ${LISTEN_PORT} 未按预期生效（是否还有站点占用 443？），已自动回滚"
  fi
  ok "Nginx 已生效：${LISTEN_PORT} 由 stream 监听"
}

ensure_firewall_443() {
  CURRENT_STAGE="检查防火墙 443"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    if ufw status 2>/dev/null | grep -Eq '(^|[[:space:]])443/tcp[[:space:]]+ALLOW'; then
      ok "UFW 已放行 ${LISTEN_PORT}/tcp"
    else
      log "UFW 未放行 ${LISTEN_PORT}/tcp，添加放行规则 ..."
      ufw allow "${LISTEN_PORT}/tcp" >/dev/null
      touch "${STATE_DIR}/ufw_added"
    fi
  else
    log "未检测到启用的 UFW（或由面板/其他防火墙管理），请确认公网 ${LISTEN_PORT}/tcp 已放行；${XRAY_PORT}/${FALLBACK_PORT}/${RELAY_PORT}/${PANEL_PORT}/${NODE_PORT} 无需放行"
  fi
}

nginx_self_test() {
  local all_ok=1
  local lines stale legacy
  echo
  log "开始自检 ..."

  if "$NGINX_BIN" -t >/dev/null 2>&1; then ok "nginx -t 通过"; else warn "nginx -t 失败"; all_ok=0; fi

  lines="$(port_lines "$LISTEN_PORT")"
  if [ -n "$lines" ] && printf '%s\n' "$lines" | grep -q '"nginx"'; then
    ok "stream ${LISTEN_PORT} 监听正常（nginx）：$(printf '%s\n' "$lines" | awk '{print $4}' | sort -u | tr '\n' ' ')"
  else
    warn "stream ${LISTEN_PORT} 未由 nginx 监听"; all_ok=0
  fi

  lines="$(port_lines "$RELAY_PORT")"
  if [ -n "$lines" ] && printf '%s\n' "$lines" | grep -q '"nginx"'; then
    ok "Xray 中继 ${RELAY_PORT} 监听正常（nginx，PROXY protocol）"
  else
    warn "Xray 中继 ${RELAY_PORT} 未由 nginx 监听"; all_ok=0
  fi

  lines="$(port_lines "$FALLBACK_PORT")"
  if [ "$MIGRATED_LISTEN_COUNT" -gt 0 ] || [ -n "$lines" ]; then
    if printf '%s\n' "$lines" | grep -q '"nginx"'; then
      ok "本地 HTTPS 回退 ${FALLBACK_PORT} 监听正常（nginx）"
    else
      warn "本地 HTTPS 回退 ${FALLBACK_PORT} 未监听"; all_ok=0
    fi
  else
    log "原配置中没有公网 443 HTTPS 站点，无需迁移；${FALLBACK_PORT} 回退端口当前无站点监听（不影响代理与现有 80 站点）"
  fi

  stale="$("$NGINX_BIN" -T 2>/dev/null | grep -E "^[[:space:]]*listen[[:space:]]+127\.0\.0\.1:${FALLBACK_PORT}([[:space:]][^;]*)?;" | grep -v -e proxy_protocol -e quic || true)"
  if [ -n "$stale" ]; then
    warn "以下站点监听缺少 proxy_protocol 参数，经 ${LISTEN_PORT} 访问会失败（重新运行本脚本可修复）："
    printf '%s\n' "$stale" >&2
    all_ok=0
  fi

  legacy="$(python3 - "$NGINX_BIN" "$FALLBACK_PORT" <<'PY'
import re, subprocess, sys

out = subprocess.run([sys.argv[1], "-T"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout
fallback = re.escape(sys.argv[2])
path, migrated, legacy, hits = "", False, False, []
for raw in out.decode("utf-8", "replace").splitlines():
    m = re.match(r"# configuration file (.+):$", raw)
    if m:
        if migrated and legacy:
            hits.append(path)
        path, migrated, legacy = m.group(1), False, False
    elif re.match(r"\s*listen\s+127\.0\.0\.1:%s\b" % fallback, raw):
        migrated = True
    elif re.match(r"\s*if\s*\(\s*\$server_port\s*(?:!=|!~\*?)\s*[\"']?443", raw):
        legacy = True
if migrated and legacy:
    hits.append(path)
sys.stdout.write("\n".join(hits))
PY
)"
  if [ -n "$legacy" ]; then
    warn "以下站点仍按端口 ${LISTEN_PORT} 判断是否 HTTPS，经 ${LISTEN_PORT} 访问会循环重定向（重新运行本脚本可修复）："
    printf '%s\n' "$legacy" >&2
    all_ok=0
  fi

  if [ "$QUIC_LISTEN_COUNT" -gt 0 ]; then
    lines="$(port_lines "$LISTEN_PORT" u)"
    if [ -n "$lines" ] && printf '%s\n' "$lines" | grep -q '"nginx"'; then
      ok "站点 QUIC(HTTP/3) ${LISTEN_PORT}/udp 由 nginx 直接监听（不经过 stream 分流）"
    else
      warn "${LISTEN_PORT}/udp 未由 nginx 监听，站点 HTTP/3 不可用（TCP 访问不受影响）"; all_ok=0
    fi
  fi

  [ "$all_ok" = 1 ]
}

run_self_test() {
  CURRENT_STAGE="部署后自检"
  local all_ok=1 code addrs
  nginx_self_test || all_ok=0

  if service_running "$PANEL_SERVICE"; then
    ok "面板容器运行中"
  else
    warn "面板容器未运行"; all_ok=0
  fi
  if service_running "$NODE_SERVICE"; then
    ok "node 容器运行中"
  else
    warn "node 容器未运行"; all_ok=0
  fi

  addrs="$(port_addrs "$NODE_PORT")"
  if [ "$addrs" = "${XRAY_LISTEN_ADDR}:${NODE_PORT}" ]; then
    ok "node 管理接口仅监听回环：${addrs}"
  else
    warn "node 管理接口监听异常：${addrs:-无}"; all_ok=0
  fi

  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${PANEL_PORT}/dashboard/" 2>/dev/null || true)"
  case "$code" in
    200|301|302|307|308)
      ok "面板可访问：http://127.0.0.1:${PANEL_PORT}/dashboard/"
      ;;
    *)
      warn "面板访问异常（HTTP ${code:-无响应}）"; all_ok=0
      ;;
  esac

  if xray_is_ready; then
    XRAY_READY=1
    ok "Xray 仅监听回环：${XRAY_LISTEN_ADDR}:${XRAY_PORT}"
    if command -v openssl >/dev/null 2>&1; then
      local probe
      probe="$(timeout 12 bash -c "printf '' | openssl s_client -connect 127.0.0.1:${LISTEN_PORT} -servername '${REALITY_SNI}' 2>/dev/null | openssl x509 -noout -subject 2>/dev/null" || true)"
      if [ -n "$probe" ]; then
        ok "SNI 探测（${REALITY_SNI}）经 ${LISTEN_PORT} -> Xray 返回证书：${probe}"
      else
        warn "SNI 探测未取得证书（非致命）"
      fi
    fi
  else
    log "Xray 尚未监听 ${XRAY_LISTEN_ADDR}:${XRAY_PORT}：在面板完成注册 node 与创建用户后启动，届时可重新执行本脚本复核"
  fi

  if [ "$all_ok" = 1 ]; then
    ok "全部自检通过"
    return 0
  fi
  warn "自检存在失败项"
  return 1
}

panel_owner() {
  python3 - "$PANEL_DB" 2>/dev/null <<'PY' || true
import sqlite3, sys

conn = sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True, timeout=10)
try:
    row = conn.execute(
        "select a.username from admins a join admin_roles r on r.id = a.role_id where r.is_owner = 1 limit 1"
    ).fetchone()
finally:
    conn.close()
print(row[0] if row else "")
PY
}

print_summary() {
  local test_status="$1" i owner xray_state="未启动（待面板初始化）"
  if [ "$XRAY_READY" = 1 ]; then
    xray_state="已监听"
  fi
  owner="$(panel_owner)"
  echo
  echo "==================== 部署完成 ===================="
  echo "Nginx stream : 0.0.0.0:${LISTEN_PORT}  (SNI=${REALITY_SNI} -> Xray；其他/无 SNI -> 127.0.0.1:${FALLBACK_PORT}；站点经 PROXY protocol 保留访客真实 IP)"
  if [ "$QUIC_LISTEN_COUNT" -gt 0 ]; then
    echo "HTTP/3       : ${LISTEN_PORT}/udp 由站点 Nginx 直接监听（${QUIC_LISTEN_COUNT} 条监听，不经过 stream 分流，访客真实 IP 无需 PROXY protocol）"
  fi
  echo "PasarGuard   : Docker Compose 项目 ${COMPOSE_PROJECT}（network_mode: host，SQLite）"
  echo "面板         : http://127.0.0.1:${PANEL_PORT}/dashboard/"
  echo "node         : ${XRAY_LISTEN_ADDR}:${NODE_PORT}（${NODE_PROTOCOL}）"
  echo "Xray         : ${XRAY_LISTEN_ADDR}:${XRAY_PORT}  (VLESS + Reality，由 node 运行；当前${xray_state})"
  echo "SSH 隧道     : ssh -N -L ${PANEL_PORT}:127.0.0.1:${PANEL_PORT} root@<服务器IP>"
  if [ -n "$owner" ]; then
    echo "所有者账号   : ${owner}（已创建）"
  else
    echo "所有者账号   : 尚未创建"
  fi
  echo "SNI          : ${REALITY_SNI}"
  echo "Short ID     : ${SHORT_ID}"
  echo "node API Key : ${NODE_API_KEY}"
  echo "node 证书    : ${NODE_CERT}"
  echo
  echo "改动/生成的文件："
  echo "  - ${COMPOSE_FILE}"
  echo "  - ${XRAY_CONFIG}"
  echo "  - ${NODE_CERT}"
  echo "  - ${NODE_KEY}"
  echo "  - ${STREAM_CONF}"
  if [ "$NGINX_CONF_CHANGED" = 1 ]; then
    echo "  - ${NGINX_CONF} (stream 块内加入 include)"
  fi
  for i in $(seq 0 $(( ${#MIGRATED_FILES[@]} - 1 ))); do
    echo "  - ${MIGRATED_FILES[$i]} (${MIGRATED_INFO[$i]})"
  done
  echo "  - ${PANEL_DB} (SQLite)"
  echo "  - ${CRED_FILE} (凭据，权限 600)"
  echo
  echo "原始备份     : ${BACKUP_FILES}"
  echo "备份清单     : ${MANIFEST}"
  echo "回滚命令     : bash ${SCRIPT_PATH} --rollback"
  echo "后续步骤："
  if [ -n "$owner" ]; then
    echo "  面板已初始化：SSH 隧道进入面板 -> Users 新增用户 -> 分组选 Reality -> 导入该用户的订阅链接"
    echo "               订阅已内置分流规则：服务器自身、局域网与国内站点直连，其余走代理"
  else
    echo "  1. bash ${SCRIPT_DIR}/setup-panel.sh <用户名> <密码>"
    echo "     用你指定的账号创建面板所有者，并自动登记 node、新建 Host（端口 ${LISTEN_PORT}）与分组"
    echo "     （或 bash ${SCRIPT_DIR}/owner-key.sh 获取临时密钥，在面板登录页手动创建所有者，再手工完成 Nodes / Hosts / Groups）"
    echo "  2. SSH 隧道进入面板 -> Users 新增用户 -> 分组选 Reality"
    echo "  3. 复制用户订阅链接导入客户端（Mihomo 系客户端可直接使用；已内置分流规则："
    echo "     服务器自身、局域网与国内站点直连，GitHub/OneDrive/被墙站点及其余境外流量走代理）"
  fi
  echo "自检结果     : ${test_status}"
  echo "==================================================="
}

print_migrate_summary() {
  local test_status="$1" i changed=0
  echo
  echo "==================== 站点迁移完成 ===================="
  echo "Nginx stream : 0.0.0.0:${LISTEN_PORT}  (SNI 分流；其他/无 SNI -> 127.0.0.1:${FALLBACK_PORT}；站点经 PROXY protocol 保留访客真实 IP)"
  if [ "$QUIC_LISTEN_COUNT" -gt 0 ]; then
    echo "HTTP/3       : ${LISTEN_PORT}/udp 由站点 Nginx 直接监听（${QUIC_LISTEN_COUNT} 条监听，不经过 stream 分流）"
  fi
  echo
  echo "改动/生成的文件："
  if [ "$NGINX_CONF_CHANGED" = 1 ]; then
    echo "  - ${NGINX_CONF} (stream 块内加入 include)"
    changed=1
  fi
  for i in $(seq 0 $(( ${#MIGRATED_FILES[@]} - 1 ))); do
    echo "  - ${MIGRATED_FILES[$i]} (${MIGRATED_INFO[$i]})"
    changed=1
  done
  if [ "$changed" = 0 ]; then
    echo "  （无：站点已是迁移后的状态）"
  fi
  echo
  echo "原始备份     : ${BACKUP_FILES}"
  echo "备份清单     : ${MANIFEST}（本次改动的站点已记入，--rollback 时一并恢复）"
  echo "自检结果     : ${test_status}"
  echo "======================================================"
}

run_migrate() {
  CURRENT_STAGE="迁移 Nginx 站点"
  local test_status="通过"
  log "开始迁移 Nginx 站点：只处理 stream include 与 ${LISTEN_PORT} 站点，不涉及代理服务"
  UNDO_DIR="$(mktemp -d)"
  TMP_DIRS+=("$UNDO_DIR")
  mkdir -p "$STATE_DIR" "$BACKUP_DIR" "$BACKUP_FILES"
  chmod 700 "$STATE_DIR"
  touch "$MANIFEST"
  detect_nginx
  check_nginx_stream
  preflight_nginx
  report_realip
  if [ ! -f "$STREAM_CONF" ]; then
    die "未找到 stream 分流配置 ${STREAM_CONF}：请先执行 bash ${SCRIPT_PATH} 完成部署"
  fi
  if ! grep -q "listen 127.0.0.1:${RELAY_PORT} proxy_protocol;" "$STREAM_CONF"; then
    die "${STREAM_CONF} 不是当前脚本版本生成的格式：请重新执行 bash ${SCRIPT_PATH}（完整流程会重写该配置并迁移站点）"
  fi
  ensure_nginx_stream_include
  migrate_nginx_https_sites
  apply_nginx_changes
  nginx_self_test || test_status="存在失败项"
  if [ "$test_status" = "通过" ]; then ok "全部自检通过"; else warn "自检存在失败项"; fi
  print_migrate_summary "$test_status"
  if [ "$test_status" != "通过" ]; then
    exit 2
  fi
}

main() {
  local mode="install"
  case "${1:-}" in
    "") ;;
    --migrate) mode="migrate" ;;
    --rollback) mode="rollback" ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; die "未知参数：$1" ;;
  esac
  [ "$#" -le 1 ] || die "参数过多（使用 --help 查看用法）"
  RUN_MODE="$mode"

  if [ "$mode" = "rollback" ]; then
    [ "$(id -u)" -eq 0 ] || die "请以 root 身份运行"
    detect_nginx
    detect_compose_optional
    do_rollback
    exit 0
  fi

  [ "$(id -u)" -eq 0 ] || die "请以 root 身份运行"

  if [ "$mode" = "migrate" ]; then
    run_migrate
    exit
  fi

  detect_compose

  log "部署开始：Nginx Stream SNI 分流 + PasarGuard（Docker Compose，SQLite）"
  mkdir -p "$STATE_DIR" "$BACKUP_DIR" "$BACKUP_FILES" "$PANEL_DATA_DIR" "$NODE_DATA_DIR"
  chmod 700 "$STATE_DIR"
  touch "$MANIFEST"

  detect_nginx
  check_nginx_stream
  preflight
  prepare_credentials
  write_compose_file

  if ! compose pull; then
    die "拉取 PasarGuard 镜像失败，请检查网络或 Docker 配置"
  fi

  write_xray_config
  ensure_node_cert
  write_stream_conf
  migrate_nginx_https_sites
  ensure_nginx_stream_include

  if [ ! -e "$PANEL_DB" ]; then
    touch "${STATE_DIR}/db_created"
    DB_FRESH=1
  fi

  start_pasarguard
  apply_nginx_changes
  ensure_firewall_443

  local test_status="通过"
  if ! run_self_test; then test_status="存在失败项"; fi

  print_summary "$test_status"
  if [ "$test_status" != "通过" ]; then
    exit 2
  fi
}

main "$@"
