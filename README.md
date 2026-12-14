# FRPS 一键部署与管理

在使用 systemd 的 Linux 主机上安装 [FRP 服务端](https://github.com/fatedier/frp/releases)，通过 `frps-ctl` 管理。脚本保留历史文件名 `frps-docker.sh`，运行时无需 Docker。下载后会按同一版本的 SHA-256 清单校验，再调用 `frps verify` 检查配置。

## 快速开始

将脚本保存到服务器，在脚本所在目录运行。无参数打开菜单，选 **1** 安装，按回车使用默认值。

```bash
bash ./frps-docker.sh --help
sudo bash ./frps-docker.sh
```

也可以直接免交互安装。以下示例使用 HTTP 端口 8081，只允许映射 10022。

```bash
sudo FRPS_HTTP_PORT=8081 FRPS_ALLOW_PORTS=10022 bash ./frps-docker.sh -y
sudo frps-ctl check
sudo frps-ctl info
```

首次安装会生成 16 位面板密码和 32 位 Token。安装日志不显示凭证，`info` 会显示明文及客户端示例，请在可信终端查看。示例中的服务器地址由脚本查询公网 IP 得到，使用前请核对，尤其是多网卡或 NAT 环境。

**新装默认仅允许本机访问面板，并保留现有防火墙规则。** 在自己的电脑上运行以下命令，将 `user@server` 替换为服务器的 SSH 登录地址。保持连接，浏览器打开 [本机面板](http://127.0.0.1:7500/)。

```bash
ssh -N -L 7500:127.0.0.1:7500 user@server
```

## 已有安装如何升级

- **只换管理脚本**。先用新脚本检查现有服务，再替换管理入口。以下操作不会重启 FRPS，也不会改动原端口、面板地址或 Token。
  ```bash
  sudo bash ./frps-docker.sh check
  sudo install -m 755 ./frps-docker.sh /usr/local/bin/frps-ctl
  ```
- **更新 FRPS 程序**。执行 `sudo frps-ctl update`。下载内容相同就跳过替换和重启。版本有变化时仅重启原本运行中的服务，已停止的服务保持停止。更新不会重写 TOML 或凭证。
- **重新部署**。执行 `sudo bash ./frps-docker.sh -y`，会沿用已有配置、安装管理入口、启动服务并设置开机自启。正在运行的服务会重启。已有程序默认沿用原版本，指定 `FRPS_VERSION` 可切换版本。

## 常用命令

| 命令 | 作用 |
| --- | --- |
| `sudo frps-ctl` | 打开菜单，选 3 修改配置、4 重置密码和 Token、10 卸载 |
| `sudo frps-ctl check` | 只读检查版本、服务状态、自启状态、配置和文件权限 |
| `sudo frps-ctl info` | 查看凭证与客户端配置示例 |
| `sudo frps-ctl status` | 查看 systemd 服务状态 |
| `sudo frps-ctl start` / `stop` / `restart` | 启动、停止或重启 |
| `sudo frps-ctl logs` | 跟踪最近的 100 行服务日志 |
| `sudo FRPS_VERSION=0.72.1 frps-ctl update` | 更新到指定的官方版本 |

## 安装选项

首次安装时可通过环境变量提供以下参数。已有配置优先，后续修改请用菜单。端口使用无前导零的十进制数字。

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `FRPS_DIR` | `/opt/frps` | 使用独立的绝对路径。安装目录和上级目录须归 root 所有，组和其他用户不可写 |
| `FRPS_VERSION` | 最新稳定版 | 接受 `0.72.1` 或 `v0.72.1`，也适用于更新 |
| `FRPS_BIND_PORT` | `7000` | 客户端 TCP 和 KCP（UDP）通信端口 |
| `FRPS_DASHBOARD_ADDR` | `127.0.0.1` | 可选 `0.0.0.0` 对外监听。面板使用 HTTP，建议通过 SSH 隧道访问 |
| `FRPS_DASHBOARD_PORT` | `7500` | 面板端口 |
| `FRPS_HTTP_PORT`、`FRPS_HTTPS_PORT` | `8080`、`8443` | HTTP / HTTPS 穿透端口，单项填 0 可关闭 |
| `FRPS_ALLOW_PORTS` | `10000-60000` | 可填单个端口、连续范围或 `none` 取消映射限制 |
| `FRPS_USER` | `admin` | 面板账号 |
| `FRPS_PWD`、`FRPS_TOKEN` | 随机生成 | 面板密码和客户端 Token，建议用交互菜单输入，避免留在命令历史中 |
| `FRPS_OPEN_FIREWALL` | `0` | 本次安装或修改配置时，显式设为 `1` 才会尝试添加 UFW / firewalld 规则 |

映射范围用于限制客户端申请的端口。请按需放行本机防火墙和云安全组。自动放行会添加通信端口的 TCP/UDP、启用的 HTTP(S) 端口、对外监听的面板端口和指定的 TCP 映射范围。建议先缩小范围。设为 `none` 时不自动添加映射规则。修改端口和卸载时不删除旧规则。

## 配置与恢复

- `frps.toml` 是运行配置，`.env` 保存管理参数，`credentials.txt` 保存凭证和客户端示例。脚本生成的这三个文件权限均为 600。请勿将它们提交到仓库。
- 手动编辑过 TOML 后，如检测到与脚本模板不一致，重新部署会保留已有配置并跳过防火墙设置，菜单修改和重置会中止。此时凭证文件可能已过时，请以实际配置为准。
- 更换 Token 后，所有客户端须同步修改。卸载会单独询问是否删除配置，默认保留。
- 部署前检查参数、发布包和配置。替换后启动失败会尝试恢复原文件和服务状态。恢复未完成时脚本会打印保留的备份路径。用 `sudo journalctl -u frps.service -n 50 --no-pager` 查看失败原因。

## 从旧容器版迁移

1. 备份原配置目录和 `/usr/local/bin/frps-ctl`，记录 FRP 版本和容器重启策略。
2. 在维护窗口将旧容器的重启策略改为 `no`，停止旧容器以释放端口。
3. 确认旧目录中有配套的 `.env` 和 `frps.toml`。指定旧版 `FRPS_VERSION` 和原目录 `FRPS_DIR`，执行免交互安装。旧版默认的面板监听地址会保留。
4. 用原客户端验证登录和转发。如需回退，停止原生服务、恢复备份和原重启策略，再启动旧容器。脚本不会修改 Docker 服务。

## 运行环境与测试

需要 Bash、systemd、curl、tar、gzip、sha256sum、flock、cmp、sed、awk 和常用 GNU 工具。主机有 `ss` 时，首次安装还会预查 IPv4 端口占用。可识别 x86_64、ARM64、ARMv7、32 位 x86、RISC-V 64 和 LoongArch 64，实际支持取决于目标版本是否提供对应发布包及校验值。

在仓库根目录可运行以下测试。测试在临时目录中模拟发布包、systemd 和防火墙，无需 root 或联网。

```bash
bash -n frps-docker.sh
bash tests/regression.sh
```
