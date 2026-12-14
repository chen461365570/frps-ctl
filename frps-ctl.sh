#!/usr/bin/env bash
# frps-ctl 在 Linux 上安装并通过 systemd 管理 FRP 服务端。
set -euo pipefail
umask 077

UNIT_FILE=/etc/systemd/system/frps.service
INSTALL_DIR="${FRPS_DIR:-}"
DEFAULT_BIND_PORT="${FRPS_BIND_PORT:-7000}"              # 客户端连接通信端口
DEFAULT_DASHBOARD_PORT="${FRPS_DASHBOARD_PORT:-7500}"    # Web 管理后台端口
DEFAULT_DASHBOARD_ADDR="${FRPS_DASHBOARD_ADDR:-127.0.0.1}"
DEFAULT_VHOST_HTTP_PORT="${FRPS_HTTP_PORT:-8080}"        # HTTP 穿透端口（填 0 关闭）
DEFAULT_VHOST_HTTPS_PORT="${FRPS_HTTPS_PORT:-8443}"      # HTTPS 穿透端口（填 0 关闭）
DEFAULT_ALLOW_PORTS="${FRPS_ALLOW_PORTS:-10000-60000}"   # 填 none 不限制

DEFAULT_DASHBOARD_USER="${FRPS_USER:-admin}"             # 面板登录账号
DEFAULT_DASHBOARD_PWD="${FRPS_PWD:-}"                    # 面板登录密码（留空则自动生成随机强密码）
DEFAULT_AUTH_TOKEN="${FRPS_TOKEN:-}"                     # 通信凭证 Token（留空则自动生成随机 32 位凭证）

SHORTCUT_PATH="/usr/local/bin/frps-ctl"

AUTO_YES=0
OPEN_FIREWALL="${FRPS_OPEN_FIREWALL:-0}"
unset FRPS_PWD FRPS_TOKEN

# ========================== 终端颜色 ==========================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'
if [[ ! -t 1 || -n "${NO_COLOR:-}" ]]; then
    RED='' GREEN='' YELLOW='' BLUE='' CYAN='' BOLD='' NC=''
fi

info()    { printf '%b %s\n' "${BLUE}[INFO]${NC}" "$*"; }
success() { printf '%b %s\n' "${GREEN}[OK]${NC}" "$*"; }
warn()    { printf '%b %s\n' "${YELLOW}[WARN]${NC}" "$*" >&2; }
error()   { printf '%b %s\n' "${RED}[ERROR]${NC}" "$*" >&2; }

# ========================== 基础工具函数 ==========================
check_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        error "请使用 root 用户或 sudo 运行此脚本！"
        echo "示例: sudo bash $0"
        exit 1
    fi
}

gen_random() {
    local len="$1" value
    value=$(head -c "$((len * 3))" /dev/urandom | base64 | LC_ALL=C tr -dc 'A-Za-z0-9') || return 1
    (( ${#value} >= len )) || { error "随机凭证生成失败"; return 1; }
    printf '%s' "${value:0:len}"
}

toml_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    # 防止凭证中的双花括号被 FRP 当作 Go 模板。
    s="${s//\{/\\u007B}"
    printf '%s' "$s"
}

is_valid_port() {
    local p="$1"
    local allow_zero="${2:-0}"
    [[ "$allow_zero" == 1 && "$p" == 0 ]] && return 0
    [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] && (( p <= 65535 ))
}

is_valid_port_range() {
    local r="$1"
    [[ -z "$r" ]] && return 0
    local start="${r%%-*}" end="${r#*-}"
    is_valid_port "$start" && is_valid_port "$end" && (( start <= end ))
}

validate_params() {
    local port seen=" " value
    is_valid_port "$CUR_BIND_PORT" && is_valid_port "$CUR_DASHBOARD_PORT" &&
        is_valid_port "$CUR_VHOST_HTTP_PORT" 1 && is_valid_port "$CUR_VHOST_HTTPS_PORT" 1 &&
        is_valid_port_range "$CUR_ALLOW_PORTS" || { error "端口或映射范围无效，请使用无前导零的十进制数"; return 1; }
    for port in "$CUR_BIND_PORT" "$CUR_DASHBOARD_PORT" "$CUR_VHOST_HTTP_PORT" "$CUR_VHOST_HTTPS_PORT"; do
        [[ "$port" == 0 ]] && continue
        [[ "$seen" != *" $port "* ]] || { error "TCP 监听端口 $port 重复，请修改端口"; return 1; }
        seen+="$port "
    done
    [[ "$CUR_DASHBOARD_ADDR" == 127.0.0.1 || "$CUR_DASHBOARD_ADDR" == 0.0.0.0 ]] ||
        { error "面板地址只支持 127.0.0.1 或 0.0.0.0"; return 1; }
    for value in "$CUR_DASHBOARD_USER" "$CUR_DASHBOARD_PWD" "$CUR_AUTH_TOKEN"; do
        [[ -n "$value" && "$value" != *[[:cntrl:]]* ]] ||
            { error "面板账号、密码和 Token 不能为空或包含控制字符"; return 1; }
    done
}

# 仅在新装时探测 IPv4 监听，避免把正在运行的 FRPS 误判为端口冲突。
check_listeners() {
    command -v ss >/dev/null || return 0
    local entry port type listeners protocol
    for entry in "$CUR_BIND_PORT/t" "$CUR_BIND_PORT/u" "$CUR_DASHBOARD_PORT/t" \
                 "$CUR_VHOST_HTTP_PORT/t" "$CUR_VHOST_HTTPS_PORT/t"; do
        port=${entry%/*}
        type=${entry#*/}
        [[ "$port" != 0 ]] || continue
        listeners=$(ss -H -ln4"$type" "sport = :$port" 2>/dev/null) || return 0
        [[ -n "$listeners" ]] || continue
        if [[ "$port" == "$CUR_DASHBOARD_PORT" && "$CUR_DASHBOARD_ADDR" == 127.0.0.1 ]]; then
            [[ "$listeners" =~ [[:space:]](127\.0\.0\.1|0\.0\.0\.0|\*): ]] || continue
        fi
        protocol=tcp
        [[ "$type" != u ]] || protocol=udp
        error "$port/$protocol 已被占用，请改用其他端口或停止冲突服务"
        return 1
    done
    return 0
}

get_public_ip() {
    local ip="" url
    for url in "https://api.ipify.org" "https://ifconfig.me" "https://ip.sb"; do
        ip=$(curl -q -fsSL --proto '=https' --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ -n "$ip" && "$ip" =~ ^[0-9a-fA-F.:]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    echo "${ip:-你的服务器公网IP}"
}

# 从官方发布包提取并校验当前架构的 frps。
download_binary() {
    local dest="$1" version="${FRPS_VERSION:-}" arch base archive sum url
    local -a fetch=(curl -q -fsSL --proto '=https' --connect-timeout 10 --max-time 180 --retry 2)
    case "$(uname -m)" in
        x86_64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        armv7l) arch=arm_hf ;;
        riscv64) arch=riscv64 ;;
        loongarch64) arch=loong64 ;;
        i?86) arch=386 ;;
        *) error "暂不支持架构 $(uname -m)"; return 1 ;;
    esac
    url=https://github.com/fatedier/frp/releases
    if [[ -z "$version" ]]; then
        version=$("${fetch[@]}" -I -o /dev/null -w '%{url_effective}' "$url/latest")
        version=${version##*/}
    fi
    version=${version#v}
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { error "无效的 FRP 版本号"; return 1; }
    base="frp_${version}_linux_${arch}"
    archive="${base}.tar.gz"
    url="$url/download/v$version"
    info "正在下载 FRP v${version}（${arch}）并校验 SHA-256"
    "${fetch[@]}" "$url/frp_sha256_checksums.txt" -o "$dest/checksums"
    sum=$(awk -v f="$archive" '$2 == f {print tolower($1)}' "$dest/checksums")
    [[ "$sum" =~ ^[a-fA-F0-9]{64}$ ]] || { error "发布清单中缺少 $archive 的校验值"; return 1; }
    "${fetch[@]}" "$url/$archive" -o "$dest/$archive"
    local actual
    actual=$(sha256sum < "$dest/$archive")
    [[ "${actual%% *}" == "$sum" ]] || { error "SHA-256 校验失败，已中止安装"; return 1; }
    tar -xOf "$dest/$archive" "$base/frps" > "$dest/frps"
    chmod 755 "$dest/frps"
}

# 仅解析脚本写出的 printf %q 数据，绝不以 root 身份执行 .env。
load_env() {
    local line key raw value seen=" " quote="\\\\'" apostrophe="'"
    CUR_DASHBOARD_ADDR=0.0.0.0  # 旧版固定监听所有地址
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == '#'* ]] && continue
        key=${line%%=*}
        [[ "$line" == *=* && "$seen" != *" $key "* ]] || { error ".env 格式错误或存在重复字段"; return 1; }
        case "$key" in
            BIND_PORT|DASHBOARD_PORT|DASHBOARD_ADDR|VHOST_HTTP_PORT|VHOST_HTTPS_PORT|ALLOW_PORTS|DASHBOARD_USER|DASHBOARD_PWD|AUTH_TOKEN) ;;
            DOCKER_IMAGE|CONTAINER_NAME|NET_MODE) continue ;;  # 兼容早期容器版
            *) error ".env 包含无法识别的字段"; return 1 ;;
        esac
        raw=${line#*=}
        case "$raw" in
            "''") value="" ;;
            \$\'*\')
                # 在 C 区域设置下，%q 会把非 ASCII 字节写成八进制。
                raw=${raw:2:${#raw}-3}
                printf -v value '%b' "${raw//$quote/$apostrophe}"
                ;;
            *)
                # 不加 -r，仅还原反斜杠转义，不展开命令和变量。
                IFS= read value <<< "$raw" || { error ".env 转义不完整"; return 1; }
                ;;
        esac
        printf -v "CUR_$key" '%s' "$value"
        seen+="$key "
    done < "$ENV_FILE"
    for key in BIND_PORT DASHBOARD_PORT VHOST_HTTP_PORT VHOST_HTTPS_PORT ALLOW_PORTS DASHBOARD_USER DASHBOARD_PWD AUTH_TOKEN; do
        [[ "$seen" == *" $key "* ]] || { error ".env 缺少 ${key}，已保留原文件"; return 1; }
    done
    validate_params
}

# ========================== 配置文件生成 ==========================
render_toml() {
    local esc_user esc_pwd esc_token
    esc_user="$(toml_escape "$CUR_DASHBOARD_USER")"
    esc_pwd="$(toml_escape "$CUR_DASHBOARD_PWD")"
    esc_token="$(toml_escape "$CUR_AUTH_TOKEN")"

    {
        echo "# =========================================="
        echo "# FRPS 服务端配置（由 frps-ctl 生成）"
        echo "# 生成时间: $(date '+%Y-%m-%d %H:%M:%S')"
        echo "# =========================================="
        echo ""
        echo "bindAddr = \"0.0.0.0\""
        echo "bindPort = ${CUR_BIND_PORT}"
        echo "kcpBindPort = ${CUR_BIND_PORT}"
        echo ""
        if [[ "$CUR_VHOST_HTTP_PORT" != "0" ]]; then
            echo "vhostHTTPPort = ${CUR_VHOST_HTTP_PORT}"
        fi
        if [[ "$CUR_VHOST_HTTPS_PORT" != "0" ]]; then
            echo "vhostHTTPSPort = ${CUR_VHOST_HTTPS_PORT}"
        fi
        echo ""
        echo "# 身份验证凭证 (Token)"
        echo "auth.method = \"token\""
        printf 'auth.token = "%s"\n' "$esc_token"
        echo ""
        echo "# Web 管理后台 (Dashboard)"
        echo "webServer.addr = \"${CUR_DASHBOARD_ADDR}\""
        echo "webServer.port = ${CUR_DASHBOARD_PORT}"
        printf 'webServer.user = "%s"\n' "$esc_user"
        printf 'webServer.password = "%s"\n' "$esc_pwd"
        echo ""
        if [[ -n "$CUR_ALLOW_PORTS" ]]; then
            echo "# 允许客户端映射的端口限制"
            if [[ "$CUR_ALLOW_PORTS" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                echo "allowPorts = ["
                echo "  { start = ${BASH_REMATCH[1]}, end = ${BASH_REMATCH[2]} }"
                echo "]"
            else
                echo "allowPorts = ["
                echo "  { single = ${CUR_ALLOW_PORTS} }"
                echo "]"
            fi
            echo ""
        fi
        echo "# 日志输出到控制台，由 journald 管理"
        echo "log.to = \"console\""
        echo "log.level = \"info\""
    }
}

write_configs() {
    local stage="$1" pub_ip dashboard_host esc_token
    local LC_ALL=C  # 保证不同语言环境下写出相同的 %q 转义
    cat >"$stage/.env" <<EOF
# FRPS 部署参数（由 frps-ctl 自动维护）
BIND_PORT=$(printf '%q' "$CUR_BIND_PORT")
DASHBOARD_PORT=$(printf '%q' "$CUR_DASHBOARD_PORT")
DASHBOARD_ADDR=$(printf '%q' "$CUR_DASHBOARD_ADDR")
VHOST_HTTP_PORT=$(printf '%q' "$CUR_VHOST_HTTP_PORT")
VHOST_HTTPS_PORT=$(printf '%q' "$CUR_VHOST_HTTPS_PORT")
ALLOW_PORTS=$(printf '%q' "$CUR_ALLOW_PORTS")
DASHBOARD_USER=$(printf '%q' "$CUR_DASHBOARD_USER")
DASHBOARD_PWD=$(printf '%q' "$CUR_DASHBOARD_PWD")
AUTH_TOKEN=$(printf '%q' "$CUR_AUTH_TOKEN")
EOF

    render_toml >"$stage/frps.toml"
    esc_token=$(toml_escape "$CUR_AUTH_TOKEN")
    pub_ip=$(get_public_ip)
    dashboard_host=$CUR_DASHBOARD_ADDR
    if [[ "$dashboard_host" == 0.0.0.0 ]]; then
        dashboard_host=$pub_ip
        [[ "$pub_ip" != *:* ]] || dashboard_host="[$pub_ip]"
    fi
    cat >"$stage/credentials.txt" <<EOF
============================================================
                 FRPS 服务端凭证与连接信息
============================================================
管理后台地址 : http://${dashboard_host}:${CUR_DASHBOARD_PORT}
面板登录账号 : ${CUR_DASHBOARD_USER}
面板登录密码 : ${CUR_DASHBOARD_PWD}
------------------------------------------------------------
服务通信端口 : ${CUR_BIND_PORT} (TCP / UDP KCP)
通信认证Token: ${CUR_AUTH_TOKEN}
HTTP 穿透端口: $( [[ "$CUR_VHOST_HTTP_PORT" == "0" ]] && echo "未启用" || echo "$CUR_VHOST_HTTP_PORT" )
HTTPS穿透端口: $( [[ "$CUR_VHOST_HTTPS_PORT" == "0" ]] && echo "未启用" || echo "$CUR_VHOST_HTTPS_PORT" )
允许映射端口 : ${CUR_ALLOW_PORTS:-不限制}
服务管理方式 : systemd
配置目录路径 : ${INSTALL_DIR}
============================================================

[客户端 frpc.toml 快速对接示例]
------------------------------------------------------------
serverAddr = "${pub_ip}"
serverPort = ${CUR_BIND_PORT}

auth.method = "token"
auth.token = "${esc_token}"

[[proxies]]
name = "demo-ssh"
type = "tcp"
localIP = "127.0.0.1"
localPort = 22
remotePort = $( [[ "$CUR_ALLOW_PORTS" =~ ^([0-9]+) ]] && echo "${BASH_REMATCH[1]}" || echo "10022" )
------------------------------------------------------------
EOF
}

open_firewall() {
    local rule failed=0
    local -a rules=("$CUR_BIND_PORT/tcp" "$CUR_BIND_PORT/udp")
    [[ "$CUR_DASHBOARD_ADDR" != 0.0.0.0 ]] || rules+=("$CUR_DASHBOARD_PORT/tcp")
    [[ "$CUR_VHOST_HTTP_PORT" == 0 ]] || rules+=("$CUR_VHOST_HTTP_PORT/tcp")
    [[ "$CUR_VHOST_HTTPS_PORT" == 0 ]] || rules+=("$CUR_VHOST_HTTPS_PORT/tcp")
    [[ -z "$CUR_ALLOW_PORTS" ]] || rules+=("$CUR_ALLOW_PORTS/tcp")

    info "请按需检查本机防火墙及云安全组（${rules[*]}）"
    [[ "$OPEN_FIREWALL" == 1 ]] || return 0
    if command -v ufw >/dev/null && LC_ALL=C ufw status 2>/dev/null | grep '^Status: active' >/dev/null; then
        for rule in "${rules[@]}"; do
            ufw allow "${rule/-/:}" >/dev/null || { warn "UFW 放行 $rule 失败"; failed=1; }
        done
    elif command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
        for rule in "${rules[@]}"; do
            firewall-cmd --add-port="$rule" >/dev/null &&
                firewall-cmd --permanent --add-port="$rule" >/dev/null ||
                { warn "firewalld 放行 $rule 失败"; failed=1; }
        done
    else
        warn "未检测到启用的 UFW 或 firewalld，未修改防火墙"
        return 0
    fi
    if (( failed )); then
        warn "服务已部署，部分规则失败，请手动检查防火墙"
    else
        success "本机防火墙已放行以上端口"
    fi
}

show_credentials() {
    if [[ ! -f "$CRED_FILE" ]]; then
        warn "尚未部署 FRPS 或凭证文件不存在。"
        return 1
    fi
    echo ""
    printf '%b' "${CYAN}"
    cat "$CRED_FILE"
    printf '%b\n' "${NC}"
    warn "请妥善保管凭证。仅放行业务需要的端口，面板建议通过 SSH 隧道访问。"
    echo -e "${GREEN}快捷管理命令：随时输入 ${BOLD}frps-ctl${NC}${GREEN} 可呼出管理菜单。${NC}"
    echo ""
}

# ========================== 交互收集参数 ==========================
init_params() {
    CUR_BIND_PORT="$DEFAULT_BIND_PORT"
    CUR_DASHBOARD_PORT="$DEFAULT_DASHBOARD_PORT"
    CUR_DASHBOARD_ADDR="$DEFAULT_DASHBOARD_ADDR"
    CUR_VHOST_HTTP_PORT="$DEFAULT_VHOST_HTTP_PORT"
    CUR_VHOST_HTTPS_PORT="$DEFAULT_VHOST_HTTPS_PORT"
    CUR_ALLOW_PORTS="$DEFAULT_ALLOW_PORTS"
    [[ "$CUR_ALLOW_PORTS" != none ]] || CUR_ALLOW_PORTS=""
    CUR_DASHBOARD_USER="$DEFAULT_DASHBOARD_USER"
    CUR_DASHBOARD_PWD="${DEFAULT_DASHBOARD_PWD:-$(gen_random 16)}"
    CUR_AUTH_TOKEN="${DEFAULT_AUTH_TOKEN:-$(gen_random 32)}"
}

prompt_port() {
    local input
    while true; do
        read -rp "$1 [$2]: " input || return 1
        input=${input:-$2}
        if is_valid_port "$input" "$3"; then
            printf '%s' "$input"
            return 0
        fi
        warn "端口无效，请输入 1-65535，只有 HTTP / HTTPS 可以填 0 关闭"
    done
}

prompt_params() {
    local input
    echo -e "\n${BOLD}配置 FRPS（直接回车保留当前值）${NC}"
    CUR_BIND_PORT=$(prompt_port "1. 客户端通信端口" "$CUR_BIND_PORT" 0)
    CUR_DASHBOARD_PORT=$(prompt_port "2. Web 管理面板端口" "$CUR_DASHBOARD_PORT" 0)
    CUR_VHOST_HTTP_PORT=$(prompt_port "3. HTTP 穿透端口（0 关闭）" "$CUR_VHOST_HTTP_PORT" 1)
    CUR_VHOST_HTTPS_PORT=$(prompt_port "4. HTTPS 穿透端口（0 关闭）" "$CUR_VHOST_HTTPS_PORT" 1)
    while true; do
        read -rp "5. 映射端口范围（单端口、起止范围或 none 不限制）[${CUR_ALLOW_PORTS:-none}]: " input
        input=${input:-$CUR_ALLOW_PORTS}
        [[ "$input" != none && "$input" != NONE ]] || input=""
        if is_valid_port_range "$input"; then CUR_ALLOW_PORTS=$input; break; fi
        warn "格式无效，请输入 10000-60000、单个端口或 none"
    done

    read -rp "6. 面板地址（127.0.0.1 仅本机，0.0.0.0 对外监听）[$CUR_DASHBOARD_ADDR]: " input
    CUR_DASHBOARD_ADDR=${input:-$CUR_DASHBOARD_ADDR}
    read -rp "7. 面板账号 [$CUR_DASHBOARD_USER]: " input
    CUR_DASHBOARD_USER=${input:-$CUR_DASHBOARD_USER}
    IFS= read -rsp "8. 面板密码（隐藏输入，回车保留）: " input
    echo
    CUR_DASHBOARD_PWD=${input:-$CUR_DASHBOARD_PWD}
    IFS= read -rsp "9. 客户端 Token（隐藏输入，回车保留）: " input
    echo
    CUR_AUTH_TOKEN=${input:-$CUR_AUTH_TOKEN}
}

# ========================== 业务功能 ==========================
lock_changes() {
    exec 9>>/run/frps-ctl.lock
    flock -x 9
}

check_unit() {
    local fragment
    fragment=$(systemctl show frps.service -p FragmentPath --value)
    if [[ -n "$fragment" || -e "$UNIT_FILE" || -L "$UNIT_FILE" ]]; then
        [[ -f "$UNIT_FILE" && ! -L "$UNIT_FILE" && ( -z "$fragment" || "$fragment" == "$UNIT_FILE" ) ]] &&
            grep -Fxq '# Managed by frps-ctl' "$UNIT_FILE" &&
            grep -Fxq "WorkingDirectory=$INSTALL_DIR" "$UNIT_FILE" || {
            error "发现其他 frps.service 或配置目录不匹配"; return 1;
        }
    fi
}

# 拒绝由其他用户控制的路径，避免以 root 权限执行被替换的程序。
check_paths() {
    local path="$INSTALL_DIR" meta
    while [[ "$path" != / ]]; do
        if [[ -e "$path" || -L "$path" ]]; then
            [[ -d "$path" && ! -L "$path" ]] || { error "目录无效：$path"; return 1; }
            meta=$(stat -c '%u:%a' "$path")
            [[ "$meta" == 0:* ]] && (( (8#${meta#*:} & 022) == 0 )) ||
                { error "目录须由 root 拥有，且组和其他用户不可写：$path"; return 1; }
        fi
        path=${path%/*}
        path=${path:-/}
    done
    for path in "$INSTALL_DIR/frps" "$ENV_FILE" "$CONF_FILE" "$CRED_FILE" "$SHORTCUT_PATH" "$UNIT_FILE"; do
        [[ -e "$path" || -L "$path" ]] || continue
        [[ -f "$path" && ! -L "$path" ]] || { error "拒绝使用链接或特殊文件：$path"; return 1; }
        meta=$(stat -c '%u:%a' "$path")
        [[ "$meta" == 0:* ]] && (( (8#${meta#*:} & 022) == 0 )) ||
            { error "文件须由 root 拥有，且组和其他用户不可写：$path"; return 1; }
    done
}

require_installed() {
    [[ -f "$UNIT_FILE" ]] || { error "尚未安装，请先运行安装脚本"; return 1; }
}

# 只兼容旧版固定标题和日志注释，保留用户手动增加的设置和注释。
matches_template() {
    local expected actual
    local normalize='
        2s/^# FRPS 服务端配置文件 (仿宝塔固定端口与凭证)$/# FRPS 服务端配置（由 frps-ctl 生成）/
        /^# 生成时间: /d
        /^# 日志输出到控制台，由 Docker 统一轮转管理$/d
        /^# 日志输出到控制台，由 journald 管理$/d'
    expected=$(render_toml | sed "$normalize") || return 1
    actual=$(sed "$normalize" "$CONF_FILE") || return 1
    [[ "$expected" == "$actual" ]]
}

check_installation() {
    local file version
    check_unit
    require_installed
    [[ -x "$INSTALL_DIR/frps" && -f "$CONF_FILE" ]] || { error "缺少 frps 程序或 frps.toml"; return 1; }
    version=$("$INSTALL_DIR/frps" --version)
    info "FRPS $version  ·  $INSTALL_DIR"
    info "服务状态 $(get_status_badge)  ·  开机启动 $(systemctl is-enabled frps.service || true)"
    "$INSTALL_DIR/frps" verify -c "$CONF_FILE"
    [[ -f "$ENV_FILE" ]] || { error "缺少 .env，无法通过菜单修改配置"; return 1; }
    load_env
    matches_template || warn "frps.toml 与管理参数不一致，菜单不会覆盖它。连接信息请以实际配置为准"
    [[ -f "$CRED_FILE" ]] || warn "未找到 credentials.txt"
    for file in "$CONF_FILE" "$ENV_FILE" "$CRED_FILE"; do
        if [[ -f "$file" && "$(stat -c %a "$file")" != 600 ]]; then
            warn "$file 包含凭证，建议将文件权限设为 600"
        fi
    done
    success "配置校验通过"
}

# 同一文件系统内原子替换，避免覆盖正在运行的可执行文件。
publish_file() {
    local src="$1" dest="$2" mode="$3" tmp
    tmp=$(mktemp "${dest}.XXXXXX") || return 1
    install -m "$mode" "$src" "$tmp" && mv -fT "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
}

deploy() (
    local op="$1" binary="$INSTALL_DIR/frps" config="$CONF_FILE" file i managed=1
    local -a sources=() modes=()
    # 子 shell 独立保存恢复状态。Bash 可能在执行 EXIT 前已释放函数局部变量。
    was_active=0 was_enabled=0 changed=0 restarted=0 enable_attempted=0
    targets=()
    lock_changes
    check_unit
    check_paths
    [[ "$op" == install ]] || require_installed
    if [[ "$op" == install && -e "$SHORTCUT_PATH" ]] &&
       ! grep -Fxq '# FRPS 部署参数（由 frps-ctl 自动维护）' "$SHORTCUT_PATH"; then
        error "$SHORTCUT_PATH 已被其他程序占用，拒绝覆盖"
        exit 1
    fi
    if [[ "$op" == update ]]; then
        [[ -f "$CONF_FILE" ]] || { error "缺少 frps.toml，取消更新"; exit 1; }
    else
        if [[ -f "$ENV_FILE" ]]; then
            load_env
            if [[ -f "$CONF_FILE" ]] && ! matches_template; then
                [[ "$op" == install ]] || { error "检测到自定义 frps.toml，已取消操作以免覆盖，请手动维护配置"; exit 1; }
                warn "保留自定义 frps.toml 和原凭证文件，跳过防火墙设置。连接参数请以实际配置为准"
                managed=0
            fi
        elif [[ -f "$CONF_FILE" || -f "$UNIT_FILE" || -e "$binary" || -e "$CRED_FILE" ]]; then
            error "发现已有文件但缺少配套 .env，拒绝覆盖。若只更新程序，请使用 update"
            exit 1
        else
            init_params
            if (( ! AUTO_YES )); then prompt_params; fi
        fi
        case "$op" in
            modify) prompt_params ;;
            reset)
                CUR_DASHBOARD_PWD=$(gen_random 16)
                CUR_AUTH_TOKEN=$(gen_random 32)
                ;;
        esac
        validate_params
        if [[ ! -e "$UNIT_FILE" && ! -e "$CONF_FILE" ]]; then check_listeners; fi
    fi

    # 暂存到安装目录，兼容 /tmp 禁止执行程序的主机。
    if [[ ! -d "$INSTALL_DIR" ]]; then install -d -m 700 "$INSTALL_DIR"; fi
    stage=$(mktemp -d "$INSTALL_DIR/.frps-ctl.XXXXXXXX")
    finish() {
        local rc=$? failed=0 file backup
        trap - EXIT
        trap '' INT TERM HUP
        if (( rc != 0 && changed )); then
            set +e
            if (( restarted )); then systemctl stop frps.service || failed=1; fi
            if (( enable_attempted && ! was_enabled )); then systemctl disable frps.service || failed=1; fi
            for file in "${targets[@]}"; do
                backup="$stage/backup/${file##*/}"
                if [[ -f "$backup" ]]; then
                    publish_file "$backup" "$file" "$(stat -c %a "$backup")" || failed=1
                else
                    rm -f -- "$file" || failed=1
                fi
            done
            systemctl daemon-reload || failed=1
            if (( restarted && was_active )); then
                systemctl reset-failed frps.service >/dev/null 2>&1
                systemctl start frps.service && sleep 1 && systemctl is-active --quiet frps.service || failed=1
            fi
            if (( failed )); then
                error "自动恢复未完成，已保留备份：$stage/backup，请检查 frps.service"
                exit "$rc"
            fi
            error "部署失败，已恢复原文件和服务状态"
        fi
        rm -rf -- "$stage"
        exit "$rc"
    }
    trap finish EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ ! -f "$UNIT_FILE" || ! -x "$binary" || "$op" == update || ( "$op" == install && -n "${FRPS_VERSION:-}" ) ]]; then
        download_binary "$stage"
        binary="$stage/frps"
        targets+=("$INSTALL_DIR/frps"); sources+=("$binary"); modes+=(755)
    fi
    if [[ "$op" != update && "$managed" == 1 ]]; then
        write_configs "$stage"
        if [[ "$op" == install && -f "$CONF_FILE" ]]; then
            cp -- "$CONF_FILE" "$stage/frps.toml"
        fi
        config="$stage/frps.toml"
        targets+=("$ENV_FILE" "$CONF_FILE" "$CRED_FILE")
        sources+=("$stage/.env" "$config" "$stage/credentials.txt")
        modes+=(600 600 600)
    fi
    "$binary" verify -c "$config"
    if [[ "$op" == update && -x "$INSTALL_DIR/frps" ]] && cmp -s "$binary" "$INSTALL_DIR/frps"; then
        success "当前程序与发布包一致，无需替换或重启"
        exit 0
    fi

    if [[ "$op" == install ]]; then
        cat > "$stage/frps.service" <<EOF
# Managed by frps-ctl
[Unit]
Description=FRP Server
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
WorkingDirectory=$INSTALL_DIR
ExecStart="$INSTALL_DIR/frps" -c "$CONF_FILE"
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
        targets+=("$UNIT_FILE" "$SHORTCUT_PATH")
        sources+=("$stage/frps.service" "$(realpath "${BASH_SOURCE[0]}")")
        modes+=(644 755)
    fi
    mkdir "$stage/backup"
    for file in "${targets[@]}"; do
        if [[ -e "$file" ]]; then cp -p -- "$file" "$stage/backup/"; fi
    done
    systemctl is-active --quiet frps.service && was_active=1
    systemctl is-enabled --quiet frps.service 2>/dev/null && was_enabled=1
    changed=1
    for i in "${!targets[@]}"; do
        publish_file "${sources[i]}" "${targets[i]}" "${modes[i]}"
    done
    if [[ "$op" == install ]]; then systemctl daemon-reload; fi
    if [[ "$op" == install || "$was_active" == 1 ]]; then
        restarted=1
        systemctl restart frps.service
        sleep 1
        systemctl is-active --quiet frps.service || {
            error "FRPS 启动失败，请检查端口占用及 journalctl -u frps.service -n 50"; exit 1;
        }
    else
        info "服务原先已停止，保持停止状态"
    fi
    if [[ "$op" == install && "$was_enabled" == 0 ]]; then
        enable_attempted=1
        systemctl enable frps.service
    fi
    changed=0
    success "FRPS $("$INSTALL_DIR/frps" --version) 已部署，目录 $INSTALL_DIR"
    if [[ "$op" != update && "$managed" == 1 ]]; then
        if [[ "$op" != reset ]]; then open_firewall; fi
        if [[ "$CUR_DASHBOARD_ADDR" == 127.0.0.1 ]]; then
            info "管理面板仅监听本机 http://127.0.0.1:${CUR_DASHBOARD_PORT}，可通过 SSH 隧道访问"
        else
            warn "管理面板对外监听，请限制访问来源并使用加密连接"
        fi
        info "请用 sudo frps-ctl info 查看凭证和客户端配置"
    fi
)

action_service() (
    case "$1" in
        update) deploy update ;;
        logs) journalctl -u frps.service -f -n 100 ;;
        status) systemctl --no-pager status frps.service ;;
        start|stop|restart) lock_changes; check_unit; require_installed; check_paths; systemctl "$1" frps.service ;;
    esac
)

action_uninstall() (
    lock_changes
    check_unit
    require_installed
    check_paths
    read -rp "停止并卸载 frps.service？[y/N]: " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || return 0
    systemctl disable --now frps.service
    rm -f -- "$UNIT_FILE" "$INSTALL_DIR/frps"
    if [[ -f "$SHORTCUT_PATH" ]] && grep -Fxq '# FRPS 部署参数（由 frps-ctl 自动维护）' "$SHORTCUT_PATH"; then
        rm -f -- "$SHORTCUT_PATH"
    fi
    systemctl daemon-reload
    read -rp "同时删除配置和凭证？[y/N]: " confirm || confirm=n
    if [[ "$confirm" =~ ^[Yy]$ ]]; then
        rm -f -- "$ENV_FILE" "$CONF_FILE" "$CRED_FILE"
        rmdir -- "$INSTALL_DIR" 2>/dev/null || true
    fi
    success "FRPS 已卸载"
)

get_status_badge() {
    local state
    state=$(systemctl is-active frps.service 2>/dev/null || true)
    case "$state" in
        active) printf '%b' "${GREEN}运行中${NC}" ;;
        failed) printf '%b' "${RED}启动失败${NC}" ;;
        inactive) if [[ -f "$UNIT_FILE" ]]; then echo "已停止"; else echo "未安装"; fi ;;
        *) echo "${state:-未知}" ;;
    esac
}

menu_action() {
    local confirm
    case "$1" in
        1)  deploy install ;;
        2)  check_paths; show_credentials ;;
        3)  deploy modify ;;
        4)
            read -rp "重置后客户端须更换 Token，确认继续？[y/N]: " confirm
            [[ "$confirm" =~ ^[Yy]$ ]] || return 0
            deploy reset
            ;;
        5)  action_service restart ;;
        6)  action_service start ;;
        7)  action_service stop ;;
        8)  action_service logs ;;
        9)  action_service update ;;
        10) action_uninstall ;;
        11) check_paths; check_installation ;;
        *)  warn "无效选项，请重新输入。" ;;
    esac
}

show_menu() {
    local choice rc
    while true; do
        echo ""
        printf '%b  %s\n' "${BOLD}frps-ctl  /  systemd${NC}" "$(get_status_badge)"
        printf '目录  %s\n\n' "$INSTALL_DIR"
        printf '%b\n' "${CYAN}安装与配置${NC}"
        echo "  1  安装或重新部署       2  查看凭证和客户端示例"
        echo "  3  修改端口与面板设置   4  重置密码和 Token"
        printf '\n%b\n' "${CYAN}服务管理${NC}"
        echo "  5  重启                 6  启动"
        echo "  7  停止                 8  跟踪日志（Ctrl+C 退出）"
        printf '\n%b\n' "${CYAN}维护${NC}"
        echo "  9  更新 FRPS           10  卸载"
        echo " 11  检查版本和配置       0  退出"
        echo ""
        read -rp "请输入选项 [0-11]: " choice || return 0
        [[ "$choice" != 0 ]] || return 0
        # 不把部署放在 if 或 || 中，否则 Bash 会忽略整个函数里的 errexit。
        set +e
        ( set -e; menu_action "$choice" )
        rc=$?
        set -e
        if (( rc != 0 )); then warn "操作未完成（退出码 ${rc}），已返回菜单"; fi
    done
}

# ========================== 入口 ==========================
usage() {
    cat <<'EOF'
用法  sudo frps-ctl [命令]  或  sudo bash ./frps-ctl.sh [命令]

  无参数         打开交互菜单，修改设置、重置凭证或卸载
  install, -y    免交互安装或重新部署，保留已有配置，启动并启用服务
  check          检查版本、服务状态和配置，不输出凭证
  info           显示密码、Token 和客户端示例，请在可信终端执行
  status         查看 systemd 状态
  start | stop | restart
                 启动、停止或重启服务
  logs           跟踪最近的服务日志
  update         更新官方二进制，保留配置和服务启停状态
  -h, --help     显示帮助

可用 FRPS_VERSION 固定版本。首次安装默认面板仅本机可用。
自动添加本机防火墙规则须显式指定 FRPS_OPEN_FIREWALL=1。
EOF
}

main() {
    if (( $# > 1 )); then usage >&2; exit 2; fi
    case "${1:-}" in
        -h|--help|help) usage; return 0 ;;
        ""|-y|--yes|install|info|cred|credentials|check|restart|start|stop|update|logs|status) ;;
        *) error "未知命令 $1，请使用 --help 查看用法"; exit 2 ;;
    esac
    check_root
    if [[ $(uname -s) != Linux || ! -d /run/systemd/system ]] || ! command -v systemctl >/dev/null; then
        error "此脚本需要使用 systemd 的 Linux 主机"
        exit 1
    fi
    [[ "$OPEN_FIREWALL" == 0 || "$OPEN_FIREWALL" == 1 ]] || { error "FRPS_OPEN_FIREWALL 只能为 0 或 1"; exit 2; }
    local current_dir
    current_dir=$(systemctl show frps.service -p WorkingDirectory --value 2>/dev/null || true)
    INSTALL_DIR=${INSTALL_DIR:-${current_dir:-/opt/frps}}
    [[ "$INSTALL_DIR" =~ ^/[a-zA-Z0-9_./[:space:]-]+$ && "$INSTALL_DIR" != *[[:cntrl:]]* && "$INSTALL_DIR" != *" " && "$(realpath -m "$INSTALL_DIR")" == "$INSTALL_DIR" && "$INSTALL_DIR" != "/" ]] || {
        error "请使用专用配置目录的绝对路径"; exit 1;
    }
    ENV_FILE="$INSTALL_DIR/.env"
    CONF_FILE="$INSTALL_DIR/frps.toml"
    CRED_FILE="$INSTALL_DIR/credentials.txt"
    case "${1:-}" in
        -y|--yes|install)
            AUTO_YES=1
            deploy install
            ;;
        info|cred|credentials)
            check_paths
            show_credentials
            ;;
        check)
            check_paths
            check_installation
            ;;
        restart|start|stop|update|logs|status)
            action_service "$1"
            ;;
        "")
            show_menu
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
