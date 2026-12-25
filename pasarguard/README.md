# PasarGuard 一键部署（Docker Compose）

Nginx Stream SNI 分流 + PasarGuard（面板 + node，SQLite，版本固定）。

## 架构

| 组件 | 镜像 | 监听 | 说明 |
| --- | --- | --- | --- |
| 面板 | `pasarguard/panel:v5.6.0` | `127.0.0.1:8888` | 管理界面与订阅接口，不运行 Xray |
| node | `pasarguard/node:v0.5.7` | `127.0.0.1:62050` | 运行 Xray（镜像内置 v26.10.31），配置由面板下发 |
| Xray | node 镜像内置 | `127.0.0.1:1443` | VLESS + Reality + Vision，仅回环 |
| Nginx stream | 宿主机 | `0.0.0.0:443` | 按 SNI 分流：伪装域名 → 1443，其余 → `127.0.0.1:8443` |

- 两个容器均为 `network_mode: host`，所有端口只绑定回环地址，公网仅暴露 Nginx 的 443。
- node 未授予 `NET_ADMIN`，且 `PG_NODE_WG_HOST_ROUTING=0`，不会修改宿主机的转发与 nftables 规则。
- 镜像使用固定版本号，不跟随 `latest`。

## 环境要求

- root 权限
- 已安装 Docker，以及 `docker compose` 或 `docker-compose` 命令（缺失时脚本直接退出）
- 已安装 Nginx，且带 `--with-stream` 与 `--with-stream_ssl_preread_module`
- `curl`、`openssl`、`python3`、`systemctl`、`ss`、`timeout`

## 部署

上传整个 `pasarguard/` 目录到服务器后执行：

```bash
cd pasarguard
bash install.sh
```

脚本会：

1. 检查 Docker Compose、Nginx stream 模块、端口占用
2. 生成并保存 Reality 密钥、shortId 与 node API Key（重跑复用）
3. 写入 `docker-compose.yml`、`data/panel/xray_config.json` 与 node 自签名证书
4. 拉取镜像并启动面板与 node
5. 面板数据库就绪后，把 Xray Core 配置和 Clash 订阅模板写入数据库并重启面板，再校验结果
6. 配置 Nginx stream，并把既有 `listen 443` 站点迁移到 `127.0.0.1:8443`
7. 自检 Nginx、容器、面板、node 端口

**安装脚本不会创建任何账号**。此时 Xray 尚未启动，需要先初始化面板。

## 初始化面板

```bash
bash setup-panel.sh <用户名> <密码>
```

用你指定的用户名和密码创建所有者账号（已存在则直接登录），并通过面板接口自动完成：

- 登记 node：`127.0.0.1:62050`，gRPC，API Key 与证书取自安装时生成的文件
- 新建 Host：服务器公网 IPv4（自动探测，可用环境变量 `SERVER_ADDR` 覆盖），端口 `443`，Inbound `VLESS TCP REALITY`
- 新建分组 `Reality`，包含入站 `VLESS TCP REALITY`

密码只用于本次登录，不会写入磁盘。密码要求：至少 12 位，含至少 2 个大写字母、2 个小写字母、2 个数字和 1 个特殊字符，且不能包含用户名或双引号；含特殊字符时请用单引号包裹。完成后 node 会启动 Xray。

## 创建用户并使用

1. 通过 SSH 隧道打开面板：

   ```bash
   ssh -N -L 8888:127.0.0.1:8888 root@<SERVER_IP>
   ```

   浏览器打开 `http://localhost:8888/dashboard/`，用刚创建的所有者账号登录。

2. Users → 新增用户，**分组必须选 `Reality`**。不属于任何分组的用户没有可用入站，订阅会是空的。

3. 复制该用户的订阅链接导入客户端。Clash Verge、FlClash 等 Mihomo 内核客户端可直接使用，订阅已内置分流规则：

   ```yaml
   rules:
     - IP-CIDR,<服务器IP>/32,DIRECT,no-resolve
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

   服务器自身、局域网与国内站点直连，GitHub、OneDrive、被墙站点以及其余境外流量走代理。规则需要客户端具备 GeoIP / GeoSite 数据库（Mihomo 系客户端会自动下载或内置）。要调整规则，修改面板 Client Templates 页的 `Mihomo Reality` 模板；该模板由脚本管理，重跑 `install.sh` 会把它恢复为脚本版本。

确认 Xray 已启动：

```bash
ss -lntp | grep -E ':(443|1443)\b'
```

也可以重新执行 `bash install.sh` 复核，届时自检会包含 Xray 监听和 SNI 探测。

## 不用脚本，手动初始化

`bash owner-key.sh` 生成一次性临时密钥（5 分钟内有效、仅一次），在面板登录页 Owner access 中输入并选择 Create owner，自行设置用户名和密码。然后在面板中手工完成：

| 页面 | 填写内容 |
| --- | --- |
| Nodes | Node Address `127.0.0.1`，Node Port `62050`，Connection Type `grpc`，API Key 为 `install.sh` 输出的 `node API Key`，Certificate 为 `data/node/certs/ssl_cert.pem` 的全部内容，Core Configuration 选 Default Core Config |
| Hosts | Address 填服务器公网 IP，Port `443`，Inbound `VLESS TCP REALITY` |
| Groups | 名称任意，Inbound 选 `VLESS TCP REALITY` |

Port 必须是 443 而不是 1443，因为客户端经 Nginx stream 进入。

## 环境变量

`install.sh`：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `REALITY_SNI` | `www.microsoft.com` | 伪装域名，同时用于 Xray `serverNames`/`dest` 和 Nginx stream 分流 |
| `PANEL_PORT` | `8888` | 面板本地端口 |
| `NODE_PORT` | `62050` | node 本地管理端口 |
| `PANEL_IMAGE` | `pasarguard/panel:v5.6.0` | 面板镜像 |
| `NODE_IMAGE` | `pasarguard/node:v0.5.7` | node 镜像 |

`setup-panel.sh`：`SERVER_ADDR`，写入 Host 的服务器公网 IPv4，默认自动探测。

面板与 node 应使用同一发布日期的配套版本。

## 回滚

```bash
bash install.sh --rollback
```

回滚会停止并移除两个容器、恢复 Nginx 原始配置并重启、删除本次生成的数据库、凭据与 node 证书。面板中创建的所有者账号和用户随数据库一起删除。

回滚依赖 `/root/pasarguard-reality/` 下的备份清单，请勿手动删除该目录；要卸载请执行 `--rollback`。

## 文件说明

- `install.sh`：一键部署脚本，不创建账号
- `setup-panel.sh`：创建所有者账号并自动登记 node、Host、分组
- `owner-key.sh`：生成创建所有者用的一次性临时密钥（手动初始化时使用）
- `docker-compose.yml`：面板与 node 的服务定义（脚本会按环境变量重写，含 node API Key，权限 600）
- `data/xray_config.json`：VLESS Reality 入站模板，脚本替换占位符后写入面板数据库；运行后含真实私钥，请勿提交或公开
- `data/panel/db.sqlite3`：面板 SQLite 数据库
- `data/node/certs/`：node 自签名证书与私钥
- `/root/pasarguard-reality/`：凭据、Nginx 备份与 `manifest.tsv`

## 注意事项

- Xray Core 配置保存在面板数据库中。PasarGuard v5.6.0 在数据库首次初始化时从 `XRAY_JSON` 导入配置的功能有缺陷，会静默回退成内置的 Shadowsocks 配置（监听 `0.0.0.0:1080`）。脚本在面板首次启动后会把 `data/panel/xray_config.json` 直接写入数据库并重启面板，然后校验结果。之后修改配置请在面板 Cores 页面操作；重跑脚本时 `REALITY_SNI` 必须与首次部署一致，否则脚本会报错退出。
- v5.6.0 的 Flow 是入站级设置（写在 Core 配置的 `settings.flow`），不是用户级设置，当前为 `xtls-rprx-vision`。
- Xray 26.9.8 及以上版本的 Reality 服务端要求客户端握手携带 `X25519MLKEM768`，Mihomo 需要在节点的 `reality-opts` 里设置 `support-x25519mlkem768: true`，而 PasarGuard 默认的 Clash 订阅模板不带这一项。安装脚本会新增一个名为 `Mihomo Reality` 的 Clash 订阅模板并设为默认，为所有 Reality 节点补上该项，并把默认的单一 `MATCH,PROXY` 规则替换为上面的分流规则。Xray 内核的客户端不受影响。
- 面板和订阅接口只在本机回环地址提供，建议通过 SSH 隧道访问。如需公开订阅，在 Nginx 中增加独立 HTTPS 站点，仅反向代理 `/sub/` 到 `127.0.0.1:8888`，其他路径返回 404。
