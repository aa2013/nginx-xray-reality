#!/usr/bin/env bash
set -Eeuo pipefail

readonly LISTEN_PORT=443
readonly XRAY_PORT=1443
readonly FALLBACK_PORT=8443
readonly RELAY_PORT=8444
readonly XRAY_LISTEN_ADDR="127.0.0.1"
readonly DEFAULT_SNI="www.microsoft.com"
readonly DEFAULT_XRAY_VERSION="v26.12.22"

readonly XRAY_BIN="/usr/local/bin/xray"
readonly XRAY_CONF_DIR="/usr/local/etc/xray"
readonly XRAY_CONF="${XRAY_CONF_DIR}/config.json"
readonly XRAY_UNIT="/etc/systemd/system/xray.service"
readonly XRAY_USER="xray"

readonly STATE_DIR="/root/xray-reality"
readonly BACKUP_DIR="${STATE_DIR}/backup"
readonly BACKUP_FILES="${BACKUP_DIR}/files"
readonly MANIFEST="${BACKUP_DIR}/manifest.tsv"
readonly CRED_FILE="${STATE_DIR}/credentials.env"
readonly CLASH_YAML="/root/clash-reality.yaml"
readonly DEFAULT_CLASH_MIXED_PORT="7890"

readonly STREAM_CONF_NAME="reality-sni.conf"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || echo "${BASH_SOURCE[0]:-$0}")"

REALITY_SNI="${REALITY_SNI:-}"
REALITY_DEST=""
XRAY_VERSION="${XRAY_VERSION:-$DEFAULT_XRAY_VERSION}"
XRAY_DOWNLOAD_BASE="${XRAY_DOWNLOAD_BASE:-}"
CLASH_TEMPLATE="${CLASH_TEMPLATE:-}"
CLASH_MIXED_PORT="${CLASH_MIXED_PORT:-$DEFAULT_CLASH_MIXED_PORT}"
NGINX_BIN=""
NGINX_CONF=""
STREAM_DIR=""
STREAM_CONF=""
NGINX_REALIP=0
UUID=""
PRIVATE_KEY=""
PUBLIC_KEY=""
SHORT_ID=""
SERVER_ADDR_EFFECTIVE=""
NODE_NAME=""
CURRENT_STAGE="初始化"
TMP_DIRS=()
MIGRATED_FILES=()
MIGRATED_INFO=()
MIGRATED_LISTEN_COUNT=0
QUIC_LISTEN_COUNT=0
NGINX_CONF_CHANGED=0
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
  bash $(basename "$SCRIPT_PATH")               安装 / 幂等重跑
  bash $(basename "$SCRIPT_PATH") --migrate     只迁移 / 修正 Nginx 站点（需已部署，不改动 Xray）
  bash $(basename "$SCRIPT_PATH") --rollback    回滚到首次运行前的状态
  bash $(basename "$SCRIPT_PATH") --help        显示本帮助

--migrate 用于部署之后：面板新建了 HTTPS 站点、重新保存站点设置把 listen 443 或按端口判断 HTTPS 的写法写回、
或 nginx.conf 丢了 stream include 时执行。只补回 stream include、迁移站点并校验生效；失败时只还原本次改动。

可选环境变量:
  REALITY_SNI      伪装域名（默认 ${DEFAULT_SNI}）
  XRAY_VERSION     Xray-core 版本（默认 ${DEFAULT_XRAY_VERSION}）
  SERVER_ADDR      写入客户端配置的服务器地址（默认自动探测）
  XRAY_DOWNLOAD_BASE 自定义 Xray 下载前缀（默认 GitHub Release）
  CLASH_TEMPLATE   可选：外部 Clash 配置模板路径（默认使用内置模板）
  CLASH_MIXED_PORT 模板中 {{MIXED_PORT}} 的替换值（默认 ${DEFAULT_CLASH_MIXED_PORT}）

部署结果:
  - Xray VLESS+Reality+Vision 监听 127.0.0.1:${XRAY_PORT}（仅回环）
  - Nginx stream 监听 :${LISTEN_PORT}：SNI=${REALITY_SNI} -> Xray；其余 SNI/无 SNI -> 127.0.0.1:${FALLBACK_PORT}
  - 原 HTTPS 站点 listen 443 迁移为 listen 127.0.0.1:${FALLBACK_PORT}（经 PROXY protocol 保留访客真实 IP），QUIC(HTTP/3) 监听保持 ${LISTEN_PORT}/udp 直连
  - 站点内按端口 ${LISTEN_PORT} 判断 HTTPS、X-Forwarded-Port 与自动跳转带端口的写法随监听迁移同步修正
  - Clash 配置: ${CLASH_YAML}（由内置模板渲染，可用 CLASH_TEMPLATE 覆盖）
  - 原文备份: ${BACKUP_FILES}；清单: ${MANIFEST}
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

  local unit_action
  unit_action="$(manifest_action "$XRAY_UNIT")"
  if [ "$unit_action" = "CREATED" ]; then
    systemctl disable --now xray >/dev/null 2>&1 || true
  elif [ "$unit_action" = "MODIFIED" ]; then
    systemctl stop xray >/dev/null 2>&1 || true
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

  systemctl daemon-reload >/dev/null 2>&1 || true

  [ -n "$STREAM_DIR" ] && rmdir "$STREAM_DIR" 2>/dev/null || true
  rmdir "$XRAY_CONF_DIR" 2>/dev/null || true
  rmdir "$BACKUP_FILES" 2>/dev/null || true

  if [ -f "${STATE_DIR}/created_user" ]; then
    rm -f "${STATE_DIR}/created_user"
    if id -u "$XRAY_USER" >/dev/null 2>&1; then
      userdel "$XRAY_USER" >/dev/null 2>&1 || warn "删除用户 ${XRAY_USER} 失败（可忽略）"
    fi
  fi
  rm -f "$CRED_FILE"

  if [ -f "${STATE_DIR}/ufw_added" ]; then
    ufw delete allow "${LISTEN_PORT}/tcp" >/dev/null 2>&1 || true
    rm -f "${STATE_DIR}/ufw_added"
  fi

  if "$NGINX_BIN" -t >/dev/null 2>&1; then
    if nginx_restart; then
      ok "回滚完成：Nginx 已恢复原配置并重启，Xray 已停止并移除"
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

check_port_owner() {
  local port="$1" owner="$2" lines
  lines="$(port_lines "$port")"
  [ -n "$lines" ] || return 0
  if printf '%s\n' "$lines" | grep -vq "\"${owner}\""; then
    printf '%s\n' "$lines" >&2
    die "端口 ${port} 已被其他进程占用（仅允许 ${owner}），请先处理"
  fi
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
  local c
  for c in curl openssl python3 systemctl ss sha256sum awk sed grep; do
    command -v "$c" >/dev/null 2>&1 || die "缺少必需命令：${c}"
  done
  [[ "$XRAY_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "XRAY_VERSION 格式不合法（应形如 v26.12.22）：${XRAY_VERSION}"

  preflight_nginx
  check_port_owner "$XRAY_PORT" "xray"
  ok "端口占用检查通过（${LISTEN_PORT}/${FALLBACK_PORT}/${RELAY_PORT} 仅允许 nginx，${XRAY_PORT} 仅允许 xray）"

  local real_sni
  real_sni="$(printf '%s' "${REALITY_SNI:-$DEFAULT_SNI}" | tr -d '[:space:]')"
  [[ "$real_sni" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "$real_sni" == *.* ]] \
    || die "REALITY_SNI 格式不合法：${real_sni:-<empty>}"
  report_realip

  if ! [[ "$CLASH_MIXED_PORT" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$CLASH_MIXED_PORT" -gt 65535 ]; then
    die "CLASH_MIXED_PORT 不合法（应为 1-65535 的整数）：${CLASH_MIXED_PORT}"
  fi
  if [ -n "$CLASH_TEMPLATE" ]; then
    [ -f "$CLASH_TEMPLATE" ] || die "找不到 Clash 配置模板：${CLASH_TEMPLATE}"
    [ -r "$CLASH_TEMPLATE" ] || die "无法读取 Clash 配置模板：${CLASH_TEMPLATE}"
    ok "Clash 配置模板就绪（${CLASH_TEMPLATE}）"
  else
    ok "Clash 配置将使用内置模板渲染"
  fi
}

install_xray() {
  CURRENT_STAGE="安装 Xray-core ${XRAY_VERSION}"
  local need_install=1 installed_ver=""
  if [ -x "$XRAY_BIN" ]; then
    installed_ver="$("$XRAY_BIN" version 2>/dev/null || true)"
  fi
  if [[ "${installed_ver%%$'\n'*}" == "Xray ${XRAY_VERSION#v} "* ]]; then
    need_install=0
    ok "已安装 Xray ${XRAY_VERSION#v}，跳过下载"
  fi
  [ "$need_install" = 0 ] && { [ -x "$XRAY_BIN" ] || die "Xray 可执行文件不存在：${XRAY_BIN}"; return 0; }

  if ! command -v unzip >/dev/null 2>&1; then
    command -v apt-get >/dev/null 2>&1 || die "缺少 unzip，且无法通过 apt-get 自动安装"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq unzip >/dev/null 2>&1 || die "安装 unzip 失败"
  fi

  local arch asset base url
  case "$(uname -m)" in
    x86_64|amd64) arch="amd64"; asset="Xray-linux-64.zip" ;;
    aarch64|arm64) arch="arm64"; asset="Xray-linux-arm64-v8a.zip" ;;
    *) die "不支持的 CPU 架构：$(uname -m)" ;;
  esac
  base="${XRAY_DOWNLOAD_BASE:-https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}}"
  base="${base%/}"
  url="${base}/${asset}"

  local tmp
  tmp="$(mktemp -d)"
  TMP_DIRS+=("$tmp")
  log "下载官方 Xray-core ${XRAY_VERSION} (${arch})：${url}"
  curl -fsSL --retry 3 --connect-timeout 15 --max-time 300 -o "${tmp}/${asset}" "$url" \
    || die "Xray 下载失败，请检查网络或通过 XRAY_DOWNLOAD_BASE 指定镜像"

  local dgst_file="${tmp}/${asset}.dgst" expected actual
  if curl -fsSL --retry 2 --connect-timeout 15 --max-time 60 -o "$dgst_file" "${url}.dgst"; then
    expected="$(grep -E '^SHA2-256=' "$dgst_file" | awk '{print $2}' | tr -d '\r' | head -n1)"
    actual="$(sha256sum "${tmp}/${asset}" | awk '{print $1}')"
    [ -n "$expected" ] || die "无法从 .dgst 解析 SHA2-256"
    [ "$expected" = "$actual" ] || die "Xray 安装包 SHA2-256 校验失败（expected=${expected}, got=${actual}）"
    ok "Xray 安装包 SHA2-256 校验通过"
  elif [ -n "$XRAY_DOWNLOAD_BASE" ]; then
    warn "自定义下载源无 .dgst 文件，跳过校验"
  else
    die "无法下载 .dgst 校验文件，中止安装"
  fi

  if ! unzip -q -o "${tmp}/${asset}" -d "${tmp}/unpack"; then
    die "解压 Xray 安装包失败"
  fi
  [ -f "${tmp}/unpack/xray" ] || die "安装包内未找到 xray 二进制"
  backup_path "$XRAY_BIN"
  install -m 0755 "${tmp}/unpack/xray" "$XRAY_BIN"
  ok "已安装 $("$XRAY_BIN" version 2>/dev/null | sed -n '1p')"
}

ensure_xray_user() {
  if ! id -u "$XRAY_USER" >/dev/null 2>&1; then
    useradd --system --user-group --no-create-home --shell /usr/sbin/nologin "$XRAY_USER" \
      || die "创建系统用户 ${XRAY_USER} 失败"
    touch "${STATE_DIR}/created_user"
    ok "已创建系统用户 ${XRAY_USER}"
  fi
}

prepare_credentials() {
  CURRENT_STAGE="准备 Reality 凭据"
  local env_sni="${REALITY_SNI:-}"
  local saved_sni=""

  if [ -f "$CRED_FILE" ]; then
    source "$CRED_FILE"
    UUID="${RP_UUID:-}"
    PRIVATE_KEY="${RP_PRIVATE_KEY:-}"
    PUBLIC_KEY="${RP_PUBLIC_KEY:-}"
    SHORT_ID="${RP_SHORT_ID:-}"
    saved_sni="${RP_REALITY_SNI:-}"
  fi

  if [ -z "$UUID" ] && [ -f "$XRAY_CONF" ]; then
    local parsed
    mapfile -t parsed < <(python3 - "$XRAY_CONF" <<'PY'
import json, sys
vals = ["", "", "", ""]
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        cfg = json.load(f)
    inb = cfg["inbounds"][0]
    vals[0] = inb["settings"]["clients"][0].get("id", "")
    rs = inb["streamSettings"]["realitySettings"]
    vals[1] = rs.get("privateKey", "")
    sids = rs.get("shortIds") or []
    vals[2] = sids[0] if sids else ""
    sns = rs.get("serverNames") or []
    vals[3] = sns[0] if sns else ""
except Exception:
    pass
for v in vals:
    print(v)
PY
)
    if [ "${#parsed[@]}" -ge 4 ]; then
      UUID="${parsed[0]}"
      PRIVATE_KEY="${parsed[1]}"
      SHORT_ID="${parsed[2]}"
      [ -n "$saved_sni" ] || saved_sni="${parsed[3]}"
    fi
  fi

  REALITY_SNI="$(printf '%s' "${env_sni:-${saved_sni:-$DEFAULT_SNI}}" | tr -d '[:space:]')"
  [[ "$REALITY_SNI" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "$REALITY_SNI" == *.* ]] \
    || die "REALITY_SNI 格式不合法：${REALITY_SNI:-<empty>}"
  REALITY_DEST="${REALITY_SNI}:${LISTEN_PORT}"

  [ -n "$UUID" ] || UUID="$("$XRAY_BIN" uuid | tr -d '\r\n')"
  if [ -z "$PRIVATE_KEY" ]; then
    local key_out
    key_out="$("$XRAY_BIN" x25519)"
    PRIVATE_KEY="$(printf '%s\n' "$key_out" | awk -F': *' 'tolower($1) ~ /^private ?key$/ {print $2; exit}')"
    PUBLIC_KEY="$(printf '%s\n' "$key_out" | awk -F': *' '/PublicKey|Public ?Key/ {print $2; exit}')"
  elif [ -z "$PUBLIC_KEY" ]; then
    PUBLIC_KEY="$("$XRAY_BIN" x25519 -i "$PRIVATE_KEY" | awk -F': *' '/PublicKey|Public ?Key/ {print $2; exit}')"
  fi
  [ -n "$SHORT_ID" ] || SHORT_ID="$(openssl rand -hex 8 | tr -d '\r\n')"

  [[ "$UUID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
    || die "UUID 格式异常：${UUID}"
  [[ "$PRIVATE_KEY" =~ ^[A-Za-z0-9_-]{43}$ ]] || die "Reality 私钥格式异常"
  [[ "$PUBLIC_KEY" =~ ^[A-Za-z0-9_-]{43}$ ]] || die "Reality 公钥格式异常"
  if ! [[ "$SHORT_ID" =~ ^[0-9a-fA-F]{2,32}$ ]] || [ $(( ${#SHORT_ID} % 2 )) -ne 0 ]; then
    die "shortId 格式异常：${SHORT_ID}"
  fi

  cat > "$CRED_FILE" <<EOF
RP_UUID='${UUID}'
RP_PRIVATE_KEY='${PRIVATE_KEY}'
RP_PUBLIC_KEY='${PUBLIC_KEY}'
RP_SHORT_ID='${SHORT_ID}'
RP_REALITY_SNI='${REALITY_SNI}'
EOF
  chmod 600 "$CRED_FILE"
  ok "凭据已准备（重跑会自动复用；保存于 ${CRED_FILE}）"
}

write_xray_config() {
  CURRENT_STAGE="写入 Xray 配置"
  mkdir -p "$XRAY_CONF_DIR"
  backup_path "$XRAY_CONF"
  RP_UUID="$UUID" RP_PRIVATE_KEY="$PRIVATE_KEY" RP_REALITY_SNI="$REALITY_SNI" RP_REALITY_DEST="$REALITY_DEST" \
  RP_SHORT_ID="$SHORT_ID" RP_XRAY_LISTEN="$XRAY_LISTEN_ADDR" RP_XRAY_PORT="$XRAY_PORT" \
  python3 - "$XRAY_CONF" <<'PY'
import json, os, sys
env = os.environ
cfg = {
    "log": {"loglevel": "warning"},
    "inbounds": [{
        "tag": "vless-reality",
        "listen": env["RP_XRAY_LISTEN"],
        "port": int(env["RP_XRAY_PORT"]),
        "protocol": "vless",
        "settings": {
            "clients": [{"id": env["RP_UUID"], "flow": "xtls-rprx-vision"}],
            "decryption": "none",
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
    }],
    "outbounds": [{"tag": "direct", "protocol": "freedom", "settings": {}}],
}
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write("\n")
PY
  chown root:"$XRAY_USER" "$XRAY_CONF_DIR" "$XRAY_CONF"
  chmod 750 "$XRAY_CONF_DIR"
  chmod 640 "$XRAY_CONF"

  local test_out
  if ! test_out="$("$XRAY_BIN" run -test -config "$XRAY_CONF" 2>&1)"; then
    printf '%s\n' "$test_out" >&2
    die "Xray 配置校验失败"
  fi
  ok "Xray 配置校验通过（${XRAY_CONF}）"
}

write_xray_service() {
  CURRENT_STAGE="写入 Xray systemd 服务"
  backup_path "$XRAY_UNIT"
  cat > "$XRAY_UNIT" <<EOF
[Unit]
Description=Xray Service (VLESS Reality, loopback only)
Documentation=https://github.com/XTLS/Xray-core
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=${XRAY_USER}
Group=${XRAY_USER}
ExecStart=${XRAY_BIN} run -config ${XRAY_CONF}
Restart=on-failure
RestartSec=3
LimitNPROC=10000
LimitNOFILE=1000000
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$XRAY_UNIT"
  systemctl daemon-reload
  systemctl enable xray >/dev/null 2>&1 || true
  if ! systemctl restart xray; then
    journalctl -u xray -n 30 --no-pager >&2 || true
    die "Xray 服务启动失败"
  fi
  ok "Xray 服务已启动（systemd: xray）"
}

start_xray_and_check() {
  CURRENT_STAGE="启动 Xray 并校验监听"
  local i lines addrs
  for i in $(seq 1 20); do
    lines="$(port_lines "$XRAY_PORT")"
    if [ -n "$lines" ] && printf '%s\n' "$lines" | grep -q '"xray"'; then break; fi
    if ! systemctl is-active --quiet xray; then break; fi
    sleep 0.5
  done
  lines="$(port_lines "$XRAY_PORT")"
  addrs="$(printf '%s\n' "$lines" | awk '{print $4}' | sort -u)"
  if [ "$addrs" != "${XRAY_LISTEN_ADDR}:${XRAY_PORT}" ] || ! printf '%s\n' "$lines" | grep -q '"xray"'; then
    journalctl -u xray -n 30 --no-pager >&2 || true
    die "Xray 未按预期仅监听 ${XRAY_LISTEN_ADDR}:${XRAY_PORT}（当前：${addrs:-无}）"
  fi
  ok "Xray 仅监听 ${XRAY_LISTEN_ADDR}:${XRAY_PORT}"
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
  local lines addrs
  stream_router_live || return 1
  if [ "$MIGRATED_LISTEN_COUNT" -gt 0 ]; then
    lines="$(port_lines "$FALLBACK_PORT")"
    [ -n "$lines" ] && printf '%s\n' "$lines" | grep -q '"nginx"' || return 1
  fi
  [ "$RUN_MODE" = "migrate" ] && return 0

  lines="$(port_lines "$XRAY_PORT")"
  addrs="$(printf '%s\n' "$lines" | awk '{print $4}' | sort -u)"
  [ "$addrs" = "${XRAY_LISTEN_ADDR}:${XRAY_PORT}" ] || return 1
  printf '%s\n' "$lines" | grep -q '"xray"' || return 1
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
    log "未检测到启用的 UFW（或由面板/其他防火墙管理），请确认公网 ${LISTEN_PORT}/tcp 已放行；${XRAY_PORT}/${FALLBACK_PORT}/${RELAY_PORT} 无需放行"
  fi
}

write_clash_yaml() {
  CURRENT_STAGE="生成 Clash 配置"
  local server_addr="${SERVER_ADDR:-}" tpl_label

  if [ -z "$server_addr" ]; then
    server_addr="$(curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null | tr -d '\r\n' || true)"
  fi
  if ! [[ "$server_addr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    server_addr="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  [[ "$server_addr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "无法确定服务器公网 IP，请通过 SERVER_ADDR=x.x.x.x 指定"
  SERVER_ADDR_EFFECTIVE="$server_addr"
  NODE_NAME="Reality-${server_addr}"

  backup_path "$CLASH_YAML"
  RP_T_TEMPLATE="$CLASH_TEMPLATE" RP_T_NODE_NAME="$NODE_NAME" RP_T_SERVER_ADDR="$server_addr" RP_T_PORT="$LISTEN_PORT" RP_T_MIXED_PORT="$CLASH_MIXED_PORT" \
  RP_T_UUID="$UUID" RP_T_SNI="$REALITY_SNI" RP_T_PUBLIC_KEY="$PUBLIC_KEY" RP_T_SHORT_ID="$SHORT_ID" \
  python3 - "$CLASH_YAML" <<'PY'
import os, re, sys

out_path = sys.argv[1]
template_path = os.environ.get("RP_T_TEMPLATE", "")
env = os.environ
mapping = {
    "{{NODE_NAME}}": env["RP_T_NODE_NAME"],
    "{{SERVER_ADDR}}": env["RP_T_SERVER_ADDR"],
    "{{PORT}}": env["RP_T_PORT"],
    "{{MIXED_PORT}}": env["RP_T_MIXED_PORT"],
    "{{UUID}}": env["RP_T_UUID"],
    "{{REALITY_SNI}}": env["RP_T_SNI"],
    "{{PUBLIC_KEY}}": env["RP_T_PUBLIC_KEY"],
    "{{SHORT_ID}}": env["RP_T_SHORT_ID"],
}

if template_path:
    with open(template_path, encoding="utf-8") as f:
        text = f.read()
else:
    text = """mixed-port: {{MIXED_PORT}}
allow-lan: false
mode: rule
log-level: info
ipv6: false

proxies:
  - name: "{{NODE_NAME}}"
    type: vless
    server: {{SERVER_ADDR}}
    port: {{PORT}}
    uuid: {{UUID}}
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: {{REALITY_SNI}}
    client-fingerprint: chrome
    reality-opts:
      public-key: {{PUBLIC_KEY}}
      short-id: {{SHORT_ID}}
      support-x25519mlkem768: true

proxy-groups:
  - name: "PROXY"
    type: select
    proxies:
      - "{{NODE_NAME}}"
      - DIRECT

rules:
  - IP-CIDR,{{SERVER_ADDR}}/32,DIRECT,no-resolve
  - DOMAIN-SUFFIX,local,DIRECT
  - DOMAIN-SUFFIX,lan,DIRECT
  - DOMAIN-SUFFIX,home.arpa,DIRECT
  - GEOSITE,private,DIRECT
  - GEOSITE,cn,DIRECT
  - GEOSITE,apple,DIRECT
  - GEOSITE,google-cn,DIRECT
  - GEOSITE,steam@cn,DIRECT
  - GEOSITE,category-games@cn,DIRECT
  - GEOSITE,win-update,DIRECT
  - GEOSITE,github,PROXY
  - GEOSITE,onedrive,PROXY
  - GEOSITE,microsoft,DIRECT
  - GEOSITE,gfw,PROXY
  - IP-CIDR,127.0.0.0/8,DIRECT
  - IP-CIDR,10.0.0.0/8,DIRECT
  - IP-CIDR,172.16.0.0/12,DIRECT
  - IP-CIDR,192.168.0.0/16,DIRECT
  - GEOIP,CN,DIRECT
  - MATCH,PROXY
"""

for key, value in mapping.items():
    text = text.replace(key, value)

left = sorted(set(re.findall(r"\{\{[A-Z0-9_]+\}\}", text)))
if left:
    sys.stderr.write("[ERROR] 模板存在未识别的占位符: %s\n" % ", ".join(left))
    sys.exit(2)

if not text.endswith("\n"):
    text += "\n"

with open(out_path, "w", encoding="utf-8", newline="\n") as f:
    f.write(text)
PY
  chmod 600 "$CLASH_YAML"
  if [ -n "$CLASH_TEMPLATE" ]; then tpl_label="外部模板 ${CLASH_TEMPLATE}"; else tpl_label="内置模板"; fi
  ok "Clash 配置已生成：${CLASH_YAML}（${tpl_label}）"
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
  local all_ok=1 lines addrs
  nginx_self_test || all_ok=0

  lines="$(port_lines "$XRAY_PORT")"
  addrs="$(printf '%s\n' "$lines" | awk '{print $4}' | sort -u | tr '\n' ' ')"
  if [ "$(printf '%s\n' "$lines" | awk '{print $4}' | sort -u)" = "${XRAY_LISTEN_ADDR}:${XRAY_PORT}" ] && printf '%s\n' "$lines" | grep -q '"xray"'; then
    ok "Xray 本地端口监听正常且仅绑定回环：${addrs}"
  else
    warn "Xray 监听异常：${addrs:-无}"; all_ok=0
  fi

  if command -v openssl >/dev/null 2>&1; then
    local probe
    probe="$(timeout 12 bash -c "printf '' | openssl s_client -connect 127.0.0.1:${LISTEN_PORT} -servername '${REALITY_SNI}' 2>/dev/null | openssl x509 -noout -subject 2>/dev/null" || true)"
    if [ -n "$probe" ]; then
      ok "SNI 探测（${REALITY_SNI}）经 443 -> Xray 返回证书：${probe}"
    else
      warn "SNI 探测未取得证书（非致命，不影响代理自检）"
    fi
  fi

  local tmp socks_port
  tmp="$(mktemp -d)"
  TMP_DIRS+=("$tmp")
  socks_port="$(python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)"
  RP_C_UUID="$UUID" RP_C_PUBLIC_KEY="$PUBLIC_KEY" RP_C_SHORT_ID="$SHORT_ID" RP_C_SNI="$REALITY_SNI" \
  RP_C_SOCKS_PORT="$socks_port" RP_LISTEN_PORT="$LISTEN_PORT" \
  python3 - "$tmp/client.json" <<'PY'
import json, os, sys
env = os.environ
cfg = {
    "log": {"loglevel": "warning"},
    "inbounds": [{
        "listen": "127.0.0.1",
        "port": int(env["RP_C_SOCKS_PORT"]),
        "protocol": "socks",
        "settings": {"udp": True},
    }],
    "outbounds": [{
        "protocol": "vless",
        "settings": {
            "address": "127.0.0.1",
            "port": int(env["RP_LISTEN_PORT"]),
            "id": env["RP_C_UUID"],
            "encryption": "none",
            "flow": "xtls-rprx-vision",
        },
        "streamSettings": {
            "network": "tcp",
            "security": "reality",
            "realitySettings": {
                "serverName": env["RP_C_SNI"],
                "fingerprint": "chrome",
                "publicKey": env["RP_C_PUBLIC_KEY"],
                "shortId": env["RP_C_SHORT_ID"],
                "spiderX": "/",
            },
        },
    }],
}
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
PY

  "$XRAY_BIN" run -config "$tmp/client.json" > "${tmp}/client.log" 2>&1 &
  local client_pid=$!
  local ready=0 i
  for i in $(seq 1 20); do
    if port_lines "$socks_port" | grep -q '"xray"'; then ready=1; break; fi
    if ! kill -0 "$client_pid" 2>/dev/null; then break; fi
    sleep 0.25
  done

  if [ "$ready" != 1 ]; then
    warn "临时 Xray 客户端启动失败，日志："
    cat "${tmp}/client.log" >&2 || true
    all_ok=0
  else
    local egress
    if egress="$(curl -fsS --max-time 25 -x "socks5h://127.0.0.1:${socks_port}" https://api.ipify.org 2>/dev/null | tr -d '\r\n')" \
      && [[ "$egress" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      ok "端到端代理自检通过：127.0.0.1:${LISTEN_PORT}（SNI 分流）-> Xray Reality -> 外网，出口 IP ${egress}"
    else
      warn "端到端代理自检失败：经 VLESS+Reality 无法访问 https://api.ipify.org"
      cat "${tmp}/client.log" >&2 || true
      all_ok=0
    fi
  fi
  kill "$client_pid" 2>/dev/null || true
  wait "$client_pid" 2>/dev/null || true

  if [ "$all_ok" = 1 ]; then
    ok "全部自检通过"
    return 0
  fi
  warn "自检存在失败项"
  return 1
}

print_summary() {
  local test_status="$1" i
  echo
  echo "==================== 部署完成 ===================="
  echo "Nginx stream : 0.0.0.0:${LISTEN_PORT}  (SNI=${REALITY_SNI} -> Xray；其他/无 SNI -> 127.0.0.1:${FALLBACK_PORT}；站点经 PROXY protocol 保留访客真实 IP)"
  if [ "$QUIC_LISTEN_COUNT" -gt 0 ]; then
    echo "HTTP/3       : ${LISTEN_PORT}/udp 由站点 Nginx 直接监听（${QUIC_LISTEN_COUNT} 条监听，不经过 stream 分流，访客真实 IP 无需 PROXY protocol）"
  fi
  echo "Xray         : ${XRAY_LISTEN_ADDR}:${XRAY_PORT}  (VLESS + Reality + xtls-rprx-vision，仅回环)"
  echo "客户端连接   : ${SERVER_ADDR_EFFECTIVE}:${LISTEN_PORT}"
  echo "SNI          : ${REALITY_SNI}"
  echo "UUID         : ${UUID}"
  echo "Public Key   : ${PUBLIC_KEY}"
  echo "Short ID     : ${SHORT_ID}"
  echo
  echo "Clash 配置   : ${CLASH_YAML}  (由内置模板渲染，Mihomo / Clash Meta 内核通用)"
  echo "节点片段："
  sed -n '/^proxies:/,/^proxy-groups:/p' "$CLASH_YAML" | sed '$d'
  echo "改动/生成的文件："
  echo "  - ${XRAY_BIN}"
  echo "  - ${XRAY_CONF}"
  echo "  - ${XRAY_UNIT}"
  echo "  - ${STREAM_CONF}"
  [ "$NGINX_CONF_CHANGED" = 1 ] && echo "  - ${NGINX_CONF} (stream 块内加入 include)"
  for i in $(seq 0 $(( ${#MIGRATED_FILES[@]} - 1 ))); do
    echo "  - ${MIGRATED_FILES[$i]} (${MIGRATED_INFO[$i]})"
  done
  echo "  - ${CLASH_YAML}"
  echo "  - ${CRED_FILE} (凭据，权限 600)"
  echo
  echo "原始备份     : ${BACKUP_FILES}"
  echo "备份清单     : ${MANIFEST}"
  echo "回滚命令     : bash ${SCRIPT_PATH} --rollback"
  echo "自检结果     : ${test_status}"
  echo "=================================================="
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
    do_rollback
    exit 0
  fi

  [ "$(id -u)" -eq 0 ] || die "请以 root 身份运行"

  if [ "$mode" = "migrate" ]; then
    run_migrate
    exit
  fi

  log "部署开始：Nginx Stream SNI 分流 + Xray VLESS+Reality+Vision（Xray ${XRAY_VERSION}）"
  mkdir -p "$STATE_DIR" "$BACKUP_DIR" "$BACKUP_FILES"
  touch "$MANIFEST"

  detect_nginx
  check_nginx_stream
  preflight

  install_xray
  ensure_xray_user
  prepare_credentials
  write_xray_config
  write_xray_service
  start_xray_and_check

  write_stream_conf
  migrate_nginx_https_sites
  ensure_nginx_stream_include
  apply_nginx_changes

  ensure_firewall_443
  write_clash_yaml

  local test_status="通过"
  if ! run_self_test; then test_status="存在失败项"; fi

  print_summary "$test_status"
  if [ "$test_status" != "通过" ]; then
    exit 2
  fi
}

main "$@"
