# nginx-xray-reality

一键部署 Nginx Stream（SNI 分流）+ Xray-core VLESS + Reality + Vision，并渲染 Clash 配置（单文件脚本，内置模板）。

本仓库提供两套部署脚本，按需选择：

- `install-xray.sh`：Nginx Stream SNI 分流 + 独立 Xray-core（无面板，本文档以下内容）
- `pasarguard/install.sh`：Nginx Stream SNI 分流 + PasarGuard 管理面板（Docker Compose + SQLite，Xray 由 node 容器运行），说明见 [`pasarguard/README.md`](pasarguard/README.md)

## 功能

- 公网 `443` 仅由 Nginx stream（`ssl_preread`）监听，按 TLS SNI 分流：
  - SNI 为伪装域名 → Xray VLESS + Reality + `xtls-rprx-vision`（经 `127.0.0.1:8444` 中继去除 PROXY protocol 头后转发到 `127.0.0.1:1443`）
  - 其他 SNI / 无 SNI → `127.0.0.1:8443`（本地 HTTPS 站点回退）
- Xray 仅监听 `127.0.0.1:1443`，不直接暴露公网。
- 现有 HTTPS 站点仅把 `listen 443` 迁移为 `listen 127.0.0.1:8443`，域名、证书、站点内容不动；stream 通过 PROXY protocol 传递访客地址，站点日志与按 IP 的访问限制看到的仍是访客真实 IP。
- 开启 HTTP/3 的站点，其 `listen 443 quic`（UDP 监听）保持不变，仍由 Nginx 直接提供服务。
- 站点内依赖监听端口的写法随迁移同步修正（面板“强制 HTTPS”生成的按端口判断、`X-Forwarded-Port`、Nginx 自动跳转带端口），站点行为与迁移前一致。
- 安装官方 Xray-core（GitHub Release，SHA2-256 校验），systemd 管理，专用无登录用户 `xray` 运行。
- 幂等重跑；`--rollback` 一键回滚；部署后自动自检；失败自动回滚。
- `--migrate`：只迁移 / 修正 Nginx 站点（面板新建 HTTPS 站点或改回站点配置后使用），不重跑部署，失败时只还原本次改动。
- 内置 Clash 配置模板：端口、地址、凭据均为占位符，不写死；按 GeoIP / GeoSite 分流（大陆直连、国外走代理），渲染输出 `/root/clash-reality.yaml`。

## 目录

| 文件 | 说明 |
| --- | --- |
| `install-xray.sh` | 独立 Xray 一键部署脚本（内置 Clash 配置模板） |
| `pasarguard/install.sh` | PasarGuard 面板 + node 一键部署脚本（Docker Compose，镜像版本固定） |
| `pasarguard/setup-panel.sh` | 用指定的用户名密码创建面板所有者，并自动登记 node、Host、分组 |
| `pasarguard/owner-key.sh` | 生成一次性临时密钥，用于在面板登录页手动创建所有者 |
| `pasarguard/docker-compose.yml` | PasarGuard 面板与 node 的 Docker Compose 配置（脚本会按环境变量重写） |
| `pasarguard/data/xray_config.json` | VLESS Reality 入站配置模板（占位符由脚本自动填充，部署时写入面板数据库） |
| `pasarguard/README.md` | PasarGuard 部署说明 |
| `README.md` | 说明文档 |

Clash 配置模板已内嵌在 `install-xray.sh` 中，无需单独文件。

## 环境要求

- Ubuntu / Debian，root 权限
- 已安装 Nginx，且包含 `--with-stream` 与 `--with-stream_ssl_preread_module`（脚本会检查；Debian/Ubuntu 系统 Nginx 缺模块时会尝试安装 `libnginx-mod-stream`）
- `systemd`、`python3`、`curl`、`openssl`、`unzip`、`ss`
- 支持系统 `/etc/nginx` 与面板编译版 Nginx（自动识别 `/www/server/nginx` 等路径）
- 公网 `443/tcp` 可访问（UFW 启用时脚本会检查，未放行则添加放行规则）

## 快速开始

只需上传单个脚本：

```bash
scp install-xray.sh root@<SERVER_IP>:/root/

bash /root/install-xray.sh              # 安装 / 幂等重跑
bash /root/install-xray.sh --migrate    # 部署之后：只迁移 / 修正 Nginx 站点
bash /root/install-xray.sh --rollback   # 回滚
bash /root/install-xray.sh --help       # 帮助
```

### 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `REALITY_SNI` | `www.microsoft.com` | 伪装域名，同时作为 Reality `dest` 主机（`REALITY_SNI:443`） |
| `XRAY_VERSION` | `v26.12.22` | Xray-core 版本 |
| `SERVER_ADDR` | 自动探测公网 IPv4 | 渲染到模板 `{{SERVER_ADDR}}` |
| `XRAY_DOWNLOAD_BASE` | GitHub Release | 自定义下载前缀 |
| `CLASH_TEMPLATE` | 使用内置模板 | 可选：外部 Clash 配置模板路径（覆盖内置模板） |
| `CLASH_MIXED_PORT` | `7890` | 模板 `{{MIXED_PORT}}` 的替换值 |

示例：

```bash
CLASH_MIXED_PORT=1080 bash /root/install-xray.sh
REALITY_SNI=www.apple.com bash /root/install-xray.sh
CLASH_TEMPLATE=/root/custom-template bash /root/install-xray.sh
```

## 内置模板与占位符

Clash 配置模板已内嵌在 `install-xray.sh` 中，端口、地址与凭据均使用占位符，由脚本渲染时替换：

| 占位符 | 替换值 |
| --- | --- |
| `{{NODE_NAME}}` | `Reality-<服务器地址>` |
| `{{SERVER_ADDR}}` | 服务器地址（`SERVER_ADDR` 或自动探测） |
| `{{PORT}}` | 服务端公网监听端口（当前架构为 443） |
| `{{MIXED_PORT}}` | 客户端本地混合端口（`CLASH_MIXED_PORT`，默认 7890） |
| `{{UUID}}` | VLESS 用户 UUID |
| `{{REALITY_SNI}}` | Reality 伪装域名 |
| `{{PUBLIC_KEY}}` | Reality 公钥 |
| `{{SHORT_ID}}` | Reality shortId |

规则：

- 输出 `/root/clash-reality.yaml`（权限 `600`）；渲染后若残留未知 `{{...}}` 占位符则报错退出。
- 预检阶段会检查 `CLASH_MIXED_PORT` 为 1–65535 的整数；若通过 `CLASH_TEMPLATE` 指定外部模板，还会检查文件存在可读，缺失时在改动系统前退出。
- 内置模板不含密钥；渲染后的配置含凭据，请勿公开分享。
- 默认使用内置模板，无需额外文件；如使用外部 `CLASH_TEMPLATE`，该文件为输入文件，`--rollback` 不会删除它。

内置模板内容：

```yaml
mixed-port: {{MIXED_PORT}}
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
```

其中 `IP-CIDR,{{SERVER_ADDR}}/32,DIRECT,no-resolve` 让访问服务器自身（面板端口、SSH、80 等）的流量直连，不经过代理，避免经代理回环或第三方代理不支持非常规端口导致面板/SSH 无法访问。

分流逻辑：

- `GEOSITE,private,DIRECT` 与私网 IP 规则（不带 `no-resolve`）让局域网/内网域名直连；
- `GEOSITE,cn,DIRECT`：常见大陆域名直连；
- `GEOSITE,apple,DIRECT`：苹果及 iCloud 相关域名直连；
- `GEOSITE,google-cn,DIRECT`：Google 在中国可直连的静态资源、字体、更新、Android/GMS 辅助服务等域名直连（完整 Google 服务仍走代理）；
- `GEOSITE,steam@cn,DIRECT`、`GEOSITE,category-games@cn,DIRECT`：Steam 中国 CDN、国内游戏相关域名直连；
- `GEOSITE,win-update,DIRECT`：Windows 更新相关域名直连；
- `GEOSITE,github,PROXY`、`GEOSITE,onedrive,PROXY`：GitHub 和 OneDrive 放在 `GEOSITE,microsoft,DIRECT` 之前，避免被微软分类一起直连；
- `GEOSITE,microsoft,DIRECT`：微软、Bing、MSN、Office、Xbox 等微软系域名直连（其中 GitHub、OneDrive 已在前面单独走代理）；
- `GEOSITE,gfw,PROXY`：已知被墙域名强制走代理，避免本地 DNS 污染返回国内 IP 而被误判为直连；
- `GEOIP,CN,DIRECT`：其余域名或纯 IP 连接解析后属于大陆 IP 的直连；
- 最后 `MATCH,PROXY`：其余境外流量走代理。

以上规则需要客户端具备 GeoIP / GeoSite 数据库（Mihomo 系客户端通常会自动下载或内置；若启动提示数据库缺失，请在客户端更新 Geo 数据库）。

> 若你使用的是其他代理客户端或系统代理（例如机场订阅），模板里的规则不会自动生效：需要在对应客户端规则中加入服务器 IP 直连（`IP-CIDR,<SERVER_IP>/32,DIRECT,no-resolve`），或把服务器 IP 加入系统代理绕过列表，或访问面板时关闭代理。

渲染后的节点结构示例（实际值由脚本生成）：

```yaml
proxies:
  - name: "Reality-<SERVER_ADDR>"
    type: vless
    server: <SERVER_ADDR>
    port: <PORT>
    uuid: <UUID>
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: <REALITY_SNI>
    client-fingerprint: chrome
    reality-opts:
      public-key: <PUBLIC_KEY>
      short-id: <SHORT_ID>
      support-x25519mlkem768: true
```

## 架构

```
客户端 / 普通访问
      │  :443
      ▼
Nginx stream (ssl_preread，仅读取 SNI，不解密；proxy_protocol on)
      ├─ SNI == 伪装域名 ────────► 127.0.0.1:8444  Nginx 中继（去除 PROXY 头）
      │                                             └─► 127.0.0.1:1443  Xray VLESS + Reality + Vision
      │                                                                   └─ 回落/伪装到 <REALITY_SNI>:443
      └─ 其他 SNI / 无 SNI ──────► 127.0.0.1:8443  Nginx HTTPS 站点（原 443 站点迁移至此，
                                                    经 PROXY protocol 取回访客真实 IP）
```

- 公网监听：`0.0.0.0:443` 与 `[::]:443`（Nginx stream）；Xray 仅监听 `127.0.0.1:1443`；`8444`（中继）与 `8443`（HTTPS 站点）仅回环。
- 原 HTTPS 站点只改 `listen`：`443` → `127.0.0.1:8443 proxy_protocol`，并在该 `server` 块内加入 `set_real_ip_from 127.0.0.1;` 与 `real_ip_header proxy_protocol;`；IPv6 `[::]:443` 行注释停用（公网 IPv6 由 stream 统一接收入口后转发到 `127.0.0.1:8443`）。
- stream 只接管 TCP 443：站点里带 `quic` 参数的监听（HTTP/3，UDP）保持原样，不经过 stream。
- 监听端口变成 `8443` 后，站点里依赖端口的写法会失效，脚本在被迁移的 `server` 块内同步修正：
  - `if ($server_port != 443)` / `!~ 443` 这类“是否 HTTPS”的判断改为 `if ($scheme != "https")`（否则 HTTPS 请求会循环重定向）；
  - `proxy_set_header X-Forwarded-Port $server_port;` 改为公网端口 `443`；
  - 加入 `port_in_redirect off;`，Nginx 自动生成的跳转（如目录补斜杠）不会带上 `8443`。
- 80 端口及其他已有端口不变。
- Xray 配置权限 `640 root:xray`，以系统用户 `xray` 运行。

## 脚本流程

1. **预检**：root 权限、依赖命令、Nginx stream / `ssl_preread` 模块、当前 `nginx -t`、端口占用（443/8443/8444 仅允许 nginx，1443 仅允许 xray）、`CLASH_MIXED_PORT` 合法、`CLASH_TEMPLATE`（若指定）可读；检测 Nginx 是否带 `http_realip_module`。
2. **安装 Xray-core**：下载官方 Release 安装包（amd64 / arm64），用 `.dgst` 做 SHA2-256 校验，安装到 `/usr/local/bin/xray`。
3. **生成凭据**：首次安装随机生成 UUID（`xray uuid`）、X25519 密钥对（`xray x25519`）、16 位十六进制 shortId（`openssl rand -hex 8`）；保存到 `/root/xray-reality/credentials.env`（600），重跑自动复用；凭据文件丢失但配置存在时从配置解析复用。
4. **写入 Xray 配置与服务**：`/usr/local/etc/xray/config.json`（VLESS + Reality + Vision，监听 `127.0.0.1:1443`，`dest/serverNames` 为伪装域名）；`xray run -test` 校验后创建 systemd 服务并启动。
5. **写入 Nginx stream 配置**：`<nginx_conf_dir>/stream.d/reality-sni.conf`（`map $ssl_preread_server_name` + upstream + `ssl_preread on` + `proxy_protocol on`，以及去除 PROXY 头的 Xray 中继 `127.0.0.1:8444`）；在主配置已有的顶层 `stream {}` 块内加入 include（无顶层 stream 块时在文件末尾新建）。
6. **迁移 443 站点**：通过 `nginx -T` 获取生效配置，将非 stream 上下文中 `listen ...443` 改写为 `127.0.0.1:8443 ... proxy_protocol`（保留 `ssl/http2/default_server` 等参数；带 `quic` 参数的 HTTP/3 监听是 UDP，保持不变），并在该 `server` 块加入 realip 指令（Nginx 带 `http_realip_module` 时）与 `port_in_redirect off;`，同时把块内按端口 443 判断 HTTPS 的条件和 `X-Forwarded-Port $server_port` 改为不依赖监听端口的写法；重跑时已迁移的站点会自动补齐。原文件备份到 `/root/xray-reality/backup/files/`，清单写入 `manifest.tsv`。
7. **应用 Nginx**：`nginx -t` 通过后 `reload`（正在处理的请求不中断），再校验监听：
   - 首次部署时 443 要从站点交给 stream，个别环境下 reload 完不成交接（stream 仍未接管 443），脚本会改为 `restart`（预计中断 <1 秒）；
   - 校验仍不通过则自动回滚。
8. **防火墙**：UFW 启用且未放行 `443/tcp` 时添加规则；不开放 `1443`/`8443`/`8444`。
9. **渲染 Clash 配置**：读取内置模板（可用 `CLASH_TEMPLATE` 指定外部模板）并替换占位符，写入 `/root/clash-reality.yaml`（600）。
10. **自检**：`nginx -t`、监听与绑定地址（含中继 `8444`；站点有 HTTP/3 监听时还包括 `443/udp`）、`8443` 监听是否都带 `proxy_protocol`、是否仍有站点按端口 443 判断 HTTPS（会导致循环重定向）、SNI TLS 探测、临时 Xray 客户端经 `127.0.0.1:443` 端到端访问外网。
11. **回滚**：按清单逆序恢复原文件、删除本次新建文件、停止并移除 xray 服务与用户、重启 Nginx 恢复原配置。

## 仅迁移站点：`--migrate`

部署之后，Nginx 这一侧的配置可能被面板改回去：新建了 HTTPS 站点（面板写入 `listen 443`）、重新保存站点设置（写回 `listen 443` 或按端口判断 HTTPS 的 `if ($server_port != 443)`）、或 `nginx.conf` 被覆盖丢了 stream include。这时不必重跑完整部署：

```bash
bash /root/install-xray.sh --migrate
```

只处理 Nginx，不安装、不重启 Xray，也不要求 Xray 正在运行：

1. 预检：Nginx stream 模块、当前 `nginx -t`、端口占用（443/8443/8444 仅允许 nginx）；
2. 补回 `nginx.conf` 里的 stream include（已存在则跳过）；
3. 迁移 / 修正站点，与安装时的规则相同，已迁移的站点只补齐缺失的指令；
4. `nginx -t` → 生效（stream 已在监听 443 时只 `reload`）→ 自检。

- 失败时只还原这一次改动的文件并重载 Nginx，已部署的代理不受影响。
- 改动的站点同样记入备份清单，之后 `--rollback` 会一并恢复。
- 需要已部署：找不到 stream 分流配置、或该配置由旧版脚本生成时，脚本会拒绝执行并提示重跑完整部署。
- 请用与部署时相同的脚本执行（`install-xray.sh` 或 `pasarguard/install.sh`），两者对 Nginx 的处理相同。

## 默认路径

| 路径 | 说明 |
| --- | --- |
| `/usr/local/bin/xray` | Xray-core 二进制 |
| `/usr/local/etc/xray/config.json` | Xray 服务端配置（`640 root:xray`） |
| `/etc/systemd/system/xray.service` | systemd 服务单元 |
| `<nginx_conf_dir>/stream.d/reality-sni.conf` | Nginx stream SNI 分流配置 |
| `<nginx_conf_dir>/nginx.conf` | 顶层 stream 块内加入一行 `include .../stream.d/*.conf;` |
| `/root/clash-reality.yaml` | 渲染后的 Clash 配置（`600`，由内置模板生成） |
| `/root/xray-reality/credentials.env` | 凭据（`600`） |
| `/root/xray-reality/backup/` | 原始配置备份与 `manifest.tsv` |
| 系统用户 `xray` | `systemd` 服务运行用户 |

`nginx.conf` 改动示意：

```diff
 stream {
+    include <nginx_conf_dir>/stream.d/*.conf;
     ...
 }
```

已迁移站点的 `listen` 改动示意（站点开启了 HTTP/3 时，`listen 443 quic;` 一行保持原样）：

```diff
     listen 443 quic;
-    listen 443 ssl http2;
-    listen [::]:443 ssl http2;
+    listen 127.0.0.1:8443 ssl http2 proxy_protocol;
+    set_real_ip_from 127.0.0.1;
+    real_ip_header proxy_protocol;
+    port_in_redirect off;
+    # listen [::]:443 ssl http2;
```

站点内按端口 443 判断 HTTPS 的写法（面板“强制 HTTPS”生成）同步改为按协议判断，反代站点传给后端的端口取公网端口：

```diff
-    if ($server_port != 443) {
+    if ($scheme != "https") {
-        proxy_set_header X-Forwarded-Port $server_port;
+        proxy_set_header X-Forwarded-Port 443;
```

## Clash 配置与兼容性

- 服务器生成路径：`/root/clash-reality.yaml`（模板内嵌于脚本）。
- 适用于 Clash Meta / Mihomo 内核客户端：从本地文件导入 `/root/clash-reality.yaml`，或复制其中 `proxies:` 片段到已有配置。
- **`support-x25519mlkem768: true`**：Xray-core ≥ v26.9.8 的 Reality 服务端要求 ClientHello 携带 `X25519MLKEM768` 混合密钥共享；Mihomo / Clash Meta 内核需开启 `reality-opts.support-x25519mlkem768: true`，否则会报 `REALITY authentication failed`。请使用较新的内核版本。
- **分流依赖完整版 GeoIP / GeoSite 数据库**：规则用到 `google-cn`、`microsoft`、`steam@cn`、`category-games@cn`、`win-update`、`gfw` 等分类，需要客户端的完整版 `geosite.dat` 与 `Country.mmdb` / `geoip.dat`（Mihomo 系客户端通常会自动下载或内置完整版，可在客户端更新；精简版 lite 数据库可能缺少部分分类）；数据库过旧时个别新站点可能被误分类。
- **分流维护方式**：内置模板使用 v2fly / MetaCubeX GeoSite 标准分类而非手写域名清单；若需要按天更新的超大直连清单，可在客户端额外配置 Loyalsoldier `clash-rules` 的 `rule-providers`（如 `direct.txt`、`apple.txt`、`icloud.txt`、`applications.txt`），但该方式依赖运行时下载外部规则文件。

## 验证方法

```bash
nginx -t
ss -lntp | grep -E ':(443|8443|8444|1443)\b'
ss -lnup | grep -E ':443\b'   # 站点开启 HTTP/3 时，应看到 nginx 的 UDP 443
systemctl status xray --no-pager
cat /www/server/nginx/conf/stream.d/reality-sni.conf 2>/dev/null || cat /etc/nginx/stream.d/reality-sni.conf
cat /root/clash-reality.yaml
```

预期结果：

- `nginx -t` 通过。
- 443 由 nginx 监听（`0.0.0.0:443` / `[::]:443`）；nginx 监听 `127.0.0.1:8444`（Xray 中继）；Xray 仅监听 `127.0.0.1:1443`；如有迁移站点则 nginx 监听 `127.0.0.1:8443`。站点开启了 HTTP/3 时，`443/udp` 同样由 nginx 监听（QUIC 直连站点，不经过 stream）。
- SNI 探测返回伪装域名的真实证书：
  ```bash
  printf '' | openssl s_client -connect 127.0.0.1:443 -servername <REALITY_SNI> 2>/dev/null | openssl x509 -noout -subject
  ```
- 脚本自检输出包含 nginx、监听、SNI 探测与端到端代理全部通过。
- `/root/clash-reality.yaml` 存在、无 `{{...}}` 占位符；导入客户端后访问外网出口 IP 为服务器 IP。

## 注意事项与排错

- **面板环境**：若面板更新/保存设置覆盖了 `nginx.conf`，执行 `bash /root/install-xray.sh --migrate` 可补回 include。不要另行添加 443 的 TCP 代理。
- **新建 HTTPS 站点**：面板会给新站点写回 `listen 443`，与 stream 冲突（面板通常显示保存成功，但 Nginx 实际重载失败，新站点的 HTTPS 打不开）。在站点开启 SSL 之后二选一：
  1. 执行 `bash /root/install-xray.sh --migrate`（只迁移站点并 reload Nginx，正在处理的请求不中断）；
  2. 在面板的站点配置文件里手动修改后保存：

     ```nginx
     listen 127.0.0.1:8443 ssl http2 proxy_protocol;
     set_real_ip_from 127.0.0.1;
     real_ip_header proxy_protocol;
     port_in_redirect off;
     ```

     并注释掉 `listen [::]:443` 那一行；带 `quic` 的那一行（HTTP/3）不要改；站点开启了“强制 HTTPS”时，把 `if ($server_port != 443)` 改成 `if ($scheme != "https")`。漏掉 `proxy_protocol` 会导致该站点经 443 访问失败，脚本自检会列出这类监听。纯 HTTP（80）站点不受影响。
- **HTTP/3（QUIC）**：stream 只接管 TCP 443，站点配置里的 `listen 443 quic;` 是 UDP 监听，脚本原样保留，HTTP/3 照常由 Nginx 直接提供服务，访客 IP 也无需 PROXY protocol。不要给带 `quic` 的监听加 `proxy_protocol`，Nginx 不允许两者同用（`nginx -t` 报 `"proxy_protocol" parameter is incompatible with "quic"`）。
- **开启本机代理时面板/SSH 打不开**：浏览器或系统代理会把发往服务器 IP 的流量送入代理，面板的非常规端口可能被代理拒绝或回环失败。将服务器 IP 设为直连（`IP-CIDR,<SERVER_IP>/32,DIRECT,no-resolve` 或系统代理绕过列表），或访问面板时关闭代理；脚本渲染的配置已内置服务器 IP 直连规则。
- **内网域名访问一直转圈**：私网 IP 规则不带 `no-resolve`，解析到私网地址的域名（如 A 记录指向 `192.168.x.x` 的 `nas.example.com`）会自动命中私网网段直连；如果开启 fake-ip / TUN 后仍被发往代理，把内网域名后缀加入客户端 fake-ip-filter，或显式添加 `DOMAIN-SUFFIX,<域名后缀>,DIRECT`。确认客户端为“规则”模式。客户端里 `DIRECT` 显示 `Timeout` 通常只是测速 URL（如 gstatic）直连被阻断，不代表直连不可用，可更换测速地址或忽略。
- **找不到模板**：仅在设置了 `CLASH_TEMPLATE` 时才会读取外部模板，请确认路径存在可读；默认使用内置模板无需额外文件。模板存在未知 `{{...}}` 占位符时脚本会报错并列出。
- **`REALITY authentication failed`**：确认 `support-x25519mlkem768: true`、客户端内核较新；核对 `public-key`、`short-id`、`servername` 与 `/root/xray-reality/credentials.env` 一致；确认服务器时间同步（`timedatectl`）。
- **站点访客 IP**：stream 通过 PROXY protocol 把访客地址传给 `127.0.0.1:8443` 的站点，迁移时已在站点 `server` 块加入 realip 指令，访问日志与按 IP 的访问限制看到的都是访客真实 IP。Nginx 未编译 `http_realip_module` 时脚本会给出提示：站点照常工作，但 `$remote_addr` 为 `127.0.0.1`，可在日志格式中改用 `$proxy_protocol_addr`。
- **HTTPS 打不开，浏览器提示 `ERR_TOO_MANY_REDIRECTS`**：站点里仍有按端口 443 判断 HTTPS 的写法（面板“强制 HTTPS”生成的 `if ($server_port != 443)`），监听迁到 `8443` 后每个 HTTPS 请求都会被再次重定向。面板重新保存站点设置、或重新开关“强制 HTTPS”时会把这种写法写回配置；执行 `bash /root/install-xray.sh --migrate` 即可修正，脚本自检也会列出这类站点：
  ```bash
  grep -rn 'server_port.*443' /www/server/panel/vhost/nginx 2>/dev/null
  ```
- **PHP 程序读到的 `SERVER_PORT`**：PHP-FPM 通过 FastCGI 拿到的端口是站点的监听端口 `8443`（`fastcgi.conf` 里的 `SERVER_PORT $server_port`）。绝大多数程序只看域名与 `HTTPS`，不受影响；个别程序会用它拼接带端口的链接，如遇到可在程序侧改为信任反向代理头。
- **443 端口冲突**：检查是否有站点仍 `listen ...443`（带 `quic` 的是合法的 HTTP/3 监听，排除在外）：
  ```bash
  grep -rn 'listen.*443' /www/server/panel/vhost/nginx /www/server/nginx/conf /etc/nginx 2>/dev/null | grep -v quic
  ```
  执行 `bash /root/install-xray.sh --migrate` 会自动迁移。
- **日志**：`journalctl -u xray -n 50 --no-pager`；Nginx 日志路径见 Nginx 配置（通常为 `/var/log/nginx/error.log` 或面板日志目录）。
- **回滚**：`bash /root/install-xray.sh --rollback`；备份保留在 `/root/xray-reality/backup/`，可重复安装/回滚。`--migrate` 改动过的站点同样在备份清单里，回滚时一并恢复。

## 安全说明

- Xray 仅监听回环地址；除 `443` 外不新增公网代理端口。
- Xray 二进制来自官方 Release 并校验 SHA2-256；不使用第三方一键脚本或带代理字样的面板。
- 内置模板不含密钥；`/root/xray-reality/credentials.env` 与 `/root/clash-reality.yaml` 权限为 `600`，请勿公开分享渲染后的配置。
- 默认 `REALITY_SNI=www.microsoft.com`，可通过环境变量更换为其他真实大站后重跑。
