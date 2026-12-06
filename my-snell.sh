#!/bin/bash
# =========================================
# 文件名: my-snell.sh
# 描述: Debian / Ubuntu 专用 Snell v6 一键安装与管理脚本
# 功能: 安装 / 卸载 / 查看配置与导出 / 修改端口、PSK、DNS、模式 / 多用户 / 重启 / 状态 / 更新
# 仅支持: Debian / Ubuntu 系统 + Snell v6
# =========================================

SELF_SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
RESET='\033[0m'

current_version="7.2"

SNELL_RAW_BASE="${SNELL_RAW_BASE:-https://raw.githubusercontent.com/flyto23/my-snell/main}"
SNELL_MANAGER_SCRIPT_URL="${SNELL_MANAGER_SCRIPT_URL:-${SNELL_SCRIPT_URL:-${SNELL_RAW_BASE}/my-snell.sh}}"
MY_SNELL_CMD_PATH="/usr/local/bin/my-snell"

# 系统路径
INSTALL_DIR="/usr/local/bin"
SNELL_BINARY="${INSTALL_DIR}/snell-server"
SYSTEMD_DIR="/etc/systemd/system"
SNELL_CONF_DIR="/etc/snell"
USERS_DIR="${SNELL_CONF_DIR}/users"
CLIENTS_EXPORT_DIR="${SNELL_CONF_DIR}/clients"
SNELL_CONF_FILE="${USERS_DIR}/snell-main.conf"
SYSTEMD_SERVICE_FILE="${SYSTEMD_DIR}/snell.service"
THRONE_JSON_FILE="${CLIENTS_EXPORT_DIR}/snell-singbox.json"
CLASH_YAML_FILE="${CLIENTS_EXPORT_DIR}/snell-client.yaml"
SNELL_SERVICE_USER="snell"
SNELL_SERVICE_GROUP="snell"

# Snell v6
SNELL_V6_FALLBACK="v6.0.0"
SNELL_RELEASE_NOTES_URL="https://kb.nssurge.com/surge-knowledge-base/release-notes/snell"
SNELL_RELEASE_NOTES_URL_ZH="https://kb.nssurge.com/surge-knowledge-base/zh/release-notes/snell"
SNELL_V6_PSK_MIN=12
SNELL_V6_PSK_MAX=255

SNELL_MODE="default"
SNELL_DNS_IP_PREFERENCE=""
IPV6_ENABLE="true"

# ── 基础检查 ──────────────────────────────────────────────────────────────────

check_root() {
    if [ "$(id -u)" != "0" ]; then
        printf '%b\n' "${RED}请以 root 权限运行此脚本${RESET}"
        exit 1
    fi
}

check_debian() {
    local os_id=""
    if [ -f /etc/os-release ]; then
        os_id=$(. /etc/os-release; echo "${ID:-}")
    fi
    # 仅接受 Debian 及 Ubuntu（Debian 系）
    if [ "$os_id" != "debian" ] && [ "$os_id" != "ubuntu" ]; then
        printf '%b\n' "${RED}本脚本仅支持 Debian / Ubuntu（当前系统: ${os_id:-未知}）${RESET}"
        exit 1
    fi
    if ! command -v apt-get >/dev/null 2>&1; then
        printf '%b\n' "${RED}未找到 apt-get，本脚本仅支持 Debian / Ubuntu${RESET}"
        exit 1
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        printf '%b\n' "${RED}未找到 systemd（systemctl），本脚本需要 systemd 环境${RESET}"
        exit 1
    fi
}

# ── 依赖安装（仅 apt） ────────────────────────────────────────────────────────

wait_for_apt() {
    command -v fuser >/dev/null 2>&1 || return 0
    while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock >/dev/null 2>&1; do
        printf '%b\n' "${YELLOW}等待其他 apt 进程完成...${RESET}"
        sleep 2
    done
}

pkg_install() {
    wait_for_apt
    DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
}

pkg_for_cmd() {
    case "$1" in
        ip|ss) echo "iproute2" ;;
        nft) echo "nftables" ;;
        fuser) echo "psmisc" ;;
        gpg) echo "gnupg" ;;
        sysctl) echo "procps" ;;
        modprobe) echo "kmod" ;;
        *) echo "$1" ;;
    esac
}

ensure_cmds() {
    local missing="" cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || missing="${missing} $(pkg_for_cmd "$cmd")"
    done
    [ -z "$missing" ] && return 0
    printf '%b\n' "${YELLOW}正在安装依赖：${missing# }${RESET}"
    # shellcheck disable=SC2086
    pkg_install $missing || return 1
    for cmd in "$@"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            printf '%b\n' "${RED}安装后仍找不到 ${cmd}，请手动安装 $(pkg_for_cmd "$cmd")${RESET}"
            return 1
        fi
    done
}

fetch_verified_script() {
    if ! curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 "$1" -o "$2"; then
        printf '%b\n' "${RED}下载失败: $1${RESET}" >&2
        rm -f "$2"
        return 1
    fi
    if [ ! -s "$2" ]; then
        printf '%b\n' "${RED}下载的文件为空，已丢弃: $1${RESET}" >&2
        rm -f "$2"
        return 1
    fi
    if ! bash -n "$2" 2>/dev/null; then
        printf '%b\n' "${RED}下载的脚本未通过语法检查，已丢弃: $1${RESET}" >&2
        rm -f "$2"
        return 1
    fi
    return 0
}

# ── Snell v6 官方版本 ─────────────────────────────────────────────────────────

fetch_snell_release_notes() {
    local notes
    notes=$(curl -sL --max-time 15 "$SNELL_RELEASE_NOTES_URL")
    if [ -z "$notes" ]; then
        notes=$(curl -sL --max-time 15 "$SNELL_RELEASE_NOTES_URL_ZH")
    fi
    echo "$notes"
}

snell_version_sort_key() {
    echo "${1#[vV]}" | awk '{
        ver = $0
        suffix = ""
        if (match(ver, /[a-zA-Z]+[0-9]*$/)) {
            suffix = tolower(substr(ver, RSTART))
            ver = substr(ver, 1, RSTART - 1)
        }
        split(ver, part, ".")
        stage = 3
        seq = 0
        if (suffix != "") {
            stage = (suffix ~ /^rc/) ? 2 : 1
            digits = suffix
            gsub(/[^0-9]/, "", digits)
            if (digits != "") seq = digits + 0
        }
        printf "%03d.%03d.%03d.%d.%04d", part[1], part[2], part[3], stage, seq
    }'
}

get_latest_snell_v6_version() {
    local ver
    ver=$(fetch_snell_release_notes \
        | grep -oE "snell-server-v6\.[0-9]+\.[0-9]+[a-zA-Z0-9]*" \
        | sed 's/^snell-server-v//' \
        | sort -u \
        | while read -r v; do
              echo "$(snell_version_sort_key "$v") ${v}"
          done \
        | sort \
        | tail -n 1 \
        | awk '{print $2}')
    if [ -n "$ver" ]; then
        echo "v${ver}"
    else
        echo "${SNELL_V6_FALLBACK}"
    fi
}

snell_download_url_for() {
    local resolved_version="$1"
    local arch
    arch=$(uname -m)

    case "$arch" in
        "x86_64"|"amd64")  echo "https://dl.nssurge.com/snell/snell-server-${resolved_version}-linux-amd64.zip" ;;
        "i386"|"i686")     echo "https://dl.nssurge.com/snell/snell-server-${resolved_version}-linux-i386.zip" ;;
        "aarch64"|"arm64") echo "https://dl.nssurge.com/snell/snell-server-${resolved_version}-linux-aarch64.zip" ;;
        *)
            printf '%b\n' "${RED}Snell v6 不支持当前架构: ${arch}${RESET}" >&2
            return 1
            ;;
    esac
}

# ── 公网地址 ──────────────────────────────────────────────────────────────────

get_public_ipv4() { curl -s4 --connect-timeout 5 --max-time 10 https://api.ipify.org 2>/dev/null; }

IPV6_ECHO_URLS="https://api6.ipify.org https://ipv6.icanhazip.com https://v6.ident.me"

get_public_ipv6() {
    local addr local_addr u
    # 优先使用本机接口上可入站的全局 IPv6（临时地址放最后），比外网回显更可靠
    if command -v ip >/dev/null 2>&1; then
        local_addr=$(ip -6 addr show scope global 2>/dev/null | awk '
            /inet6 / {
                a=$2; sub(/\/.*/, "", a);
                if (a ~ /^(fe80|fc|fd)/) next;
                if ($0 ~ /temporary/) { if (tmp=="") tmp=a; next }
                print a; found=1; exit
            }
            END { if (!found && tmp!="") print tmp }
        ' | head -n1)
        [ -n "$local_addr" ] && { printf '%s' "$local_addr"; return 0; }
    fi
    # 本机没有全局地址时，再用 IPv6 回显服务兜底
    for u in $IPV6_ECHO_URLS; do
        addr=$(curl -6 -sS --connect-timeout 4 --max-time 8 "$u" 2>/dev/null | tr -d '[:space:]')
        [ -n "$addr" ] && break
    done
    printf '%s' "$addr"
}

get_ip_country() {
    local target="$1"
    local api raw result

    if [ -z "$target" ]; then
        echo "Unknown"
        return 1
    fi

    for api in "https://ipinfo.io/${target}/country" \
               "http://ip-api.com/line/${target}?fields=countryCode" \
               "https://ipwho.is/${target}?fields=country_code" \
               "https://ipapi.co/${target}/country/"; do
        raw=$(curl -s --connect-timeout 5 --max-time 10 "$api" 2>/dev/null)
        result=$(echo "$raw" | tr -d ' \t\r\n')
        case "$result" in
            [A-Za-z][A-Za-z]) ;;
            *) result=$(echo "$raw" | sed -n 's/.*"country_code"[[:space:]]*:[[:space:]]*"\([A-Za-z][A-Za-z]\)".*/\1/p' | head -n 1) ;;
        esac
        case "$result" in
            [A-Za-z][A-Za-z])
                echo "$result" | tr '[:lower:]' '[:upper:]'
                return 0
                ;;
        esac
    done

    echo "Unknown"
    return 1
}

# ── 防火墙（Debian: ufw / iptables / nftables） ──────────────────────────────

_fw_ufw_active() {
    command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qw "active"
}

_fw_protos() {
    case "$1" in
        tcp) echo "tcp" ;;
        udp) echo "udp" ;;
        *) echo "tcp udp" ;;
    esac
}

_fw_iptables_save() {
    mkdir -p /etc/iptables
    iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
    command -v ip6tables-save >/dev/null 2>&1 && ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true
}

_fw_iptables_open() {
    local changed=false t p
    for t in iptables ip6tables; do
        command -v "$t" >/dev/null 2>&1 || continue
        "$t" -L INPUT -n >/dev/null 2>&1 || continue
        for p in $2; do
            if ! "$t" -C INPUT -p "$p" --dport "$1" -j ACCEPT 2>/dev/null; then
                "$t" -I INPUT -p "$p" --dport "$1" -j ACCEPT 2>/dev/null && changed=true
            fi
        done
    done
    if [ "$changed" = true ]; then
        printf '%b\n' "${CYAN}在 iptables 中开放端口 $1${RESET}"
        _fw_iptables_save
    fi
}

_fw_iptables_close() {
    local changed=false t p
    for t in iptables ip6tables; do
        command -v "$t" >/dev/null 2>&1 || continue
        for p in tcp udp; do
            while "$t" -C INPUT -p "$p" --dport "$1" -j ACCEPT 2>/dev/null; do
                "$t" -D INPUT -p "$p" --dport "$1" -j ACCEPT 2>/dev/null || break
                changed=true
            done
        done
    done
    [ "$changed" = true ] && _fw_iptables_save
    return 0
}

save_nftables_rules() {
    command -v nft >/dev/null 2>&1 || return 0
    [ -f /etc/nftables.conf ] || return 0
    nft list ruleset > /etc/nftables.conf 2>/dev/null || true
    systemctl enable nftables >/dev/null 2>&1 || true
    printf '%b\n' "${GREEN}nftables 规则已保存${RESET}"
    return 0
}

_fw_nft_input_chains() {
    nft -a list ruleset 2>/dev/null | awk -v skip_ipt="$1" '
        $1 == "table" { family = $2; table = $3; gsub(/[{}]/, "", table) }
        $1 == "chain" { chain = $2; gsub(/[{}]/, "", chain); in_chain = 1; next }
        in_chain && /type filter/ && /hook input/ {
            if (!(skip_ipt == "1" && (family == "ip" || family == "ip6") && table == "filter")) print family " " table " " chain
        }
        in_chain && /^[[:space:]]*}/ { in_chain = 0 }
    '
}

open_nftables_port() {
    command -v nft >/dev/null 2>&1 || return 0
    local skip=0 chains changed=false protos family table chain p
    command -v iptables >/dev/null 2>&1 && skip=1
    chains=$(_fw_nft_input_chains "$skip")
    [ -n "$chains" ] || return 0
    protos=$(_fw_protos "${2:-both}")
    while read -r family table chain; do
        [ -n "$family" ] || continue
        for p in $protos; do
            if ! nft list chain "$family" "$table" "$chain" 2>/dev/null | grep -q "$p dport $1 .*accept"; then
                nft insert rule "$family" "$table" "$chain" "$p" dport "$1" accept 2>/dev/null && changed=true
            fi
        done
    done <<EOF
$chains
EOF
    if [ "$changed" = true ]; then
        printf '%b\n' "${CYAN}在 nftables 中开放端口 $1${RESET}"
        save_nftables_rules
    fi
}

close_nftables_port() {
    command -v nft >/dev/null 2>&1 || return 0
    local rules family table chain handle
    rules=$(nft -a list ruleset 2>/dev/null | awk -v port="$1" '
        $1 == "table" { family = $2; table = $3; gsub(/[{}]/, "", table) }
        $1 == "chain" { chain = $2; gsub(/[{}]/, "", chain) }
        ($0 ~ "(tcp|udp) dport " port " .*accept") && /# handle/ { print family " " table " " chain " " $NF }
    ')
    [ -n "$rules" ] || return 0
    while read -r family table chain handle; do
        [ -n "$handle" ] || continue
        nft delete rule "$family" "$table" "$chain" handle "$handle" 2>/dev/null || true
    done <<EOF
$rules
EOF
    save_nftables_rules
}

open_port() {
    local protos p
    protos=$(_fw_protos "${2:-both}")
    if command -v ufw >/dev/null 2>&1; then
        printf '%b\n' "${CYAN}在 UFW 中开放端口 $1${RESET}"
        for p in $protos; do
            ufw allow "$1/${p}" >/dev/null 2>&1 || true
        done
        _fw_ufw_active && return 0
    fi
    _fw_iptables_open "$1" "$protos"
    open_nftables_port "$1" "${2:-both}"
    return 0
}

close_port() {
    local p
    if command -v ufw >/dev/null 2>&1; then
        ufw delete allow "$1/tcp" >/dev/null 2>&1 || true
        ufw delete allow "$1/udp" >/dev/null 2>&1 || true
        ufw delete allow "$1" >/dev/null 2>&1 || true
    fi
    _fw_iptables_close "$1"
    close_nftables_port "$1"
    return 0
}

is_port_in_use() {
    if command -v ss >/dev/null 2>&1; then
        ss -H -ltn "( sport = :$1 )" 2>/dev/null | grep -q . && return 0
        ss -H -lun "( sport = :$1 )" 2>/dev/null | grep -q . && return 0
        return 1
    fi
    if command -v lsof >/dev/null 2>&1; then
        lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1 && return 0
        lsof -nP -iUDP:"$1" >/dev/null 2>&1
        return
    fi
    return 1
}

show_port_occupier() {
    if command -v ss >/dev/null 2>&1; then
        ss -ltnp "( sport = :$1 )" 2>/dev/null | sed 's/^/  /'
        ss -lunp "( sport = :$1 )" 2>/dev/null | sed 's/^/  /'
        return
    fi
    if command -v lsof >/dev/null 2>&1; then
        lsof -nP -iTCP:"$1" -sTCP:LISTEN 2>/dev/null | sed 's/^/  /'
        lsof -nP -iUDP:"$1" 2>/dev/null | sed 's/^/  /'
    fi
}

port_listens_ipv4() { ss -4 -H -ltn "( sport = :$1 )" 2>/dev/null | grep -q .; }
port_listens_ipv6() { ss -6 -H -ltn "( sport = :$1 )" 2>/dev/null | grep -q .; }

# 检查服务是否真的在期望的地址族上监听，避免导出连不上的 IPv6 节点
report_listen_status() {
    local conf="$1" port
    port=$(conf_port "$conf")
    [ -n "$port" ] || return 0
    command -v ss >/dev/null 2>&1 || return 0
    if ! port_listens_ipv4 "$port" && ! port_listens_ipv6 "$port"; then
        echo -e "${YELLOW}警告：端口 ${port} 当前没有任何监听，服务可能未正常启动。${RESET}"
        return 0
    fi
    if conf_ipv6 "$conf" && ! port_listens_ipv6 "$port"; then
        echo -e "${YELLOW}警告：配置要求监听 IPv6，但端口 ${port} 未发现 IPv6 监听。${RESET}"
        echo -e "${YELLOW}  排查：ss -6 -ltnp | grep ${port} ；journalctl -u snell -n 30 --no-pager${RESET}"
        echo -e "${YELLOW}  另外请确认云厂商安全组已单独放行 IPv6。${RESET}"
    fi
}

# ── 二进制安装 ────────────────────────────────────────────────────────────────

probe_snell_binary_version() {
    local binary="$1"
    [ -x "$binary" ] || return 1
    "$binary" --v 2>&1 | grep -qi 'v6'
}

install_snell_binary() {
    local force="${1:-false}" resolved url tmp_dir

    if [ -x "$SNELL_BINARY" ] && [ "$force" != "true" ]; then
        return 0
    fi

    resolved=$(get_latest_snell_v6_version)
    url=$(snell_download_url_for "$resolved") || return 1

    echo -e "${CYAN}正在下载 Snell v6 (${resolved})...${RESET}" >&2
    echo -e "${YELLOW}${url}${RESET}" >&2

    ensure_cmds curl unzip >&2 || return 1

    tmp_dir=$(mktemp -d) || return 1
    if ! curl -fL --retry 3 --connect-timeout 10 --max-time 120 -o "${tmp_dir}/snell-server.zip" "$url"; then
        echo -e "${RED}下载 Snell v6 失败: ${url}${RESET}" >&2
        rm -rf "$tmp_dir"
        return 1
    fi
    if ! unzip -t -q "${tmp_dir}/snell-server.zip" >/dev/null 2>&1; then
        echo -e "${RED}下载的压缩包已损坏，已丢弃${RESET}" >&2
        rm -rf "$tmp_dir"
        return 1
    fi
    if ! unzip -o -q "${tmp_dir}/snell-server.zip" -d "$tmp_dir"; then
        echo -e "${RED}解压 Snell v6 失败${RESET}" >&2
        rm -rf "$tmp_dir"
        return 1
    fi
    if [ ! -f "${tmp_dir}/snell-server" ]; then
        echo -e "${RED}压缩包中未找到 snell-server 可执行文件${RESET}" >&2
        rm -rf "$tmp_dir"
        return 1
    fi
    if ! install -m 755 "${tmp_dir}/snell-server" "$SNELL_BINARY"; then
        echo -e "${RED}写入 ${SNELL_BINARY} 失败${RESET}" >&2
        rm -rf "$tmp_dir"
        return 1
    fi
    rm -rf "$tmp_dir"

    if ! probe_snell_binary_version "$SNELL_BINARY"; then
        echo -e "${YELLOW}警告：${SNELL_BINARY} 自报版本不是 v6${RESET}" >&2
    fi
    echo -e "${GREEN}✓ Snell v6 (${resolved}) 已就位${RESET}" >&2
    return 0
}

# ── 配置读取与写入 ────────────────────────────────────────────────────────────

conf_value() {
    grep -E "^[[:space:]]*$2[[:space:]]*=" "$1" 2>/dev/null | head -n 1 \
        | sed -e 's/^[^=]*=[[:space:]]*//' -e 's/[[:space:]]*$//'
}

conf_port() {
    conf_value "$1" listen | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p'
}

conf_set() {
    local tmp rc
    tmp=$(mktemp) || return 1
    awk -v k="$2" -v v="$3" '
        BEGIN { done = 0 }
        $0 ~ "^[[:space:]]*" k "[[:space:]]*=" && !done { print k " = " v; done = 1; next }
        { print }
        END { if (!done) print k " = " v }
    ' "$1" > "$tmp" && cat "$tmp" > "$1"
    rc=$?
    rm -f "$tmp"
    return $rc
}

get_snell_port() {
    [ -f "$SNELL_CONF_FILE" ] && conf_port "$SNELL_CONF_FILE"
}

get_conf_mode() {
    local mode
    mode=$(conf_value "$1" mode)
    [ -z "$mode" ] && mode="default"
    echo "$mode"
}

conf_ipv6() {
    grep -Eq '^[[:space:]]*listen[[:space:]]*=.*(\[::\]|::0)' "$1" 2>/dev/null
}

build_listen() {
    local port="$1"
    if [ "$IPV6_ENABLE" = "true" ]; then
        echo "0.0.0.0:${port},[::]:${port}"
    else
        echo "0.0.0.0:${port}"
    fi
}

listen_replace_port() {
    printf '%s\n' "$1" | awk -v o="$2" -v n="$3" 'BEGIN { FS = OFS = "," }
        { for (i = 1; i <= NF; i++) sub(":" o "[[:space:]]*$", ":" n, $i); print }'
}

normalize_v6_conf() {
    local conf="$1"
    [ -f "$conf" ] || return 0
    grep -Eq '^[[:space:]]*mode[[:space:]]*=' "$conf" || echo "mode = default" >> "$conf"
    if ! grep -Eq '^[[:space:]]*dns-ip-preference[[:space:]]*=' "$conf"; then
        if conf_ipv6 "$conf"; then
            echo "dns-ip-preference = default" >> "$conf"
        else
            echo "dns-ip-preference = ipv4-only" >> "$conf"
        fi
    fi
}

write_snell_conf() {
    local conf_file="$1" listen="$2" psk="$3" dns="$4" mode="$5" pref="$6"
    [ -z "$mode" ] && mode="default"
    [ -z "$pref" ] && pref="default"
    {
        echo "[snell-server]"
        echo "listen = ${listen}"
        echo "psk = ${psk}"
        echo "mode = ${mode}"
        echo "dns-ip-preference = ${pref}"
        echo "dns = ${dns}"
    } > "$conf_file"
    chmod 600 "$conf_file" 2>/dev/null || true
    if getent passwd "${SNELL_SERVICE_USER}" >/dev/null 2>&1; then
        chown "${SNELL_SERVICE_USER}:${SNELL_SERVICE_GROUP}" "$conf_file" 2>/dev/null || true
    fi
}

gen_psk() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -base64 32 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 24
    else
        tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24
    fi
}

check_psk_for_v6() {
    local psk="$1" len
    if [[ "$psk" == *\"* || "$psk" == *\\* ]]; then
        echo -e "${RED}PSK 不能包含双引号或反斜杠（会导致客户端配置导出失败）${RESET}"
        return 1
    fi
    len=$(printf '%s' "$psk" | LC_ALL=C wc -c | tr -d ' ')
    if [ "$len" -ge "$SNELL_V6_PSK_MIN" ] && [ "$len" -le "$SNELL_V6_PSK_MAX" ]; then
        return 0
    fi
    echo -e "${RED}PSK 长度为 ${len} 字节，Snell v6 要求 ${SNELL_V6_PSK_MIN} 到 ${SNELL_V6_PSK_MAX} 字节${RESET}"
    return 1
}

# ── v6 参数选择 ───────────────────────────────────────────────────────────────

select_snell_v6_mode() {
    local current="$1"
    local default_choice="1"
    local mode_choice raw_confirm
    case "$current" in
        unshaped)   default_choice="2" ;;
        unsafe-raw) default_choice="3" ;;
    esac

    echo -e "\n${CYAN}=== Snell v6 加密模式 (mode) ===${RESET}"
    echo -e "${YELLOW}客户端必须配置与服务端完全相同的 mode，不一致将无法连接${RESET}\n"
    echo -e "${GREEN}1.${RESET} default     流量混淆 + AES 加密（推荐）"
    echo -e "${GREEN}2.${RESET} unshaped    关闭混淆，仅 AES 加密"
    echo -e "${GREEN}3.${RESET} unsafe-raw  明文转发，不加密不混淆\n"

    while true; do
        read -rp "请选择加密模式 [1-3]（回车使用 ${default_choice}）: " mode_choice || return 1
        [ -z "$mode_choice" ] && mode_choice="$default_choice"
        case "$mode_choice" in
            1) SNELL_MODE="default";    break ;;
            2) SNELL_MODE="unshaped";   break ;;
            3)
                SNELL_MODE="unsafe-raw"
                echo -e "${RED}警告：unsafe-raw 为明文传输，请确认该链路完全可信！${RESET}"
                read -rp "确认使用 unsafe-raw? [y/N]: " raw_confirm || return 1
                case "$raw_confirm" in
                    [yY]|[yY][eE][sS]) break ;;
                    *) echo -e "${CYAN}已取消，请重新选择${RESET}" ;;
                esac
                ;;
            *) echo -e "${RED}请输入正确的选项 [1-3]${RESET}" ;;
        esac
    done
    echo -e "${GREEN}已选择 mode = ${SNELL_MODE}${RESET}"
}

select_snell_v6_dns_preference() {
    local current="$1"
    local default_choice="1"
    local dns_pref_choice

    if [ -z "$current" ]; then
        [ "$IPV6_ENABLE" = "false" ] && default_choice="4"
    else
        case "$current" in
            default)     default_choice="1" ;;
            prefer-ipv4) default_choice="2" ;;
            prefer-ipv6) default_choice="3" ;;
            ipv4-only)   default_choice="4" ;;
            ipv6-only)   default_choice="5" ;;
        esac
    fi

    echo -e "\n${CYAN}=== Snell v6 DNS 解析偏好 (dns-ip-preference) ===${RESET}"
    echo -e "${GREEN}1.${RESET} default       跟随系统默认解析行为"
    echo -e "${GREEN}2.${RESET} prefer-ipv4   优先 IPv4，失败再试 IPv6"
    echo -e "${GREEN}3.${RESET} prefer-ipv6   优先 IPv6，失败再试 IPv4"
    echo -e "${GREEN}4.${RESET} ipv4-only     只使用 IPv4 解析结果"
    echo -e "${GREEN}5.${RESET} ipv6-only     只使用 IPv6 解析结果\n"

    while true; do
        read -rp "请选择 DNS 解析偏好 [1-5]（回车使用 ${default_choice}）: " dns_pref_choice || return 1
        [ -z "$dns_pref_choice" ] && dns_pref_choice="$default_choice"
        case "$dns_pref_choice" in
            1) SNELL_DNS_IP_PREFERENCE="default";     break ;;
            2) SNELL_DNS_IP_PREFERENCE="prefer-ipv4"; break ;;
            3) SNELL_DNS_IP_PREFERENCE="prefer-ipv6"; break ;;
            4) SNELL_DNS_IP_PREFERENCE="ipv4-only";   break ;;
            5) SNELL_DNS_IP_PREFERENCE="ipv6-only";   break ;;
            *) echo -e "${RED}请输入正确的选项 [1-5]${RESET}" ;;
        esac
    done
    echo -e "${GREEN}已选择 dns-ip-preference = ${SNELL_DNS_IP_PREFERENCE}${RESET}"
}

# ── 用户输入 ──────────────────────────────────────────────────────────────────

get_user_port() {
    local confirm
    while true; do
        read -rp "请输入要使用的端口号 (1-65535): " PORT || return 1
        if [[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ]; then
            if is_port_in_use "$PORT"; then
                echo -e "${YELLOW}警告：端口 ${PORT} 当前已被占用${RESET}"
                show_port_occupier "$PORT"
                read -rp "仍要使用该端口吗? [y/N]: " confirm || return 1
                case "$confirm" in
                    [yY]|[yY][eE][sS]) ;;
                    *) echo -e "${CYAN}请重新选择端口${RESET}"; continue ;;
                esac
            fi
            echo -e "${GREEN}已选择端口: $PORT${RESET}"
            return 0
        fi
        echo -e "${RED}无效端口号，请输入 1 到 65535 之间的数字。${RESET}"
    done
}

get_system_dns() {
    local system_dns
    if [ -f /etc/resolv.conf ]; then
        system_dns=$(grep -E '^nameserver' /etc/resolv.conf | awk '{print $2}' | tr '\n' ',' | sed 's/,$//')
        if [ -n "$system_dns" ]; then
            echo "$system_dns"
            return 0
        fi
    fi
    echo "1.1.1.1,8.8.8.8"
}

validate_dns_host() {
    local host="$1"
    if [[ "$host" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local seg old_ifs="$IFS"
        IFS='.'
        for seg in $host; do
            if [ "$seg" -gt 255 ] 2>/dev/null; then
                IFS="$old_ifs"
                return 1
            fi
        done
        IFS="$old_ifs"
        return 0
    fi
    if [[ "$host" == *:* ]] && [[ "$host" =~ ^[0-9A-Fa-f:.]+$ ]]; then
        return 0
    fi
    if [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]; then
        return 0
    fi
    return 1
}

validate_dns_input() {
    local dns_input="$1" item old_ifs
    dns_input="${dns_input//[[:space:]]/}"
    [ -n "$dns_input" ] || return 1
    old_ifs="$IFS"
    IFS=','
    for item in $dns_input; do
        if ! validate_dns_host "$item"; then
            IFS="$old_ifs"
            return 1
        fi
    done
    IFS="$old_ifs"
    return 0
}

get_dns() {
    local custom_dns
    while true; do
        read -rp "请输入 DNS 服务器地址 (直接回车使用系统DNS): " custom_dns || return 1
        if [ -z "$custom_dns" ]; then
            DNS=$(get_system_dns)
            echo -e "${GREEN}使用系统 DNS 服务器: $DNS${RESET}"
            return 0
        fi
        if validate_dns_input "$custom_dns"; then
            DNS="${custom_dns//[[:space:]]/}"
            echo -e "${GREEN}使用自定义 DNS 服务器: $DNS${RESET}"
            return 0
        fi
        echo -e "${RED}DNS 地址格式无效，请输入 IPv4/IPv6 地址或域名（多个请用英文逗号分隔）${RESET}"
    done
}

ipv6_stack_ok() {
    # 以 ip -6 addr 为准；某些环境 /proc/net/if_inet6 为空但 IPv6 实际可用
    if command -v ip >/dev/null 2>&1 && ip -6 addr show 2>/dev/null | grep -q 'inet6 '; then
        return 0
    fi
    [ -s /proc/net/if_inet6 ]
}

get_ipv6_choice() {
    local ipv6_choice
    IPV6_ENABLE="true"
    if ! ipv6_stack_ok; then
        IPV6_ENABLE="false"
        echo -e "${YELLOW}未检测到 IPv6 地址（ip -6 addr 无 inet6 记录），将仅监听 IPv4${RESET}"
        return 0
    fi
    echo -e "${GREEN}检测到 IPv6 地址，将同时监听 IPv4 和 IPv6${RESET}"
    read -rp "是否启用 IPv6 监听? [Y/n]: " ipv6_choice || return 1
    case "$ipv6_choice" in
        [nN]|[nN][oO])
            IPV6_ENABLE="false"
            echo -e "${GREEN}已关闭 IPv6，仅监听 IPv4${RESET}"
            ;;
        *)
            IPV6_ENABLE="true"
            echo -e "${GREEN}已启用 IPv6（同时监听 IPv4）${RESET}"
            ;;
    esac
}

# ── systemd 服务 ──────────────────────────────────────────────────────────────

ensure_snell_service_user() {
    if ! getent group "${SNELL_SERVICE_GROUP}" >/dev/null 2>&1; then
        groupadd --system "${SNELL_SERVICE_GROUP}" 2>/dev/null || true
    fi
    if ! getent passwd "${SNELL_SERVICE_USER}" >/dev/null 2>&1; then
        useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin --gid "${SNELL_SERVICE_GROUP}" "${SNELL_SERVICE_USER}" 2>/dev/null || \
        useradd -r -M -s /usr/sbin/nologin -g "${SNELL_SERVICE_GROUP}" "${SNELL_SERVICE_USER}" 2>/dev/null || true
    fi
}

ensure_snell_config_dir() {
    ensure_snell_service_user
    mkdir -p "${USERS_DIR}" "${CLIENTS_EXPORT_DIR}"
    if getent group "${SNELL_SERVICE_GROUP}" >/dev/null 2>&1 && getent passwd "${SNELL_SERVICE_USER}" >/dev/null 2>&1; then
        chown -R "${SNELL_SERVICE_USER}:${SNELL_SERVICE_GROUP}" "${SNELL_CONF_DIR}" 2>/dev/null || true
    fi
    chmod 755 "${SNELL_CONF_DIR}" "${USERS_DIR}" "${CLIENTS_EXPORT_DIR}" 2>/dev/null || true
    find "${USERS_DIR}" -maxdepth 1 -name "*.conf" -exec chmod 600 {} + 2>/dev/null || true
}

write_main_systemd_service() {
    ensure_snell_config_dir
    cat > "${SYSTEMD_SERVICE_FILE}" << EOF
[Unit]
Description=Snell Proxy Service (v6)
After=network.target

[Service]
Type=simple
User=${SNELL_SERVICE_USER}
Group=${SNELL_SERVICE_GROUP}
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
ProtectKernelModules=yes
ReadOnlyPaths=${SNELL_CONF_DIR}
LimitNOFILE=32768
ExecStart=${SNELL_BINARY} -c ${SNELL_CONF_FILE}
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
Restart=on-failure
RestartSec=2s
StandardOutput=journal
StandardError=journal
SyslogIdentifier=snell-server

[Install]
WantedBy=multi-user.target
EOF
}

write_user_service_unit() {
    local port="$1" user_conf="$2"
    cat > "${SYSTEMD_DIR}/snell-${port}.service" << EOF
[Unit]
Description=Snell Proxy Service (Port ${port}, v6)
After=network.target

[Service]
Type=simple
User=${SNELL_SERVICE_USER}
Group=${SNELL_SERVICE_GROUP}
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
ProtectKernelModules=yes
ReadOnlyPaths=${SNELL_CONF_DIR}
LimitNOFILE=32768
ExecStart=${SNELL_BINARY} -c ${user_conf}
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
Restart=on-failure
RestartSec=2s
StandardOutput=journal
StandardError=journal
SyslogIdentifier=snell-server-${port}

[Install]
WantedBy=multi-user.target
EOF
}

restart_and_verify_service() {
    local service="$1" waited=0
    if ! systemctl restart "$service" 2>/dev/null; then
        echo -e "${RED}systemctl restart ${service} 返回失败${RESET}"
        journalctl -u "$service" -n 30 --no-pager 2>/dev/null | sed 's/^/   /'
        return 1
    fi
    while [ "$waited" -lt 10 ]; do
        if systemctl is-active --quiet "$service"; then
            return 0
        fi
        sleep 1
        waited=$((waited + 1))
    done
    echo -e "${RED}${service} 在 ${waited} 秒内未进入 active 状态${RESET}"
    journalctl -u "$service" -n 30 --no-pager 2>/dev/null | sed 's/^/   /'
    return 1
}

# ── 客户端配置导出 ────────────────────────────────────────────────────────────

generate_surge_config() {
    local ip_addr="$1" port="$2" psk="$3" country="$4" mode="$5"
    local server_host="$ip_addr"
    [[ "$ip_addr" == *:* ]] && server_host="[${ip_addr}]"
    echo -e "${GREEN}${country} = snell, ${server_host}, ${port}, psk = ${psk}, version = 6, mode = ${mode}, reuse = true, tfo = true${RESET}"
}

urlencode() {
    local s="$1" i c out=""
    local LC_ALL=C
    for (( i=0; i<${#s}; i++ )); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) out+="$c" ;;
            *) printf -v hex '%%%02X' "'$c"; out+="$hex" ;;
        esac
    done
    printf '%s' "$out"
}

build_throne_link() {
    local ip_addr="$1" port="$2" psk="$3" mode="$4" label="$5"
    local host_part="$ip_addr"
    [[ "$ip_addr" == *:* ]] && host_part="[${ip_addr}]"
    local query="version=6"
    [ -n "$mode" ] && query="${query}&mode=$(urlencode "$mode")"
    printf 'snell://%s@%s:%s?%s#%s\n' "$(urlencode "$psk")" "$host_part" "$port" "$query" "$(urlencode "$label")"
}

export_and_display_all_client_configs() {
    local ipv4_addr="$1" ipv4_country="$2" ipv6_addr="$3" ipv6_country="$4"

    mkdir -p "$CLIENTS_EXPORT_DIR" 2>/dev/null || true

    local conf_files=() uf
    [ -f "$SNELL_CONF_FILE" ] && conf_files+=("$SNELL_CONF_FILE")
    if [ -d "$USERS_DIR" ]; then
        for uf in "$USERS_DIR"/snell-*.conf; do
            [ -f "$uf" ] || continue
            [ "$uf" = "$SNELL_CONF_FILE" ] && continue
            conf_files+=("$uf")
        done
    fi

    if [ ${#conf_files[@]} -eq 0 ]; then
        echo -e "${YELLOW}未找到可用配置，跳过客户端导出。${RESET}"
        return 1
    fi

    local nodes=() cf port psk mode tag
    for cf in "${conf_files[@]}"; do
        port=$(conf_port "$cf")
        psk=$(conf_value "$cf" psk)
        mode=$(get_conf_mode "$cf")
        { [ -n "$port" ] && [ -n "$psk" ]; } || continue
        if [ -n "$ipv4_addr" ]; then
            tag="${ipv4_country:-IPv4}-IPv4-v6-${port}"
            nodes+=("${tag}|${ipv4_addr}|${port}|${psk}|${mode}")
        fi
        if [ -n "$ipv6_addr" ]; then
            tag="${ipv6_country:-IPv6}-IPv6-v6-${port}"
            nodes+=("${tag}|${ipv6_addr}|${port}|${psk}|${mode}")
        fi
    done

    if [ ${#nodes[@]} -eq 0 ]; then
        echo -e "${YELLOW}未获取到有效公网 IP，跳过客户端导出。${RESET}"
        return 1
    fi

    local outbounds_json="" selector_tags_json="" item n_tag n_srv n_port n_psk n_mode
    for item in "${nodes[@]}"; do
        IFS='|' read -r n_tag n_srv n_port n_psk n_mode <<< "$item"
        outbounds_json="${outbounds_json}
    {
      \"type\": \"snell\",
      \"tag\": \"${n_tag}\",
      \"server\": \"${n_srv}\",
      \"server_port\": ${n_port},
      \"psk\": \"${n_psk}\",
      \"version\": 6,
      \"mode\": \"${n_mode}\"
    },"
        selector_tags_json="${selector_tags_json}
        \"${n_tag}\","
    done

    local first_tag
    first_tag=$(printf '%s' "${nodes[0]}" | cut -d'|' -f1)

    cat > "$THRONE_JSON_FILE" << EOF
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "tag": "remote-dns",
        "address": "https://1.1.1.1/dns-query",
        "detour": "proxy"
      },
      {
        "tag": "local-dns",
        "address": "223.5.5.5",
        "detour": "direct"
      }
    ],
    "final": "remote-dns"
  },
  "inbounds": [
    {
      "type": "mixed",
      "tag": "mixed-in",
      "listen": "127.0.0.1",
      "listen_port": 2080,
      "sniff": true,
      "sniff_override_destination": true
    }
  ],
  "outbounds": [
    {
      "type": "selector",
      "tag": "proxy",
      "outbounds": [${selector_tags_json}
        "direct"
      ],
      "default": "${first_tag}"
    },${outbounds_json}
    {
      "type": "direct",
      "tag": "direct"
    },
    {
      "type": "block",
      "tag": "block"
    }
  ],
  "route": {
    "final": "proxy",
    "rules": [
      {
        "ip_is_private": true,
        "outbound": "direct"
      }
    ]
  }
}
EOF
    chmod 600 "$THRONE_JSON_FILE" 2>/dev/null || true

    {
        cat << 'EOF'
port: 7890
socks-port: 7891
allow-lan: false
mode: rule
log-level: info
ipv6: true
external-controller: 127.0.0.1:9090

dns:
  enable: true
  enhanced-mode: fake-ip
  nameserver:
    - https://1.1.1.1/dns-query
    - https://8.8.8.8/dns-query
  fallback:
    - tls://1.0.0.1:853

proxies:
EOF
        for item in "${nodes[@]}"; do
            IFS='|' read -r n_tag n_srv n_port n_psk n_mode <<< "$item"
            cat << EOF
  - name: "${n_tag}"
    type: snell
    server: "${n_srv}"
    port: ${n_port}
    psk: "${n_psk}"
    version: 6
    mode: ${n_mode}
    udp: true
EOF
        done

        cat << 'EOF'

proxy-groups:
  - name: "节点选择"
    type: select
    proxies:
EOF
        for item in "${nodes[@]}"; do
            IFS='|' read -r n_tag _ <<< "$item"
            echo "      - \"${n_tag}\""
        done
        cat << 'EOF'
      - DIRECT

rules:
  - GEOIP,LAN,DIRECT
  - GEOIP,CN,DIRECT
  - MATCH,节点选择
EOF
    } > "$CLASH_YAML_FILE"
    chmod 600 "$CLASH_YAML_FILE" 2>/dev/null || true

    echo -e "\n${CYAN}=============== Throne 链接（snell://） ===============${RESET}"
    local link
    for item in "${nodes[@]}"; do
        IFS='|' read -r n_tag n_srv n_port n_psk n_mode <<< "$item"
        link=$(build_throne_link "$n_srv" "$n_port" "$n_psk" "$n_mode" "$n_tag")
        echo -e "\n${GREEN}[${n_tag}]${RESET}"
        echo -e "${YELLOW}Throne 链接：${RESET}${link}"
    done

    echo -e "\n${CYAN}=============== 客户端完整配置文件保存位置 ===============${RESET}"
    echo -e "${GREEN}Throne (sing-box) 完整 JSON 文件：${RESET}${THRONE_JSON_FILE}"
    echo -e "${GREEN}Clash  (Mihomo)   完整 YAML 文件：${RESET}${CLASH_YAML_FILE}"
    echo -e "${CYAN}==========================================================${RESET}"
}

# ── 管理命令 ──────────────────────────────────────────────────────────────────

write_management_script() {
    mkdir -p /usr/local/bin
    cat > "${MY_SNELL_CMD_PATH}" << EOFSCRIPT
#!/bin/bash

RED='\\033[0;31m'
GREEN='\\033[0;32m'
YELLOW='\\033[0;33m'
CYAN='\\033[0;36m'
RESET='\\033[0m'

if [ "\$(id -u)" != "0" ]; then
    echo -e "\${RED}请以 root 权限运行此脚本\${RESET}"
    exit 1
fi

echo -e "\${CYAN}正在获取最新版本的 my-snell.sh 管理脚本...\${RESET}"
TMP_SCRIPT=\$(mktemp "\${TMPDIR:-/tmp}/my-snell.XXXXXX")
if [ -z "\$TMP_SCRIPT" ]; then
    echo -e "\${RED}无法创建临时文件\${RESET}"
    exit 1
fi
cleanup() { rm -f "\$TMP_SCRIPT"; }
trap cleanup EXIT INT TERM

if curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 "${SNELL_MANAGER_SCRIPT_URL}" -o "\$TMP_SCRIPT" \\
    && [ -s "\$TMP_SCRIPT" ] && bash -n "\$TMP_SCRIPT" 2>/dev/null; then
    bash "\$TMP_SCRIPT"
else
    echo -e "\${RED}下载或校验 my-snell.sh 失败，请检查网络连接。\${RESET}"
    exit 1
fi
EOFSCRIPT
    chmod +x "${MY_SNELL_CMD_PATH}"
    rm -f /usr/local/bin/snell /usr/local/bin/snell-debian
}

# ── 安装 / 卸载 ───────────────────────────────────────────────────────────────

install_snell() {
    check_root
    check_debian

    local keep_existing="false"
    if [ -f "$SNELL_CONF_FILE" ]; then
        echo -e "${YELLOW}检测到已存在主用户配置：${SNELL_CONF_FILE}${RESET}"
        echo -e "${YELLOW}  当前端口: $(get_snell_port)${RESET}"
        echo -e "${GREEN}1.${RESET} 保留现有端口和 PSK（仅重装二进制/修复服务）"
        echo -e "${GREEN}2.${RESET} 全新安装（重新生成端口和 PSK）"
        echo -e "${GREEN}0.${RESET} 取消"
        read -rp "请输入选项 [0-2]: " reinstall_choice || return 0
        case "$reinstall_choice" in
            1) keep_existing="true" ;;
            2) keep_existing="false" ;;
            *) echo -e "${YELLOW}已取消安装。${RESET}"; return 0 ;;
        esac
    fi

    ensure_cmds curl unzip ss || return 1

    if ! install_snell_binary "true"; then
        echo -e "${RED}安装 Snell v6 失败。${RESET}"
        return 1
    fi

    ensure_snell_config_dir

    if [ "$keep_existing" = "true" ]; then
        PORT=$(get_snell_port)
        [ -z "$PORT" ] && get_user_port
        PSK=$(conf_value "$SNELL_CONF_FILE" psk)
        [ -z "$PSK" ] && PSK=$(gen_psk)
        if ! check_psk_for_v6 "$PSK"; then
            echo -e "${YELLOW}现有 PSK 不满足 v6 要求，已重新生成${RESET}"
            PSK=$(gen_psk)
        fi
        DNS=$(conf_value "$SNELL_CONF_FILE" dns)
        [ -z "$DNS" ] && DNS=$(get_system_dns)
        if conf_ipv6 "$SNELL_CONF_FILE"; then
            IPV6_ENABLE="true"
        elif ipv6_stack_ok; then
            IPV6_ENABLE="true"
            echo -e "${YELLOW}检测到 IPv6 地址，已自动启用 IPv6 监听${RESET}"
        else
            IPV6_ENABLE="false"
        fi
        normalize_v6_conf "$SNELL_CONF_FILE"
        SNELL_MODE=$(get_conf_mode "$SNELL_CONF_FILE")
        SNELL_DNS_IP_PREFERENCE=$(conf_value "$SNELL_CONF_FILE" dns-ip-preference)
        [ -z "$SNELL_DNS_IP_PREFERENCE" ] && SNELL_DNS_IP_PREFERENCE="default"
        # 重写为纯 v6 配置，清掉旧配置可能残留的无关字段
        write_snell_conf "$SNELL_CONF_FILE" "$(build_listen "$PORT")" "$PSK" "$DNS" "$SNELL_MODE" "$SNELL_DNS_IP_PREFERENCE"
    else
        get_user_port || return 1
        get_dns || return 1
        get_ipv6_choice || return 1
        select_snell_v6_mode "" || return 1
        select_snell_v6_dns_preference "" || return 1
        PSK=$(gen_psk)
        write_snell_conf "$SNELL_CONF_FILE" "$(build_listen "$PORT")" "$PSK" "$DNS" "$SNELL_MODE" "$SNELL_DNS_IP_PREFERENCE"
    fi

    write_main_systemd_service
    systemctl daemon-reload || { echo -e "${RED}systemctl daemon-reload 失败${RESET}"; return 1; }
    systemctl enable snell >/dev/null 2>&1
    if ! restart_and_verify_service snell; then
        echo -e "${RED}Snell 服务启动失败${RESET}"
        return 1
    fi
    open_port "$PORT"
    report_listen_status "$SNELL_CONF_FILE"

    echo -e "\n${GREEN}安装完成！以下是您的配置信息：${RESET}"
    echo -e "${CYAN}--------------------------------${RESET}"
    echo -e "${YELLOW}监听端口: ${PORT}${RESET}"
    echo -e "${YELLOW}PSK 密钥: ${PSK}${RESET}"
    echo -e "${YELLOW}加密模式: ${SNELL_MODE}${RESET}"
    echo -e "${YELLOW}DNS 偏好: ${SNELL_DNS_IP_PREFERENCE}${RESET}"
    echo -e "${YELLOW}DNS 服务器: ${DNS}${RESET}"
    echo -e "${CYAN}--------------------------------${RESET}"

    IPV4_ADDR=$(get_public_ipv4)
    IP_COUNTRY_IPV4=""
    if [ -n "$IPV4_ADDR" ]; then
        IP_COUNTRY_IPV4=$(get_ip_country "${IPV4_ADDR}")
        echo -e "${GREEN}IPv4 地址: ${RESET}${IPV4_ADDR} ${GREEN}所在国家: ${RESET}${IP_COUNTRY_IPV4}"
    fi

    IPV6_ADDR=$(get_public_ipv6)
    IP_COUNTRY_IPV6=""
    if [ -n "$IPV6_ADDR" ]; then
        IP_COUNTRY_IPV6=$(get_ip_country "${IPV6_ADDR}")
        echo -e "${GREEN}IPv6 地址: ${RESET}${IPV6_ADDR} ${GREEN}所在国家: ${RESET}${IP_COUNTRY_IPV6}"
    fi

    echo -e "\n${GREEN}Surge 配置格式：${RESET}"
    [ -n "$IPV4_ADDR" ] && generate_surge_config "$IPV4_ADDR" "$PORT" "$PSK" "$IP_COUNTRY_IPV4" "$SNELL_MODE"
    [ -n "$IPV6_ADDR" ] && generate_surge_config "$IPV6_ADDR" "$PORT" "$PSK" "$IP_COUNTRY_IPV6" "$SNELL_MODE"

    export_and_display_all_client_configs "$IPV4_ADDR" "$IP_COUNTRY_IPV4" "$IPV6_ADDR" "$IP_COUNTRY_IPV6"

    echo -e "\n${CYAN}正在安装 my-snell 管理命令...${RESET}"
    if write_management_script; then
        echo -e "${GREEN}管理命令安装成功！${RESET}"
        echo -e "${YELLOW}您可以在终端输入 'my-snell' 进入管理菜单。${RESET}"
    else
        echo -e "${RED}创建 my-snell 管理命令失败。${RESET}"
    fi
}

purge_script_and_temp_files() {
    local p d self_abs
    self_abs=$(readlink -f "$SELF_SCRIPT_PATH" 2>/dev/null || echo "$SELF_SCRIPT_PATH")
    for p in \
        "$SELF_SCRIPT_PATH" \
        "$self_abs" \
        "$PWD/my-snell.sh" \
        "$HOME/my-snell.sh" \
        /root/my-snell.sh \
        /tmp/my-snell.sh \
        /usr/local/bin/my-snell.sh \
        "$MY_SNELL_CMD_PATH" \
        /usr/local/bin/my-snell \
        /usr/local/bin/snell \
        /usr/local/bin/snell-debian \
        /usr/local/bin/snell.sh; do
        [ -n "$p" ] || continue
        case "$p" in
            /bin/bash|/usr/bin/bash|/bin/sh|/usr/bin/sh|/dev/*|/proc/*) continue ;;
        esac
        rm -f "${p}.backup" "${p}.new" 2>/dev/null || true
        if [ -f "$p" ] || [ -L "$p" ]; then
            rm -f "$p" 2>/dev/null || true
        fi
    done

    # 新版管理命令固定使用 /tmp/my-snell.XXXXXX 作为临时脚本名
    for p in "${TMPDIR:-/tmp}"/my-snell.*; do
        [ -f "$p" ] && rm -f "$p" 2>/dev/null || true
    done
    # 旧版管理命令使用随机 tmp.XXXXXXXXXX，仅删除包含本脚本标记的文件
    for p in "${TMPDIR:-/tmp}"/tmp.??????????; do
        [ -f "$p" ] || continue
        if head -n 60 "$p" 2>/dev/null | grep -q 'MY_SNELL_CMD_PATH="/usr/local/bin/my-snell"'; then
            rm -f "$p" 2>/dev/null || true
        fi
    done
    # 安装中断后可能残留的下载/解压目录
    for d in "${TMPDIR:-/tmp}"/tmp.*; do
        [ -d "$d" ] || continue
        if [ -f "$d/snell-server.zip" ] || [ -f "$d/snell-server" ]; then
            rm -rf "$d" 2>/dev/null || true
        fi
    done
}

uninstall_snell() {
    check_root
    local confirm
    echo -e "${YELLOW}此操作将删除 Snell 程序、所有用户配置、systemd 服务、防火墙规则、snell 系统用户，以及 my-snell 管理命令和当前脚本文件。${RESET}"
    read -rp "确认卸载? [y/N]: " confirm || return 0
    case "$confirm" in
        [yY]|[yY][eE][sS]) ;;
        *) echo -e "${YELLOW}已取消卸载${RESET}"; return 0 ;;
    esac

    echo -e "${CYAN}正在卸载 Snell...${RESET}"

    local ports=() user_conf unit port svc
    # 从配置文件和 systemd 单元中收集端口，确保残留服务也能清理
    if [ -d "$USERS_DIR" ]; then
        for user_conf in "$USERS_DIR"/*.conf; do
            [ -f "$user_conf" ] || continue
            port=$(conf_port "$user_conf")
            [ -n "$port" ] && ports+=("$port")
        done
    fi
    for unit in "$SYSTEMD_DIR"/snell-*.service; do
        [ -f "$unit" ] || continue
        port=$(basename "$unit" .service)
        port=${port#snell-}
        [[ "$port" =~ ^[0-9]+$ ]] && ports+=("$port")
    done
    if [ ${#ports[@]} -gt 0 ]; then
        mapfile -t ports < <(printf '%s\n' "${ports[@]}" | sort -u)
    fi

    # 停止并禁用主服务、多用户服务以及任何残留的 snell* 单元
    systemctl stop snell 2>/dev/null || true
    systemctl disable snell 2>/dev/null || true
    for port in "${ports[@]}"; do
        systemctl stop "snell-${port}" 2>/dev/null || true
        systemctl disable "snell-${port}" 2>/dev/null || true
    done
    for svc in $(systemctl list-units --type=service --all --no-legend 'snell*' 2>/dev/null | awk '{print $1}'); do
        systemctl stop "$svc" 2>/dev/null || true
        systemctl disable "$svc" 2>/dev/null || true
    done

    # 删除 systemd 单元、enable 软链接和 drop-in
    rm -f "${SYSTEMD_DIR}/snell.service" "${SYSTEMD_DIR}"/snell-*.service
    rm -f "${SYSTEMD_DIR}"/multi-user.target.wants/snell.service
    rm -f "${SYSTEMD_DIR}"/multi-user.target.wants/snell-*.service
    rm -rf "${SYSTEMD_DIR}/snell.service.d" "${SYSTEMD_DIR}"/snell-*.service.d
    rm -f /lib/systemd/system/snell.service /usr/lib/systemd/system/snell.service
    rm -f /lib/systemd/system/snell-*.service /usr/lib/systemd/system/snell-*.service
    systemctl daemon-reload 2>/dev/null || true
    systemctl reset-failed 2>/dev/null || true

    # 关闭安装时开放的防火墙端口
    for port in "${ports[@]}"; do
        close_port "$port" >/dev/null 2>&1 || true
    done

    # 删除程序、配置和导出文件
    rm -f "${INSTALL_DIR}/snell-server" "${INSTALL_DIR}/snell-server-v6" "${INSTALL_DIR}/snell-server.zip"
    rm -rf "$SNELL_CONF_DIR"

    # 删除 my-snell 命令、当前脚本、其他位置的脚本副本、临时脚本和更新备份
    purge_script_and_temp_files

    # 删除脚本创建的系统用户、用户组及可能的邮件文件
    if getent passwd "$SNELL_SERVICE_USER" >/dev/null 2>&1; then
        pkill -u "$SNELL_SERVICE_USER" 2>/dev/null || true
        userdel "$SNELL_SERVICE_USER" 2>/dev/null || true
    fi
    if getent group "$SNELL_SERVICE_GROUP" >/dev/null 2>&1; then
        groupdel "$SNELL_SERVICE_GROUP" 2>/dev/null || true
    fi
    rm -f "/var/mail/${SNELL_SERVICE_USER}" "/var/spool/mail/${SNELL_SERVICE_USER}" 2>/dev/null || true

    echo -e "${GREEN}Snell、全部配置文件、systemd 服务、防火墙规则、snell 用户、my-snell 命令、临时脚本及脚本文件已全部卸载${RESET}"
}

# ── 查看 / 修改主配置 ─────────────────────────────────────────────────────────

view_snell_config() {
    echo -e "${GREEN}Snell 配置与客户端导出信息:${RESET}"
    echo -e "${CYAN}================================${RESET}"

    IPV4_ADDR=$(get_public_ipv4)
    IP_COUNTRY_IPV4=""
    if [ -n "$IPV4_ADDR" ]; then
        IP_COUNTRY_IPV4=$(get_ip_country "${IPV4_ADDR}")
        echo -e "${GREEN}IPv4 地址: ${RESET}${IPV4_ADDR} ${GREEN}所在国家: ${RESET}${IP_COUNTRY_IPV4}"
    fi

    IPV6_ADDR=$(get_public_ipv6)
    IP_COUNTRY_IPV6=""
    if [ -n "$IPV6_ADDR" ]; then
        IP_COUNTRY_IPV6=$(get_ip_country "${IPV6_ADDR}")
        echo -e "${GREEN}IPv6 地址: ${RESET}${IPV6_ADDR} ${GREEN}所在国家: ${RESET}${IP_COUNTRY_IPV6}"
    fi

    if [ -z "$IPV4_ADDR" ] && [ -z "$IPV6_ADDR" ]; then
        echo -e "${RED}无法获取到公网 IP 地址，请检查网络连接。${RESET}"
        return
    fi

    if [ -f "$SNELL_CONF_FILE" ]; then
        local main_port main_psk main_mode
        main_port=$(conf_port "$SNELL_CONF_FILE")
        main_psk=$(conf_value "$SNELL_CONF_FILE" psk)
        main_mode=$(get_conf_mode "$SNELL_CONF_FILE")

        echo -e "\n${GREEN}Surge 配置格式：${RESET}"
        [ -n "$IPV4_ADDR" ] && generate_surge_config "$IPV4_ADDR" "$main_port" "$main_psk" "$IP_COUNTRY_IPV4" "$main_mode"
        [ -n "$IPV6_ADDR" ] && generate_surge_config "$IPV6_ADDR" "$main_port" "$main_psk" "$IP_COUNTRY_IPV6" "$main_mode"
    fi

    export_and_display_all_client_configs "$IPV4_ADDR" "$IP_COUNTRY_IPV4" "$IPV6_ADDR" "$IP_COUNTRY_IPV6"
}

edit_snell_port() {
    local conf="$1" service="$2" old new listen
    old=$(conf_port "$conf")
    listen=$(conf_value "$conf" listen)
    read -rp "新端口（1-65535，直接回车取消）: " new || return 0
    [ -z "$new" ] && return 0
    [[ "$new" =~ ^[0-9]+$ ]] && [ "$new" -ge 1 ] && [ "$new" -le 65535 ] || { echo -e "${RED}端口无效${RESET}"; return 1; }
    if [ "$new" != "$old" ] && ! check_port_usage "$new"; then
        echo -e "${RED}端口 $new 已被使用，请选择其他端口${RESET}"
        return 1
    fi
    conf_set "$conf" listen "$(listen_replace_port "$listen" "$old" "$new")" || return 1
    if ! restart_and_verify_service "$service"; then
        echo -e "${YELLOW}端口修改失败，正在回滚到 ${old}...${RESET}"
        conf_set "$conf" listen "$listen"
        restart_and_verify_service "$service" || true
        return 1
    fi
    close_port "$old" >/dev/null 2>&1
    open_port "$new"
    echo -e "${GREEN}✓ 端口已改为 ${new}${RESET}"
}

edit_snell_ipv6_listen() {
    local conf="$1" service="$2" port old_listen new_listen
    port=$(conf_port "$conf")
    if [ -z "$port" ]; then
        echo -e "${RED}无法从配置中读取端口${RESET}"
        return 1
    fi
    old_listen=$(conf_value "$conf" listen)
    if conf_ipv6 "$conf"; then
        new_listen="0.0.0.0:${port}"
        echo -e "${YELLOW}当前已同时监听 IPv4/IPv6，正在关闭 IPv6 监听...${RESET}"
    else
        new_listen="0.0.0.0:${port},[::]:${port}"
        echo -e "${YELLOW}当前仅监听 IPv4，正在启用 IPv6 监听...${RESET}"
    fi
    conf_set "$conf" listen "$new_listen" || { echo -e "${RED}写入配置失败${RESET}"; return 1; }
    if ! restart_and_verify_service "$service"; then
        echo -e "${RED}重启 ${service} 失败，正在回滚...${RESET}"
        conf_set "$conf" listen "$old_listen"
        restart_and_verify_service "$service" || true
        return 1
    fi
    echo -e "${GREEN}监听地址已更新为: ${new_listen}${RESET}"
    open_port "$port" >/dev/null 2>&1 || true
    report_listen_status "$conf"
    if conf_ipv6 "$conf"; then
        echo -e "${GREEN}IPv6 监听已启用，请在「查看配置」中重新导出客户端配置。${RESET}"
    else
        echo -e "${GREEN}IPv6 监听已关闭，仅监听 IPv4。${RESET}"
    fi
}

edit_snell_psk() {
    local conf="$1" service="$2" psk old_psk
    read -rp "新 PSK（直接回车随机生成）: " psk || return 0
    [ -z "$psk" ] && psk=$(gen_psk)
    if [ -n "$psk" ] && ! check_psk_for_v6 "$psk"; then
        return 1
    fi
    old_psk=$(conf_value "$conf" psk)
    conf_set "$conf" psk "$psk" || return 1
    if ! restart_and_verify_service "$service"; then
        conf_set "$conf" psk "$old_psk"
        restart_and_verify_service "$service" || true
        echo -e "${RED}PSK 修改失败，已回滚${RESET}"
        return 1
    fi
    echo -e "${GREEN}✓ PSK 已改为 ${psk}${RESET}"
}

edit_snell_dns() {
    local conf="$1" service="$2" old_dns
    old_dns=$(conf_value "$conf" dns)
    get_dns || return 1
    conf_set "$conf" dns "$DNS" || return 1
    if ! restart_and_verify_service "$service"; then
        conf_set "$conf" dns "$old_dns"
        restart_and_verify_service "$service" || true
        echo -e "${RED}DNS 修改失败，已回滚${RESET}"
        return 1
    fi
    echo -e "${GREEN}✓ DNS 已改为 ${DNS}${RESET}"
}

edit_snell_mode() {
    local conf="$1" service="$2" old_mode
    old_mode=$(get_conf_mode "$conf")
    select_snell_v6_mode "$old_mode" || return 1
    conf_set "$conf" mode "$SNELL_MODE" || return 1
    if ! restart_and_verify_service "$service"; then
        conf_set "$conf" mode "$old_mode"
        restart_and_verify_service "$service" || true
        echo -e "${RED}mode 修改失败，已回滚${RESET}"
        return 1
    fi
    echo -e "${GREEN}✓ mode 已改为 ${SNELL_MODE}（客户端需一致）${RESET}"
}

edit_snell_config() {
    if [ ! -f "$SNELL_CONF_FILE" ]; then
        echo -e "${YELLOW}还没有安装 Snell${RESET}"
        return 0
    fi
    local svc choice listen_state
    svc="snell"
    if conf_ipv6 "$SNELL_CONF_FILE"; then listen_state="IPv4 + IPv6"; else listen_state="仅 IPv4"; fi
    echo -e "${CYAN}当前监听: ${listen_state}${RESET}"
    echo -e "${GREEN}1${RESET} 端口  ${GREEN}2${RESET} PSK  ${GREEN}3${RESET} DNS  ${GREEN}4${RESET} 加密模式  ${GREEN}5${RESET} IPv6 监听  ${GREEN}0${RESET} 返回"
    read -rp "请选择: " choice
    case "$choice" in
        1) edit_snell_port "$SNELL_CONF_FILE" "$svc" ;;
        2) edit_snell_psk "$SNELL_CONF_FILE" "$svc" ;;
        3) edit_snell_dns "$SNELL_CONF_FILE" "$svc" ;;
        4) edit_snell_mode "$SNELL_CONF_FILE" "$svc" ;;
        5) edit_snell_ipv6_listen "$SNELL_CONF_FILE" "$svc" ;;
        *) return 0 ;;
    esac
}

# ── 多用户管理 ────────────────────────────────────────────────────────────────

list_users() {
    echo -e "\n${YELLOW}=== 当前用户列表 ===${RESET}"
    if [ ! -d "$USERS_DIR" ]; then
        echo -e "${YELLOW}当前没有配置的用户${RESET}"
        return 0
    fi
    local count=0 user_index=0 conf port psk mode name
    for conf in "$USERS_DIR"/snell-*.conf; do
        [ -f "$conf" ] || continue
        count=$((count + 1))
        port=$(conf_port "$conf")
        psk=$(conf_value "$conf" psk)
        mode=$(get_conf_mode "$conf")
        if [ "$conf" = "$SNELL_CONF_FILE" ]; then
            name="主用户"
        else
            user_index=$((user_index + 1))
            name="用户 ${user_index}"
        fi
        echo -e "${GREEN}${name}:${RESET} 端口=${port}  PSK=${psk}  mode=${mode}"
        echo -e "  配置文件: ${conf}"
    done
    [ "$count" -eq 0 ] && echo -e "${YELLOW}当前没有配置的用户${RESET}"
    return 0
}

check_port_usage() {
    local port="$1" conf used_port
    if [ -d "$USERS_DIR" ]; then
        for conf in "$USERS_DIR"/*; do
            [ -f "$conf" ] || continue
            used_port=$(conf_port "$conf")
            [ "$used_port" = "$port" ] && return 1
        done
    fi
    if command -v ss >/dev/null 2>&1 && ss -tulnH 2>/dev/null | grep -q ":${port} "; then
        return 1
    fi
    return 0
}

add_user() {
    [ -f "$SNELL_CONF_FILE" ] || { echo -e "${RED}请先安装 Snell${RESET}"; return 1; }

    local psk user_conf service
    echo -e "\n${YELLOW}=== 添加新用户 ===${RESET}"

    while true; do
        read -rp "请输入新用户端口号 (1-65535): " PORT || return 1
        if [[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ]; then
            if ! check_port_usage "$PORT"; then
                echo -e "${RED}端口 $PORT 已被使用，请选择其他端口${RESET}"
                continue
            fi
            break
        fi
        echo -e "${RED}无效端口号，请输入 1 到 65535 之间的数字${RESET}"
    done

    psk=$(gen_psk)
    get_dns || return 1

    if conf_ipv6 "$SNELL_CONF_FILE"; then
        IPV6_ENABLE="true"
    else
        IPV6_ENABLE="false"
    fi

    select_snell_v6_mode "$(get_conf_mode "$SNELL_CONF_FILE")" || return 1
    select_snell_v6_dns_preference "$(conf_value "$SNELL_CONF_FILE" dns-ip-preference)" || return 1

    ensure_snell_config_dir
    user_conf="${USERS_DIR}/snell-${PORT}.conf"
    write_snell_conf "$user_conf" "$(build_listen "$PORT")" "$psk" "$DNS" "$SNELL_MODE" "$SNELL_DNS_IP_PREFERENCE"

    service="snell-${PORT}"
    write_user_service_unit "$PORT" "$user_conf"
    systemctl daemon-reload
    systemctl enable "$service" >/dev/null 2>&1

    if ! restart_and_verify_service "$service"; then
        echo -e "${RED}用户服务启动失败，正在回收本次创建的配置...${RESET}"
        systemctl disable "$service" 2>/dev/null
        rm -f "${SYSTEMD_DIR}/${service}.service" "$user_conf"
        systemctl daemon-reload
        echo -e "${YELLOW}已回收，可换个端口重试。${RESET}"
        return 1
    fi

    open_port "$PORT"

    echo -e "\n${GREEN}用户添加成功！配置信息：${RESET}"
    echo -e "${CYAN}--------------------------------${RESET}"
    echo -e "${YELLOW}端口: ${PORT}${RESET}"
    echo -e "${YELLOW}PSK: ${psk}${RESET}"
    echo -e "${YELLOW}mode: ${SNELL_MODE}（客户端需一致）${RESET}"
    echo -e "${YELLOW}配置文件: ${user_conf}${RESET}"
    echo -e "${CYAN}--------------------------------${RESET}"
}

delete_user() {
    echo -e "\n${YELLOW}=== 删除用户 ===${RESET}"
    list_users
    local del_port user_conf service
    read -rp "请输入要删除的用户端口号: " del_port || return 1
    [[ "$del_port" =~ ^[0-9]+$ ]] && [ "$del_port" -ge 1 ] && [ "$del_port" -le 65535 ] || { echo -e "${RED}无效端口号${RESET}"; return 1; }

    if [ "$del_port" = "$(get_snell_port)" ]; then
        echo -e "${RED}主用户请使用主菜单的卸载功能${RESET}"
        return 1
    fi

    user_conf="${USERS_DIR}/snell-${del_port}.conf"
    service="snell-${del_port}"
    if [ -f "$user_conf" ]; then
        systemctl stop "$service" 2>/dev/null || true
        systemctl disable "$service" 2>/dev/null || true
        rm -f "${SYSTEMD_DIR}/${service}.service" "$user_conf"
        close_port "$del_port"
        systemctl daemon-reload
        echo -e "${GREEN}用户已成功删除${RESET}"
    else
        echo -e "${RED}未找到端口为 ${del_port} 的用户${RESET}"
    fi
}

modify_user() {
    echo -e "\n${YELLOW}=== 修改用户配置 ===${RESET}"
    list_users
    local mod_port user_conf service mod_choice
    read -rp "请输入要修改的用户端口号: " mod_port || return 1
    [[ "$mod_port" =~ ^[0-9]+$ ]] && [ "$mod_port" -ge 1 ] && [ "$mod_port" -le 65535 ] || { echo -e "${RED}无效端口号${RESET}"; return 1; }

    if [ "$mod_port" = "$(get_snell_port)" ]; then
        echo -e "${RED}主用户请在主菜单的「修改端口/PSK/DNS」中操作${RESET}"
        return 1
    fi

    user_conf="${USERS_DIR}/snell-${mod_port}.conf"
    service="snell-${mod_port}"
    if [ ! -f "$user_conf" ]; then
        echo -e "${RED}未找到端口为 ${mod_port} 的用户${RESET}"
        return 1
    fi

    echo -e "${GREEN}1.${RESET} 修改端口  ${GREEN}2.${RESET} 重置 PSK  ${GREEN}3.${RESET} 修改 DNS  ${GREEN}4.${RESET} 修改加密模式  ${GREEN}5.${RESET} IPv6 监听  ${GREEN}0.${RESET} 返回"
    read -rp "请输入选项 [0-5]: " mod_choice
    case "$mod_choice" in
        1)
            local new_port old_listen new_listen new_conf backup
            while true; do
                read -rp "请输入新端口号 (1-65535): " new_port || return 1
                if [[ "$new_port" =~ ^[0-9]+$ ]] && [ "$new_port" -ge 1 ] && [ "$new_port" -le 65535 ]; then
                    if ! check_port_usage "$new_port"; then
                        echo -e "${RED}端口 $new_port 已被使用，请选择其他端口${RESET}"
                        continue
                    fi
                    break
                fi
                echo -e "${RED}无效端口号，请输入 1 到 65535 之间的数字${RESET}"
            done

            backup=$(mktemp)
            cp -a "$user_conf" "$backup"

            systemctl stop "$service" 2>/dev/null || true
            systemctl disable "$service" 2>/dev/null || true

            old_listen=$(conf_value "$user_conf" listen)
            new_listen=$(listen_replace_port "$old_listen" "$mod_port" "$new_port")
            conf_set "$user_conf" listen "$new_listen"

            new_conf="${USERS_DIR}/snell-${new_port}.conf"
            mv "$user_conf" "$new_conf"
            rm -f "${SYSTEMD_DIR}/${service}.service"
            write_user_service_unit "$new_port" "$new_conf"
            systemctl daemon-reload
            systemctl enable "snell-${new_port}" >/dev/null 2>&1

            if restart_and_verify_service "snell-${new_port}"; then
                close_port "$mod_port"
                open_port "$new_port"
                rm -f "$backup"
                echo -e "${GREEN}端口修改成功: ${mod_port} -> ${new_port}${RESET}"
            else
                echo -e "${RED}新端口服务启动失败，正在回滚...${RESET}"
                systemctl disable "snell-${new_port}" 2>/dev/null || true
                rm -f "${SYSTEMD_DIR}/snell-${new_port}.service"
                mv "$new_conf" "$user_conf"
                cat "$backup" > "$user_conf"
                rm -f "$backup"
                write_user_service_unit "$mod_port" "$user_conf"
                systemctl daemon-reload
                systemctl enable "$service" >/dev/null 2>&1
                restart_and_verify_service "$service" || true
                echo -e "${YELLOW}已回滚到端口 ${mod_port}${RESET}"
            fi
            ;;
        2)
            local new_psk
            new_psk=$(gen_psk)
            conf_set "$user_conf" psk "$new_psk" && restart_and_verify_service "$service" \
                && echo -e "${GREEN}PSK 已重置为: ${new_psk}${RESET}"
            ;;
        3)
            get_dns
            conf_set "$user_conf" dns "$DNS" && restart_and_verify_service "$service" \
                && echo -e "${GREEN}DNS 修改成功${RESET}"
            ;;
        4)
            select_snell_v6_mode "$(get_conf_mode "$user_conf")"
            conf_set "$user_conf" mode "$SNELL_MODE" && restart_and_verify_service "$service" \
                && echo -e "${GREEN}mode 已改为 ${SNELL_MODE}（客户端需一致）${RESET}"
            ;;
        5)
            edit_snell_ipv6_listen "$user_conf" "$service"
            ;;
        0|"") return 0 ;;
        *) echo -e "${RED}无效选项${RESET}" ;;
    esac
}

show_user_config() {
    echo -e "\n${YELLOW}=== 用户配置信息 ===${RESET}"
    list_users
    local view_port user_conf port psk dns mode listen
    read -rp "请输入要查看的用户端口号: " view_port || return 1
    [[ "$view_port" =~ ^[0-9]+$ ]] && [ "$view_port" -ge 1 ] && [ "$view_port" -le 65535 ] || { echo -e "${RED}无效端口号${RESET}"; return 1; }

    if [ "$view_port" = "$(get_snell_port)" ]; then
        user_conf="$SNELL_CONF_FILE"
    else
        user_conf="${USERS_DIR}/snell-${view_port}.conf"
    fi

    if [ ! -f "$user_conf" ]; then
        echo -e "${RED}未找到端口为 ${view_port} 的用户${RESET}"
        return 1
    fi

    port=$(conf_port "$user_conf")
    psk=$(conf_value "$user_conf" psk)
    dns=$(conf_value "$user_conf" dns)
    mode=$(get_conf_mode "$user_conf")
    listen=$(conf_value "$user_conf" listen)

    echo -e "\n${GREEN}用户配置详情：${RESET}"
    echo -e "${CYAN}--------------------------------${RESET}"
    echo -e "${YELLOW}端口: ${port}${RESET}"
    echo -e "${YELLOW}监听: ${listen}${RESET}"
    echo -e "${YELLOW}PSK: ${psk}${RESET}"
    echo -e "${YELLOW}mode: ${mode}${RESET}"
    echo -e "${YELLOW}DNS: ${dns}${RESET}"

    local ipv4_addr ipv6_addr country
    ipv4_addr=$(get_public_ipv4)
    if [ -n "$ipv4_addr" ]; then
        country=$(get_ip_country "$ipv4_addr")
        echo -e "\n${GREEN}IPv4 配置：${RESET}"
        generate_surge_config "$ipv4_addr" "$port" "$psk" "$country" "$mode"
    fi

    ipv6_addr=$(get_public_ipv6)
    if [ -n "$ipv6_addr" ]; then
        country=$(get_ip_country "$ipv6_addr")
        echo -e "\n${GREEN}IPv6 配置：${RESET}"
        generate_surge_config "$ipv6_addr" "$port" "$psk" "$country" "$mode"
    fi
    echo -e "${CYAN}--------------------------------${RESET}"
}

multi_user_menu() {
    local choice
    while true; do
        echo -e "\n${CYAN}=============== 多用户管理 ===============${RESET}"
        echo -e "${GREEN}1.${RESET} 查看所有用户"
        echo -e "${GREEN}2.${RESET} 添加新用户"
        echo -e "${GREEN}3.${RESET} 删除用户"
        echo -e "${GREEN}4.${RESET} 修改用户配置"
        echo -e "${GREEN}5.${RESET} 查看用户详细配置"
        echo -e "${GREEN}0.${RESET} 返回"
        read -rp "请选择 [0-5]: " choice || return 0
        case "$choice" in
            1) list_users ;;
            2) add_user ;;
            3) delete_user ;;
            4) modify_user ;;
            5) show_user_config ;;
            0|"") return 0 ;;
            *) echo -e "${RED}请输入正确的选项 [0-5]${RESET}" ;;
        esac
        echo -e "\n${CYAN}按任意键继续...${RESET}"
        read -n 1 -s -r || return 0
    done
}

# ── 重启 / 状态 / 更新 ────────────────────────────────────────────────────────

restart_snell() {
    echo -e "${YELLOW}正在重启所有 Snell 服务...${RESET}"
    if [ ! -f "$SNELL_CONF_FILE" ]; then
        echo -e "${RED}还没有安装 Snell${RESET}"
        return 1
    fi
    systemctl restart snell && echo -e "${GREEN}主 Snell 服务已成功重启${RESET}" || echo -e "${RED}重启主 Snell 服务失败${RESET}"
    report_listen_status "$SNELL_CONF_FILE"

    local user_conf port
    for user_conf in "$USERS_DIR"/snell-*.conf; do
        [ -f "$user_conf" ] || continue
        [ "$user_conf" = "$SNELL_CONF_FILE" ] && continue
        port=$(conf_port "$user_conf")
        [ -n "$port" ] && systemctl restart "snell-${port}" 2>/dev/null
        report_listen_status "$user_conf"
    done
}

check_and_show_status() {
    echo -e "\n${CYAN}=============== 服务状态检查 ===============${RESET}"
    if command -v snell-server >/dev/null 2>&1; then
        local user_count=1 running_count=0 pid mem cpu
        systemctl is-active --quiet snell && running_count=$((running_count + 1))

        local conf port
        for conf in "$USERS_DIR"/snell-*.conf; do
            [ -f "$conf" ] || continue
            [ "$conf" = "$SNELL_CONF_FILE" ] && continue
            port=$(conf_port "$conf")
            [ -n "$port" ] || continue
            user_count=$((user_count + 1))
            systemctl is-active --quiet "snell-${port}" && running_count=$((running_count + 1))
        done

        local lconf lport lfam
        echo -e "${CYAN}端口监听情况：${RESET}"
        for lconf in "$USERS_DIR"/snell-*.conf; do
            [ -f "$lconf" ] || continue
            lport=$(conf_port "$lconf")
            [ -n "$lport" ] || continue
            lfam=""
            port_listens_ipv4 "$lport" && lfam="${lfam}IPv4 "
            port_listens_ipv6 "$lport" && lfam="${lfam}IPv6 "
            [ -z "$lfam" ] && lfam="无监听"
            echo -e "  端口 ${lport}: ${lfam}"
        done

        pid=$(systemctl show -p MainPID snell 2>/dev/null | cut -d'=' -f2)
        if [ -n "$pid" ] && [ "$pid" != "0" ]; then
            mem=$(ps -o rss= -p "$pid" 2>/dev/null | tr -d ' ')
            cpu=$(ps -o %cpu= -p "$pid" 2>/dev/null | tr -d ' ')
            mem=$(awk -v m="${mem:-0}" 'BEGIN { printf "%.2f", m / 1024 }')
            printf "${GREEN}Snell 已安装${RESET}  ${YELLOW}CPU：%s%%  内存：%s MB${RESET}  ${GREEN}运行中：%d/%d${RESET}\n" "${cpu:-0}" "$mem" "$running_count" "$user_count"
        else
            printf "${GREEN}Snell 已安装${RESET}  ${GREEN}运行中：%d/%d${RESET}\n" "$running_count" "$user_count"
        fi
    else
        echo -e "${YELLOW}Snell 未安装${RESET}"
    fi
    echo -e "${CYAN}============================================${RESET}\n"
}

update_script() {
    echo -e "${CYAN}正在检查 my-snell.sh 更新...${RESET}"
    local tmp new_version
    tmp=$(mktemp) || return 1
    if fetch_verified_script "$SNELL_MANAGER_SCRIPT_URL" "$tmp"; then
        new_version=$(grep -m1 -E '^current_version="' "$tmp" | cut -d'"' -f2)
        if [ -n "$new_version" ] && [ "$new_version" != "$current_version" ]; then
            echo -e "${YELLOW}发现新版本 ${new_version}（当前 ${current_version}）${RESET}"
            if [ -f "$0" ] && [ -w "$0" ] && [[ "$0" == *my-snell.sh ]]; then
                cp "$0" "${0}.backup"
                if cp "$tmp" "${0}.new" && chmod +x "${0}.new" && mv -f "${0}.new" "$0"; then
                    echo -e "${GREEN}my-snell.sh 已更新，请重新运行。${RESET}"
                else
                    rm -f "${0}.new"
                    echo -e "${RED}更新写入失败，已保留原脚本。${RESET}"
                fi
            else
                echo -e "${GREEN}当前为在线运行模式，my-snell 每次都会拉取最新脚本，无需手动更新。${RESET}"
            fi
        else
            echo -e "${GREEN}当前已是最新版本（${current_version}）。${RESET}"
        fi
    fi
    rm -f "$tmp"
    write_management_script
}

# ── 主菜单 ────────────────────────────────────────────────────────────────────

show_menu() {
    clear 2>/dev/null || true
    echo -e "\n${CYAN}=============== my-snell 管理菜单 (v${current_version}) ===============${RESET}"
    echo -e "  ${GREEN}1.${RESET} 安装 Snell          ${GREEN}6.${RESET} 重启服务"
    echo -e "  ${GREEN}2.${RESET} 卸载 Snell          ${GREEN}7.${RESET} 服务状态"
    echo -e "  ${GREEN}3.${RESET} 查看配置与导出      ${GREEN}8.${RESET} 更新脚本"
    echo -e "  ${GREEN}4.${RESET} 修改端口/PSK/DNS/模式"
    echo -e "  ${GREEN}5.${RESET} 多用户管理"
    echo -e "  ${GREEN}0.${RESET} 退出"
    echo -e "${CYAN}=======================================================================${RESET}"
    read -rp "请选择: " num
}

initial_check() {
    check_root
    check_debian
    if ! command -v curl >/dev/null 2>&1; then
        ensure_cmds curl || exit 1
    fi
}

initial_check

while true; do
    show_menu
    case "$num" in
        1) install_snell ;;
        2) uninstall_snell ;;
        3) view_snell_config ;;
        4) edit_snell_config ;;
        5) multi_user_menu ;;
        6) restart_snell ;;
        7) check_and_show_status ;;
        8) update_script ;;
        0) echo -e "${GREEN}感谢使用，再见！${RESET}"; exit 0 ;;
        *) echo -e "${RED}请输入正确的选项 [0-8]${RESET}" ;;
    esac
    echo -e "\n${CYAN}按任意键返回主菜单...${RESET}"
    read -n 1 -s -r || exit 0
done
