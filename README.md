# frps-ctl

在 Linux 上一键安装 [FRP 服务端（frps）](https://github.com/fatedier/frp)，由 systemd 管理服务。安装后运行 `sudo frps-ctl`，即可修改端口、查看客户端配置、更新版本或卸载。

[查看安装脚本](./frps-ctl.sh) · [已有服务如何更新](#更新已有服务) · [常用命令](#常用命令) · [安装参数](#安装参数)

## 首次安装

在使用 systemd 的 Linux 服务器上执行以下命令。进入菜单后选 **1**，按回车使用默认值。

```bash
curl -fsSL https://raw.githubusercontent.com/chen461365570/frps-ctl/main/frps-ctl.sh -o frps-ctl.sh &&
sudo bash ./frps-ctl.sh
```

脚本会下载适合当前架构的官方发布包，核对 SHA-256，校验配置，然后启动 `frps.service` 并设置开机自启。安装后执行以下命令。

```bash
sudo frps-ctl check    # 查看版本、服务状态，检查配置和文件权限
sudo frps-ctl info     # 查看面板凭证、Token 和 frpc.toml 示例
```

首次安装默认生成 16 位面板密码和 32 位 Token。只有在可信终端中才运行 `info`，它会显示明文凭证。复制客户端示例前，请核对 `serverAddr` 和 `remotePort`。服务器有多个网卡或位于 NAT 后面时，脚本查询到的公网 IP 可能不适用。

### 免交互安装

下载脚本后可直接使用 `-y`。例如，服务器的 8080 已被占用，希望改用 8081，并且只允许客户端映射 10022 端口。

```bash
sudo FRPS_HTTP_PORT=8081 FRPS_ALLOW_PORTS=10022 bash ./frps-ctl.sh -y
```

### 端口与面板

**新装默认仅允许本机访问面板，不自动修改防火墙。** 根据实际用途配置服务器防火墙和云安全组。

| 用途 | 默认端口 | 何时放行 |
| --- | --- | --- |
| 客户端连接 | `7000/tcp`、`7000/udp` | TCP 客户端使用 TCP，KCP 客户端使用 UDP |
| 管理面板 | `127.0.0.1:7500` | 通过 SSH 隧道访问时无需对公网开放 |
| HTTP / HTTPS 穿透 | `8080/tcp`、`8443/tcp` | 使用相应协议时放行 |
| 客户端映射 | `10000-60000` | 这是允许申请的范围。只放行实际使用的端口和协议 |

在**自己的电脑**上打开 SSH 隧道，将 `user@server` 换成服务器的 SSH 登录地址。保持连接，然后访问 [http://127.0.0.1:7500](http://127.0.0.1:7500/)。

```bash
ssh -N -L 7500:127.0.0.1:7500 user@server
```

## 更新已有服务

**已经安装过 systemd 版的用户无需重新部署。** 新脚本名为 `frps-ctl.sh`，管理命令仍是 `frps-ctl`，服务名仍是 `frps.service`。如果自动化脚本写死了旧下载地址，请改用下面的新地址。

### 只更新管理脚本

这组命令先检查现有服务，通过后替换管理入口。不会重启 FRPS，也不会修改端口、面板监听地址或 Token。

```bash
curl -fsSL https://raw.githubusercontent.com/chen461365570/frps-ctl/main/frps-ctl.sh -o frps-ctl.sh &&
sudo bash ./frps-ctl.sh check &&
sudo install -m 755 ./frps-ctl.sh /usr/local/bin/frps-ctl
```

### 更新 FRPS 程序

```bash
sudo frps-ctl update
```

如需指定版本，可改用 `sudo FRPS_VERSION=0.72.1 frps-ctl update`。更新保留配置和凭证。程序内容相同时跳过替换和重启。程序有变化时，仅重启原本运行中的服务。

> 重新执行 `sudo bash ./frps-ctl.sh -y` 会重新部署、启动服务并启用开机自启。运行中的服务会重启。已有程序默认沿用原版本。

## 常用命令

| 命令 | 操作 |
| --- | --- |
| `sudo frps-ctl` | 打开菜单。选 3 修改配置，选 4 重置面板密码和 Token，选 10 卸载 |
| `sudo frps-ctl check` | 只读检查版本、服务、配置及文件权限 |
| `sudo frps-ctl info` | 查看凭证和客户端配置示例 |
| `sudo frps-ctl status` | 查看 systemd 服务状态 |
| `sudo frps-ctl start` / `sudo frps-ctl stop` | 启动或停止 |
| `sudo frps-ctl restart` | 重启服务 |
| `sudo frps-ctl logs` | 显示最近 100 行日志并持续跟踪，按 Ctrl+C 退出 |
| `sudo frps-ctl update` | 更新 FRPS 程序 |
| `frps-ctl --help` | 查看命令帮助 |

## 安装参数

首次安装可通过环境变量设置以下参数。已有安装优先沿用保存的配置，后续调整请用菜单选项 **3**。端口请使用无前导零的十进制数。

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `FRPS_DIR` | `/opt/frps` | 专用目录的绝对路径。目录及其上级目录须归 root 所有，组和其他用户不可写 |
| `FRPS_VERSION` | 最新稳定版 | 接受 `0.72.1` 或 `v0.72.1`，也可用于更新 |
| `FRPS_BIND_PORT` | `7000` | 客户端 TCP 与 KCP 共用的端口号 |
| `FRPS_DASHBOARD_ADDR` | `127.0.0.1` | 可设为 `0.0.0.0` 对外监听。面板使用 HTTP，建议保留本机监听 |
| `FRPS_DASHBOARD_PORT` | `7500` | 管理面板端口 |
| `FRPS_HTTP_PORT` / `FRPS_HTTPS_PORT` | `8080` / `8443` | HTTP / HTTPS 穿透端口，填 0 可单独关闭 |
| `FRPS_ALLOW_PORTS` | `10000-60000` | 单个端口、连续范围或 `none`（取消映射限制） |
| `FRPS_USER` | `admin` | 面板账号 |
| `FRPS_PWD` / `FRPS_TOKEN` | 随机生成 | 面板密码与客户端 Token。建议通过菜单输入，避免留在命令历史中 |
| `FRPS_OPEN_FIREWALL` | `0` | 本次安装或修改配置时设为 `1`，尝试向 UFW 或 firewalld 添加规则 |

启用自动放行前，建议先缩小 `FRPS_ALLOW_PORTS`。脚本会放行通信端口的 TCP 和 UDP、启用的 HTTP(S) 端口、对外监听的面板端口，以及**整个指定范围的 TCP 端口**。设为 `none` 时不自动添加映射端口规则。修改端口和卸载不会删除旧规则。

## 配置与恢复

默认目录 `/opt/frps` 下的三个文件均含敏感信息，脚本生成时权限为 `600`。请勿将它们提交到仓库。

| 文件 | 用途 |
| --- | --- |
| `frps.toml` | FRPS 实际加载的运行配置 |
| `.env` | 管理脚本保存的参数 |
| `credentials.txt` | 面板凭证、Token 和客户端示例 |

- 手动编辑过 TOML 后，如果内容与脚本模板不一致，菜单会中止修改和重置。重新部署会保留原配置并跳过防火墙设置。此时请以实际配置为准。
- 重置 Token 后，所有客户端都需要同步更新。卸载时会单独询问是否删除配置，默认保留。
- 部署后启动失败时，脚本会尝试恢复原文件和服务状态。恢复未完成时会打印备份路径。用 `sudo journalctl -u frps.service -n 50 --no-pager` 查看错误。

<details>
<summary>从旧容器版迁移</summary>

1. 备份配置目录和 `/usr/local/bin/frps-ctl`，记录原 FRP 版本和容器重启策略。
2. 在维护窗口将旧容器的重启策略改为 `no`，停止容器以释放端口。
3. 确认旧目录中有配套的 `.env` 和 `frps.toml`，通过 `FRPS_VERSION` 指定原版本，`FRPS_DIR` 指定原目录，再执行免交互安装。面板将沿用原监听地址。
4. 用原客户端验证登录和转发。如需回退，停止原生服务、恢复备份和原重启策略，再启动旧容器。

</details>

<details>
<summary>运行环境与回归测试</summary>

需要 Bash、systemd、curl、tar、gzip、sha256sum、flock、cmp、sed、awk 和常用 GNU 工具。主机有 `ss` 时，首次安装会预查 IPv4 端口占用。脚本识别 x86_64、ARM64、ARMv7、32 位 x86、RISC-V 64 和 LoongArch 64，目标版本需提供对应发布包及校验值。

在仓库根目录运行以下测试。测试使用临时目录模拟发布包、systemd 和防火墙，无需 root 或网络连接。

```bash
bash -n frps-ctl.sh
bash tests/regression.sh
```

</details>
