#!/usr/bin/env bash
# 临时目录内模拟 systemd 和发布包，不需要 root、网络或正在运行的服务。
set -euo pipefail
cd "$(dirname "$0")/.."
unset FRPS_PWD FRPS_USER FRPS_TOKEN FRPS_VERSION FRPS_OPEN_FIREWALL FRPS_DIR
unset FRPS_BIND_PORT FRPS_DASHBOARD_ADDR FRPS_DASHBOARD_PORT FRPS_HTTP_PORT FRPS_HTTPS_PORT FRPS_ALLOW_PORTS
source ./frps-ctl.sh

sandbox=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf -- "$sandbox"' EXIT
INSTALL_DIR="$sandbox/managed"
UNIT_FILE="$sandbox/frps.service"
SHORTCUT_PATH="$sandbox/frps-ctl"
ENV_FILE="$INSTALL_DIR/.env"
CONF_FILE="$INSTALL_DIR/frps.toml"
CRED_FILE="$INSTALL_DIR/credentials.txt"
AUTO_YES=1
FRPS_VERSION=1.0.0
NO_COLOR=1
fail() { echo "失败：$*" >&2; exit 1; }
pass() { echo "通过：$*"; }

# 条件表达式会隐式关闭 errexit，必须在独立子进程里验证失败路径。
expect_failure() {
    local rc
    set +e
    ( set -e; "$@" ) >"$sandbox/error" 2>&1
    rc=$?
    set -e
    (( rc != 0 )) || fail "预期失败却成功：$*"
}

lock_changes() { :; }
sleep() { :; }
get_public_ip() { echo '2001:db8::1'; }
uname() { echo x86_64; }
ss() {
    if [[ "$2" == -ln4t && "$3" == "sport = :${BUSY_PORT:-}" ]]; then
        echo "LISTEN 0 128 0.0.0.0:$BUSY_PORT 0.0.0.0:*"
    fi
}
stat() {
    if [[ "$2" == '%u:%a' ]]; then echo 0:700
    elif [[ "$OSTYPE" == darwin* ]]; then command stat -f %Lp "$3"
    else command stat "$@"; fi
}
mv() {
    if [[ "$1" == -fT && "$OSTYPE" == darwin* ]]; then shift; fi
    command mv "$@"
}
ufw() {
    if [[ "$1" == status ]]; then echo 'Status: active'; return; fi
    echo "$*" >> "$sandbox/rules"
    [[ "$2" != "${FAIL_RULE:-}" ]]
}
systemctl() {
    echo "$*" >> "$sandbox/actions"
    case "$1" in
        show) if [[ -f "$UNIT_FILE" ]]; then echo "$UNIT_FILE"; fi ;;
        is-active) [[ -f "$sandbox/running" ]] ;;
        is-enabled) [[ -f "$sandbox/enabled" ]] ;;
        start|restart)
            if [[ "$1" == restart && -e "$sandbox/break-restart" ]] ||
               [[ "$1" == start && -e "$sandbox/break-start" ]]; then
                rm -f "$sandbox/running"
                return 1
            fi
            touch "$sandbox/running" ;;
        enable) touch "$sandbox/enabled" ;;
        disable) rm -f "$sandbox/enabled" "$sandbox/running" ;;
        stop) rm -f "$sandbox/running" ;;
        reset-failed|daemon-reload) ;;
        *) fail "意外 systemctl 命令 $*" ;;
    esac
}

# 让真实下载流程走完校验、解包和 verify，仅替换网络传输。
curl() {
    local src="" dest="" base="frp_${FRPS_VERSION}_linux_amd64"
    while (( $# )); do
        case "$1" in
            https://*) src=${1##*/} ;;
            -o) shift; dest=$1 ;;
        esac
        shift
    done
    [[ -n "$dest" ]] || fail "意外网络请求"
    touch "$sandbox/downloaded"
    if [[ "$src" == frp_sha256_checksums.txt ]]; then
        mkdir -p "$sandbox/$base"
        cat > "$sandbox/$base/frps" <<EOF
#!/usr/bin/env bash
case "\$1" in
    --version) echo "$FRPS_VERSION" ;;
    verify) [[ -s "\$3" && ! -e "$sandbox/break-verify" ]] ;;
    *) exit 1 ;;
esac
EOF
        (cd "$sandbox" && tar -czf "$base.tar.gz" "$base/frps" && sha256sum "$base.tar.gz") > "$dest"
    else
        cp "$sandbox/$src" "$dest"
        if [[ -f "$sandbox/corrupt" ]]; then echo damaged >> "$dest"; fi
    fi
}

bash ./frps-ctl.sh --help > "$sandbox/help"
grep -Fq 'sudo bash ./frps-ctl.sh' "$sandbox/help"
expect_failure bash ./frps-ctl.sh update --invalid
for p in 0 70000 08 08080 18446744073709551617 '1+2'; do
    if is_valid_port "$p"; then fail "接受了无效端口 $p"; fi
done
for p in 0-200 123-1 1-2-3 70000 01-23; do
    if is_valid_port_range "$p"; then fail "接受了无效范围 $p"; fi
done
DEFAULT_DASHBOARD_PORT=7000 expect_failure deploy install
grep -q '重复' "$sandbox/error"
BUSY_PORT=8080 expect_failure deploy install
grep -q '8080/tcp 已被占用' "$sandbox/error"
[[ ! -e "$sandbox/downloaded" ]] || fail "无效参数不应触发下载"
pass "命令、端口边界、重复端口、端口占用和映射范围"

touch "$sandbox/corrupt"
expect_failure deploy install
grep -q 'SHA-256 校验失败' "$sandbox/error"
[[ ! -e "$UNIT_FILE" && ! -e "$CONF_FILE" ]] || fail "损坏的包被安装"
rm "$sandbox/corrupt"
pass "校验和不匹配时拒绝安装"

touch "$sandbox/break-restart"
expect_failure deploy install
grep -q '已恢复原文件和服务状态' "$sandbox/error"
[[ ! -e "$UNIT_FILE" && ! -e "$CONF_FILE" && ! -e "$SHORTCUT_PATH" && ! -e "$INSTALL_DIR/frps" ]]
rm "$sandbox/break-restart"
pass "首次启动失败后清理新文件"

DEFAULT_DASHBOARD_PWD="中 文\\'\"\$(literal)"
DEFAULT_AUTH_TOKEN='sample\\{{abc}} "token"'
DEFAULT_VHOST_HTTP_PORT=0
DEFAULT_VHOST_HTTPS_PORT=0
deploy install >"$sandbox/out"
load_env
[[ "$CUR_DASHBOARD_PWD" == "$DEFAULT_DASHBOARD_PWD" && "$CUR_AUTH_TOKEN" == "$DEFAULT_AUTH_TOKEN" ]]
matches_template
grep -Fq 'webServer.addr = "127.0.0.1"' "$CONF_FILE"
grep -Fq 'http://127.0.0.1:7500' "$CRED_FILE"
[[ ! -e "$sandbox/rules" && -e "$sandbox/running" && -e "$sandbox/enabled" ]]
for file in "$ENV_FILE" "$CONF_FILE" "$CRED_FILE"; do [[ "$(stat -c %a "$file")" == 600 ]]; done
check_installation >>"$sandbox/out"
if grep -Fq 'literal' "$sandbox/out" || grep -Fq 'sample' "$sandbox/out"; then fail "安装或检查时输出凭证"; fi
pass "安装、凭证转义、600 权限、默认面板和只读检查"

grep -Fxq '# FRPS 服务端配置（由 frps-ctl 生成）' "$CONF_FILE"
sed '2c\
# FRPS 服务端配置文件 (仿宝塔固定端口与凭证)
' "$CONF_FILE" > "$sandbox/legacy.toml"
CONF_FILE="$sandbox/legacy.toml" matches_template
echo '# 保留我的注释' >> "$sandbox/legacy.toml"
CONF_FILE="$sandbox/legacy.toml" expect_failure matches_template
pass "识别旧版配置标题，保留用户自定义注释"

OPEN_FIREWALL=1 FAIL_RULE=7000/tcp open_firewall >"$sandbox/fw-out" 2>"$sandbox/fw-err"
grep -q '部分规则失败' "$sandbox/fw-err"
grep -q '10000:60000/tcp' "$sandbox/rules"
if grep -q '7500' "$sandbox/rules"; then fail "放行了仅本机面板"; fi
pass "防火墙显式放行、过滤本地面板和失败提示"

cp "$ENV_FILE" "$sandbox/save.env"
echo "touch $sandbox/executed" >> "$ENV_FILE"
expect_failure load_env
[[ ! -f "$sandbox/executed" ]]
sed '/^AUTH_TOKEN=/d' "$sandbox/save.env" > "$ENV_FILE"
expect_failure load_env
sed '/^DASHBOARD_ADDR=/d' "$sandbox/save.env" > "$ENV_FILE"
echo 'DOCKER_IMAGE=legacy' >> "$ENV_FILE"
load_env
[[ "$CUR_DASHBOARD_ADDR" == 0.0.0.0 ]]
cp "$sandbox/save.env" "$ENV_FILE"
pass "不执行 .env，拒绝缺失字段，兼容旧版设置"

ln -s "$sandbox/save.env" "$sandbox/linked"
ENV_FILE="$sandbox/linked" expect_failure deploy install
grep -q '特殊文件' "$sandbox/error"
cp "$UNIT_FILE" "$sandbox/orig.service"
echo '# foreign service' > "$UNIT_FILE"
expect_failure action_service stop
[[ -e "$sandbox/running" ]]
cp "$sandbox/orig.service" "$UNIT_FILE"
pass "拒绝使用链接，保护其他程序创建的同名服务"

touch "$sandbox/corrupt"
show_menu >"$sandbox/menu" 2>&1 <<< $'9\n11\n0'
grep -q '操作未完成' "$sandbox/menu"
grep -q '配置校验通过' "$sandbox/menu"
for leftover in "$INSTALL_DIR"/.frps-ctl.*; do
    [[ ! -d "$leftover" ]] || fail "菜单失败后暂存目录未清理"
done
rm "$sandbox/corrupt"
pass "菜单操作失败后仍可继续检查"

echo 'maxPortsPerClient = 3' >> "$CONF_FILE"
cp "$CONF_FILE" "$sandbox/custom"
expect_failure deploy reset
expect_failure deploy modify
deploy install >"$sandbox/out" 2>&1
cmp "$CONF_FILE" "$sandbox/custom"
: > "$sandbox/actions"
deploy update >"$sandbox/out"
if grep -q restart "$sandbox/actions"; then fail "相同版本触发了重启"; fi
pass "手写 TOML 保护与相同二进制免重启"

FRPS_VERSION=1.0.1
touch "$sandbox/break-verify"
expect_failure deploy update
rm "$sandbox/break-verify"
[[ "$("$INSTALL_DIR/frps" --version)" == 1.0.0 && -e "$sandbox/running" ]]
touch "$sandbox/break-restart"
expect_failure action_service update
grep -q '已恢复原文件和服务状态' "$sandbox/error"
[[ "$("$INSTALL_DIR/frps" --version)" == 1.0.0 && -e "$sandbox/running" && -e "$sandbox/enabled" ]]
cmp "$CONF_FILE" "$sandbox/custom"
touch "$sandbox/break-start"
expect_failure deploy update
grep -q '已保留备份' "$sandbox/error"
test -f "$INSTALL_DIR"/.frps-ctl.*/backup/frps
rm "$sandbox/break-restart" "$sandbox/break-start"
pass "配置校验失败、重启失败回滚和恢复失败保留备份"

deploy update >"$sandbox/out"
[[ "$("$INSTALL_DIR/frps" --version)" == 1.0.1 && ! -e "$sandbox/running" ]]
cmp "$CONF_FILE" "$sandbox/custom"
cmp "$ENV_FILE" "$sandbox/save.env"
pass "停止状态下更新不启动，不改配置或凭证"

load_env
render_toml >"$CONF_FILE"
deploy modify >"$sandbox/out" 2>&1 <<< $'7010\n7501\n0\n0\nnone\n0.0.0.0\n\n\n'
load_env
[[ "$CUR_BIND_PORT" == 7010 && -z "$CUR_ALLOW_PORTS" && "$CUR_DASHBOARD_ADDR" == 0.0.0.0 ]]
[[ "$CUR_AUTH_TOKEN" == "$DEFAULT_AUTH_TOKEN" && "$CUR_DASHBOARD_PWD" == "$DEFAULT_DASHBOARD_PWD" ]]
grep -Fq 'http://[2001:db8::1]:7501' "$CRED_FILE"
pass "交互改端口、保留凭证和 IPv6 地址格式"
deploy reset >"$sandbox/out" 2>&1
load_env
[[ ${#CUR_DASHBOARD_PWD} == 16 && ${#CUR_AUTH_TOKEN} == 32 ]]
[[ ! -e "$sandbox/running" ]]
action_uninstall >/dev/null <<< $'y\nn'
[[ -f "$CONF_FILE" && -f "$ENV_FILE" && -f "$CRED_FILE" && ! -e "$UNIT_FILE" && ! -e "$INSTALL_DIR/frps" ]]
pass "重置凭证和卸载保留配置"
