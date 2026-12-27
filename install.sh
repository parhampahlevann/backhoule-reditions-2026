#!/bin/bash

# =====================================================================================
# Backhaul Tunnel Manager (Iran <-> Kharej) — v14
# Uses the custom Backhaul v0.7.2-enhanced release binaries (amd64 & arm64).
#
# v14 — custom binary URLs + all new protocols
#   * Downloads and installs Backhaul directly from the custom release URLs:
#       - amd64: https://github.com/user-attachments/files/36895521/backhaul_linux_amd64.tar.gz
#       - arm64: https://github.com/user-attachments/files/36895498/backhaul_linux_arm64.tar.gz
#     Auto-upgrades an older binary (e.g. stock v0.7.2) with safe backup/rollback.
#   * Added all 6 new protocols (+ ws_framed & udp) to the installer, TOML writer,
#     firewall (TCP + UDP), listener checks, IPv6 repair, status, and watchdog:
#       - New: quic, kcp, tls, tlsmux, h2, h2c
#       - Existing: wss, wssmux, ws, wsmux, tcp, tcpmux, udp
#       - Optional: ws_framed (for CDN/Nginx on wsmux/wssmux), accept_udp (tcp/tls),
#                   kcp_mode/kcp_crypt/FEC/MTU, quic_keepalive/quic_max_idle,
#                   edge_ip, tls_sni, allow_any_source_ip
#   * Updated SMUX defaults to match v0.7.2-enhanced (v2, 8MB recv, 2MB stream).
#   * UDP-aware firewall rules (iptables/ip6tables/ufw/firewalld), listener checks,
#     TCP-probe skips, and watchdog checks so quic/kcp/udp tunnels work cleanly.
#   * Fixed leftover "Menu 10" reminder text to point to menu 8 (token change).
#   * Supports optional CLI flag `--install-binary` to download/upgrade only the binary.
#
# Run this SEPARATELY on each server (every Iran server + the Kharej server).
# Order: set up the Iran server(s) first, note their IP / tunnel port / token,
# then run the Kharej setup.
# Token: the SAME value on every server. Default "123" is weak (it is the only
# authentication). Pick your own or "r" (random) at the prompt, or:
#   BACKHAUL_TOKEN='long-random-string' bash backhaul-manager.sh
# =====================================================================================

VERSION="v14"
BINARY_URL_AMD64="https://github.com/user-attachments/files/36895521/backhaul_linux_amd64.tar.gz"
BINARY_URL_ARM64="https://github.com/user-attachments/files/36895498/backhaul_linux_arm64.tar.gz"
EXPECTED_VERSION="v0.7.2-enhanced2"

INSTALL_DIR="${BACKHAUL_DIR:-/root/backhaul-core}"
SYSTEMD_DIR="${BACKHAUL_SYSTEMD_DIR:-/etc/systemd/system}"
SYSCTL_DIR="${BACKHAUL_SYSCTL_DIR:-/etc/sysctl.d}"
STATE_FILE="$INSTALL_DIR/state.env"
FIXED_TOKEN="${BACKHAUL_TOKEN:-123}"
WATCHDOG_SCRIPT="$INSTALL_DIR/watchdog.sh"
WATCHDOG_LOG="$INSTALL_DIR/watchdog.log"
WATCHDOG_STATE_DIR="$INSTALL_DIR/watchdog-state"
WATCHDOG_IDLE_THRESHOLD=30
MSS_SCRIPT="$INSTALL_DIR/mss.sh"
MSS_ENV="$INSTALL_DIR/mss.env"
FW_ADDED_LIST="$INSTALL_DIR/fw-added.list"
DEFAULT_MSS_V6=1220     # MTU 1280 (IPv6 minimum) - 60
DEFAULT_MSS_V4=1360     # MTU 1400 - 40
MTU_CAP=1400

MSS_V6=$DEFAULT_MSS_V6
MSS_V4=$DEFAULT_MSS_V4
MSS_ON=1                # MSS clamp requested
FW_OPEN=1               # open the tunnel/inbound ports in the local firewall (Iran side)
MSS_INBOUND=1
MSS_ENABLE=1
TRANSPORT="wss"
TOKEN="$FIXED_TOKEN"
IP_MODE=4
PING6_CMD=""
PKG_MGR=""
LOCAL_ROLE=""
TUNNEL_PORT=""

# Protocol-specific options (set during install_flow)
WS_FRAMED=0
EDGE_IP=""
TLS_SNI=""
ACCEPT_UDP=0
ALLOW_ANY_IP=0
KCP_MODE="fast"
KCP_CRYPT="aes-128"
KCP_DATA_SHARDS=0
KCP_PARITY_SHARDS=0
KCP_MTU=1350
QUIC_KEEPALIVE=10
QUIC_MAX_IDLE=30
CONN_POOL=8

# ============================================================
# Transport helpers
# ============================================================

transport_is_udp_tunnel() {
    case "$1" in
        quic|kcp) return 0 ;;
        *) return 1 ;;
    esac
}

transport_uses_udp_port() {
    case "$1" in
        quic|kcp|udp) return 0 ;;
        *) return 1 ;;
    esac
}

transport_uses_tcp_port() {
    case "$1" in
        quic|kcp) return 1 ;;
        *) return 0 ;;
    esac
}

transport_needs_tls_cert() {
    case "$1" in
        wss|wssmux|tls|tlsmux|quic|h2) return 0 ;;
        *) return 1 ;;
    esac
}

transport_is_mux() {
    case "$1" in
        tcpmux|tlsmux|wsmux|wssmux|kcp) return 0 ;;
        *) return 1 ;;
    esac
}

transport_uses_mss() {
    case "$1" in
        tcp|tcpmux|tls|tlsmux) return 0 ;;
        *) return 1 ;;
    esac
}

transport_uses_ws() {
    case "$1" in
        ws|wss|wsmux|wssmux) return 0 ;;
        *) return 1 ;;
    esac
}

transport_supports_edge_ip() {
    case "$1" in
        ws|wss|wsmux|wssmux|h2|h2c) return 0 ;;
        *) return 1 ;;
    esac
}

transport_supports_accept_udp() {
    case "$1" in
        tcp|tls) return 0 ;;
        *) return 1 ;;
    esac
}

transport_supports_sni() {
    case "$1" in
        wss|wssmux|tls|tlsmux|quic|h2) return 0 ;;
        *) return 1 ;;
    esac
}

reset_protocol_opts() {
    WS_FRAMED=0
    EDGE_IP=""
    TLS_SNI=""
    ACCEPT_UDP=0
    ALLOW_ANY_IP=0
    KCP_MODE="fast"
    KCP_CRYPT="aes-128"
    KCP_DATA_SHARDS=0
    KCP_PARITY_SHARDS=0
    KCP_MTU=1350
    QUIC_KEEPALIVE=10
    QUIC_MAX_IDLE=30
    CONN_POOL=8
}

# ============================================================
# Small helpers
# ============================================================

warn() { echo "Warning: $*"; }

ask() {
    # ask <var> <prompt> [default] — exits cleanly when stdin is closed (no endless prompt loops)
    local __v="$1" __p="$2" __d="${3:-}" __a=""
    if ! read -r -p "$__p" __a; then
        echo ""
        echo "Input closed — exiting."
        exit 1
    fi
    __a="${__a:-$__d}"
    printf -v "$__v" '%s' "$__a"
}

ask_yn() {
    # usage: ask_yn "Question?" [y|n]   -> returns 0 for yes, 1 for no
    local prompt="$1" def="${2:-n}" ans
    ask ans "$prompt [$def]: " "$def"
    case "$ans" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

choose() {
    # choose <var> <label> item...  -> sets <var> to the chosen item; returns 1 when cancelled (0)
    local __v="$1" __l="$2" __i __n __ans
    shift 2
    local -a __items=("$@")
    __n=${#__items[@]}
    while true; do
        for __i in "${!__items[@]}"; do
            printf '  %d) %s\n' $((__i + 1)) "${__items[__i]}"
        done
        ask __ans "${__l} [1-${__n}, 0 = cancel]: "
        if [ "$__ans" = "0" ]; then
            return 1
        fi
        if [[ "$__ans" =~ ^[0-9]+$ ]] && [ "$__ans" -ge 1 ] && [ "$__ans" -le "$__n" ]; then
            printf -v "$__v" '%s' "${__items[__ans-1]}"
            return 0
        fi
        echo "Invalid selection."
    done
}

gen_port() {
    # below the default ephemeral range (32768+) so outgoing connections are less likely to collide
    echo $(( (RANDOM % 22000) + 10000 ))
}

# ---------- token ----------

valid_token() {
    # letters, digits and . _ ~ + = -  (safe inside the .toml and inside sed), 3-128 characters
    [[ "$1" =~ ^[A-Za-z0-9._~+=-]{3,128}$ ]]
}

gen_token() {
    # 24 random letters/digits
    local t=""
    t=$(tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 24)
    if [ "${#t}" -lt 24 ] && command -v openssl >/dev/null 2>&1; then
        t=$(openssl rand -hex 12)
    fi
    echo "$t"
}

# ---------- IP / port validation + formatting (IPv4 and IPv6) ----------

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

valid_ipv4() {
    local ip="$1" o
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do
        [ "$o" -le 255 ] || return 1
    done
    return 0
}

valid_ipv6() {
    local ip="$1" colons
    [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || return 1
    colons="${ip//[^:]/}"
    [ "${#colons}" -ge 2 ] || return 1
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import ipaddress,sys; ipaddress.IPv6Address(sys.argv[1])' "$ip" >/dev/null 2>&1
        return $?
    fi
    return 0
}

clean_ip_input() {
    # strip spaces and [ ] brackets the user may have typed around an IPv6 address
    local ip="$1"
    ip="${ip//[[:space:]]/}"
    ip="${ip//\[/}"
    ip="${ip//\]/}"
    echo "$ip"
}

format_hostport() {
    # IPv6 literals must be wrapped in [] when followed by :port
    local host="$1" port="$2"
    if [[ "$host" == *:* ]]; then
        echo "[${host}]:${port}"
    else
        echo "${host}:${port}"
    fi
}

make_tag() {
    # filesystem/systemd-safe tag from an IP address
    echo "$1" | tr ':.' '__'
}

valid_port_entry() {
    # Backhaul "ports" entries: 443 | 4000=5000 | 1000-1010 | 1000-1010:5201 | 443=1.1.1.1:5201 | 127.0.0.2:443=5201 | [::1]:443=[::1]:5201
    local e="$1" ip='([0-9]{1,3}\.){3}[0-9]{1,3}' ip6='\[[0-9a-fA-F:]+\]' p='[0-9]{1,5}' n
    local host="(${ip}|${ip6})"
    [[ "$e" =~ ^(${host}:)?${p}(-${p})?((=|:)(${host}:)?${p})?$ ]] || return 1
    for n in $(echo "$e" | sed -E 's/\[[0-9a-fA-F:]+\]//g; s/([0-9]{1,3}\.){3}[0-9]{1,3}//g' | grep -oE '[0-9]+'); do
        [ "$n" -ge 1 ] && [ "$n" -le 65535 ] || return 1
    done
    return 0
}

entry_local_spec() {
    # prints the LOCAL port / port range of a Backhaul "ports" entry (no bind-IP, no target)
    local e="$1" l
    l="${e%%=*}"
    if [[ "$l" =~ ^\[[0-9a-fA-F:]+\]:(.+)$ ]]; then
        l="${BASH_REMATCH[1]}"
    elif [[ "$l" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:(.+)$ ]]; then
        l="${BASH_REMATCH[2]}"
    else
        l="${l%%:*}"
    fi
    echo "$l"
}

has_global_ipv6() {
    ip -6 addr show scope global 2>/dev/null | grep -q "inet6"
}

tcp_probe() {
    # tcp_probe <host> <port> [timeout]  -> prints OPEN | REFUSED | TIMEOUT | UNREACH | FAIL
    local host="$1" port="$2" t="${3:-6}" err rc
    err=$(timeout "$t" bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ]; then echo OPEN
    elif [ "$rc" -eq 124 ]; then echo TIMEOUT
    elif echo "$err" | grep -qi 'refused'; then echo REFUSED
    elif echo "$err" | grep -qiE 'unreachable|no route'; then echo UNREACH
    else echo FAIL
    fi
}

detect_ping6() {
    [ -n "$PING6_CMD" ] && return 0
    if ping -6 -c1 -W1 -n ::1 >/dev/null 2>&1; then
        PING6_CMD="ping -6"
    elif command -v ping6 >/dev/null 2>&1; then
        PING6_CMD="ping6"
    else
        PING6_CMD="ping -6"
    fi
}

run_ping() {
    local host="$1"
    shift
    if [[ "$host" == *:* ]]; then
        detect_ping6
        # shellcheck disable=SC2086
        $PING6_CMD "$@" "$host"
    else
        ping -4 "$@" "$host"
    fi
}

ping_ok() {
    run_ping "$1" -n -c "${2:-1}" -W "${3:-2}" >/dev/null 2>&1
}

# ---------- detection ----------

detect_public_ip() {
    local ip svc
    for svc in https://ifconfig.me https://api.ipify.org https://ipv4.icanhazip.com; do
        ip=$(curl -fsSL -4 --max-time 5 "$svc" 2>/dev/null | tr -d '[:space:]')
        if valid_ipv4 "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    ip route get 1.1.1.1 2>/dev/null | grep -oE 'src [0-9.]+' | awk '{print $2}' | head -n1
}

list_stable_ipv6() {
    ip -6 -o addr show scope global 2>/dev/null | grep -vE 'temporary|deprecated|tentative|dadfailed' \
        | awk '{print $4}' | cut -d/ -f1
}

detect_public_ip6() {
    local ip="" svc stable
    stable=$(list_stable_ipv6)
    for svc in https://ifconfig.me https://api6.ipify.org https://ipv6.icanhazip.com; do
        ip=$(curl -fsSL -6 --max-time 5 "$svc" 2>/dev/null | tr -d '[:space:]')
        if [[ "$ip" == *:* ]] && valid_ipv6 "$ip"; then
            break
        fi
        ip=""
    done
    if [ -n "$ip" ]; then
        if [ -n "$stable" ] && ! grep -qxF "$ip" <<< "$stable"; then
            ip=$(head -n1 <<< "$stable")
        fi
        echo "$ip"
        return 0
    fi
    if [ -n "$stable" ]; then
        head -n1 <<< "$stable"
        return 0
    fi
    ip -6 route get 2606:4700:4700::1111 2>/dev/null | grep -oE 'src [0-9a-fA-F:]+' | awk '{print $2}' | head -n1
}

detect_default_iface() {
    local iface
    iface=$(ip -o -4 route show to default 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
    [ -z "$iface" ] && iface=$(ip -o -6 route show to default 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
    [ -z "$iface" ] && iface=$(ip -o link show up 2>/dev/null | awk -F': ' '$2!="lo"{print $2; exit}' | cut -d@ -f1)
    [ -z "$iface" ] && iface="eth0"
    echo "$iface"
}

# ---------- packages ----------

detect_pkg_mgr() {
    [ -n "$PKG_MGR" ] && return 0
    if command -v apt-get >/dev/null 2>&1; then PKG_MGR=apt
    elif command -v dnf >/dev/null 2>&1; then PKG_MGR=dnf
    elif command -v yum >/dev/null 2>&1; then PKG_MGR=yum
    elif command -v apk >/dev/null 2>&1; then PKG_MGR=apk
    else PKG_MGR=none
    fi
}

pkg_for_cmd() {
    case "$PKG_MGR:$1" in
        apt:ip|apt:ss|apk:ip|apk:ss) echo iproute2 ;;
        dnf:ip|dnf:ss|yum:ip|yum:ss) echo iproute ;;
        apt:ping) echo iputils-ping ;;
        dnf:ping|yum:ping|apk:ping) echo iputils ;;
        *:ip6tables) echo iptables ;;
        *) echo "$1" ;;
    esac
}

ensure_cmds() {
    local c p rc=0
    local -a pkgs=()
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 && continue
        detect_pkg_mgr
        if [ "$PKG_MGR" = "none" ]; then
            warn "'$c' is missing and no supported package manager was found."
            continue
        fi
        p=$(pkg_for_cmd "$c")
        [[ " ${pkgs[*]} " == *" $p "* ]] || pkgs+=("$p")
    done
    if [ "${#pkgs[@]}" -gt 0 ]; then
        echo "Installing missing packages: ${pkgs[*]}"
        case "$PKG_MGR" in
            apt)
                DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}" >/dev/null 2>&1 \
                    || { apt-get update -qq >/dev/null 2>&1; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}" >/dev/null 2>&1; } ;;
            dnf) dnf install -y -q "${pkgs[@]}" >/dev/null 2>&1 ;;
            yum) yum install -y -q "${pkgs[@]}" >/dev/null 2>&1 ;;
            apk) apk add --no-cache "${pkgs[@]}" >/dev/null 2>&1 ;;
        esac
    fi
    for c in "$@"; do
        if ! command -v "$c" >/dev/null 2>&1; then
            warn "could not install '$c'."
            rc=1
        fi
    done
    return $rc
}

# ============================================================
# Binary + TLS certificate
# ============================================================

ensure_backhaul_local() {
    local asset_arch url tmp attempt cur_ver="" had_backup=0 found_bin
    mkdir -p "$INSTALL_DIR"

    if [ -x "$INSTALL_DIR/backhaul" ] && "$INSTALL_DIR/backhaul" -v >/dev/null 2>&1; then
        cur_ver=$("$INSTALL_DIR/backhaul" -v 2>/dev/null | head -n1 | tr -d '[:space:]')
        if [ "$cur_ver" = "$EXPECTED_VERSION" ]; then
            echo "Backhaul binary is already installed: ${cur_ver}"
            return 0
        fi
        echo "Existing Backhaul binary is '${cur_ver}' (expected '${EXPECTED_VERSION}') — installing custom build..."
    fi

    case "$(uname -m)" in
        x86_64|amd64)
            asset_arch="amd64"
            url="${BACKHAUL_URL:-$BINARY_URL_AMD64}"
            ;;
        aarch64|arm64)
            asset_arch="arm64"
            url="${BACKHAUL_URL:-$BINARY_URL_ARM64}"
            ;;
        *)
            echo "Unsupported architecture: $(uname -m)"
            return 1
            ;;
    esac

    tmp="$INSTALL_DIR/backhaul.tar.gz"
    while true; do
        rm -f "$tmp"
        if [ -f "$url" ]; then
            cp "$url" "$tmp"
        else
            echo "Downloading Backhaul (${asset_arch}) from:"
            echo "  $url"
            attempt=0
            until curl -fSL --retry 3 --retry-delay 2 --connect-timeout 15 -o "$tmp" "$url"; do
                attempt=$((attempt + 1))
                if [ "$attempt" -ge 3 ]; then
                    break
                fi
                echo "Retrying download..."
                sleep 2
            done
        fi
        if [ -s "$tmp" ] && tar -tzf "$tmp" >/dev/null 2>&1; then
            break
        fi
        rm -f "$tmp"
        echo "Download failed or the file is not a valid .tar.gz (check disk space (df -h), DNS and GitHub access)."
        ask url "Paste another download URL or a local .tar.gz path (empty = cancel): "
        if [ -z "$url" ]; then
            return 1
        fi
    done

    if [ -f "$INSTALL_DIR/backhaul" ]; then
        cp -f "$INSTALL_DIR/backhaul" "$INSTALL_DIR/backhaul.bak" && had_backup=1
    fi

    if ! tar -xzf "$tmp" -C "$INSTALL_DIR"; then
        echo "Extraction failed."
        rm -f "$tmp"
        if [ "$had_backup" = "1" ]; then
            mv -f "$INSTALL_DIR/backhaul.bak" "$INSTALL_DIR/backhaul"
        fi
        return 1
    fi
    rm -f "$tmp"

    if [ ! -f "$INSTALL_DIR/backhaul" ]; then
        found_bin=$(find "$INSTALL_DIR" -maxdepth 2 -type f -name backhaul | head -n1)
        if [ -n "$found_bin" ]; then
            mv -f "$found_bin" "$INSTALL_DIR/backhaul"
        fi
    fi

    chmod +x "$INSTALL_DIR/backhaul" 2>/dev/null
    if ! "$INSTALL_DIR/backhaul" -v >/dev/null 2>&1; then
        echo "The extracted binary does not run on this machine (wrong architecture or archive layout)."
        if [ "$had_backup" = "1" ]; then
            mv -f "$INSTALL_DIR/backhaul.bak" "$INSTALL_DIR/backhaul"
            echo "Restored previous binary."
        fi
        return 1
    fi
    rm -f "$INSTALL_DIR/backhaul.bak"
    echo "Backhaul binary installed: $("$INSTALL_DIR/backhaul" -v 2>/dev/null | head -n1)"
    return 0
}

ensure_tls_cert_local() {
    # wss/wssmux/tls/tlsmux/quic/h2 use tls_cert/tls_key on the server side.
    if [ -s "$INSTALL_DIR/server.crt" ] && [ -s "$INSTALL_DIR/server.key" ]; then
        return 0
    fi
    ensure_cmds openssl || return 1
    echo "Generating self-signed TLS certificate for ${TRANSPORT}..."
    if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
            -keyout "$INSTALL_DIR/server.key" -out "$INSTALL_DIR/server.crt" \
            -days 3650 -subj "/CN=backhaul" >/dev/null 2>&1; then
        if ! openssl req -x509 -newkey rsa:2048 -nodes \
                -keyout "$INSTALL_DIR/server.key" -out "$INSTALL_DIR/server.crt" \
                -days 3650 -subj "/CN=backhaul" >/dev/null 2>&1; then
            echo "openssl could not generate the certificate."
            rm -f "$INSTALL_DIR/server.key" "$INSTALL_DIR/server.crt"
            return 1
        fi
    fi
    chmod 600 "$INSTALL_DIR/server.key"
    return 0
}

# ============================================================
# Unit / toml lookups
# ============================================================

list_backhaul_units() {
    local f
    for f in "$SYSTEMD_DIR"/backhaul-*.service; do
        [ -e "$f" ] && basename "$f"
    done
}

list_tunnel_units() {
    list_backhaul_units | grep -vE '^backhaul-(mtu|mss|watchdog)\.service$' || true
}

unit_toml() {
    local f="$SYSTEMD_DIR/$1"
    [ -f "$f" ] || return 0
    sed -n 's/^ExecStart=.*[[:space:]]-c[[:space:]]\{1,\}\([^[:space:]]\{1,\}\.toml\).*$/\1/p' "$f" | head -n1
}

delete_tunnel_unit() {
    local u="$1" toml
    toml=$(unit_toml "$u")
    systemctl disable --now "$u" >/dev/null 2>&1
    rm -f "$SYSTEMD_DIR/$u"
    [ -n "$toml" ] && rm -f "$toml"
    rm -f "$WATCHDOG_STATE_DIR/${u}".*
    systemctl daemon-reload
}

toml_str() {
    grep -E "^$2[[:space:]]*=" "$1" 2>/dev/null | head -n1 | cut -d'"' -f2
}

toml_bool() {
    grep -E "^$2[[:space:]]*=" "$1" 2>/dev/null | head -n1 | grep -qiE '=[[:space:]]*true'
}

toml_tunnel_port() {
    grep -E '^(bind_addr|remote_addr)[[:space:]]*=' "$1" 2>/dev/null | head -n1 | grep -oE '[0-9]+"$' | tr -d '"'
}

toml_family() {
    local addr
    addr=$(grep -E '^(bind_addr|remote_addr)[[:space:]]*=' "$1" 2>/dev/null | head -n1 | cut -d'"' -f2)
    if [[ "$addr" == \[* ]]; then echo 6; else echo 4; fi
}

toml_peer_host() {
    local addr host
    addr=$(toml_str "$1" remote_addr)
    host=${addr%:*}
    host=${host#\[}
    host=${host%\]}
    echo "$host"
}

unit_conn_count() {
    # number of established tunnel connections (or active UDP sockets for quic/kcp)
    local unit="$1" toml port pid tr
    toml=$(unit_toml "$unit")
    if [ -z "$toml" ] || [ ! -f "$toml" ]; then echo 0; return 0; fi
    port=$(toml_tunnel_port "$toml")
    if [ -z "$port" ]; then echo 0; return 0; fi
    tr=$(toml_str "$toml" transport)

    if transport_is_udp_tunnel "$tr"; then
        if grep -q '^\[server\]' "$toml"; then
            if ss -H -lun "( sport = :${port} )" 2>/dev/null | grep -q .; then
                echo "UDP"
            else
                echo 0
            fi
        else
            pid=$(systemctl show -p MainPID --value "$unit" 2>/dev/null)
            if [ -z "$pid" ] || [ "$pid" = "0" ]; then echo 0; return 0; fi
            ss -H -unp "( dport = :${port} )" 2>/dev/null | grep -c "pid=${pid},"
        fi
        return 0
    fi

    if grep -q '^\[server\]' "$toml"; then
        ss -H -tn state established "( sport = :${port} )" 2>/dev/null | grep -c .
    else
        pid=$(systemctl show -p MainPID --value "$unit" 2>/dev/null)
        if [ -z "$pid" ] || [ "$pid" = "0" ]; then echo 0; return 0; fi
        ss -H -tnp state established "( dport = :${port} )" 2>/dev/null | grep -c "pid=${pid},"
    fi
    return 0
}

# ---------- ports ----------

port_owner() {
    local proto="${2:-tcp}"
    if [ "$proto" = "udp" ]; then
        ss -H -lunp "( sport = :$1 )" 2>/dev/null | grep -oE 'users:\(\("[^"]+"' | head -n1 | sed 's/users:(("//; s/"$//'
    else
        ss -H -ltnp "( sport = :$1 )" 2>/dev/null | grep -oE 'users:\(\("[^"]+"' | head -n1 | sed 's/users:(("//; s/"$//'
    fi
}

ports_conflict_ok() {
    # ports_conflict_ok <tcp|udp|both> spec...
    local mode="$1" spec owner bad=0
    shift
    for spec in "$@"; do
        [[ "$spec" =~ ^[0-9]+$ ]] || continue
        if [ "$mode" = "tcp" ] || [ "$mode" = "both" ]; then
            if ss -H -ltn "( sport = :${spec} )" 2>/dev/null | grep -q .; then
                owner=$(port_owner "$spec" tcp)
                if [ "$owner" != "backhaul" ]; then
                    echo "  TCP port ${spec} is already in use by '${owner:-another program}'."
                    bad=1
                fi
            fi
        fi
        if [ "$mode" = "udp" ] || [ "$mode" = "both" ]; then
            if ss -H -lun "( sport = :${spec} )" 2>/dev/null | grep -q .; then
                owner=$(port_owner "$spec" udp)
                if [ "$owner" != "backhaul" ]; then
                    echo "  UDP port ${spec} is already in use by '${owner:-another program}'."
                    bad=1
                fi
            fi
        fi
    done
    if [ "$bad" = "1" ]; then
        echo "  Backhaul's server may fail to bind one of its ports."
        ask_yn "Continue anyway?" n
        return $?
    fi
    return 0
}

collect_reserved_ports() {
    local toml addr port e spec
    local -a out=()
    for toml in "$INSTALL_DIR"/*.toml; do
        [ -f "$toml" ] || continue
        grep -q '^\[server\]' "$toml" || continue
        addr=$(toml_str "$toml" bind_addr)
        port=${addr##*:}
        [[ "$port" =~ ^[0-9]+$ ]] && out+=("$port")
        while IFS= read -r e; do
            [ -n "$e" ] || continue
            spec=$(entry_local_spec "$e")
            [[ "$spec" =~ ^[0-9]+(-[0-9]+)?$ ]] && out+=("$spec")
        done < <(sed -n '/^ports = \[/,/^\]/p' "$toml" | grep -oE '"[^"]+"' | tr -d '"')
    done
    [ "${#out[@]}" -eq 0 ] && return 0
    printf '%s\n' "${out[@]}" | sort -u | paste -sd, -
}

collect_fw_rules() {
    # prints "<proto> <port-or-range>" lines (unique) for all [server] configs
    local toml tr addr port e spec
    local -a rules=()
    for toml in "$INSTALL_DIR"/*.toml; do
        [ -f "$toml" ] || continue
        grep -q '^\[server\]' "$toml" || continue
        tr=$(toml_str "$toml" transport)
        addr=$(toml_str "$toml" bind_addr)
        port=${addr##*:}
        if [[ "$port" =~ ^[0-9]+$ ]]; then
            transport_uses_tcp_port "$tr" && rules+=("tcp $port")
            transport_uses_udp_port "$tr" && rules+=("udp $port")
        fi
        while IFS= read -r e; do
            [ -n "$e" ] || continue
            spec=$(entry_local_spec "$e")
            [[ "$spec" =~ ^[0-9]+(-[0-9]+)?$ ]] || continue
            if [ "$tr" = "udp" ]; then
                rules+=("udp $spec")
            else
                rules+=("tcp $spec")
                if toml_bool "$toml" accept_udp; then
                    rules+=("udp $spec")
                fi
            fi
        done < <(sed -n '/^ports = \[/,/^\]/p' "$toml" | grep -oE '"[^"]+"' | tr -d '"')
    done
    [ "${#rules[@]}" -eq 0 ] && return 0
    printf '%s\n' "${rules[@]}" | sort -u
}

update_reserved_ports() {
    local ours cur merged conf="${SYSCTL_DIR}/96-backhaul-reserved.conf"
    ours=$(collect_reserved_ports)
    if [ -z "$ours" ]; then
        rm -f "$conf"
        return 0
    fi
    cur=$(sysctl -n net.ipv4.ip_local_reserved_ports 2>/dev/null)
    merged=$(printf '%s\n' "${cur}${cur:+,}${ours}" | tr ',' '\n' | grep -v '^$' | sort -u | paste -sd, -)
    sysctl -w "net.ipv4.ip_local_reserved_ports=${merged}" >/dev/null 2>&1 || return 1
    echo "net.ipv4.ip_local_reserved_ports=${merged}" > "$conf"
    return 0
}

ipv6_sysctls() {
    local conf="${SYSCTL_DIR}/98-backhaul-ipv6.conf" iface ifc
    iface=$(detect_default_iface)
    sysctl -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null 2>&1
    sysctl -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1
    sysctl -w net.ipv6.bindv6only=0 >/dev/null 2>&1
    sysctl -w net.ipv6.conf.all.use_tempaddr=0 >/dev/null 2>&1
    sysctl -w net.ipv6.conf.default.use_tempaddr=0 >/dev/null 2>&1
    sysctl -w "net.ipv6.conf.${iface}.use_tempaddr=0" >/dev/null 2>&1
    cat > "$conf" << EOF
-net.ipv6.conf.all.disable_ipv6=0
-net.ipv6.conf.default.disable_ipv6=0
-net.ipv6.bindv6only=0
-net.ipv6.conf.all.use_tempaddr=0
-net.ipv6.conf.default.use_tempaddr=0
-net.ipv6.conf.${iface}.use_tempaddr=0
EOF
    for ifc in $(ip -o link show up 2>/dev/null | awk -F': ' '$2!="lo"{print $2}' | cut -d@ -f1); do
        if ip -6 addr show dev "$ifc" scope global 2>/dev/null | grep -q "inet6"; then
            sysctl -w "net.ipv6.conf.${ifc}.use_tempaddr=0" >/dev/null 2>&1
            echo "net.ipv6.conf.${ifc}.use_tempaddr=0" >> "$conf"
        fi
    done
}

prepare_ipv6() {
    ipv6_sysctls
    if has_global_ipv6; then
        return 0
    fi
    echo "Warning: no global (public) IPv6 address was detected on this server."
    echo "         An IPv6 tunnel will not work until the server gets an IPv6 address."
    if ask_yn "Continue with IPv6 anyway?" n; then
        return 0
    fi
    return 1
}

ask_ip_version() {
    local prompt="$1" c
    echo ""
    echo "$prompt"
    echo "  1) IPv4"
    echo "  2) IPv6"
    ask c "Enter choice [1-2] (default 1): " "1"
    case "$c" in
        2) IP_MODE=6 ;;
        *) IP_MODE=4 ;;
    esac
}

# ============================================================
# Connectivity diagnostics
# ============================================================

check_listener() {
    # check_listener <port> <4|6> [transport]
    local port="$1" mode="$2" tr="${3:-tcp}" addrs ok=1
    if transport_uses_tcp_port "$tr"; then
        addrs=$(ss -H -ltn "( sport = :${port} )" 2>/dev/null | awk '{print $4}' | paste -sd' ' -)
        if [ -z "$addrs" ]; then
            echo "  Warning: nothing is listening on TCP tunnel port ${port}."
            ok=0
        else
            echo "  Listening TCP: ${addrs}"
            if [ "$mode" = "6" ] && ! echo "$addrs" | grep -qE '(^| )(\[::\]|\*):'; then
                echo "  Warning: IPv6 mode, but TCP port is not listening on [::] / *."
                ok=0
            fi
        fi
    fi
    if transport_uses_udp_port "$tr"; then
        addrs=$(ss -H -lun "( sport = :${port} )" 2>/dev/null | awk '{print $4}' | paste -sd' ' -)
        if [ -z "$addrs" ]; then
            echo "  Warning: nothing is listening on UDP tunnel port ${port}."
            ok=0
        else
            echo "  Listening UDP: ${addrs}"
            if [ "$mode" = "6" ] && ! echo "$addrs" | grep -qE '(^| )(\[::\]|\*):'; then
                echo "  Warning: IPv6 mode, but UDP port is not listening on [::] / *."
                ok=0
            fi
        fi
    fi
    [ "$ok" = "1" ]
}

diagnose_connect() {
    local host="$1" port="$2" r="${3:-}" p res fam other_open=0 summary=""
    [[ "$host" == *:* ]] && fam=6 || fam=4
    echo ""
    echo "--- Connectivity test to $(format_hostport "$host" "$port") ---"
    if ping_ok "$host" 3 2; then echo "  ping (ICMP)            : reply"; else echo "  ping (ICMP)            : no reply"; fi
    [ -n "$r" ] || r=$(tcp_probe "$host" "$port" 6)
    echo "  TCP ${port} (tunnel port) : ${r}"
    if [ "$r" != "OPEN" ]; then
        for p in 22 443 80; do
            [ "$p" = "$port" ] && continue
            res=$(tcp_probe "$host" "$p" 4)
            summary="${summary} ${p}=${res}"
            [ "$res" = "OPEN" ] && other_open=1
        done
        echo "  other TCP ports        :${summary}"
    fi
    case "$r" in
        OPEN)
            echo "  => The TCP handshake works: the network path is fine."
            echo "     If the tunnel still shows 0 connections: token / transport mismatch between the two"
            echo "     .toml files, or the service on the Iran side stopped. Check: journalctl -u <service> -n 30"
            ;;
        REFUSED)
            echo "  => The host answered with a reset: it is reachable, but NOTHING LISTENS on port ${port}"
            echo "     for IPv${fam}. On the Iran server: menu 9."
            ;;
        UNREACH)
            echo "  => No route: this server has no working IPv${fam} path to that address."
            ;;
        TIMEOUT|FAIL)
            echo "  => The SYN gets NO answer. Ping working only proves ICMP passes; TCP is being dropped."
            if [ "$other_open" = "1" ]; then
                echo "     Other TCP ports answer, only port ${port} does not -> port-specific block."
                echo "     Fix: open ${port}/tcp on the Iran server (menu 9) AND in the provider panel / cloud firewall."
            else
                echo "     No TCP port answers over IPv${fam} while ping works -> upstream filtering or host firewall."
                echo "     Try IPv4, a UDP transport (quic/kcp), or ask the provider to allow inbound IPv${fam}."
            fi
            echo "     Then re-check with menu 9 (IPv6 check + repair) on the Iran server."
            ;;
    esac
    echo ""
}

fw_active() {
    ip6tables -S BACKHAUL_FW >/dev/null 2>&1 || iptables -S BACKHAUL_FW >/dev/null 2>&1
}

# ============================================================
# Firewall opening (Iran side, TCP and UDP)
# ============================================================

open_fw_managers() {
    local proto spec r
    local -a rules=()
    mapfile -t rules < <(collect_fw_rules)
    [ "${#rules[@]}" -gt 0 ] || return 0

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
        for r in "${rules[@]}"; do
            read -r proto spec <<< "$r"
            if ! ufw status 2>/dev/null | grep -qE "^${spec/-/:}/${proto}[[:space:]]"; then
                if ufw allow "${spec/-/:}/${proto}" >/dev/null 2>&1; then
                    grep -qxF "ufw ${spec} ${proto}" "$FW_ADDED_LIST" 2>/dev/null || echo "ufw ${spec} ${proto}" >> "$FW_ADDED_LIST"
                fi
            fi
        done
        echo "ufw: allowed ${rules[*]}."
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        for r in "${rules[@]}"; do
            read -r proto spec <<< "$r"
            if ! firewall-cmd -q --query-port="${spec}/${proto}" 2>/dev/null; then
                firewall-cmd -q --permanent --add-port="${spec}/${proto}" >/dev/null 2>&1
                firewall-cmd -q --add-port="${spec}/${proto}" >/dev/null 2>&1
                grep -qxF "firewalld ${spec} ${proto}" "$FW_ADDED_LIST" 2>/dev/null || echo "firewalld ${spec} ${proto}" >> "$FW_ADDED_LIST"
            fi
        done
        echo "firewalld: allowed ${rules[*]}."
    fi
    return 0
}

close_fw_managers() {
    local kind spec proto
    [ -f "$FW_ADDED_LIST" ] || return 0
    while read -r kind spec proto; do
        proto="${proto:-tcp}"
        case "$kind" in
            ufw) ufw --force delete allow "${spec/-/:}/${proto}" >/dev/null 2>&1 ;;
            firewalld)
                firewall-cmd -q --permanent --remove-port="${spec}/${proto}" >/dev/null 2>&1
                firewall-cmd -q --remove-port="${spec}/${proto}" >/dev/null 2>&1 ;;
        esac
    done < "$FW_ADDED_LIST"
    rm -f "$FW_ADDED_LIST"
}

# ============================================================
# Path MTU / MSS + Firewall ACCEPT chain (TCP and UDP)
# ============================================================

mss_load_env() {
    MSS_V6=$DEFAULT_MSS_V6
    MSS_V4=$DEFAULT_MSS_V4
    MSS_ON=1
    FW_OPEN=1
    MSS_INBOUND=1
    # shellcheck disable=SC1090
    [ -f "$MSS_ENV" ] && . "$MSS_ENV"
}

mss_save_env() {
    mkdir -p "$INSTALL_DIR"
    cat > "$MSS_ENV" << EOF
MSS_V6=${MSS_V6}
MSS_V4=${MSS_V4}
MSS_ON=${MSS_ON}
FW_OPEN=${FW_OPEN}
MSS_INBOUND=${MSS_INBOUND}
EOF
}

mss_from_mtu() {
    local mtu="$1" fam="$2"
    [ "$mtu" -gt "$MTU_CAP" ] && mtu=$MTU_CAP
    if [ "$fam" = "6" ]; then
        [ "$mtu" -lt 1280 ] && mtu=1280
        echo $((mtu - 60))
    else
        echo $((mtu - 40))
    fi
}

pingdf() {
    run_ping "$1" -n -c 3 -i 0.3 -W 2 -M 'do' -s "$2" >/dev/null 2>&1
}

probe_pmtu() {
    local host="$1" hdr lo hi mid best l h dev
    if [[ "$host" == *:* ]]; then hdr=48; lo=1280; else hdr=28; lo=1200; fi
    hi=1500
    dev=$(ip route get "$host" 2>/dev/null | grep -oE 'dev [^ ]+' | head -n1 | awk '{print $2}')
    if [ -n "$dev" ] && [ -r "/sys/class/net/$dev/mtu" ]; then
        l=$(cat "/sys/class/net/$dev/mtu")
        [[ "$l" =~ ^[0-9]+$ ]] && [ "$l" -lt "$hi" ] && hi=$l
    fi
    run_ping "$host" -n -c 2 -W 2 -s 56 >/dev/null 2>&1 || return 1
    pingdf "$host" $((lo - hdr)) || return 1
    if [ "$hi" -le "$lo" ]; then echo "$lo"; return 0; fi
    if pingdf "$host" $((hi - hdr)); then echo "$hi"; return 0; fi
    best=$lo
    l=$((lo + 1))
    h=$((hi - 1))
    while [ "$l" -le "$h" ]; do
        mid=$(( (l + h) / 2 ))
        if pingdf "$host" $((mid - hdr)); then
            best=$mid
            l=$((mid + 1))
        else
            h=$((mid - 1))
        fi
    done
    echo "$best"
}

write_mss_script() {
    mkdir -p "$INSTALL_DIR"
    cat > "$MSS_SCRIPT" << 'MSSEOF'
#!/bin/bash
# Backhaul network rules (TCP MSS clamp + TCP/UDP firewall ACCEPT). Rebuilt from *.toml on every run.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHAIN="BACKHAUL_MSS"
ICMP_CHAIN="BACKHAUL_ICMP"
FW_CHAIN="BACKHAUL_FW"
MSS_V6=1220
MSS_V4=1360
MSS_ON=1
FW_OPEN=1
MSS_INBOUND=1
# shellcheck disable=SC1091
[ -f "$DIR/mss.env" ] && . "$DIR/mss.env"

WAIT4=""
WAIT6=""
SERVER_TCP_PORTS=()
INBOUND_TCP_SPECS=()
ALLOW_TCP_SPECS=()
ALLOW_UDP_SPECS=()
CLIENT_TCP_PEERS=()

have_ipt() {
    if [ "$1" = 6 ]; then command -v ip6tables >/dev/null 2>&1; else command -v iptables >/dev/null 2>&1; fi
}

init_wait() {
    local f bin w
    for f in 4 6; do
        have_ipt "$f" || continue
        bin=iptables
        [ "$f" = 6 ] && bin=ip6tables
        w=""
        if "$bin" -w 10 -S >/dev/null 2>&1; then
            w="-w 10"
        elif "$bin" -w -S >/dev/null 2>&1; then
            w="-w"
        fi
        if [ "$f" = 4 ]; then WAIT4="$w"; else WAIT6="$w"; fi
    done
}

ipt() {
    local fam="$1"
    shift
    # shellcheck disable=SC2086
    if [ "$fam" = 6 ]; then ip6tables $WAIT6 "$@"; else iptables $WAIT4 "$@"; fi
}

del_chain() {
    local fam="$1" table="$2" chain="$3" parent="$4"
    while ipt "$fam" -t "$table" -D "$parent" -j "$chain" 2>/dev/null; do :; done
    ipt "$fam" -t "$table" -F "$chain" 2>/dev/null
    ipt "$fam" -t "$table" -X "$chain" 2>/dev/null
}

parse_tomls() {
    local toml tr addr port host e l acc_udp
    for toml in "$DIR"/*.toml; do
        [ -f "$toml" ] || continue
        tr=$(grep -E '^transport[[:space:]]*=' "$toml" | head -n1 | cut -d'"' -f2)
        if grep -q '^\[server\]' "$toml"; then
            addr=$(grep -E '^bind_addr[[:space:]]*=' "$toml" | head -n1 | cut -d'"' -f2)
            port=${addr##*:}
            if [[ "$port" =~ ^[0-9]+$ ]]; then
                case "$tr" in
                    quic|kcp)
                        ALLOW_UDP_SPECS+=("$port")
                        ;;
                    udp)
                        ALLOW_TCP_SPECS+=("$port")
                        ALLOW_UDP_SPECS+=("$port")
                        SERVER_TCP_PORTS+=("$port")
                        ;;
                    *)
                        ALLOW_TCP_SPECS+=("$port")
                        SERVER_TCP_PORTS+=("$port")
                        ;;
                esac
            fi
            acc_udp=0
            grep -qiE '^accept_udp[[:space:]]*=[[:space:]]*true' "$toml" && acc_udp=1
            while IFS= read -r e; do
                [ -n "$e" ] || continue
                l="${e%%=*}"
                if [[ "$l" =~ ^\[[0-9a-fA-F:]+\]:(.+)$ ]]; then
                    l="${BASH_REMATCH[1]}"
                elif [[ "$l" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:(.+)$ ]]; then
                    l="${BASH_REMATCH[2]}"
                else
                    l="${l%%:*}"
                fi
                [[ "$l" =~ ^[0-9]+(-[0-9]+)?$ ]] || continue
                if [ "$tr" = "udp" ]; then
                    ALLOW_UDP_SPECS+=("$l")
                else
                    ALLOW_TCP_SPECS+=("$l")
                    INBOUND_TCP_SPECS+=("$l")
                    [ "$acc_udp" = "1" ] && ALLOW_UDP_SPECS+=("$l")
                fi
            done < <(sed -n '/^ports = \[/,/^\]/p' "$toml" | grep -oE '"[^"]+"' | tr -d '"')
        elif grep -q '^\[client\]' "$toml"; then
            case "$tr" in quic|kcp) continue ;; esac
            addr=$(grep -E '^remote_addr[[:space:]]*=' "$toml" | head -n1 | cut -d'"' -f2)
            port=${addr##*:}
            host=${addr%:*}
            host=${host#\[}
            host=${host%\]}
            if [[ "$port" =~ ^[0-9]+$ ]] && [ -n "$host" ]; then
                CLIENT_TCP_PEERS+=("$host $port")
            fi
        fi
    done
}

remove_rules() {
    local fam
    for fam in 6 4; do
        have_ipt "$fam" || continue
        del_chain "$fam" mangle "$CHAIN" OUTPUT
        del_chain "$fam" filter "$ICMP_CHAIN" INPUT
        del_chain "$fam" filter "$FW_CHAIN" INPUT
    done
}

apply() {
    local fam mss p peer host port hfam spec rc=0 done_any=0 seen
    local -a clamp_specs=()
    parse_tomls
    init_wait
    if [ "${#ALLOW_TCP_SPECS[@]}" -eq 0 ] && [ "${#ALLOW_UDP_SPECS[@]}" -eq 0 ] && [ "${#CLIENT_TCP_PEERS[@]}" -eq 0 ]; then
        remove_rules
        echo "No tunnel configs in $DIR — nothing to apply."
        return 0
    fi
    if [ "$MSS_ON" != 1 ] && { [ "$FW_OPEN" != 1 ] || { [ "${#ALLOW_TCP_SPECS[@]}" -eq 0 ] && [ "${#ALLOW_UDP_SPECS[@]}" -eq 0 ]; }; }; then
        remove_rules
        echo "MSS clamp and firewall rules are both off — nothing to apply."
        return 0
    fi
    for fam in 6 4; do
        if ! have_ipt "$fam"; then
            echo "IPv$fam: iptables binary not found — skipped."
            continue
        fi

        # ---- firewall ACCEPT chain (filter/INPUT, TCP + UDP) ----
        if [ "$FW_OPEN" = 1 ] && { [ "${#ALLOW_TCP_SPECS[@]}" -gt 0 ] || [ "${#ALLOW_UDP_SPECS[@]}" -gt 0 ]; }; then
            ipt "$fam" -N "$FW_CHAIN" 2>/dev/null
            if ipt "$fam" -F "$FW_CHAIN" 2>/dev/null; then
                seen=" "
                for spec in "${ALLOW_TCP_SPECS[@]}"; do
                    case "$seen" in *" tcp:$spec "*) continue ;; esac
                    seen="${seen}tcp:${spec} "
                    ipt "$fam" -A "$FW_CHAIN" -p tcp --dport "${spec/-/:}" -j ACCEPT || rc=1
                done
                for spec in "${ALLOW_UDP_SPECS[@]}"; do
                    case "$seen" in *" udp:$spec "*) continue ;; esac
                    seen="${seen}udp:${spec} "
                    ipt "$fam" -A "$FW_CHAIN" -p udp --dport "${spec/-/:}" -j ACCEPT || rc=1
                done
                ipt "$fam" -C INPUT -j "$FW_CHAIN" 2>/dev/null || ipt "$fam" -I INPUT 1 -j "$FW_CHAIN" || rc=1
                echo "IPv$fam: firewall ACCEPT active (TCP: ${ALLOW_TCP_SPECS[*]:-none} | UDP: ${ALLOW_UDP_SPECS[*]:-none})"
                done_any=1
            else
                echo "IPv$fam: filter table not usable here — firewall rules skipped."
                rc=1
            fi
        else
            del_chain "$fam" filter "$FW_CHAIN" INPUT
        fi

        # ---- MSS clamp (mangle/OUTPUT) ----
        if [ "$MSS_ON" != 1 ]; then
            del_chain "$fam" mangle "$CHAIN" OUTPUT
            del_chain "$fam" filter "$ICMP_CHAIN" INPUT
            continue
        fi
        if ! ipt "$fam" -t mangle -S >/dev/null 2>&1; then
            echo "IPv$fam: netfilter mangle table not usable here — MSS clamp skipped."
            continue
        fi
        if [ "$fam" = 6 ]; then mss=$MSS_V6; else mss=$MSS_V4; fi

        ipt "$fam" -t mangle -N "$CHAIN" 2>/dev/null
        if ! ipt "$fam" -t mangle -F "$CHAIN"; then
            rc=1
            continue
        fi
        ipt "$fam" -t mangle -C OUTPUT -j "$CHAIN" 2>/dev/null || ipt "$fam" -t mangle -I OUTPUT 1 -j "$CHAIN" || rc=1

        clamp_specs=("${SERVER_TCP_PORTS[@]}")
        [ "$MSS_INBOUND" = 1 ] && clamp_specs+=("${INBOUND_TCP_SPECS[@]}")
        seen=" "
        for p in "${clamp_specs[@]}"; do
            case "$seen" in *" $p "*) continue ;; esac
            seen="${seen}${p} "
            ipt "$fam" -t mangle -A "$CHAIN" -p tcp --sport "${p/-/:}" --tcp-flags SYN,RST SYN \
                -j TCPMSS --set-mss "$mss" || rc=1
        done
        for peer in "${CLIENT_TCP_PEERS[@]}"; do
            read -r host port <<< "$peer"
            if [[ "$host" == *:* ]]; then hfam=6; else hfam=4; fi
            [ "$hfam" = "$fam" ] || continue
            ipt "$fam" -t mangle -A "$CHAIN" -p tcp -d "$host" --dport "$port" --tcp-flags SYN,RST SYN \
                -j TCPMSS --set-mss "$mss" || rc=1
        done

        ipt "$fam" -N "$ICMP_CHAIN" 2>/dev/null
        ipt "$fam" -F "$ICMP_CHAIN" 2>/dev/null
        if [ "$fam" = 6 ]; then
            ipt 6 -A "$ICMP_CHAIN" -p icmpv6 --icmpv6-type packet-too-big -j ACCEPT 2>/dev/null
        else
            ipt 4 -A "$ICMP_CHAIN" -p icmp --icmp-type fragmentation-needed -j ACCEPT 2>/dev/null
        fi
        ipt "$fam" -C INPUT -j "$ICMP_CHAIN" 2>/dev/null || ipt "$fam" -I INPUT 1 -j "$ICMP_CHAIN" 2>/dev/null

        echo "IPv$fam: MSS clamp active (MSS $mss)."
        done_any=1
    done
    [ "$done_any" = 1 ] || rc=1
    return $rc
}

status() {
    local fam
    init_wait
    for fam in 6 4; do
        have_ipt "$fam" || continue
        echo "--- IPv$fam  mangle/OUTPUT -> $CHAIN ---"
        ipt "$fam" -t mangle -L "$CHAIN" -n -v 2>&1 | sed 's/^/  /'
        echo "--- IPv$fam  filter/INPUT -> $FW_CHAIN ---"
        ipt "$fam" -L "$FW_CHAIN" -n -v 2>&1 | sed 's/^/  /'
    done
}

case "${1:-apply}" in
    apply)  apply ;;
    remove) init_wait; remove_rules; echo "Backhaul MSS / firewall rules removed." ;;
    status) status ;;
    *) echo "usage: $0 apply|remove|status"; exit 2 ;;
esac
MSSEOF
    chmod +x "$MSS_SCRIPT"
}

write_mss_unit() {
    cat > "$SYSTEMD_DIR/backhaul-mss.service" << EOF
[Unit]
Description=Backhaul network rules (TCP MSS clamp + TCP/UDP firewall ACCEPT)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash ${MSS_SCRIPT} apply
ExecStop=/bin/bash ${MSS_SCRIPT} remove

[Install]
WantedBy=multi-user.target
EOF
}

mss_refresh() {
    [ -f "$MSS_SCRIPT" ] && bash "$MSS_SCRIPT" apply >/dev/null 2>&1
    return 0
}

refresh_net_rules() {
    mss_load_env
    mss_refresh
    if [ "$FW_OPEN" = "1" ] && [ -f "$MSS_SCRIPT" ]; then
        open_fw_managers >/dev/null
    fi
    return 0
}

mss_active() {
    ip6tables -t mangle -S BACKHAUL_MSS 2>/dev/null | grep -q TCPMSS \
        || iptables -t mangle -S BACKHAUL_MSS 2>/dev/null | grep -q TCPMSS
}

sync_toml_mss() {
    local toml tr fam val changed=1
    mss_load_env
    for toml in "$INSTALL_DIR"/*.toml; do
        [ -f "$toml" ] || continue
        tr=$(toml_str "$toml" transport)
        transport_uses_mss "$tr" || continue
        fam=$(toml_family "$toml")
        if [ "$fam" = "6" ]; then val=$MSS_V6; else val=$MSS_V4; fi
        if grep -qE '^mss[[:space:]]*=' "$toml"; then
            sed -i -E "s/^mss[[:space:]]*=.*/mss = ${val}/" "$toml"
        else
            sed -i -E "/^transport[[:space:]]*=/a mss = ${val}" "$toml"
        fi
        changed=0
    done
    return $changed
}

setup_net_rules() {
    ensure_cmds iptables ip6tables >/dev/null 2>&1
    write_mss_script
    write_mss_unit
    mss_save_env
    if [ "$MSS_ON" = "1" ]; then
        sysctl -w net.ipv4.tcp_mtu_probing=1 >/dev/null 2>&1
        echo "net.ipv4.tcp_mtu_probing=1" > "${SYSCTL_DIR}/97-backhaul-mtu.conf"
    fi
    systemctl daemon-reload >/dev/null 2>&1
    systemctl enable backhaul-mss.service >/dev/null 2>&1
    echo ""
    echo "=== Network rules (MSS / path-MTU protection + TCP/UDP firewall ACCEPT) ==="
    if bash "$MSS_SCRIPT" apply; then
        [ "$MSS_ON" = "1" ] && echo "Done: tunnel connections use safe segments (survives reboot via backhaul-mss.service)."
    else
        warn "some iptables rules could not be installed on this host."
        if [ "$MSS_ON" = "1" ]; then
            echo "         Falling back to tcp_mtu_probing=2."
            sysctl -w net.ipv4.tcp_mtu_probing=2 >/dev/null 2>&1
            echo "net.ipv4.tcp_mtu_probing=2" > "${SYSCTL_DIR}/97-backhaul-mtu.conf"
        fi
    fi
    if [ "$FW_OPEN" = "1" ]; then
        open_fw_managers
    fi
    return 0
}

setup_mss_protection() {
    MSS_ON=1
    setup_net_rules
}

peer_list() {
    local u toml peer p t tp
    local -a peers=()
    for u in $(list_tunnel_units); do
        toml=$(unit_toml "$u")
        [ -f "$toml" ] || continue
        if grep -q '^\[client\]' "$toml"; then
            peer=$(toml_peer_host "$toml")
            [ -n "$peer" ] && peers+=("$peer")
        fi
    done
    if [ "${#peers[@]}" -eq 0 ]; then
        for t in "$INSTALL_DIR"/*.toml; do
            [ -f "$t" ] && grep -q '^\[server\]' "$t" || continue
            tp=$(toml_tunnel_port "$t")
            [ -n "$tp" ] || continue
            while IFS= read -r p; do
                p=${p%:*}
                p=${p#\[}
                p=${p%\]}
                p=${p#::ffff:}
                [ -n "$p" ] && peers+=("$p")
            done < <(ss -H -tn state established "( sport = :${tp} )" 2>/dev/null | awk '{print $4}')
        done
        if [ "${#peers[@]}" -gt 0 ]; then
            mapfile -t peers < <(printf '%s\n' "${peers[@]}" | sort -u)
            echo "(other end taken from the established tunnel connections: ${peers[*]})" >&2
        fi
    fi
    if [ "${#peers[@]}" -eq 0 ] && [ "${PEER_NOASK:-0}" != "1" ]; then
        ask p "IPv4/IPv6 address of the OTHER server to test against (Enter = skip): " >&2
        p=$(clean_ip_input "$p")
        [ -n "$p" ] && peers+=("$p")
    fi
    [ "${#peers[@]}" -gt 0 ] && printf '%s\n' "${peers[@]}"
    return 0
}

detect_and_apply_mss() {
    local peer pm m fam best6="" best4=""
    ensure_cmds ping ip >/dev/null 2>&1
    while IFS= read -r peer; do
        [ -n "$peer" ] || continue
        echo "Probing path MTU to ${peer} (up to ~30s)..."
        pm=$(probe_pmtu "$peer")
        if [ -z "$pm" ]; then
            echo "  could not measure (no ICMP echo reply) — skipped."
            continue
        fi
        if [[ "$peer" == *:* ]]; then fam=6; else fam=4; fi
        m=$(mss_from_mtu "$pm" "$fam")
        echo "  path MTU ${pm}  ->  MSS ${m}"
        if [ "$fam" = "6" ]; then
            if [ -z "$best6" ] || [ "$m" -lt "$best6" ]; then best6=$m; fi
        else
            if [ -z "$best4" ] || [ "$m" -lt "$best4" ]; then best4=$m; fi
        fi
    done < <(peer_list)
    if [ -z "$best6" ] && [ -z "$best4" ]; then
        echo "Nothing could be measured — MSS left unchanged."
        return 0
    fi
    mss_load_env
    [ -n "$best6" ] && MSS_V6=$best6
    [ -n "$best4" ] && MSS_V4=$best4
    setup_mss_protection
    sync_toml_mss && echo "tcp/tcpmux/tls/tlsmux configs updated — restart those services (menu 4) to use the new mss."
}

# ============================================================
# IPv6 check + repair  (menu 9; runs automatically after an IPv6 install)
# ============================================================

ipv6_repair() {
    local auto="${1:-}" iface stable temps u toml host port tr r src found_srv=0 found_cli=0 bind lport rt
    ensure_cmds ip ss ping >/dev/null 2>&1
    [ "$auto" = "auto" ] && PEER_NOASK=1
    iface=$(detect_default_iface)
    echo ""
    echo "=== IPv6 check / repair ==="

    ipv6_sysctls
    echo "[1] Kernel: IPv6 enabled, dual-stack listeners, stable source address (use_tempaddr=0) — applied and saved."

    stable=$(list_stable_ipv6 | paste -sd' ' -)
    temps=$(ip -6 -o addr show scope global 2>/dev/null | grep -c 'temporary')
    if [ -z "$stable" ]; then
        echo "[2] PROBLEM: no stable global IPv6 address on ${iface}. An IPv6 tunnel cannot work here:"
        echo "    ask the provider to enable IPv6, or use IPv4 for this tunnel."
    else
        echo "[2] Stable global IPv6 on ${iface}: ${stable}"
        [ "${temps:-0}" -gt 0 ] && echo "    (${temps} temporary address(es) exist — they are no longer preferred as the source address.)"
        echo "    Give the Kharej side one of the STABLE addresses above (not a temporary one)."
    fi
    rt=$(ip -6 route show default 2>/dev/null | head -n1)
    if [ -z "$rt" ]; then
        echo "    PROBLEM: no IPv6 default route — this server cannot reach any IPv6 destination."
    else
        echo "    default route: ${rt}"
    fi

    for toml in "$INSTALL_DIR"/*.toml; do
        [ -f "$toml" ] || continue
        grep -q '^\[server\]' "$toml" || continue
        found_srv=1
        tr=$(toml_str "$toml" transport)
        bind=$(toml_str "$toml" bind_addr)
        lport=${bind##*:}
        echo "[3] Iran: $(basename "$toml")  (${tr})  bind ${bind}"
        if [ "$(toml_family "$toml")" = "6" ]; then
            if check_listener "$lport" 6 "$tr"; then echo "    listener OK (IPv6, dual-stack)"; fi
        else
            echo "    This tunnel is IPv4 (bind ${bind}): an IPv6 Kharej client cannot use it."
        fi
    done
    if [ "$found_srv" = "1" ]; then
        mss_load_env
        FW_OPEN=1
        if [ "$auto" = "auto" ] && fw_active; then
            echo "    firewall ACCEPT chain (IPv4 + IPv6): present"
        else
            setup_net_rules
        fi
        if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active' \
            && grep -qiE '^IPV6=no' /etc/default/ufw 2>/dev/null; then
            echo "    note: ufw has IPV6=no (it ignores IPv6). The ip6tables ACCEPT chain covers it anyway."
        fi
        echo "    A firewall in the PROVIDER panel must allow the same port(s) (TCP/UDP) for IPv6."
    fi

    for u in $(list_tunnel_units); do
        toml=$(unit_toml "$u")
        [ -n "$toml" ] && [ -f "$toml" ] || continue
        grep -q '^\[client\]' "$toml" || continue
        host=$(toml_peer_host "$toml")
        [[ "$host" == *:* ]] || continue
        port=$(toml_tunnel_port "$toml")
        tr=$(toml_str "$toml" transport)
        found_cli=1
        src=$(ip -6 route get "$host" 2>/dev/null | grep -oE 'src [0-9a-fA-F:]+' | awk '{print $2}' | head -n1)
        echo "[4] Kharej: ${u} (${tr})  ->  $(format_hostport "$host" "$port")"
        echo "    outgoing source address: ${src:-unknown}"
        if [ -n "$src" ] && ip -6 -o addr show 2>/dev/null | grep -F " ${src}/" | grep -q 'temporary'; then
            echo "    WARNING: the source is a TEMPORARY address — restart the tunnel after this repair."
        fi
        if transport_is_udp_tunnel "$tr"; then
            echo "    UDP transport (${tr}) — skipping TCP probe | active UDP sockets: $(unit_conn_count "$u")"
        else
            r=$(tcp_probe "$host" "$port" 6)
            echo "    TCP to the Iran tunnel port: ${r}   |   tunnel connections now: $(unit_conn_count "$u")"
            if [ "$r" != "OPEN" ]; then
                diagnose_connect "$host" "$port" "$r"
            fi
        fi
    done

    if [ "$found_srv" = "0" ] && [ "$found_cli" = "0" ]; then
        echo "[3/4] No IPv6 tunnel config found on this machine (only the kernel part above was applied)."
        PEER_NOASK=0
        return 0
    fi

    echo "[5] MSS / path MTU"
    if [ "$auto" = "auto" ] || ask_yn "Measure the real path MTU to the other server and set the MSS now?" y; then
        detect_and_apply_mss
    fi

    if [ "$auto" != "auto" ] && ask_yn "Restart the tunnel service(s) now to apply everything?" y; then
        for u in $(list_tunnel_units); do
            rm -f "$WATCHDOG_STATE_DIR/${u}.paused"
            systemctl restart "$u" >/dev/null 2>&1 && echo "  restarted $u" || echo "  restart failed: $u"
        done
        echo "  Give it ~10 s, then check menu 2."
    fi
    PEER_NOASK=0
    return 0
}

# ============================================================
# Watchdog (TCP + UDP aware, exponential back-off)
# ============================================================

setup_watchdog() {
    echo ""
    echo "=== Installing Watchdog ==="
    mkdir -p "$WATCHDOG_STATE_DIR"

    cat > "$WATCHDOG_SCRIPT" << 'WDEOF'
#!/bin/bash
# Backhaul watchdog — runs every 10s via backhaul-watchdog.timer (TCP & UDP transport aware)
INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="$INSTALL_DIR/watchdog-state"
LOG_FILE="$INSTALL_DIR/watchdog.log"
SYSTEMD_DIR="/etc/systemd/system"
BASE_IDLE=30
MAX_IDLE=600

mkdir -p "$STATE_DIR"

if [ -f "$LOG_FILE" ] && [ "$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    tail -n 500 "$LOG_FILE" > "$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
fi

log() { echo "$(date '+%F %T') $*" >> "$LOG_FILE"; }

for unit_file in "$SYSTEMD_DIR"/backhaul-*.service; do
    [ -e "$unit_file" ] || continue
    unit=$(basename "$unit_file")
    case "$unit" in
        backhaul-mtu.service|backhaul-mss.service|backhaul-watchdog.service) continue ;;
    esac
    [ -e "$STATE_DIR/${unit}.paused" ] && continue
    systemctl is-enabled --quiet "$unit" 2>/dev/null || continue

    now=$(date +%s)
    state_file="$STATE_DIR/${unit}.state"
    last_ok=""
    fails=""
    [ -f "$state_file" ] && read -r last_ok fails < "$state_file"
    last_ok=${last_ok:-$now}
    fails=${fails:-0}

    if ! systemctl is-active --quiet "$unit"; then
        systemctl reset-failed "$unit" 2>/dev/null
        systemctl restart "$unit" 2>/dev/null
        log "restarted $unit (service was inactive)"
        echo "$now $fails" > "$state_file"
        continue
    fi

    toml=$(sed -n 's/^ExecStart=.*[[:space:]]-c[[:space:]]\{1,\}\([^[:space:]]\{1,\}\.toml\).*$/\1/p' "$unit_file" | head -n1)
    { [ -z "$toml" ] || [ ! -f "$toml" ]; } && continue

    tr=$(grep -E '^transport[[:space:]]*=' "$toml" | head -n1 | cut -d'"' -f2)
    port=$(grep -E '^(bind_addr|remote_addr)[[:space:]]*=' "$toml" | head -n1 | grep -oE '[0-9]+"$' | tr -d '"')
    [ -z "$port" ] && continue
    pid=$(systemctl show -p MainPID --value "$unit" 2>/dev/null)
    { [ -z "$pid" ] || [ "$pid" = "0" ]; } && continue

    case "$tr" in
        quic|kcp)
            if grep -q '^\[server\]' "$toml" 2>/dev/null; then
                # UDP server is connectionless: healthy as long as the UDP socket is listening
                active_conns=$(ss -H -lun "( sport = :${port} )" 2>/dev/null | grep -c .)
            else
                active_conns=$(ss -H -unp "( dport = :${port} )" 2>/dev/null | grep -c "pid=${pid},")
            fi
            ;;
        *)
            if grep -q '^\[server\]' "$toml" 2>/dev/null; then
                active_conns=$(ss -H -tn state established "( sport = :${port} )" 2>/dev/null | grep -c .)
            else
                active_conns=$(ss -H -tnp state established "( dport = :${port} )" 2>/dev/null | grep -c "pid=${pid},")
            fi
            ;;
    esac

    if [ "${active_conns:-0}" -gt 0 ]; then
        echo "$now 0" > "$state_file"
        continue
    fi

    [ "$fails" -gt 5 ] && fails=5
    threshold=$(( BASE_IDLE << fails ))
    [ "$threshold" -gt "$MAX_IDLE" ] && threshold=$MAX_IDLE
    idle=$(( now - last_ok ))
    if [ "$idle" -ge "$threshold" ]; then
        systemctl restart "$unit" 2>/dev/null
        log "restarted $unit (no active connections/listener for ${idle}s on port ${port}, transport=${tr})"
        echo "$now $(( fails + 1 ))" > "$state_file"
    else
        echo "$last_ok $fails" > "$state_file"
    fi
done
WDEOF
    chmod +x "$WATCHDOG_SCRIPT"

    cat > "$SYSTEMD_DIR/backhaul-watchdog.service" << EOF
[Unit]
Description=Backhaul Watchdog (health check / auto-restart)

[Service]
Type=oneshot
ExecStart=${WATCHDOG_SCRIPT}
EOF

    cat > "$SYSTEMD_DIR/backhaul-watchdog.timer" << 'EOF'
[Unit]
Description=Run Backhaul Watchdog every 10 seconds

[Timer]
OnBootSec=20
OnUnitActiveSec=10
AccuracySec=1
Unit=backhaul-watchdog.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now backhaul-watchdog.timer >/dev/null 2>&1
    echo "Watchdog installed — checks every 10s; restarts after ${WATCHDOG_IDLE_THRESHOLD}s idle (backoff up to 10 min)."
    echo "Log: $WATCHDOG_LOG"
}

# ============================================================
# Status
# ============================================================

show_status() {
    local units tunnel_units u toml addr state warn_txt found_warning n host port tr

    units=$(list_backhaul_units)
    tunnel_units=$(list_tunnel_units)

    if [ -x "$INSTALL_DIR/backhaul" ]; then
        echo ""
        echo "Backhaul binary on this server: $("$INSTALL_DIR/backhaul" -v 2>/dev/null | head -n1)"
    fi

    if [ -n "$tunnel_units" ]; then
        echo ""
        echo "=== Tunnel summary (service / state / proto / conns / address) ==="
        for u in $tunnel_units; do
            toml=$(unit_toml "$u")
            addr=""
            tr=""
            if [ -n "$toml" ] && [ -f "$toml" ]; then
                tr=$(toml_str "$toml" transport)
                addr=$(toml_str "$toml" bind_addr)
                [ -z "$addr" ] && addr=$(toml_str "$toml" remote_addr)
            fi
            state=$(systemctl is-active "$u" 2>/dev/null)
            n=$(unit_conn_count "$u")
            printf '%-45s %-10s %-8s %-5s %s\n' "$u" "$state" "${tr:-?}" "$n" "$addr"
        done

        for u in $tunnel_units; do
            toml=$(unit_toml "$u")
            [ -n "$toml" ] && [ -f "$toml" ] || continue
            grep -q '^\[client\]' "$toml" || continue
            systemctl is-active --quiet "$u" || continue
            tr=$(toml_str "$toml" transport)
            transport_is_udp_tunnel "$tr" && continue
            [ "$(unit_conn_count "$u")" -gt 0 ] && continue
            host=$(toml_peer_host "$toml")
            port=$(toml_tunnel_port "$toml")
            [ -n "$host" ] && [ -n "$port" ] || continue
            echo ""
            echo ">>> $u has NO tunnel connection — testing the path to the Iran server:"
            diagnose_connect "$host" "$port"
            echo "    (If this is an OLD client for a port that no longer exists: menu 4 -> pick it -> 10 deletes it.)"
        done
    fi

    echo ""
    echo "=== MSS / path-MTU protection ==="
    mss_load_env
    if mss_active; then
        echo "MSS clamp: ACTIVE  (IPv6 MSS ${MSS_V6}, IPv4 MSS ${MSS_V4})"
    else
        echo "MSS clamp: NOT active — run menu 9 or re-run install."
    fi
    if grep -qs '^\[server\]' "$INSTALL_DIR"/*.toml 2>/dev/null; then
        if fw_active; then
            echo "Firewall ACCEPT for tunnel / inbound ports (TCP & UDP): ACTIVE"
        else
            echo "Firewall ACCEPT for tunnel / inbound ports: NOT active — re-run install or menu 9."
        fi
    fi

    echo ""
    echo "=== Backhaul services ==="
    if [ -z "$units" ]; then
        echo "No Backhaul services found."
    else
        for u in $units; do
            echo "--- $u ---"
            systemctl status "$u" --no-pager -l | head -n 6
            echo ""
        done
    fi

    echo "=== Recent warnings ==="
    found_warning=0
    for u in $tunnel_units; do
        warn_txt=$(journalctl -u "$u" -n 20 --no-pager 2>/dev/null | grep -iE "invalid security token|invalid signal|error|failed|unreachable|refused|timeout" | tail -n 3)
        if [ -n "$warn_txt" ]; then
            found_warning=1
            echo "--- $u ---"
            echo "$warn_txt"
        fi
    done
    if [ "$found_warning" = "0" ]; then
        echo "None found in the last 20 log lines of each service."
    else
        echo ""
        echo "If you see 'invalid security token': menu 8 changes the token (must match on both servers)."
        echo "If you see 'i/o timeout': run menu 9 on both servers and verify the provider-panel firewall (TCP/UDP)."
    fi

    if [ -f "$WATCHDOG_LOG" ]; then
        echo ""
        echo "=== Last 10 watchdog restarts ==="
        tail -n 10 "$WATCHDOG_LOG"
    fi
}

# ============================================================
# Token change (all tunnels on THIS server)
# ============================================================

change_token() {
    local new u f count=0
    local -a tomls=()
    mapfile -t tomls < <(ls "$INSTALL_DIR"/*.toml 2>/dev/null)
    if [ "${#tomls[@]}" -eq 0 ]; then
        echo "No tunnel config found on this machine."
        return 0
    fi
    echo ""
    echo "This changes the token in ALL ${#tomls[@]} tunnel config(s) on THIS server and restarts the tunnels."
    ask new "New token (r = generate a random one, empty = cancel): "
    if [ -z "$new" ]; then
        echo "Cancelled."
        return 0
    fi
    if [ "$new" = "r" ] || [ "$new" = "R" ]; then
        new=$(gen_token)
    fi
    if ! valid_token "$new"; then
        echo "Token may only contain letters, digits and . _ ~ + = -  (3-128 characters). Nothing changed."
        return 0
    fi
    for f in "${tomls[@]}"; do
        if grep -qE '^token[[:space:]]*=' "$f"; then
            sed -i -E "s/^token[[:space:]]*=.*/token = \"${new}\"/" "$f"
            count=$((count + 1))
        fi
    done
    echo "Token updated in ${count} config(s)."
    for u in $(list_tunnel_units); do
        rm -f "$WATCHDOG_STATE_DIR/${u}.paused"
        if systemctl restart "$u" 2>/dev/null; then
            echo "  restarted $u"
        else
            echo "  restart failed: $u (journalctl -u ${u%.service} -n 30)"
        fi
    done
    echo ""
    echo ">>> NEW TOKEN: ${new}"
    echo ">>> Copy it to the other server(s) now (menu 8 there)."
}

# ============================================================
# Manage inbound ports (Iran server side only)
# ============================================================

manage_ports() {
    local TOML_FILE PCHOICE SERVICE_NAME NEWPORT OLDPORT p i found line_no end_line tmp spec tr pmode="tcp"
    local -a tomls=() CUR_PORTS=() NEW_PORTS=()

    mapfile -t tomls < <(ls "$INSTALL_DIR"/iran*.toml 2>/dev/null)
    if [ "${#tomls[@]}" -eq 0 ]; then
        echo "No Iran server config found on this machine. Run this on the Iran server."
        return
    fi

    echo "Found config(s):"
    choose TOML_FILE "Config" "${tomls[@]}" || return 0
    tr=$(toml_str "$TOML_FILE" transport)
    if [ "$tr" = "udp" ]; then
        pmode="udp"
    elif toml_bool "$TOML_FILE" accept_udp; then
        pmode="both"
    fi

    mapfile -t CUR_PORTS < <(sed -n '/^ports = \[/,/^\]/p' "$TOML_FILE" | grep -oE '"[^"]+"' | tr -d '"')

    echo ""
    echo "Current ports:"
    for p in "${CUR_PORTS[@]}"; do
        echo "  - $p"
    done

    echo ""
    echo "1) Add a port"
    echo "2) Remove a port"
    ask PCHOICE "Choice [1-2]: "

    SERVICE_NAME="backhaul-$(basename "$TOML_FILE" .toml).service"

    if [ "$PCHOICE" = "1" ]; then
        ask NEWPORT "Port to add (e.g. 443, 443=8443, 1000-1010): "
        NEWPORT="${NEWPORT// /}"
        if [ -z "$NEWPORT" ]; then
            echo "Nothing entered."
            return
        fi
        if ! valid_port_entry "$NEWPORT"; then
            echo "Invalid entry. Allowed: 443 | 4000=5000 | 1000-1010 | 1000-1010:5201 | 443=1.1.1.1:5201 | 127.0.0.2:443=5201 | [::1]:443=[::1]:5201"
            return
        fi
        spec=$(entry_local_spec "$NEWPORT")
        ports_conflict_ok "$pmode" "$spec" || return
        CUR_PORTS+=("$NEWPORT")
        echo "Added port ${NEWPORT}."
    elif [ "$PCHOICE" = "2" ]; then
        ask OLDPORT "Port entry to remove (exactly as listed above): "
        found=0
        for p in "${CUR_PORTS[@]}"; do
            if [ "$p" = "$OLDPORT" ]; then
                found=1
            else
                NEW_PORTS+=("$p")
            fi
        done
        if [ "$found" = "0" ]; then
            echo "Port entry '${OLDPORT}' not found."
            return
        fi
        if [ "${#NEW_PORTS[@]}" -eq 0 ]; then
            echo "Cannot remove the last port — Backhaul needs at least one."
            return
        fi
        CUR_PORTS=("${NEW_PORTS[@]}")
        echo "Removed port ${OLDPORT}."
    else
        echo "Invalid choice."
        return
    fi

    line_no=$(grep -n '^ports = \[' "$TOML_FILE" | head -n1 | cut -d: -f1)
    if [ -z "$line_no" ]; then
        echo "Could not find the 'ports = [' block in $TOML_FILE — nothing changed."
        return
    fi
    end_line=$(awk -v s="$line_no" 'NR>s && /^\]/ {print NR; exit}' "$TOML_FILE")
    [ -z "$end_line" ] && end_line="$line_no"

    tmp="${TOML_FILE}.tmp"
    head -n $((line_no - 1)) "$TOML_FILE" > "$tmp"
    {
        echo "ports = ["
        for i in "${!CUR_PORTS[@]}"; do
            if [ $((i+1)) -eq ${#CUR_PORTS[@]} ]; then
                echo "    \"${CUR_PORTS[i]}\""
            else
                echo "    \"${CUR_PORTS[i]}\","
            fi
        done
        echo "]"
    } >> "$tmp"
    tail -n +$((end_line + 1)) "$TOML_FILE" >> "$tmp"
    mv "$tmp" "$TOML_FILE"

    update_reserved_ports
    refresh_net_rules
    rm -f "$WATCHDOG_STATE_DIR/${SERVICE_NAME}.paused"
    if systemctl restart "$SERVICE_NAME"; then
        echo "Restarted $SERVICE_NAME."
    else
        echo "Restart failed — see: journalctl -u ${SERVICE_NAME} -n 30"
    fi
}

# ============================================================
# Service management
# ============================================================

manage_services() {
    local SERVICE_NAME TOML_FILE SCHOICE editor e
    local -a units=()
    mapfile -t units < <(list_tunnel_units)
    if [ "${#units[@]}" -eq 0 ]; then
        echo "No Backhaul tunnel services found on this server."
        return
    fi

    echo ""
    echo "Select a service to manage:"
    choose SERVICE_NAME "Service" "${units[@]}" || return 0

    TOML_FILE=$(unit_toml "$SERVICE_NAME")

    while true; do
        echo ""
        echo "=== $SERVICE_NAME ==="
        systemctl is-active --quiet "$SERVICE_NAME" && echo "Status: RUNNING" || echo "Status: STOPPED"
        systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null && echo "Auto-start: enabled" || echo "Auto-start: disabled"
        echo ""
        echo "1) Start"
        echo "2) Stop   (the watchdog will leave it alone until you start it again)"
        echo "3) Restart"
        echo "4) Full status"
        echo "5) Live logs (Ctrl+C to return)"
        echo "6) Enable auto-start"
        echo "7) Disable auto-start"
        echo "8) View config"
        echo "9) Edit config"
        echo "10) Delete this service"
        echo "0) Back"
        ask SCHOICE "Select: "
        case "$SCHOICE" in
            1) rm -f "$WATCHDOG_STATE_DIR/${SERVICE_NAME}.paused"
               systemctl start "$SERVICE_NAME" && echo "Started." || echo "Start failed — see option 5." ;;
            2) mkdir -p "$WATCHDOG_STATE_DIR"; touch "$WATCHDOG_STATE_DIR/${SERVICE_NAME}.paused"
               systemctl stop "$SERVICE_NAME"; echo "Stopped." ;;
            3) rm -f "$WATCHDOG_STATE_DIR/${SERVICE_NAME}.paused"
               systemctl restart "$SERVICE_NAME" && echo "Restarted." || echo "Restart failed — see option 5." ;;
            4) systemctl status "$SERVICE_NAME" --no-pager -l ;;
            5) trap 'echo' INT
               journalctl -u "$SERVICE_NAME" -f
               trap - INT ;;
            6) systemctl enable "$SERVICE_NAME"; echo "Enabled." ;;
            7) systemctl disable "$SERVICE_NAME"; echo "Disabled." ;;
            8) if [ -n "$TOML_FILE" ] && [ -f "$TOML_FILE" ]; then cat "$TOML_FILE"; else echo "Config path not found."; fi ;;
            9) if [ -n "$TOML_FILE" ] && [ -f "$TOML_FILE" ]; then
                   editor="${EDITOR:-}"
                   if [ -z "$editor" ]; then
                       for e in nano vim vi; do
                           if command -v "$e" >/dev/null 2>&1; then editor="$e"; break; fi
                       done
                   fi
                   if [ -z "$editor" ]; then
                       echo "No editor found (install nano or set EDITOR)."
                   else
                       "$editor" "$TOML_FILE"
                       update_reserved_ports
                       refresh_net_rules
                       if ask_yn "Restart service to apply changes?" y; then
                           rm -f "$WATCHDOG_STATE_DIR/${SERVICE_NAME}.paused"
                           systemctl restart "$SERVICE_NAME" && echo "Restarted." || echo "Restart failed."
                       fi
                   fi
               else
                   echo "Config path not found."
               fi ;;
            10) if ask_yn "Delete $SERVICE_NAME and its config?" n; then
                    delete_tunnel_unit "$SERVICE_NAME"
                    update_reserved_ports
                    refresh_net_rules
                    echo "Deleted."
                    return
                fi ;;
            0) return ;;
            *) echo "Invalid option." ;;
        esac
    done
}

# ============================================================
# Uninstall
# ============================================================

uninstall_all() {
    local u
    if ! ask_yn "This will remove ALL Backhaul services (including watchdog / MSS / firewall units) on THIS server. Continue?" n; then
        echo "Cancelled."
        return
    fi
    [ -f "$MSS_SCRIPT" ] && bash "$MSS_SCRIPT" remove
    close_fw_managers

    for u in $(list_backhaul_units); do
        systemctl disable --now "$u" >/dev/null 2>&1
        rm -f "$SYSTEMD_DIR/$u"
    done
    systemctl disable --now backhaul-watchdog.timer >/dev/null 2>&1
    rm -f "$SYSTEMD_DIR/backhaul-watchdog.timer" "$SYSTEMD_DIR/backhaul-watchdog.service"

    systemctl daemon-reload
    rm -rf "$INSTALL_DIR"
    echo "Uninstalled."
}

# ============================================================
# Install: shared pieces
# ============================================================

write_service() {
    cat > "$SYSTEMD_DIR/$1.service" << EOF
[Unit]
Description=$2
After=network-online.target backhaul-mss.service
Wants=network-online.target backhaul-mss.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
ExecStart=${INSTALL_DIR}/backhaul -c $3
Restart=always
RestartSec=2
LimitNOFILE=1048576
TasksMax=infinity
LimitMEMLOCK=infinity
OOMScoreAdjust=-500
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
}

write_server_toml() {
    local toml="$1" bind="$2" mss="$3" i port
    shift 3
    local -a entries=("$@")
    {
        echo "[server]"
        echo "bind_addr = \"${bind}\""
        echo "transport = \"${TRANSPORT}\""
        echo "token = \"${TOKEN}\""
        echo "keepalive_period = 15"
        echo "nodelay = true"
        echo "channel_size = 16384"
        echo "heartbeat = 15"

        if transport_is_mux "$TRANSPORT"; then
            echo "mux_con = 8"
            echo "mux_version = 2"
            echo "mux_framesize = 32768"
            echo "mux_recievebuffer = 8388608"
            echo "mux_streambuffer = 2097152"
        fi
        if transport_uses_mss "$TRANSPORT"; then
            echo "mss = ${mss}"
        fi
        if transport_supports_accept_udp "$TRANSPORT" && [ "$ACCEPT_UDP" = "1" ]; then
            echo "accept_udp = true"
        fi
        if [ "$ALLOW_ANY_IP" = "1" ]; then
            echo "allow_any_source_ip = true"
        fi
        if transport_uses_ws "$TRANSPORT"; then
            echo "ws_compression = false"
            if [ "$TRANSPORT" = "wsmux" ] || [ "$TRANSPORT" = "wssmux" ]; then
                if [ "$WS_FRAMED" = "1" ]; then
                    echo "ws_framed = true"
                else
                    echo "ws_framed = false"
                fi
            fi
        fi
        if [ "$TRANSPORT" = "kcp" ]; then
            echo "kcp_mode = \"${KCP_MODE}\""
            echo "kcp_crypt = \"${KCP_CRYPT}\""
            echo "kcp_data_shards = ${KCP_DATA_SHARDS}"
            echo "kcp_parity_shards = ${KCP_PARITY_SHARDS}"
            echo "kcp_mtu = ${KCP_MTU}"
        fi
        if [ "$TRANSPORT" = "quic" ]; then
            echo "quic_keepalive = ${QUIC_KEEPALIVE}"
            echo "quic_max_idle = ${QUIC_MAX_IDLE}"
        fi
        if transport_needs_tls_cert "$TRANSPORT"; then
            echo "tls_cert = \"${INSTALL_DIR}/server.crt\""
            echo "tls_key = \"${INSTALL_DIR}/server.key\""
        fi

        echo "sniffer = false"
        echo "web_port = 0"
        echo "log_level = \"warn\""
        echo ""
        echo "ports = ["
        for i in "${!entries[@]}"; do
            port=$(echo "${entries[i]}" | xargs)
            if [ $((i + 1)) -eq ${#entries[@]} ]; then
                echo "    \"${port}\""
            else
                echo "    \"${port}\","
            fi
        done
        echo "]"
    } > "$toml"
}

write_client_toml() {
    local toml="$1" remote="$2" mss="$3"
    {
        echo "[client]"
        echo "remote_addr = \"${remote}\""
        echo "transport = \"${TRANSPORT}\""
        echo "token = \"${TOKEN}\""
        echo "connection_pool = ${CONN_POOL}"
        echo "aggressive_pool = true"
        echo "keepalive_period = 15"
        echo "nodelay = true"
        echo "retry_interval = 1"
        echo "dial_timeout = 10"

        if transport_is_mux "$TRANSPORT"; then
            echo "mux_version = 2"
            echo "mux_framesize = 32768"
            echo "mux_recievebuffer = 8388608"
            echo "mux_streambuffer = 2097152"
        fi
        if transport_uses_mss "$TRANSPORT"; then
            echo "mss = ${mss}"
        fi
        if transport_uses_ws "$TRANSPORT"; then
            echo "ws_compression = false"
            if [ "$TRANSPORT" = "wsmux" ] || [ "$TRANSPORT" = "wssmux" ]; then
                if [ "$WS_FRAMED" = "1" ]; then
                    echo "ws_framed = true"
                else
                    echo "ws_framed = false"
                fi
            fi
        fi
        if transport_supports_edge_ip "$TRANSPORT" && [ -n "$EDGE_IP" ]; then
            echo "edge_ip = \"${EDGE_IP}\""
        fi
        if transport_supports_sni "$TRANSPORT" && [ -n "$TLS_SNI" ]; then
            echo "tls_sni = \"${TLS_SNI}\""
        fi
        if [ "$TRANSPORT" = "kcp" ]; then
            echo "kcp_mode = \"${KCP_MODE}\""
            echo "kcp_crypt = \"${KCP_CRYPT}\""
            echo "kcp_data_shards = ${KCP_DATA_SHARDS}"
            echo "kcp_parity_shards = ${KCP_PARITY_SHARDS}"
            echo "kcp_mtu = ${KCP_MTU}"
        fi
        if [ "$TRANSPORT" = "quic" ]; then
            echo "quic_keepalive = ${QUIC_KEEPALIVE}"
            echo "quic_max_idle = ${QUIC_MAX_IDLE}"
        fi

        echo "sniffer = false"
        echo "web_port = 0"
        echo "log_level = \"warn\""
    } > "$toml"
}

# ============================================================
# Protocol-specific interactive options
# ============================================================

ask_protocol_options() {
    local c ds ps mtu ka mi cp def_pool

    if [ "$TRANSPORT" = "wsmux" ] || [ "$TRANSPORT" = "wssmux" ]; then
        echo ""
        echo "WS framing: enable ws_framed if passing through Cloudflare/Nginx/CDN (both servers must match)."
        if ask_yn "Enable ws_framed?" n; then WS_FRAMED=1; else WS_FRAMED=0; fi
    fi

    if [ "$LOCAL_ROLE" = "Iran" ] && transport_supports_accept_udp "$TRANSPORT"; then
        echo ""
        if ask_yn "Enable UDP-over-TCP (accept_udp) on inbound ports?" n; then ACCEPT_UDP=1; else ACCEPT_UDP=0; fi
    fi

    if [ "$LOCAL_ROLE" = "Iran" ] && { [ "$TRANSPORT" = "tcp" ] || [ "$TRANSPORT" = "tcpmux" ] || [ "$TRANSPORT" = "tls" ] || [ "$TRANSPORT" = "tlsmux" ]; }; then
        echo ""
        if ask_yn "Allow client reconnections from any source IP (for CGNAT/multi-IP Kharej)?" n; then ALLOW_ANY_IP=1; else ALLOW_ANY_IP=0; fi
    fi

    if [ "$TRANSPORT" = "kcp" ]; then
        echo ""
        echo "KCP mode (must match on both servers):"
        echo "  1) fast   (recommended balance)"
        echo "  2) fast2  (lower latency, 10ms interval)"
        echo "  3) fast3  (most aggressive, lowest latency)"
        echo "  4) normal (lowest overhead)"
        ask c "Enter choice [1-4] (default 1): " "1"
        case "$c" in
            2) KCP_MODE="fast2" ;;
            3) KCP_MODE="fast3" ;;
            4) KCP_MODE="normal" ;;
            *) KCP_MODE="fast" ;;
        esac

        echo "KCP encryption (must match on both servers):"
        echo "  1) aes-128 (recommended, fast)"
        echo "  2) aes     (AES-256)"
        echo "  3) salsa20"
        echo "  4) none"
        ask c "Enter choice [1-4] (default 1): " "1"
        case "$c" in
            2) KCP_CRYPT="aes" ;;
            3) KCP_CRYPT="salsa20" ;;
            4) KCP_CRYPT="none" ;;
            *) KCP_CRYPT="aes-128" ;;
        esac

        ask ds "KCP FEC data shards (0 = off, e.g. 10 for lossy links) [0]: " "0"
        ask ps "KCP FEC parity shards (0 = off, e.g. 3 for lossy links) [0]: " "0"
        [[ "$ds" =~ ^[0-9]+$ ]] && KCP_DATA_SHARDS="$ds"
        [[ "$ps" =~ ^[0-9]+$ ]] && KCP_PARITY_SHARDS="$ps"

        ask mtu "KCP MTU [1350]: " "1350"
        if [[ "$mtu" =~ ^[0-9]+$ ]] && [ "$mtu" -ge 576 ] && [ "$mtu" -le 1500 ]; then
            KCP_MTU="$mtu"
        fi
    fi

    if [ "$TRANSPORT" = "quic" ]; then
        echo ""
        ask ka "QUIC keepalive period in seconds [10]: " "10"
        ask mi "QUIC max idle timeout in seconds [30]: " "30"
        if [[ "$ka" =~ ^[0-9]+$ ]] && [ "$ka" -ge 1 ]; then QUIC_KEEPALIVE="$ka"; fi
        if [[ "$mi" =~ ^[0-9]+$ ]] && [ "$mi" -ge 5 ]; then QUIC_MAX_IDLE="$mi"; fi
    fi

    if [ "$LOCAL_ROLE" = "Kharej" ]; then
        if transport_is_udp_tunnel "$TRANSPORT"; then
            def_pool=2
        else
            def_pool=8
        fi
        ask cp "Connection pool size [${def_pool}]: " "$def_pool"
        if [[ "$cp" =~ ^[0-9]+$ ]] && [ "$cp" -ge 1 ] && [ "$cp" -le 64 ]; then
            CONN_POOL="$cp"
        else
            CONN_POOL="$def_pool"
        fi

        if transport_supports_edge_ip "$TRANSPORT"; then
            ask EDGE_IP "Optional CDN edge IP (Enter = direct connection): " ""
            EDGE_IP=$(clean_ip_input "$EDGE_IP")
        fi

        if transport_supports_sni "$TRANSPORT"; then
            ask TLS_SNI "Optional TLS SNI / server name (Enter = auto): " ""
            TLS_SNI="${TLS_SNI//[[:space:]]/}"
        fi
    fi
}

# ============================================================
# Install: Iran server side
# ============================================================

setup_iran_server() {
    local bind_addr guess public_ip default_port port p spec mss unit tunnel_proto="tcp" in_proto="tcp"
    local -a PORT_ARRAY=() BAD=() SPECS=()

    if [ "$TRANSPORT" = "udp" ]; then
        tunnel_proto="both"
        in_proto="udp"
    elif transport_is_udp_tunnel "$TRANSPORT"; then
        tunnel_proto="udp"
        in_proto="tcp"
    elif [ "$ACCEPT_UDP" = "1" ]; then
        in_proto="both"
    fi

    while true; do
        echo ""
        echo "(IPv4 listens on 0.0.0.0:PORT. IPv6 listens on [::]:PORT, dual-stack.)"
        ask_ip_version "Which IP version should the tunnel use on this Iran server?"
        if [ "$IP_MODE" = "6" ]; then
            if prepare_ipv6; then break; fi
            echo "Pick again."
        else
            break
        fi
    done

    if [ "$IP_MODE" = "6" ]; then
        guess=$(detect_public_ip6)
    else
        guess=$(detect_public_ip)
    fi
    while true; do
        ask public_ip "This Iran server's public IPv${IP_MODE} [${guess}]: " "$guess"
        public_ip=$(clean_ip_input "$public_ip")
        if [ "$IP_MODE" = "6" ]; then
            valid_ipv6 "$public_ip" && break
            echo "Not a valid IPv6 address (example: 2001:db8::10)."
        else
            valid_ipv4 "$public_ip" && break
            echo "Not a valid IPv4 address (example: 203.0.113.10)."
        fi
    done

    if [ "$IP_MODE" = "6" ]; then
        echo "Stable global IPv6 addresses on this server — give the Kharej side one of these:"
        list_stable_ipv6 | sed 's/^/    /'
        echo ""
    fi

    default_port=$(gen_port)
    echo "(Tip: common ports like 443 or 8443 are often less filtered.)"
    while true; do
        ask TUNNEL_PORT "Tunnel port [${default_port}]: " "$default_port"
        if ! valid_port "$TUNNEL_PORT"; then
            echo "Invalid port (1-65535)."
            continue
        fi
        unit="backhaul-iran${TUNNEL_PORT}.service"
        if [ -f "$SYSTEMD_DIR/$unit" ]; then
            systemctl stop "$unit" >/dev/null 2>&1
        fi
        ports_conflict_ok "$tunnel_proto" "$TUNNEL_PORT" && break
    done

    while true; do
        ask INBOUND_PORTS "Inbound ports on this Iran server (comma separated, e.g. 2050,2023 or 443=8443 or 1000-1010): "
        INBOUND_PORTS="${INBOUND_PORTS// /}"
        if [ -z "$INBOUND_PORTS" ]; then
            echo "Enter at least one port."
            continue
        fi
        IFS=',' read -ra PORT_ARRAY <<< "$INBOUND_PORTS"
        BAD=()
        SPECS=()
        for p in "${PORT_ARRAY[@]}"; do
            if valid_port_entry "$p"; then
                spec=$(entry_local_spec "$p")
                SPECS+=("$spec")
            else
                BAD+=("$p")
            fi
        done
        if [ "${#BAD[@]}" -gt 0 ]; then
            echo "Invalid entry: ${BAD[*]}"
            echo "Allowed: 443 | 4000=5000 | 1000-1010 | 1000-1010:5201 | 443=1.1.1.1:5201 | 127.0.0.2:443=5201 | [::1]:443=[::1]:5201"
            continue
        fi
        ports_conflict_ok "$in_proto" "${SPECS[@]}" && break
    done

    if transport_needs_tls_cert "$TRANSPORT"; then
        ensure_tls_cert_local || return 1
    fi

    if [ "$IP_MODE" = "6" ]; then
        bind_addr="[::]:${TUNNEL_PORT}"
        mss=$MSS_V6
    else
        bind_addr="0.0.0.0:${TUNNEL_PORT}"
        mss=$MSS_V4
    fi

    TOML_FILE="$INSTALL_DIR/iran${TUNNEL_PORT}.toml"
    write_server_toml "$TOML_FILE" "$bind_addr" "$mss" "${PORT_ARRAY[@]}"
    write_service "backhaul-iran${TUNNEL_PORT}" "Backhaul Iran Server Port ${TUNNEL_PORT} (${TRANSPORT})" "$TOML_FILE"
    systemctl daemon-reload

    update_reserved_ports
    MSS_ON=$MSS_ENABLE
    setup_net_rules

    systemctl enable "backhaul-iran${TUNNEL_PORT}.service" >/dev/null 2>&1
    if ! systemctl restart "backhaul-iran${TUNNEL_PORT}.service"; then
        echo "The service failed to start — see: journalctl -u backhaul-iran${TUNNEL_PORT} -n 30"
    fi
    echo "Local Backhaul (Iran server side, ${TRANSPORT}) started on ${bind_addr}."

    sleep 2
    if check_listener "$TUNNEL_PORT" "$IP_MODE" "$TRANSPORT"; then
        echo "Check: tunnel port ${TUNNEL_PORT} is listening."
    else
        echo "         see: journalctl -u backhaul-iran${TUNNEL_PORT} -n 30"
    fi

    cat > "$STATE_FILE" << EOF
LOCAL_ROLE=Iran
TRANSPORT=${TRANSPORT}
IP_VERSION=${IP_MODE}
BIND_ADDR=${bind_addr}
TUNNEL_PORT=${TUNNEL_PORT}
PUBLIC_IP=${public_ip}
EOF

    echo ""
    echo ">>> On the Kharej server, add THIS Iran server with:"
    echo "      IP version  : IPv${IP_MODE}"
    echo "      Address     : ${public_ip}"
    echo "      Tunnel port : ${TUNNEL_PORT}"
    echo "      Transport   : ${TRANSPORT}"
    echo "      Token       : ${TOKEN}"
    [ "$TRANSPORT" = "kcp" ] && echo "      KCP opts    : mode=${KCP_MODE}, crypt=${KCP_CRYPT}, fec=${KCP_DATA_SHARDS}/${KCP_PARITY_SHARDS}, mtu=${KCP_MTU}"
    [ "$WS_FRAMED" = "1" ] && echo "      WS framed   : true"
    echo ">>> Open TCP/UDP port ${TUNNEL_PORT} in your PROVIDER panel firewall as well."
    return 0
}

# ============================================================
# Install: Kharej client side (one or many Iran servers)
# ============================================================

setup_kharej_clients() {
    local count i k ip port prev_port="" dup addr tag name toml mss n up
    local su stoml shost sport same_host keep cdef
    local -a IPS=() PORTS=() SVCS=() TARGETS=()

    echo ""
    echo "This Kharej server can connect to several Iran servers at the same time."
    while true; do
        ask count "How many Iran servers should this Kharej server connect to? [1]: " "1"
        if [[ "$count" =~ ^[0-9]+$ ]] && [ "$count" -ge 1 ] && [ "$count" -le 20 ]; then
            break
        fi
        echo "Enter a number between 1 and 20."
    done

    for ((i=1; i<=count; i++)); do
        echo ""
        echo "==== Iran server #${i} of ${count} ===="
        while true; do
            ask_ip_version "Connect to Iran server #${i} over:"
            if [ "$IP_MODE" = "6" ] && ! prepare_ipv6; then
                echo "Pick again."
                continue
            fi

            while true; do
                ask ip "Iran server #${i} public IPv${IP_MODE} address: "
                ip=$(clean_ip_input "$ip")
                if [ "$IP_MODE" = "6" ]; then
                    if valid_ipv6 "$ip"; then break; fi
                    echo "Not a valid IPv6 address (example: 2001:db8::10)."
                else
                    if valid_ipv4 "$ip"; then break; fi
                    echo "Not a valid IPv4 address (example: 203.0.113.10)."
                fi
            done

            while true; do
                ask port "Tunnel port of Iran server #${i} [${prev_port}]: " "$prev_port"
                if valid_port "$port"; then break; fi
                echo "Invalid port (1-65535)."
            done

            dup=0
            for k in "${!IPS[@]}"; do
                if [ "${IPS[k]}" = "$ip" ] && [ "${PORTS[k]}" = "$port" ]; then
                    dup=1
                fi
            done
            if [ "$dup" = "1" ]; then
                echo "That Iran server (same address and port) was already added."
                continue
            fi
            break
        done

        IPS+=("$ip")
        PORTS+=("$port")
        prev_port="$port"
    done

    for su in $(list_tunnel_units); do
        stoml=$(unit_toml "$su")
        [ -n "$stoml" ] && [ -f "$stoml" ] || continue
        grep -q '^\[client\]' "$stoml" || continue
        shost=$(toml_peer_host "$stoml")
        sport=$(toml_tunnel_port "$stoml")
        same_host=0
        keep=0
        for k in "${!IPS[@]}"; do
            if [ "${IPS[k]}" = "$shost" ]; then
                same_host=1
                [ "${PORTS[k]}" = "$sport" ] && keep=1
            fi
        done
        if [ "$same_host" = "1" ] && [ "$keep" = "0" ]; then
            n=$(unit_conn_count "$su")
            echo ""
            echo "Found an OLD client to the same Iran server on another port:"
            echo "  $su  ->  $(format_hostport "$shost" "$sport")   (connections: ${n:-0})"
            if [ "${n:-0}" -gt 0 ]; then
                cdef=n
            else
                cdef=y
            fi
            if ask_yn "Remove it?" "$cdef"; then
                delete_tunnel_unit "$su"
                echo "  removed $su"
            fi
        fi
    done

    for k in "${!IPS[@]}"; do
        ip="${IPS[k]}"
        port="${PORTS[k]}"
        addr=$(format_hostport "$ip" "$port")
        tag=$(make_tag "$ip")
        name="kharej-${tag}-${port}"
        toml="$INSTALL_DIR/${name}.toml"
        if [[ "$ip" == *:* ]]; then mss=$MSS_V6; else mss=$MSS_V4; fi

        write_client_toml "$toml" "$addr" "$mss"
        write_service "backhaul-${name}" "Backhaul Kharej Client to ${addr} (${TRANSPORT})" "$toml"
        SVCS+=("backhaul-${name}.service")
        TARGETS+=("$addr")
    done
    systemctl daemon-reload

    MSS_ON=$MSS_ENABLE
    setup_net_rules

    for k in "${!SVCS[@]}"; do
        systemctl enable "${SVCS[k]}" >/dev/null 2>&1
        systemctl restart "${SVCS[k]}" || echo "  ${SVCS[k]} failed to start — see: journalctl -u ${SVCS[k]%.service} -n 30"
    done

    echo ""
    echo "Kharej client services started (${TRANSPORT}):"
    for k in "${!SVCS[@]}"; do
        echo "  ${SVCS[k]}  ->  ${TARGETS[k]}"
    done

    echo ""
    echo "Waiting for the tunnel(s) to come up (max 15s)..."
    for ((n=0; n<15; n++)); do
        up=0
        for k in "${!SVCS[@]}"; do
            [ "$(unit_conn_count "${SVCS[k]}")" -gt 0 ] && up=$((up + 1))
        done
        [ "$up" -eq "${#SVCS[@]}" ] && break
        sleep 1
    done
    for k in "${!SVCS[@]}"; do
        n=$(unit_conn_count "${SVCS[k]}")
        if [ "${n:-0}" -gt 0 ]; then
            if transport_is_udp_tunnel "$TRANSPORT"; then
                echo "  OK    ${TARGETS[k]}  (${n} active UDP socket(s))"
            else
                echo "  OK    ${TARGETS[k]}  (${n} tunnel connection(s))"
            fi
        else
            echo "  WAIT  ${TARGETS[k]}  (no active connection yet)"
            echo "        check: menu 2 or journalctl -u ${SVCS[k]%.service} -n 30"
        fi
    done

    cat > "$STATE_FILE" << EOF
LOCAL_ROLE=Kharej
TRANSPORT=${TRANSPORT}
IRAN_SERVERS="${TARGETS[*]}"
EOF

    TUNNEL_PORT="${PORTS[*]}"
    return 0
}

# ============================================================
# Install
# ============================================================

ask_token() {
    local t
    echo ""
    echo "Token: the ONLY authentication of the tunnel — must be IDENTICAL on Iran and Kharej."
    if [ "$LOCAL_ROLE" = "Kharej" ]; then
        echo "  Type the exact token that the Iran server printed."
    else
        echo "  Enter = '${FIXED_TOKEN}'  |  type your own  |  r = generate a random token"
    fi
    while true; do
        ask t "Token [Enter = ${FIXED_TOKEN}]: " ""
        case "$t" in
            "")    TOKEN="$FIXED_TOKEN" ;;
            r|R)   if [ "$LOCAL_ROLE" = "Kharej" ]; then
                       echo "A random token would not match the Iran server — type the Iran token."
                       continue
                   fi
                   TOKEN=$(gen_token)
                   echo "Generated token: ${TOKEN}  (copy it to the Kharej server)" ;;
            *)     TOKEN="$t" ;;
        esac
        if valid_token "$TOKEN"; then
            return 0
        fi
        echo "The token may only contain letters, digits and . _ ~ + = -  (3-128 characters)."
    done
}

install_flow() {
    mkdir -p "$INSTALL_DIR"
    ensure_cmds curl tar ip ss ping >/dev/null 2>&1
    reset_protocol_opts

    echo ""
    echo "Are you setting up the Iran server or the Kharej server?"
    choose LOCAL_ROLE "Role" "Iran" "Kharej" || return 0

    echo ""
    echo "Choose transport (must be the SAME on the Iran server(s) and the Kharej server):"
    echo "  1)  wss     - WebSocket + TLS (HTTPS-like, default)"
    echo "  2)  wssmux  - WSS + SMUX v2 multiplexing (optional ws_framed for CDN)"
    echo "  3)  ws      - WebSocket (plain)"
    echo "  4)  wsmux   - WS + SMUX v2 multiplexing (optional ws_framed for CDN)"
    echo "  5)  quic    - [NEW] QUIC (TLS 1.3 over UDP, zero HoL blocking, fast)"
    echo "  6)  kcp     - [NEW] KCP ARQ over UDP + SMUX v2 (best for packet loss)"
    echo "  7)  tls     - [NEW] Direct TCP + TLS 1.2/1.3 (low overhead)"
    echo "  8)  tlsmux  - [NEW] Direct TCP + TLS 1.2/1.3 + SMUX v2"
    echo "  9)  h2      - [NEW] HTTP/2 over TLS streaming (CDN / proxy friendly)"
    echo "  10) h2c     - [NEW] HTTP/2 cleartext (behind TLS-terminating proxy)"
    echo "  11) tcp     - plain TCP (unencrypted)"
    echo "  12) tcpmux  - plain TCP + SMUX v2 multiplexing"
    echo "  13) udp     - raw UDP reverse tunnel"
    ask TRANSPORT_CHOICE "Enter choice [1-13] (default 1): " "1"
    case "$TRANSPORT_CHOICE" in
        2)  TRANSPORT="wssmux" ;;
        3)  TRANSPORT="ws" ;;
        4)  TRANSPORT="wsmux" ;;
        5)  TRANSPORT="quic" ;;
        6)  TRANSPORT="kcp" ;;
        7)  TRANSPORT="tls" ;;
        8)  TRANSPORT="tlsmux" ;;
        9)  TRANSPORT="h2" ;;
        10) TRANSPORT="h2c" ;;
        11) TRANSPORT="tcp" ;;
        12) TRANSPORT="tcpmux" ;;
        13) TRANSPORT="udp" ;;
        *)  TRANSPORT="wss" ;;
    esac

    ask_protocol_options
    ask_token

    echo ""
    echo "TCP-MSS protection stops path-MTU black holes (mostly on IPv6 links)."
    if ask_yn "Enable MSS protection (recommended)?" y; then MSS_ENABLE=1; else MSS_ENABLE=0; fi
    mss_load_env

    if [ "$LOCAL_ROLE" = "Iran" ]; then
        echo ""
        echo "Firewall: open tunnel port (TCP/UDP) and inbound ports automatically."
        if ask_yn "Open the firewall for these ports automatically (recommended)?" y; then FW_OPEN=1; else FW_OPEN=0; fi
    fi

    if ! ensure_backhaul_local; then
        echo "Backhaul binary is not available — setup aborted."
        return
    fi

    if [ "$LOCAL_ROLE" = "Iran" ]; then
        setup_iran_server || { echo "Setup aborted."; return; }
    else
        setup_kharej_clients || { echo "Setup aborted."; return; }
    fi

    echo ""
    echo "=== Setup Completed! ==="
    echo "Role: $LOCAL_ROLE   Transport: $TRANSPORT   Tunnel port(s): $TUNNEL_PORT"
    echo "Token: $TOKEN"
    echo "Backhaul version: $("$INSTALL_DIR/backhaul" -v 2>/dev/null | head -n1)"
    echo "Check: systemctl status 'backhaul-*'   (or menu option 2)"
    if [ "$TOKEN" = "123" ]; then
        echo "(Reminder: token is default '123'. Menu 8 changes it later — match on all servers.)"
    fi
    if [ "$MSS_ENABLE" = "1" ]; then
        echo "MSS clamp: IPv6 MSS ${MSS_V6}, IPv4 MSS ${MSS_V4}"
    fi

    if { [ "$LOCAL_ROLE" = "Iran" ] && [ "$IP_MODE" = "6" ]; } \
        || { [ "$LOCAL_ROLE" = "Kharej" ] && grep -qsE '^remote_addr = "\[' "$INSTALL_DIR"/kharej-*.toml 2>/dev/null; }; then
        ipv6_repair auto
    fi

    if ask_yn "Install the watchdog (auto-restart on dead/idle tunnel)?" n; then
        setup_watchdog
    fi
}

# ============================================================
# Menu
# ============================================================

main() {
    local CHOICE
    if [ "$EUID" -ne 0 ]; then
        echo "Please run as root (sudo)."
        exit 1
    fi
    mkdir -p "$INSTALL_DIR"

    # Optional direct flag to install/upgrade only the binary
    if [ "${1:-}" = "--install-binary" ]; then
        ensure_cmds curl tar >/dev/null 2>&1
        ensure_backhaul_local
        exit $?
    fi

    while true; do
        echo ""
        echo "==== Backhaul Tunnel Manager (${VERSION}) ===="
        echo "1) Install / Setup tunnel (IPv4/IPv6, 13 protocols, Kharej: multi-Iran)"
        echo "2) Show tunnel status"
        echo "3) Manage inbound ports (Iran side)"
        echo "4) Manage services (start/stop/restart/logs/edit/delete)"
        echo "5) Install/repair Watchdog (auto-restart on dead/idle tunnel)"
        echo "6) Uninstall tunnel"
        echo "7) Exit"
        echo "8) Change the token (all tunnels on this server)"
        echo "9) IPv6 check + repair (stable address, listener, firewall, probe, MSS)"
        ask CHOICE "Select an option [1-9]: "
        case "$CHOICE" in
            1) install_flow ;;
            2) show_status ;;
            3) manage_ports ;;
            4) manage_services ;;
            5) setup_watchdog ;;
            6) uninstall_all ;;
            7) exit 0 ;;
            8) change_token ;;
            9) ipv6_repair ;;
            *) echo "Invalid option." ;;
        esac
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
