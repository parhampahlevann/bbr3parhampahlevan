#!/bin/bash
# =========================================================================
# RTT (ReverseTlsTunnel) Installer - v5.4 (No Watchdog + Bugfixes + Stability)
# =========================================================================
# Goal: a fast, light and stable Iran <-> Kharej tunnel without random drops.
#
#  v5.4 changes
#   * Watchdog completely removed (false-positive restarts caused drops).
#     Legacy v5.2/v5.3 watchdog timer/service/files are detected and cleaned
#     up automatically on install, load-balancer setup, or stability fix.
#   * Stability & anti-drop upgrades:
#       - Sysctl file renamed to 99-zz-rtt-tunnel-tuning.conf so it is NOT
#         overwritten by /etc/sysctl.d/99-sysctl.conf on reboot.
#       - TCP buffers scaled by RAM (prevents OOM drops on 512MB-1GB VPSes).
#       - Safer MSS clamps (IPv4=1300, IPv6=1200 to leave room for TCP
#         timestamps inside 1280 min MTU); inserted at top of mangle chains
#         and legacy 1340/1220 rules cleaned automatically.
#       - rtt-mss-clamp.service ordered after ufw/firewalld/netfilter-persistent.
#       - Tuned keepalive (30s/10s/4), tcp_retries2=9, tcp_syn_retries=5,
#         tcp_ecn=0, tcp_base_mss=1024, tcp_orphan_retries=3.
#       - Conntrack: tcp_be_liberal=1, established=7200s (> CONN_AGE=4800s),
#         shorter wait timeouts, and hashsize scaled with RAM.
#       - Applies qdisc (fq / fq_codel) immediately to the default interface.
#       - Zero-downtime staging in install_rtt(): downloads & validates before
#         stopping active tunnels; only restarts services that were running.
#       - Container-safe OOMScoreAdjust handling in systemd drop-ins.
#       - Excludes temporary/deprecated IPv6 addresses when displaying host IPv6.
#       - Optional --parallel-cons support (only when RTT binary advertises it).
#   * Bugfixes:
#       - Fixed ssh_ports() for ssh.socket, sshd-session, dropbear & config fallback.
#       - Fixed check_port_free() checking only first listener (missed conflicts).
#       - Fixed cross-conflicts between Multiport (tunnel.service) and LB (lbtunnel.service).
#       - Fixed Iran manual-port silently stripping ":localPort" from "iran:local".
#       - Fixed manual-port pre-validation so aborting mid-list leaves no half-written units.
#       - Fixed v_port/v_range leading zeros, v_ipv6 non-python3 fallback, v_sni/v_host "..".
#       - Fixed set_exec_option()/write_unit() to write atomically with mode 644.
#       - Fixed verify_after_install() reading stale journal logs (now uses --since)
#         and needlessly stripping --ipv6 before checking the actual error.
#       - Fixed count_links() compatibility with older ss (removed -H) and ::ffff:IPv4.
#       - Fixed sync_prompt() restarting on timeout/EOF instead of aborting.
#       - Fixed remove_rtt_service() calling global "systemctl reset-failed".
#       - Fixed install_haproxy() missing apt-get update / error checking.
#       - Fixed start/stop/status/uninstall ignoring custom_tunnel & multisni services
#         and missing root_access guards.
#       - Fixed change_service_option() warning when services use different values.
#       - Fixed IPv6 sysctl check for default/interface disable_ipv6 and kernel boot flag.
#       - Fixed clean, gap-free menu numbering with matching cross-references.
# =========================================================================

#colors
red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
blue='\033[0;34m'
purple='\033[0;35m'
cyan='\033[0;36m'
white='\033[0;37m'
rest='\033[0m'

INSTALL_DIR="/root"
UNIT_DIR="/etc/systemd/system"
TUNNEL_MSS=1300
TUNNEL_MSS_V6=1200
CONN_AGE=4800
DEFAULT_SNI="samsung.com"
DEFAULT_PASSWORD="123"
RTT_INSTALLER_URL="https://raw.githubusercontent.com/radkesvat/ReverseTlsTunnel/master/scripts/install.sh"
RTT_LATEST_API="https://api.github.com/repos/radkesvat/ReverseTlsTunnel/releases/latest"

STATE_DIR="/var/lib/rtt-tunnel"
BACKUP_DIR="$STATE_DIR/backup"
SYSCTL_FILE="/etc/sysctl.d/99-zz-rtt-tunnel-tuning.conf"     # sorts after 99-sysctl.conf
LEGACY_SYSCTL_FILE="/etc/sysctl.d/99-rtt-tunnel-tuning.conf"
IPV6_SYSCTL_FILE="/etc/sysctl.d/99-zz-rtt-ipv6.conf"          # sorts after 99-sysctl.conf
MODULES_FILE="/etc/modules-load.d/rtt-tunnel.conf"
CT_MAX_PATH="/proc/sys/net/netfilter/nf_conntrack_max"
CT_HASHSIZE_PATH="/sys/module/nf_conntrack/parameters/hashsize"
MSS_CLAMP_SCRIPT="/usr/local/sbin/rtt-mss-clamp.sh"
MSS_CLAMP_SERVICE="$UNIT_DIR/rtt-mss-clamp.service"

# Legacy watchdog paths (for detection & removal only)
LEGACY_WD_SCRIPT="/usr/local/sbin/rtt-watchdog.sh"
LEGACY_WD_SERVICE="$UNIT_DIR/rtt-watchdog.service"
LEGACY_WD_TIMER="$UNIT_DIR/rtt-watchdog.timer"
LEGACY_WD_STATE_DIR="/var/lib/rtt-watchdog"
LEGACY_WD_MANUAL_DIR="/run/rtt-watchdog"

KEEP_UFW_FLAG=""
KEEP_OS_LIMIT_FLAG=""
CONN_AGE_FLAG=""
IPV6_FLAG=""
NOISE_FLAG=""
PARALLEL_FLAG=""
LPORT_RANGE="23-65535"
TUNNEL_MODE=""
IP_PROTO="4"
LB_ROLE=""
LB_ARGS=""
REPLY_VALUE=""
PASS_HINT="Password must not contain spaces or any of: \$ % \\ ' \" \` ; | & < > ( ) { } * ?"
declare -a ACTIVE_BEFORE_UPDATE=()

if [ "$EUID" -eq 0 ]; then
    SUDO=""
else
    SUDO="sudo"
fi

root_access() {
    if [ "$EUID" -ne 0 ]; then
        echo -e "${red}This action requires root access. Please run as root.${rest}"
        exit 1
    fi
}

# ------------------------------------------------------------------ helpers
trim() {
    local s="$1"
    s="${s//$'\r'/}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

list_rtt_services() {
    local svc f
    for svc in tunnel.service lbtunnel.service custom_tunnel.service; do
        [ -f "$UNIT_DIR/$svc" ] && echo "$svc"
    done
    for f in "$UNIT_DIR"/rtt-port-*.service "$UNIT_DIR"/multisni-*.service; do
        [ -e "$f" ] && basename "$f"
    done
    return 0
}

list_tunnel_services() {
    local svc f
    for svc in tunnel.service custom_tunnel.service; do
        [ -f "$UNIT_DIR/$svc" ] && echo "$svc"
    done
    for f in "$UNIT_DIR"/rtt-port-*.service "$UNIT_DIR"/multisni-*.service; do
        [ -e "$f" ] && basename "$f"
    done
    return 0
}

list_manual_port_services() {
    local f
    for f in "$UNIT_DIR"/rtt-port-*.service; do
        [ -e "$f" ] && basename "$f"
    done
    return 0
}

exec_line_of() { grep -m1 '^ExecStart=.' "$UNIT_DIR/$1" 2>/dev/null; }

# exec_arg <unit> <--option>  ->  value of --option:value in the ExecStart line
exec_arg() {
    local line tok opt="$2"
    line=$(exec_line_of "$1") || return 0
    line="${line#ExecStart=}"
    local IFS=' '
    local -a toks=()
    read -r -a toks <<< "$line"
    for tok in "${toks[@]}"; do
        case "$tok" in
            "${opt}:"*)
                printf '%s\n' "${tok#"${opt}:"}"
                return 0
                ;;
        esac
    done
    return 0
}

service_role() {
    local l
    l=$(exec_line_of "$1")
    if   [[ "$l" =~ (^|[[:space:]])--kharej([[:space:]]|$) ]]; then echo kharej
    elif [[ "$l" =~ (^|[[:space:]])--iran([[:space:]]|$)   ]]; then echo iran
    else echo other
    fi
}

# portable (no "systemctl show --value": missing on old systemd)
service_pid() {
    local p
    p=$(systemctl show -p MainPID "$1" 2>/dev/null | cut -d= -f2)
    [[ "$p" =~ ^[0-9]+$ ]] || p=0
    echo "$p"
}

# true when service is active and the SAME pid stays alive ~8s => no crash loop
service_stable() {
    local svc="$1" p1 p2
    sleep 3
    systemctl is-active --quiet "$svc" 2>/dev/null || return 1
    p1=$(service_pid "$svc")
    sleep 5
    systemctl is-active --quiet "$svc" 2>/dev/null || return 1
    p2=$(service_pid "$svc")
    [ "$p1" -gt 0 ] && [ "$p1" = "$p2" ] && kill -0 "$p2" 2>/dev/null
}

mask_args() { sed -E 's/(--password:)[^ ]+/\1********/g'; }

strip_brackets() {
    local s="$1"
    s="${s#\[}"
    s="${s%\]}"
    printf '%s' "$s"
}

rtt_version() {
    [ -x "$INSTALL_DIR/RTT" ] || return 0
    timeout 3 "$INSTALL_DIR/RTT" -v 2>&1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1
}

rtt_supports_flag() {
    local flag="$1"
    [ -x "$INSTALL_DIR/RTT" ] || return 1
    timeout 3 "$INSTALL_DIR/RTT" --help 2>&1 | grep -qE -- "(^|[^A-Za-z0-9_-])${flag}([^A-Za-z0-9_-]|$)"
}

version_gt() {
    [ -n "$1" ] && [ -n "$2" ] || return 1
    [ "$1" = "$2" ] && return 1
    [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]
}

# listening_ok <pid>  : does this pid own a listening TCP socket?
listening_ok() {
    [ "${1:-0}" -gt 0 ] 2>/dev/null || return 1
    ss -tlnp 2>/dev/null | grep -q "pid=${1},"
}

canon_ipv6() {
    local ip
    ip=$(strip_brackets "$1")
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import ipaddress, sys; print(ipaddress.IPv6Address(sys.argv[1]).compressed)' "$ip" 2>/dev/null && return 0
    fi
    printf '%s' "${ip,,}"
}

# count_links <pid> <ip_or_host> <port> [exclude_target_ip] [exclude_target_port]
# Established sockets of <pid> towards peer ip:port (compatible with older ss lacking -H)
count_links() {
    local pid="$1" raw_ip port="$3" excl_ip="" excl_port="${5:-}" target excl_addr=""
    raw_ip=$(strip_brackets "$2")
    [ -n "${4:-}" ] && excl_ip=$(strip_brackets "$4")
    [ "${pid:-0}" -gt 0 ] 2>/dev/null || { echo 0; return; }
    if v_ipv6 "$raw_ip"; then
        target=$(canon_ipv6 "$raw_ip")
        ss -tnp state established 2>/dev/null | awk -v pid="pid=${pid}," -v ip="$target" -v port="$port" '
            NR == 1 && ($1 == "State" || $1 == "Recv-Q") { next }
            index($0, pid) > 0 {
                p = tolower($4)
                if (p == "[" ip "]:" port || p == ip ":" port) c++
            }
            END { print c + 0 }
        '
    elif v_ipv4 "$raw_ip"; then
        ss -tnp state established 2>/dev/null | awk -v pid="pid=${pid}," -v ip="$raw_ip" -v port="$port" '
            NR == 1 && ($1 == "State" || $1 == "Recv-Q") { next }
            index($0, pid) > 0 {
                p = tolower($4)
                if (p == ip ":" port || p == "[::ffff:" ip "]:" port || p == "::ffff:" ip ":" port) c++
            }
            END { print c + 0 }
        '
    else
        if [ -n "$excl_ip" ] && [ -n "$excl_port" ]; then
            excl_addr="${excl_ip,,}:${excl_port}"
        fi
        ss -tnp state established 2>/dev/null | awk -v pid="pid=${pid}," -v suffix=":${port}" -v excl="$excl_addr" -v eip="${excl_ip,,}" -v eport="$excl_port" '
            NR == 1 && ($1 == "State" || $1 == "Recv-Q") { next }
            index($0, pid) > 0 {
                p = tolower($4)
                if (substr(p, length(p) - length(suffix) + 1) != suffix) next
                if (p ~ /^(127\.|\[::1\]|::1:)/) next
                if (excl != "" && (p == excl || p == "[" eip "]:" eport || p == "[::ffff:" eip "]:" eport || p == "::ffff:" eip ":" eport)) next
                c++
            }
            END { print c + 0 }
        '
    fi
}

default_iface() {
    ip -o route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}'
}

is_container() {
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        systemd-detect-virt -c -q 2>/dev/null
        return $?
    fi
    [ -f /proc/vz/veinfo ] || grep -qaE 'container=|lxc|docker|podman' /proc/1/environ 2>/dev/null
}

# ------------------------------------------------- legacy watchdog cleanup
legacy_watchdog_present() {
    [ -f "$LEGACY_WD_TIMER" ] \
        || [ -f "$LEGACY_WD_SERVICE" ] \
        || [ -f "$LEGACY_WD_SCRIPT" ] \
        || [ -d "$LEGACY_WD_STATE_DIR" ] \
        || [ -d "$LEGACY_WD_MANUAL_DIR" ] \
        || systemctl is-active --quiet rtt-watchdog.timer 2>/dev/null \
        || systemctl is-enabled --quiet rtt-watchdog.timer 2>/dev/null
}

cleanup_legacy_watchdog() {
    legacy_watchdog_present || return 0
    echo -e "${yellow}===> Legacy watchdog detected (v5.2/v5.3) - disabling and removing it...${rest}"
    $SUDO systemctl disable --now rtt-watchdog.timer >/dev/null 2>&1
    $SUDO systemctl stop rtt-watchdog.service >/dev/null 2>&1
    $SUDO systemctl disable rtt-watchdog.service >/dev/null 2>&1
    $SUDO rm -f "$LEGACY_WD_TIMER" "$LEGACY_WD_SERVICE" "$LEGACY_WD_SCRIPT"
    $SUDO rm -rf "$LEGACY_WD_STATE_DIR" "$LEGACY_WD_MANUAL_DIR"
    $SUDO systemctl daemon-reload
    $SUDO systemctl reset-failed rtt-watchdog.service rtt-watchdog.timer >/dev/null 2>&1
    echo -e "${green}Legacy watchdog removed cleanly.${rest}"
}

# ---------------------------------------------------------------- validators
v_ipv4() {
    local ip="$1" o
    local IFS=.
    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    for o in $ip; do
        [ "$((10#$o))" -le 255 ] || return 1
    done
    return 0
}

v_ipv6() {
    local ip dbl part left right has_dbl=0 groups=0
    ip=$(strip_brackets "$1")
    [[ "$ip" == *:* ]] || return 1
    [[ "$ip" =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
    # Reject triple colon or multiple ::
    [[ "$ip" == *:::* ]] && return 1
    dbl="${ip#*::}"
    if [ "$dbl" != "$ip" ]; then
        has_dbl=1
        [[ "$dbl" == *::* ]] && return 1
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import ipaddress, sys; ipaddress.IPv6Address(sys.argv[1])' "$ip" 2>/dev/null
        return $?
    fi
    # Pure-bash fallback
    if [ "$has_dbl" -eq 0 ]; then
        [[ "$ip" == :* || "$ip" == *: ]] && return 1
    else
        [[ "$ip" =~ ^:[^:] || "$ip" =~ [^:]:$ ]] && return 1
    fi
    local -a sides=() arr=()
    if [ "$has_dbl" -eq 1 ]; then
        left="${ip%%::*}"
        right="${ip#*::}"
        sides=("$left" "$right")
    else
        sides=("$ip")
    fi
    local side
    for side in "${sides[@]}"; do
        [ -z "$side" ] && continue
        IFS=':' read -r -a arr <<< "$side"
        for part in "${arr[@]}"; do
            [ -n "$part" ] || return 1
            if [[ "$part" == *.* ]]; then
                # IPv4-embedded address is only valid at the very end
                [ "$part" == "${arr[$((${#arr[@]} - 1))]}" ] || return 1
                v_ipv4 "$part" || return 1
                groups=$((groups + 2))
            else
                [[ "$part" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
                groups=$((groups + 1))
            fi
        done
    done
    if [ "$has_dbl" -eq 1 ]; then
        [ "$groups" -lt 8 ] || return 1
    else
        [ "$groups" -eq 8 ] || return 1
    fi
    return 0
}

v_host() {
    v_ipv4 "$1" && return 0
    v_ipv6 "$1" && return 0
    [[ "$1" == *..* || "$1" == *.-* || "$1" == *-.* ]] && return 1
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}

v_sni() {
    [[ "$1" == *..* || "$1" == *.-* || "$1" == *-.* ]] && return 1
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]]
}

v_pass() {
    [ -n "$1" ] || return 1
    [[ "$1" =~ [[:space:]] ]] && return 1
    case "$1" in
        *'$'*|*'%'*|*'\'*|*'"'*|*"'"*|*'`'*|*';'*|*'|'*|*'&'*|*'<'*|*'>'*|*'('*|*')'*|*'{'*|*'}'*|*'*'*|*'?'*) return 1 ;;
    esac
    return 0
}

v_posint()        { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }
v_age()           { [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]] && { [ "$1" -eq 0 ] || [ "$1" -ge 60 ]; }; }
v_port()          { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]; }
v_parallel_cons() { [[ "$1" =~ ^[1-9][0-9]?$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 64 ]; }

v_range() {
    local a b
    [[ "$1" =~ ^([1-9][0-9]{0,4})-([1-9][0-9]{0,4})$ ]] || return 1
    a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}
    [ "$a" -ge 23 ] && [ "$b" -le 65535 ] && [ "$a" -le "$b" ]
}

# Validates comma-separated ports for Kharej: "2087", "443,2087,8443", or "8443:2087,443"
v_manual_ports() {
    local spec="${1// /}" item a b
    local -a items=()
    [ -n "$spec" ] || return 1
    [[ "$spec" == ,* || "$spec" == *, || "$spec" == *,,* ]] && return 1
    IFS=',' read -r -a items <<< "$spec"
    for item in "${items[@]}"; do
        [ -n "$item" ] || return 1
        if [[ "$item" == *:* ]]; then
            [[ "$item" =~ ^([1-9][0-9]{0,4}):([1-9][0-9]{0,4})$ ]] || return 1
            a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}
            v_port "$a" && v_port "$b" || return 1
        else
            v_port "$item" || return 1
        fi
    done
    return 0
}

# Validates comma-separated ports for Iran (single ports only, no IranPort:LocalPort mapping)
v_manual_ports_iran() {
    local spec="${1// /}" item
    local -a items=()
    [ -n "$spec" ] || return 1
    [[ "$spec" == ,* || "$spec" == *, || "$spec" == *,,* ]] && return 1
    IFS=',' read -r -a items <<< "$spec"
    for item in "${items[@]}"; do
        [ -n "$item" ] || return 1
        [[ "$item" == *:* ]] && return 1
        v_port "$item" || return 1
    done
    return 0
}

# range_has <a-b> <port>...  : true if ANY of the ports is inside the range
range_has() {
    local a=${1%-*} b=${1#*-} p
    shift
    for p in "$@"; do
        [ "$p" -ge "$a" ] && [ "$p" -le "$b" ] && return 0
    done
    return 1
}

# prompt_valid "<prompt>" <validator> "<error text>" [default]  -> $REPLY_VALUE
prompt_valid() {
    local v
    while true; do
        if ! read -r -p "$1" v; then
            echo
            echo "No input - aborting."
            exit 1
        fi
        v=$(trim "$v")
        v="${v:-${4:-}}"
        if "$2" "$v"; then
            REPLY_VALUE="$v"
            return 0
        fi
        echo -e "${red}$3${rest}"
    done
}

confirm() {   # default answer is NO
    local a
    read -r -p "$1 [y/N]: " a || return 1
    a=$(trim "$a")
    [[ "$a" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# -------------------------------------------------------------- system prep
detect_distribution() {
    local os_id="" os_like=""
    if [ ! -f /etc/os-release ]; then
        echo -e "${red}Unsupported distribution (/etc/os-release not found)!${rest}"
        exit 1
    fi
    # shellcheck disable=SC1091
    source /etc/os-release
    os_id="${ID:-}"
    os_like="${ID_LIKE:-}"
    case "$os_id" in
        ubuntu|debian|linuxmint|kali|pop|raspbian)
            package_manager="apt-get"
            ;;
        fedora)
            package_manager="dnf"
            ;;
        centos|rocky|almalinux|rhel|ol|amzn)
            if command -v dnf >/dev/null 2>&1; then
                package_manager="dnf"
            else
                package_manager="yum"
            fi
            ;;
        *)
            if [[ " $os_like " == *" debian "* || " $os_like " == *" ubuntu "* ]]; then
                package_manager="apt-get"
            elif [[ " $os_like " == *" fedora "* ]]; then
                package_manager="dnf"
            elif [[ " $os_like " == *" rhel "* || " $os_like " == *" centos "* ]]; then
                if command -v dnf >/dev/null 2>&1; then package_manager="dnf"; else package_manager="yum"; fi
            else
                echo -e "${red}Unsupported distribution: ${os_id:-unknown}${rest}"
                exit 1
            fi
            ;;
    esac
}

check_dependencies() {
    detect_distribution

    local missing=() dep
    for dep in wget curl unzip iptables; do
        command -v "$dep" > /dev/null 2>&1 || missing+=("$dep")
    done
    if ! command -v ss > /dev/null 2>&1; then
        if [ "$package_manager" == "apt-get" ]; then missing+=("iproute2"); else missing+=("iproute"); fi
    fi
    if ! command -v pkill > /dev/null 2>&1 || ! command -v pgrep > /dev/null 2>&1; then
        if [ "$package_manager" == "apt-get" ]; then missing+=("procps"); else missing+=("procps-ng"); fi
    fi

    if [ ${#missing[@]} -gt 0 ]; then
        echo -e "${yellow}Installing missing packages: ${missing[*]}${rest}"
        if [ "$package_manager" == "apt-get" ]; then
            if ! $SUDO env DEBIAN_FRONTEND=noninteractive apt-get update -qq; then
                echo -e "${yellow}Warning: apt-get update returned an error; attempting package install anyway.${rest}"
            fi
            if ! $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"; then
                echo -e "${red}Failed to install required packages: ${missing[*]}${rest}"
                exit 1
            fi
        else
            if ! $SUDO "${package_manager}" install -y "${missing[@]}"; then
                echo -e "${red}Failed to install required packages: ${missing[*]}${rest}"
                exit 1
            fi
        fi
    fi

    for dep in wget curl unzip iptables ss pkill pgrep; do
        if ! command -v "$dep" > /dev/null 2>&1; then
            echo -e "${red}Required command '$dep' is still missing. Install it manually and run the script again.${rest}"
            exit 1
        fi
    done
}

# firewalld: opens a port or range (e.g. "2087" or "23-65535") for both IPv4 & IPv6
open_firewalld_range() {
    if command -v firewall-cmd &> /dev/null && $SUDO systemctl is-active --quiet firewalld; then
        echo -e "${yellow}firewalld detected and active. Opening ${1}/tcp...${rest}"
        if ! $SUDO firewall-cmd --permanent --add-port="${1}/tcp" >/dev/null 2>&1 \
            || ! $SUDO firewall-cmd --reload >/dev/null 2>&1; then
            echo -e "${yellow}Warning: failed to update firewalld for ${1}/tcp. Check manually: firewall-cmd --list-ports${rest}"
        fi
    fi
}

prompt_keep_ufw() {
    KEEP_UFW_FLAG=""
    if command -v ufw &> /dev/null && $SUDO ufw status 2>/dev/null | grep -q "Status: active"; then
        echo -e "${yellow}UFW is active on this server. By default RTT disables UFW when it starts.${rest}"
        if confirm "Keep UFW active instead (adds --keep-ufw)?"; then
            KEEP_UFW_FLAG=" --keep-ufw"
            if [ "$IP_PROTO" == "6" ] && [ -f /etc/default/ufw ] && ! grep -qi '^IPV6=yes' /etc/default/ufw; then
                echo -e "${yellow}Warning: IPV6 is not set to 'yes' in /etc/default/ufw - IPv6 tunnel traffic may be blocked.${rest}"
            fi
        fi
    fi
}

# open_ufw_range <port_or_a:b>
open_ufw_range() {
    if [ -n "$KEEP_UFW_FLAG" ]; then
        if ! $SUDO ufw allow "${1}/tcp" >/dev/null 2>&1; then
            echo -e "${yellow}Warning: failed to run 'ufw allow ${1}/tcp'. Check manually: ufw status${rest}"
        fi
    fi
}

# ---------------------------------------------------------------- pre-checks
ssh_ports() {
    local t_out=""
    t_out=$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}')
    {
        ss -tlnp 2>/dev/null | grep -E '"sshd"|"ssh"|"sshd-session"|"dropbear"' | awk '{print $4}' | sed 's/.*://'
        if [ -n "$t_out" ]; then
            printf '%s\n' "$t_out"
        else
            # Fallback if sshd -T fails (e.g. missing /run/sshd)
            grep -hE '^[[:space:]]*[Pp][Oo][Rr][Tt][[:space:]]+[0-9]+' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $2}'
        fi
        # Ubuntu 22.10+/24.04 systemd socket-activated SSH
        systemctl show -p Listen ssh.socket 2>/dev/null | grep -oE ':[0-9]+' | tr -d ':'
        [ -n "${SSH_CONNECTION:-}" ] && echo "$SSH_CONNECTION" | awk '{print $4}'
    } | grep -E '^[0-9]+$' | sort -un
}

# SSH ports >= 23 (the ones a multiport range could swallow)
ssh_conflict_ports() {
    local p
    for p in $(ssh_ports); do
        [ "$p" -ge 23 ] && echo "$p"
    done
    return 0
}

# Multiport always needs 443 for the tunnel itself; if sshd is on 443 no safe range exists
abort_if_ssh_on_443() {
    if [[ " $* " == *" 443 "* ]]; then
        echo -e "${red}sshd listens on port 443. Multiport needs 443 for the tunnel and would cut your SSH access.${rest}"
        echo -e "${yellow}Move SSH to another port, or use Manual Port Forwarding (menu 1 -> mode 2) instead.${rest}"
        exit 1
    fi
}

# Computes the largest safe range inside 23-65535 containing 443 that excludes ALL ssh ports
compute_safe_lport_range() {
    local low=23 high=65535 p
    for p in "$@"; do
        [ "$p" -lt 23 ] && continue
        if [ "$p" -lt 443 ] && [ "$p" -ge "$low" ]; then
            low=$((p + 1))
        elif [ "$p" -gt 443 ] && [ "$p" -le "$high" ]; then
            high=$((p - 1))
        fi
    done
    echo "${low}-${high}"
}

choose_lport_range() {
    LPORT_RANGE="23-65535"
    local in sug
    local -a conflict=()
    mapfile -t conflict < <(ssh_conflict_ports)
    [ ${#conflict[@]} -eq 0 ] && return 0
    abort_if_ssh_on_443 "${conflict[@]}"

    sug=$(compute_safe_lport_range "${conflict[@]}")
    echo -e "${red}WARNING: sshd listens on port(s): ${conflict[*]} - inside the forwarded range 23-65535.${rest}"
    echo -e "${yellow}RTT would redirect SSH into the tunnel and you would lose access to this server.${rest}"
    if [ "${sug%-*}" = "${sug#*-}" ]; then
        echo -e "${yellow}Only port 443 is outside your SSH port(s). Consider Manual Port Forwarding instead.${rest}"
    fi
    echo "Enter a range that includes 443 but excludes your SSH port(s), e.g. ${sug}, or type 'force' to keep 23-65535."
    while true; do
        read -r -p "Forward port range: " in || exit 1
        in=$(trim "$in")
        [ "$in" == "force" ] && return 0
        if v_range "$in" && range_has "$in" 443 && ! range_has "$in" "${conflict[@]}"; then
            LPORT_RANGE="$in"
            return 0
        fi
        echo -e "${red}Invalid. Use a range such as ${sug} that includes 443 and excludes: ${conflict[*]}${rest}"
    done
}

# check_port_free <port> : returns 0 if free/RTT-only or user confirmed, 1 if user aborted
check_port_free() {
    local port="$1" others
    others=$(ss -tlnp 2>/dev/null \
        | awk -v p="$port" '$4 ~ ("[:.]" p "$")' \
        | grep -oE '"[^"]+"' \
        | grep -vx '"RTT"' \
        | sort -u \
        | tr '\n' ' ')
    others=$(trim "$others")
    [ -n "$others" ] || return 0
    echo -e "${yellow}Port $port is already in use by ${others}.${rest}"
    echo "Nothing else may listen on port $port on this Iran server."
    confirm "Continue anyway?" || return 1
    return 0
}

check_port_443_free() { check_port_free 443 || { echo "Aborted."; exit 1; }; }

check_sni_dns() {
    local out
    if ! out=$(timeout 6 getent ahosts "$1" 2>/dev/null) || [ -z "$out" ]; then
        echo -e "${yellow}Warning: this server cannot resolve '$1'.${rest}"
        echo -e "${yellow}RTT fails with 'Resource temporarily unavailable' when the SNI domain has no IP. Pick another SNI or fix the DNS resolvers (e.g. 1.1.1.1 / 8.8.8.8).${rest}"
        return 1
    fi
    if printf '%s\n' "$out" | awk '{print $1}' | grep -q '^10\.10\.34\.'; then
        echo -e "${yellow}Warning: '$1' resolves to 10.10.34.x (Iran filtering sinkhole). Pick a cleaner/domestic SNI if you experience drops or TLS handshake errors.${rest}"
    fi
    return 0
}

tcp_probe() {   # <ip_or_host> <port>
    local raw_ip port="$2"
    raw_ip=$(strip_brackets "$1")
    if command -v python3 >/dev/null 2>&1; then
        python3 -c '
import socket, sys
s = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5)
s.close()
' "$raw_ip" "$port" 2>/dev/null
        return $?
    fi
    if command -v nc >/dev/null 2>&1; then
        nc -z -w 5 "$raw_ip" "$port" >/dev/null 2>&1
        return $?
    fi
    if v_ipv6 "$raw_ip"; then
        return 1
    fi
    timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$raw_ip" "$port" 2>/dev/null
}

check_iran_reachable() {   # <ip> <port>
    local raw_ip
    raw_ip=$(strip_brackets "$1")
    if tcp_probe "$raw_ip" "$2"; then
        echo -e "${green}Iran server ${raw_ip}:${2} is reachable.${rest}"
    else
        echo -e "${yellow}Cannot reach ${raw_ip}:${2} right now. Expected if the Iran side is not installed/started yet; otherwise check the IP, IPv6 routing, and the Iran firewall (port $2).${rest}"
    fi
}

# Global, non-deprecated, non-temporary IPv6 addresses (avoids pointing Kharej at expiring privacy IPs)
server_ipv6_addrs() {
    local addrs
    addrs=$(ip -6 -o addr show scope global 2>/dev/null \
        | awk '!/deprecated/ && !/temporary/ && !/tentative/ {print $4}' \
        | cut -d/ -f1)
    if [ -z "$addrs" ]; then
        addrs=$(ip -6 -o addr show scope global 2>/dev/null \
            | awk '!/deprecated/ {print $4}' \
            | cut -d/ -f1)
    fi
    printf '%s\n' "$addrs"
}

check_ipv6_ready() {
    local dis_all dis_def dis_if iface addrs
    if [ ! -f /proc/net/if_inet6 ]; then
        echo -e "${red}WARNING: IPv6 appears disabled at kernel boot (no /proc/net/if_inet6, e.g. ipv6.disable=1).${rest}"
        echo -e "${yellow}Enable IPv6 in GRUB/kernel parameters and reboot before using IPv6 tunnels.${rest}"
        return 1
    fi
    iface=$(default_iface)
    dis_all=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null)
    dis_def=$(sysctl -n net.ipv6.conf.default.disable_ipv6 2>/dev/null)
    dis_if=""
    [ -n "$iface" ] && dis_if=$(sysctl -n "net.ipv6.conf.${iface}.disable_ipv6" 2>/dev/null)

    if [ "$dis_all" == "1" ] || [ "$dis_def" == "1" ] || [ "$dis_if" == "1" ]; then
        echo -e "${red}WARNING: IPv6 is currently disabled in sysctl (all=${dis_all:-?}, default=${dis_def:-?}${iface:+, ${iface}=${dis_if:-?}}).${rest}"
        if confirm "Enable IPv6 in sysctl now (persistent across reboots)?"; then
            $SUDO sysctl -w net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1
            [ -n "$iface" ] && $SUDO sysctl -w "net.ipv6.conf.${iface}.disable_ipv6=0" >/dev/null 2>&1
            {
                printf 'net.ipv6.conf.all.disable_ipv6 = 0\n'
                printf 'net.ipv6.conf.default.disable_ipv6 = 0\n'
                [ -n "$iface" ] && printf 'net.ipv6.conf.%s.disable_ipv6 = 0\n' "$iface"
            } > "$IPV6_SYSCTL_FILE"
            sleep 2
        fi
    fi
    addrs=$(server_ipv6_addrs | tr '\n' ' ')
    addrs=$(trim "$addrs")
    if [ -n "$addrs" ]; then
        echo -e "${green}Detected IPv6 on this server: ${addrs}${rest}"
    else
        echo -e "${yellow}Warning: no permanent global IPv6 address detected on this server (ip -6 addr show scope global). Make sure IPv6 is configured on your VPS/interface.${rest}"
    fi
}

# Flags shared by every new install (both roles).
# compute_common_flags [ip_proto: 4|6]
compute_common_flags() {
    local proto="${1:-4}" v
    KEEP_OS_LIMIT_FLAG=""
    CONN_AGE_FLAG=""
    IPV6_FLAG=""
    if [ ! -w /proc/sys/fs/file-max ]; then
        KEEP_OS_LIMIT_FLAG=" --keep-os-limit"
        echo -e "${yellow}Cannot raise fs.file-max here (container?) - adding --keep-os-limit.${rest}"
    fi
    v=$(rtt_version)
    if [ -z "$v" ] || version_gt "$v" "5.4"; then
        CONN_AGE_FLAG=" --connection-age:$CONN_AGE"
    else
        echo -e "${yellow}RTT $v is older than 5.5 - skipping --connection-age.${rest}"
    fi
    if [ "$proto" == "6" ] && rtt_supports_flag "--ipv6"; then
        IPV6_FLAG=" --ipv6"
    fi
}

prompt_parallel_cons() {
    local pval
    PARALLEL_FLAG=""
    rtt_supports_flag "--parallel-cons" || return 0
    if confirm "Customize --parallel-cons (default: RTT built-in; lower e.g. 4 for LB or 6-8 for stability)?"; then
        prompt_valid "Enter parallel connections (1-64): " v_parallel_cons "Enter a whole number between 1 and 64."
        pval="$REPLY_VALUE"
        PARALLEL_FLAG=" --parallel-cons:$pval"
    fi
}

# ------------------------------------------------- kernel / MSS / hardening
is_iran_role() {
    local svc
    while read -r svc; do
        [ -n "$svc" ] || continue
        [ "$(service_role "$svc")" == "iran" ] && return 0
    done < <(list_rtt_services)
    return 1
}

write_mss_clamp() {
    local tmp_script tmp_unit
    tmp_script=$(mktemp "${MSS_CLAMP_SCRIPT}.XXXXXX") || return 1
    {
        echo '#!/bin/bash'
        echo "MSS=$TUNNEL_MSS"
        echo "MSS_V6=$TUNNEL_MSS_V6"
        cat <<'EOF'
# Clamp TCP SYN MSS so tunnel traffic avoids fragmentation & PMTU black holes.
# Loopback is skipped: Kharej -> 127.0.0.1 / ::1 keeps its full MSS.
ipt()  { timeout 15 iptables  -w "$@"; }
ip6t() { timeout 15 ip6tables -w "$@"; }

modprobe xt_TCPMSS 2>/dev/null || true

# Check if IPv4 mangle table is usable (may be unavailable on restricted containers)
if ! ipt -t mangle -S >/dev/null 2>&1; then
    echo "Warning: iptables mangle table unavailable - skipping MSS clamp." >&2
    exit 0
fi

# Clean up rules written by older script versions (old MSS values & rules without ! lo)
for ch in INPUT OUTPUT; do
    for old in 1340 "$MSS"; do
        while ipt -t mangle -D "$ch" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$old" 2>/dev/null; do :; done
    done
done
while ipt -t mangle -D INPUT   ! -i lo -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1340 2>/dev/null; do :; done
while ipt -t mangle -D OUTPUT  ! -o lo -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1340 2>/dev/null; do :; done
while ipt -t mangle -D FORWARD         -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1340 2>/dev/null; do :; done

ensure_v4() {
    local chain="$1"
    shift
    ipt -t mangle -C "$chain" "$@" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS" 2>/dev/null \
        || ipt -t mangle -I "$chain" 1 "$@" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS"
}
rc=0
ensure_v4 INPUT  ! -i lo || rc=1
ensure_v4 OUTPUT ! -o lo || rc=1
ensure_v4 FORWARD        || rc=1

# IPv6 MSS clamp (leaves room for TCP timestamps inside IPv6 1280-byte minimum MTU)
if [ -f /proc/net/if_inet6 ] && command -v ip6tables >/dev/null 2>&1 && ip6t -t mangle -S >/dev/null 2>&1; then
    for ch in INPUT OUTPUT; do
        for old in 1220 "$MSS_V6"; do
            while ip6t -t mangle -D "$ch" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$old" 2>/dev/null; do :; done
        done
    done
    while ip6t -t mangle -D INPUT   ! -i lo -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null; do :; done
    while ip6t -t mangle -D OUTPUT  ! -o lo -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null; do :; done
    while ip6t -t mangle -D FORWARD         -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null; do :; done

    ensure_v6() {
        local chain="$1"
        shift
        ip6t -t mangle -C "$chain" "$@" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS_V6" 2>/dev/null \
            || ip6t -t mangle -I "$chain" 1 "$@" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS_V6"
    }
    ensure_v6 INPUT  ! -i lo || rc=1
    ensure_v6 OUTPUT ! -o lo || rc=1
    ensure_v6 FORWARD        || rc=1
fi
exit "$rc"
EOF
    } > "$tmp_script" && chmod 755 "$tmp_script" && mv -f "$tmp_script" "$MSS_CLAMP_SCRIPT" || { rm -f "$tmp_script"; return 1; }

    tmp_unit=$(mktemp "${MSS_CLAMP_SERVICE}.XXXXXX") || return 1
    cat <<EOF > "$tmp_unit"
[Unit]
Description=RTT tunnel MSS clamp (IPv4 + IPv6)
After=network-online.target ufw.service firewalld.service netfilter-persistent.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$MSS_CLAMP_SCRIPT
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$tmp_unit" && mv -f "$tmp_unit" "$MSS_CLAMP_SERVICE" || { rm -f "$tmp_unit"; return 1; }
}

harden_services() {
    local svc d pid oom_line="" tmp
    if ! is_container; then
        oom_line="OOMScoreAdjust=-500"
    fi
    while read -r svc; do
        [ -n "$svc" ] || continue
        d="$UNIT_DIR/${svc}.d"
        mkdir -p "$d"
        tmp=$(mktemp "$d/.10-rtt-stability.conf.XXXXXX") || continue
        cat > "$tmp" <<EOF
[Unit]
StartLimitIntervalSec=0
After=network-online.target
Wants=network-online.target

[Service]
Restart=always
RestartSec=2
TimeoutStopSec=10
LimitNOFILE=1048576
TasksMax=infinity
${oom_line}
EOF
        chmod 644 "$tmp" && mv -f "$tmp" "$d/10-rtt-stability.conf" || rm -f "$tmp"
        if [ -n "$oom_line" ]; then
            pid=$(service_pid "$svc")
            if [ "$pid" -gt 0 ]; then
                { echo -500 > "/proc/$pid/oom_score_adj"; } 2>/dev/null
            fi
        fi
    done < <(list_rtt_services)
    $SUDO systemctl daemon-reload
}

apply_kernel_tuning() {
    echo -e "${cyan}===> Applying kernel/network stability profile (v5.4)...${rest}"

    local cc="bbr" qdisc="fq" mem_mb ct_max ct_hash buf_max rmem_def wmem_def
    local ct_block="" v6_block="" fmax_block="" iface tmp_sysctl

    if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null \
        && ! modprobe tcp_bbr 2>/dev/null; then
        echo -e "${yellow}BBR module not available, falling back to cubic + fq_codel.${rest}"
        cc="cubic"
        qdisc="fq_codel"
    elif ! modprobe sch_fq 2>/dev/null && ! command -v tc >/dev/null 2>&1; then
        # Fallback if sch_fq cannot be loaded and tc is unavailable to verify built-in support
        qdisc="fq_codel"
    fi

    mem_mb=$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
    if [ "${mem_mb:-0}" -ge 3500 ]; then
        ct_max=524288
        buf_max=16777216
        rmem_def=262144
        wmem_def=262144
    elif [ "${mem_mb:-0}" -ge 1500 ]; then
        ct_max=262144
        buf_max=8388608
        rmem_def=212992
        wmem_def=212992
    else
        ct_max=131072
        buf_max=4194304
        rmem_def=131072
        wmem_def=131072
    fi
    ct_hash=$((ct_max / 4))

    # Persist required modules at boot
    mkdir -p "$(dirname "$MODULES_FILE")"
    : > "$MODULES_FILE"
    [ "$cc" == "bbr" ] && printf 'tcp_bbr\n' >> "$MODULES_FILE"
    [ "$qdisc" == "fq" ] && printf 'sch_fq\n' >> "$MODULES_FILE"
    if is_iran_role; then
        modprobe nf_conntrack 2>/dev/null || true
        printf 'nf_conntrack\n' >> "$MODULES_FILE"
    fi

    if [ -e "$CT_MAX_PATH" ]; then
        if [ -w "$CT_HASHSIZE_PATH" ]; then
            { echo "$ct_hash" > "$CT_HASHSIZE_PATH"; } 2>/dev/null || true
        fi
        ct_block="# Conntrack: bigger table; tolerate out-of-window packets on jittery paths
# Established timeout (7200s = 2h) stays above CONN_AGE (${CONN_AGE}s) while clearing dead entries faster
net.netfilter.nf_conntrack_max = $ct_max
net.netfilter.nf_conntrack_tcp_be_liberal = 1
net.netfilter.nf_conntrack_tcp_timeout_established = 7200
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_close_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_fin_wait = 30"
    fi

    if [ -e /proc/sys/net/ipv6/bindv6only ]; then
        v6_block="# Ensure dual-stack IPv6 sockets also accept IPv4 connections
net.ipv6.bindv6only = 0"
    fi

    if [ -w /proc/sys/fs/file-max ]; then
        fmax_block="fs.file-max = 2097152"
    fi

    # Remove legacy filename that sorted before 99-sysctl.conf
    if [ -f "$LEGACY_SYSCTL_FILE" ]; then
        $SUDO rm -f "$LEGACY_SYSCTL_FILE"
    fi

    tmp_sysctl=$(mktemp "${SYSCTL_FILE}.XXXXXX") || return 1
    cat <<EOF > "$tmp_sysctl"
# RTT tunnel stability profile (v5.4) - generated by the RTT installer
# File starts with 99-zz- so it overrides /etc/sysctl.d/99-sysctl.conf on boot.

# Congestion control
net.core.default_qdisc = $qdisc
net.ipv4.tcp_congestion_control = $cc

# Buffers: scaled to VPS RAM (${mem_mb:-unknown} MB) to prevent OOM drops
net.core.netdev_max_backlog = 10000
net.core.rmem_max = $buf_max
net.core.wmem_max = $buf_max
net.core.rmem_default = $rmem_def
net.core.wmem_default = $wmem_def
net.ipv4.tcp_rmem = 4096 131072 $buf_max
net.ipv4.tcp_wmem = 4096 65536 $buf_max
net.ipv4.tcp_moderate_rcvbuf = 1

# Tunnel responsiveness & middlebox compatibility
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_fastopen = 0
net.ipv4.tcp_ecn = 0

# Probe path MTU when ICMP is filtered (PMTU black hole => stalled tunnel)
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_base_mss = 1024

# Dead-connection detection balanced for lossy/jittery Iran <-> Kharej paths
# Keepalive warms NAT/ISP state tables every 30s; retries2=9 survives brief flaps
net.ipv4.tcp_retries2 = 9
net.ipv4.tcp_keepalive_time = 30
net.ipv4.tcp_keepalive_intvl = 10
net.ipv4.tcp_keepalive_probes = 4
net.ipv4.tcp_syn_retries = 5
net.ipv4.tcp_synack_retries = 3
net.ipv4.tcp_orphan_retries = 3
net.ipv4.tcp_fin_timeout = 20
net.ipv4.tcp_tw_reuse = 1

# Listen / SYN backlog & ephemeral ports (avoids common panel ports 2053-9443)
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.ip_local_port_range = 10000 65535

# Standard reordering handling
net.ipv4.tcp_reordering = 3
net.ipv4.tcp_max_reordering = 300
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1

$fmax_block
$v6_block
$ct_block
EOF
    chmod 644 "$tmp_sysctl" && mv -f "$tmp_sysctl" "$SYSCTL_FILE" || { rm -f "$tmp_sysctl"; return 1; }

    if ! $SUDO sysctl -e -q -p "$SYSCTL_FILE" > /dev/null 2>&1; then
        echo -e "${yellow}Some kernel parameters could not be applied (normal on containers / OpenVZ).${rest}"
    fi

    # Activate chosen qdisc immediately on the default-route interface (no reboot needed)
    iface=$(default_iface)
    if [ -n "$iface" ] && command -v tc >/dev/null 2>&1; then
        if ! $SUDO tc qdisc replace dev "$iface" root "$qdisc" >/dev/null 2>&1; then
            if [ "$qdisc" == "fq" ]; then
                if $SUDO tc qdisc replace dev "$iface" root fq_codel >/dev/null 2>&1; then
                    sed -i 's/^net.core.default_qdisc = fq$/net.core.default_qdisc = fq_codel/' "$SYSCTL_FILE"
                    sed -i '/^sch_fq$/d' "$MODULES_FILE"
                    $SUDO sysctl -q -w net.core.default_qdisc=fq_codel >/dev/null 2>&1 || true
                    qdisc="fq_codel"
                fi
            fi
        fi
    fi

    if write_mss_clamp; then
        $SUDO systemctl daemon-reload
        $SUDO systemctl enable rtt-mss-clamp.service > /dev/null 2>&1
        if ! $SUDO systemctl restart rtt-mss-clamp.service; then
            echo -e "${yellow}Warning: rtt-mss-clamp.service failed to start. Check: journalctl -u rtt-mss-clamp.service -n 20${rest}"
        fi
    else
        echo -e "${yellow}Warning: failed to write $MSS_CLAMP_SCRIPT.${rest}"
    fi

    harden_services

    echo -e "${green}===> Tuning applied. cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null), qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null), retries2=$(sysctl -n net.ipv4.tcp_retries2 2>/dev/null), keepalive=$(sysctl -n net.ipv4.tcp_keepalive_time 2>/dev/null)s, MSS=${TUNNEL_MSS}/${TUNNEL_MSS_V6}${rest}"
}

# ------------------------------------------------------ RTT binary handling
stop_all_rtt_services() {
    local svc i
    ACTIVE_BEFORE_UPDATE=()
    while read -r svc; do
        [ -n "$svc" ] || continue
        if systemctl is-active --quiet "$svc" 2>/dev/null; then
            ACTIVE_BEFORE_UPDATE+=("$svc")
        fi
        $SUDO systemctl stop "$svc" 2>/dev/null
    done < <(list_rtt_services)
    pkill -x RTT 2>/dev/null
    for i in 1 2 3 4 5; do
        pgrep -x RTT >/dev/null 2>&1 || break
        sleep 1
    done
    pgrep -x RTT >/dev/null 2>&1 && pkill -9 -x RTT 2>/dev/null && sleep 1
}

restart_previous_rtt_services() {
    local svc
    for svc in "${ACTIVE_BEFORE_UPDATE[@]}"; do
        [ -f "$UNIT_DIR/$svc" ] || continue
        $SUDO systemctl restart "$svc" 2>/dev/null
    done
    ACTIVE_BEFORE_UPDATE=()
}

# Stages install.sh in a temp dir so live tunnels keep running if GitHub is unreachable.
install_rtt() {
    local rc=0 had_bak=0 tmp_dir hardcodes_root=0
    tmp_dir=$(mktemp -d /tmp/rtt-install.XXXXXX) || { echo -e "${red}Cannot create temp directory.${rest}"; return 1; }

    if ! wget --timeout=20 --tries=3 "$RTT_INSTALLER_URL" -O "$tmp_dir/install.sh"; then
        echo -e "${red}Failed to download install.sh (is GitHub reachable from this server?).${rest}"
        rm -rf "$tmp_dir"
        return 1
    fi
    chmod +x "$tmp_dir/install.sh"

    if grep -q "$INSTALL_DIR/RTT" "$tmp_dir/install.sh" 2>/dev/null; then
        hardcodes_root=1
    fi

    if [ "$hardcodes_root" -eq 0 ]; then
        # Stage safely without stopping running tunnels first
        echo -e "${cyan}===> Downloading RTT binary in staging dir (live tunnels stay up)...${rest}"
        if ! (cd "$tmp_dir" && timeout 90 bash "$tmp_dir/install.sh"); then
            echo -e "${red}install.sh failed or timed out.${rest}"
            rm -rf "$tmp_dir"
            return 1
        fi
        if [ -s "$tmp_dir/RTT" ]; then
            chmod +x "$tmp_dir/RTT"
            stop_all_rtt_services
            if [ -s "$INSTALL_DIR/RTT" ]; then
                cp -p "$INSTALL_DIR/RTT" "$INSTALL_DIR/RTT.bak" 2>/dev/null && had_bak=1
            fi
            if mv -f "$tmp_dir/RTT" "$INSTALL_DIR/RTT"; then
                chmod +x "$INSTALL_DIR/RTT"
                rm -f "$INSTALL_DIR/RTT.bak"
            else
                echo -e "${red}Failed to install new RTT binary into $INSTALL_DIR.${rest}"
                if [ "$had_bak" -eq 1 ] && [ -s "$INSTALL_DIR/RTT.bak" ]; then
                    mv -f "$INSTALL_DIR/RTT.bak" "$INSTALL_DIR/RTT"
                    chmod +x "$INSTALL_DIR/RTT"
                fi
                rc=1
            fi
            restart_previous_rtt_services
            rm -rf "$tmp_dir"
            return $rc
        fi
        # Fallback if install.sh placed RTT elsewhere (e.g. $INSTALL_DIR/RTT anyway)
        if [ -s "$INSTALL_DIR/RTT" ]; then
            chmod +x "$INSTALL_DIR/RTT"
            rm -rf "$tmp_dir"
            return 0
        fi
        echo -e "${red}RTT binary missing or empty after install.${rest}"
        rm -rf "$tmp_dir"
        return 1
    else
        # install.sh writes directly to $INSTALL_DIR/RTT: stop first to avoid Text file busy
        stop_all_rtt_services
        if [ -s "$INSTALL_DIR/RTT" ]; then
            cp -p "$INSTALL_DIR/RTT" "$INSTALL_DIR/RTT.bak" 2>/dev/null && had_bak=1
        fi
        if ! (cd "$INSTALL_DIR" && timeout 90 bash "$tmp_dir/install.sh"); then
            echo -e "${red}install.sh failed or timed out.${rest}"
            rc=1
        fi
        if [ -s "$INSTALL_DIR/RTT" ] && [ "$rc" -eq 0 ]; then
            chmod +x "$INSTALL_DIR/RTT"
            rm -f "$INSTALL_DIR/RTT.bak"
        else
            echo -e "${red}RTT binary missing or install failed.${rest}"
            if [ "$had_bak" -eq 1 ] && [ -s "$INSTALL_DIR/RTT.bak" ]; then
                mv -f "$INSTALL_DIR/RTT.bak" "$INSTALL_DIR/RTT"
                chmod +x "$INSTALL_DIR/RTT"
                echo -e "${yellow}Restored previous working RTT binary.${rest}"
            fi
            rc=1
        fi
        restart_previous_rtt_services
        rm -rf "$tmp_dir"
        return $rc
    fi
}

install_selected_version() {
    local rc
    install_rtt
    rc=$?
    if [ "$rc" -ne 0 ]; then
        if [ -x "$INSTALL_DIR/RTT" ] && [ -s "$INSTALL_DIR/RTT" ]; then
            echo -e "${yellow}Download/update failed - continuing with the RTT binary already in $INSTALL_DIR.${rest}"
        else
            echo -e "${red}No RTT binary available. If GitHub is blocked on this server, copy the RTT binary to $INSTALL_DIR/RTT (scp), run: chmod +x $INSTALL_DIR/RTT and start this script again.${rest}"
            exit 1
        fi
    fi
}

check_multiport_installed() {
    if [ -f "$UNIT_DIR/tunnel.service" ]; then
        echo -e "${red}Multiport tunnel.service is already installed. Uninstall it first (menu 3).${rest}"
        exit 1
    fi
    if [ -f "$UNIT_DIR/lbtunnel.service" ]; then
        echo -e "${red}Load-balancer lbtunnel.service is already installed (also uses port 443 / multiport). Uninstall it first (menu 8).${rest}"
        exit 1
    fi
    if [ -n "$(list_manual_port_services)" ]; then
        echo -e "${yellow}Note: manual-port tunnel service(s) are already installed; multiport intercepts ports 23-65535 and may conflict with them.${rest}"
        confirm "Continue installing Multiport anyway?" || exit 1
    fi
}

check_lbinstalled() {
    if [ -f "$UNIT_DIR/lbtunnel.service" ]; then
        echo -e "${red}The Load-balancer is already installed. Uninstall it first (menu 8).${rest}"
        exit 1
    fi
    if [ -f "$UNIT_DIR/tunnel.service" ]; then
        echo -e "${red}Multiport tunnel.service is already installed (also uses port 443 / multiport). Uninstall it first (menu 3).${rest}"
        exit 1
    fi
    if [ -n "$(list_manual_port_services)" ]; then
        echo -e "${yellow}Note: manual-port tunnel service(s) are already installed; load-balancer intercepts ports 23-65535 and may conflict with them.${rest}"
        confirm "Continue installing Load-balancer anyway?" || exit 1
    fi
}

# ------------------------------------------------- mode & IPv4/IPv6 prompts
prompt_tunnel_mode() {
    local m
    echo -e "${cyan}Select tunnel forwarding mode:${rest}"
    echo "  1) Multiport (forwards ports 23-65535, tunnel on port 443)"
    echo "  2) Manual Port Forwarding (select specific port(s) - no multiport)"
    read -r -p "Choose [1/2] (default: 1): " m
    m=$(trim "$m")
    m="${m:-1}"
    case "$m" in
        1) TUNNEL_MODE="multiport" ;;
        2) TUNNEL_MODE="manual" ;;
        *) echo -e "${red}Invalid choice.${rest}"; exit 1 ;;
    esac
}

prompt_ip_protocol() {
    local p
    echo -e "${cyan}Select tunnel connection IP version (Iran <-> Kharej):${rest}"
    echo "  1) IPv4 (default)"
    echo "  2) IPv6"
    read -r -p "Choose [1/2] (default: 1): " p
    p=$(trim "$p")
    p="${p:-1}"
    case "$p" in
        1) IP_PROTO="4" ;;
        2)
            IP_PROTO="6"
            check_ipv6_ready
            ;;
        *) echo -e "${red}Invalid choice.${rest}"; exit 1 ;;
    esac
}

prompt_iran_ip() {   # <proto: 4|6>  -> $REPLY_VALUE (brackets stripped)
    local proto="$1"
    if [ "$proto" == "6" ]; then
        prompt_valid "Please enter IRAN IPv6 address (e.g. 2a01:4f8::1): " v_ipv6 \
            "Invalid IPv6 address. Enter a valid IPv6 such as 2a01:4f8::1"
    else
        prompt_valid "Please enter IRAN IP (internal-server): " v_host \
            "Invalid IPv4 / IPv6 / hostname."
    fi
    REPLY_VALUE=$(strip_brackets "$REPLY_VALUE")
}

prompt_noise() {
    local ratio
    NOISE_FLAG=""
    if confirm "Do you want to use fake upload (--noise)?"; then
        prompt_valid "Enter upload-to-download ratio (e.g. 5 for 5:1): " v_posint "Enter a whole number >= 1."
        ratio="$REPLY_VALUE"
        [ "$ratio" -gt 1 ] && NOISE_FLAG=" --noise:$((ratio - 1))"
    fi
    return 0
}

# -------------------------------------------------- systemd unit & verify
write_unit() {
    local tmp
    tmp=$(mktemp "$UNIT_DIR/.$1.tmp.XXXXXX") || return 1
    cat <<EOL > "$tmp"
[Unit]
Description=$2
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
WorkingDirectory=$INSTALL_DIR
ExecStart=$3
Restart=always
RestartSec=2
TimeoutStopSec=10
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOL
    chmod 644 "$tmp" && mv -f "$tmp" "$UNIT_DIR/$1" || { rm -f "$tmp"; return 1; }
}

# wait_links <svc> <ip> <port> <tries> [toip] [toport]
wait_links() {
    local svc="$1" ip="$2" port="$3" tries="$4" toip="${5:-}" toport="${6:-}" i pid
    for ((i = 0; i < tries; i++)); do
        pid=$(service_pid "$svc")
        [ "$(count_links "$pid" "$ip" "$port" "$toip" "$toport")" -gt 0 ] && return 0
        sleep 2
    done
    return 1
}

ipv6_format_error_in_logs() {   # <svc> <ip as written in unit> <since_ts>
    local raw_ip
    raw_ip=$(strip_brackets "$2")
    v_ipv6 "$raw_ip" || return 1
    [[ "$2" == \[*\] ]] && return 1
    journalctl -u "$1" --since "$3" --no-pager 2>/dev/null | grep -qiE 'too many colons|missing port'
}

# verify_after_install <unit> <1=Iran|2=Kharej> <since_ts>
verify_after_install() {
    local svc="$1" role="$2" since_ts="$3" pid i ip port raw_ip toip toport logs unstable=0
    echo -e "${cyan}===> Checking that $svc stays up...${rest}"

    if ! service_stable "$svc"; then
        unstable=1
        echo -e "${red}$svc is not staying up.${rest}"
        logs=$(journalctl -u "$svc" --since "$since_ts" --no-pager 2>/dev/null)

        # Fallback 1: bracket IPv6 --iran-ip if RTT logs complain about colons/port
        if [ "$role" == "2" ]; then
            ip=$(exec_arg "$svc" --iran-ip)
            raw_ip=$(strip_brackets "$ip")
            if ipv6_format_error_in_logs "$svc" "$ip" "$since_ts"; then
                echo -e "${yellow}Retrying with bracketed IPv6 --iran-ip:[$raw_ip]...${rest}"
                set_exec_option "$svc" --iran-ip "[$raw_ip]" set
                since_ts=$(date '+%Y-%m-%d %H:%M:%S')
                $SUDO systemctl daemon-reload
                $SUDO systemctl restart "$svc"
                if service_stable "$svc"; then
                    unstable=0
                else
                    logs=$(journalctl -u "$svc" --since "$since_ts" --no-pager 2>/dev/null)
                fi
            fi
        fi

        # Fallback 2: remove --connection-age if logs mention it / unknown flag
        if [ "$unstable" -eq 1 ] && grep -q -- '--connection-age' "$UNIT_DIR/$svc"; then
            if printf '%s\n' "$logs" | grep -qiE 'connection-age|unknown|unrecognized|invalid option|invalid flag'; then
                echo -e "${yellow}Retrying without --connection-age (this RTT build may not support it)...${rest}"
                set_exec_option "$svc" --connection-age "" remove
                since_ts=$(date '+%Y-%m-%d %H:%M:%S')
                $SUDO systemctl daemon-reload
                $SUDO systemctl restart "$svc"
                if service_stable "$svc"; then
                    unstable=0
                else
                    logs=$(journalctl -u "$svc" --since "$since_ts" --no-pager 2>/dev/null)
                fi
            fi
        fi

        # Fallback 3: remove --ipv6 if unsupported by this RTT build
        if [ "$unstable" -eq 1 ] && grep -qE -- '(^|[[:space:]])--ipv6([[:space:]]|$)' "$UNIT_DIR/$svc"; then
            echo -e "${yellow}Retrying without --ipv6 (this RTT build may bind dual-stack automatically)...${rest}"
            set_exec_option "$svc" --ipv6 "" remove
            since_ts=$(date '+%Y-%m-%d %H:%M:%S')
            $SUDO systemctl daemon-reload
            $SUDO systemctl restart "$svc"
            service_stable "$svc" && unstable=0
        fi

        # Final fallback: remove --connection-age even if logs were cryptic
        if [ "$unstable" -eq 1 ] && grep -q -- '--connection-age' "$UNIT_DIR/$svc"; then
            echo -e "${yellow}Retrying without --connection-age...${rest}"
            set_exec_option "$svc" --connection-age "" remove
            since_ts=$(date '+%Y-%m-%d %H:%M:%S')
            $SUDO systemctl daemon-reload
            $SUDO systemctl restart "$svc"
            service_stable "$svc" && unstable=0
        fi

        if [ "$unstable" -eq 1 ]; then
            echo -e "${red}$svc is still failing. Check: journalctl -u $svc -n 50${rest}"
            return 1
        fi
    fi

    if [ "$role" == "1" ]; then
        for i in 1 2 3 4 5; do
            pid=$(service_pid "$svc")
            listening_ok "$pid" && break
            sleep 2
        done
        pid=$(service_pid "$svc")
        if listening_ok "$pid"; then
            echo -e "${green}$svc started successfully and is listening.${rest}"
        else
            echo -e "${yellow}$svc is running but is NOT listening yet.${rest}"
            echo -e "${yellow}Give it a few more seconds, then check: journalctl -u $svc -n 50${rest}"
        fi
        return 0
    fi

    ip=$(exec_arg "$svc" --iran-ip)
    raw_ip=$(strip_brackets "$ip")
    port=$(exec_arg "$svc" --iran-port)
    port=${port:-443}
    toip=$(exec_arg "$svc" --toip)
    toport=$(exec_arg "$svc" --toport)
    if wait_links "$svc" "$raw_ip" "$port" 15 "$toip" "$toport"; then
        echo -e "${green}$svc is UP: live connection to ${raw_ip}:${port}.${rest}"
        return 0
    fi

    # Process stayed alive but logs since start show an IPv6 formatting error
    if ipv6_format_error_in_logs "$svc" "$ip" "$since_ts"; then
        echo -e "${yellow}Detected IPv6 address formatting issue in logs - retrying with [${raw_ip}]...${rest}"
        set_exec_option "$svc" --iran-ip "[$raw_ip]" set
        since_ts=$(date '+%Y-%m-%d %H:%M:%S')
        $SUDO systemctl daemon-reload
        $SUDO systemctl restart "$svc"
        if wait_links "$svc" "$raw_ip" "$port" 10 "$toip" "$toport"; then
            echo -e "${green}$svc is UP: live IPv6 connection to [${raw_ip}]:${port}.${rest}"
            return 0
        fi
    fi
    echo -e "${yellow}No live connection to ${raw_ip}:${port} yet. Most common causes:${rest}"
    echo -e "${yellow}  1) the Iran side is not installed/started yet, or its firewall blocks port $port${rest}"
    echo -e "${yellow}  2) password or SNI differ between the two servers${rest}"
    echo -e "${yellow}  3) IPv6 routing between Iran and Kharej is blocked or not configured${rest}"
    echo -e "${yellow}  4) the SNI domain cannot be resolved or is filtered (menu 13 shows it)${rest}"
    echo -e "${yellow}Logs: journalctl -u $svc -n 50${rest}"
}

show_peer_reminder() {
    local role="$1" proto="$2" addrs
    if [ "$role" == "1" ] && [ "$proto" == "6" ]; then
        addrs=$(server_ipv6_addrs | tr '\n' ' ')
        addrs=$(trim "$addrs")
        if [ -n "$addrs" ]; then
            echo -e "${cyan}Use this Iran IPv6 on your Kharej server: ${green}${addrs}${rest}"
        fi
    fi
    echo -e "${yellow}Reminder: the OTHER server must use the SAME password, SNI, matching port(s), and --connection-age on BOTH sides.${rest}"
}

# ------------------------------------------------------------- install flows
run_tunnel_install() {
    local preset="$1"    # default | advanced
    local server_choice sni password server_ip target_ip="127.0.0.1"
    local port_spec item iran_p local_p svc ssh_list seen=" " arguments since_ts
    local -a created_units=() items=() conflict=() plan_iran=() plan_local=()

    root_access
    check_dependencies

    prompt_tunnel_mode
    prompt_ip_protocol

    if [ "$TUNNEL_MODE" == "multiport" ]; then
        check_multiport_installed
    elif [ -f "$UNIT_DIR/tunnel.service" ] || [ -f "$UNIT_DIR/lbtunnel.service" ]; then
        echo -e "${yellow}Warning: a multiport service (tunnel/lbtunnel) is currently installed (intercepts 23-65535). Manual port tunnels may conflict unless it is uninstalled.${rest}"
        confirm "Continue adding manual port tunnel anyway?" || exit 1
    fi

    read -r -p "Which server do you want to use? (1 for Iran, 2 for Kharej): " server_choice
    server_choice=$(trim "$server_choice")
    case "$server_choice" in
        1|2) ;;
        *) echo -e "${red}Invalid choice. Please enter '1' or '2'.${rest}"; exit 1 ;;
    esac

    # Fail fast before downloading RTT if sshd holds 443 in multiport Iran mode
    if [ "$TUNNEL_MODE" == "multiport" ] && [ "$server_choice" == "1" ]; then
        mapfile -t conflict < <(ssh_conflict_ports)
        [ ${#conflict[@]} -gt 0 ] && abort_if_ssh_on_443 "${conflict[@]}"
    fi

    install_selected_version

    if [ "$preset" == "default" ]; then
        sni="$DEFAULT_SNI"
        password="$DEFAULT_PASSWORD"
        echo -e "${cyan}Default preset: SNI=$sni, password=$password (fixed, identical on both sides).${rest}"
    else
        prompt_valid "Please enter SNI (default: sheypoor.com): " v_sni \
            "Invalid SNI - use a plain domain such as sheypoor.com" "sheypoor.com"
        sni="$REPLY_VALUE"
        prompt_valid "Please enter password: " v_pass "$PASS_HINT"
        password="$REPLY_VALUE"
    fi

    check_sni_dns "$sni"
    prompt_keep_ufw
    compute_common_flags "$IP_PROTO"
    NOISE_FLAG=""
    PARALLEL_FLAG=""

    if [ "$TUNNEL_MODE" == "multiport" ]; then
        # ------------------------ MULTIPORT MODE ------------------------
        if [ "$server_choice" == "2" ]; then
            prompt_iran_ip "$IP_PROTO"
            server_ip="$REPLY_VALUE"
            if [ "$preset" == "advanced" ]; then
                prompt_valid "Enter Kharej local target IP (default: 127.0.0.1, or ::1): " v_host \
                    "Invalid IP / hostname." "127.0.0.1"
                target_ip=$(strip_brackets "$REPLY_VALUE")
                prompt_parallel_cons
            fi
            check_iran_reachable "$server_ip" 443
            arguments="--kharej --iran-ip:$server_ip --iran-port:443 --toip:$target_ip --toport:multiport --password:$password --sni:$sni$IPV6_FLAG$PARALLEL_FLAG$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
        else
            if [ "$preset" == "default" ]; then
                LPORT_RANGE="23-65535"
                if [ ${#conflict[@]} -gt 0 ]; then
                    LPORT_RANGE=$(compute_safe_lport_range "${conflict[@]}")
                    echo -e "${yellow}sshd detected on port(s) ${conflict[*]} - auto-adjusted forward range to $LPORT_RANGE so SSH stays reachable.${rest}"
                    echo -e "${yellow}Note: only ports inside $LPORT_RANGE will be forwarded.${rest}"
                fi
            else
                choose_lport_range
                prompt_noise
            fi
            check_port_443_free
            arguments="--iran --lport:$LPORT_RANGE --sni:$sni --password:$password$IPV6_FLAG$NOISE_FLAG$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
            open_ufw_range "${LPORT_RANGE/-/:}"
            open_firewalld_range "$LPORT_RANGE"
        fi

        write_unit tunnel.service "RTT Tunnel Service (${preset}, IPv${IP_PROTO}, Multiport)" "$INSTALL_DIR/RTT $arguments" || {
            echo -e "${red}Failed to write tunnel.service.${rest}"; return 1;
        }
        created_units+=("tunnel.service")

    else
        # ---------------------- MANUAL PORT MODE ------------------------
        if [ "$server_choice" == "2" ]; then
            prompt_iran_ip "$IP_PROTO"
            server_ip="$REPLY_VALUE"
            if [ "$preset" == "advanced" ]; then
                prompt_valid "Enter Kharej target IP (default: 127.0.0.1, or ::1): " v_host \
                    "Invalid IP / hostname." "127.0.0.1"
                target_ip=$(strip_brackets "$REPLY_VALUE")
                prompt_parallel_cons
            fi
            echo -e "${cyan}Enter forward port(s) separated by commas.${rest}"
            echo "  Examples: 2087   |   443,2087,8443   |   8443:2087 (IranPort:LocalPort)"
            prompt_valid "Port(s): " v_manual_ports \
                "Invalid port specification. Use numbers 1-65535 like 2087, 443,2087 or 8443:2087."
            port_spec="${REPLY_VALUE// /}"

            IFS=',' read -r -a items <<< "$port_spec"
            for item in "${items[@]}"; do
                if [[ "$item" == *:* ]]; then
                    iran_p="${item%%:*}"
                    local_p="${item##*:}"
                else
                    iran_p="$item"
                    local_p="$item"
                fi
                if [[ "$seen" == *" $iran_p "* ]]; then
                    echo -e "${yellow}Iran port $iran_p is listed twice - keeping the first entry.${rest}"
                    continue
                fi
                seen+="$iran_p "
                plan_iran+=("$iran_p")
                plan_local+=("$local_p")
            done

            local idx
            for idx in "${!plan_iran[@]}"; do
                iran_p="${plan_iran[$idx]}"
                local_p="${plan_local[$idx]}"
                svc="rtt-port-${iran_p}.service"
                if [ -f "$UNIT_DIR/$svc" ]; then
                    echo -e "${yellow}$svc already exists and will be updated.${rest}"
                fi
                check_iran_reachable "$server_ip" "$iran_p"
                arguments="--kharej --iran-ip:$server_ip --iran-port:$iran_p --toip:$target_ip --toport:$local_p --password:$password --sni:$sni$IPV6_FLAG$PARALLEL_FLAG$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
                write_unit "$svc" "RTT Manual Port Tunnel (IPv${IP_PROTO}, Iran:${iran_p} -> ${target_ip}:${local_p})" "$INSTALL_DIR/RTT $arguments" || {
                    echo -e "${red}Failed to write $svc.${rest}"; continue;
                }
                created_units+=("$svc")
            done
        else
            [ "$preset" == "advanced" ] && prompt_noise
            echo -e "${cyan}Enter Iran listening/forward port(s) separated by commas (single ports only, no multiport).${rest}"
            echo "  Examples: 2087   |   443,2087,8443   (enter IranPort:LocalPort mapping on the Kharej side)"
            prompt_valid "Port(s): " v_manual_ports_iran \
                "Invalid port specification. Use port numbers 1-65535 like 2087 or 443,2087,8443 (no ':' on Iran side)."
            port_spec="${REPLY_VALUE// /}"
            ssh_list=" $(ssh_ports | tr '\n' ' ') "

            # Phase 1: validate ALL ports & check conflicts BEFORE writing any unit or firewall rule
            IFS=',' read -r -a items <<< "$port_spec"
            for item in "${items[@]}"; do
                iran_p="$item"
                if [[ "$seen" == *" $iran_p "* ]]; then
                    echo -e "${yellow}Port $iran_p is listed twice - skipping the duplicate.${rest}"
                    continue
                fi
                seen+="$iran_p "
                if [[ "$ssh_list" == *" $iran_p "* ]]; then
                    echo -e "${red}WARNING: port $iran_p is used by sshd! Skipping to protect SSH access.${rest}"
                    continue
                fi
                if ! check_port_free "$iran_p"; then
                    echo "Aborted before modifying any services."
                    return 1
                fi
                plan_iran+=("$iran_p")
            done

            # Phase 2: write units & open firewall ports
            for iran_p in "${plan_iran[@]}"; do
                svc="rtt-port-${iran_p}.service"
                if [ -f "$UNIT_DIR/$svc" ]; then
                    echo -e "${yellow}$svc already exists and will be updated.${rest}"
                fi
                arguments="--iran --lport:$iran_p --sni:$sni --password:$password$IPV6_FLAG$NOISE_FLAG$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
                write_unit "$svc" "RTT Manual Port Tunnel (IPv${IP_PROTO}, Port ${iran_p})" "$INSTALL_DIR/RTT $arguments" || {
                    echo -e "${red}Failed to write $svc.${rest}"; continue;
                }
                open_ufw_range "$iran_p"
                open_firewalld_range "$iran_p"
                created_units+=("$svc")
            done
        fi
    fi

    if [ ${#created_units[@]} -eq 0 ]; then
        echo -e "${red}No tunnel services were created.${rest}"
        return 1
    fi

    cleanup_legacy_watchdog

    $SUDO systemctl daemon-reload
    for svc in "${created_units[@]}"; do
        $SUDO systemctl enable "$svc" > /dev/null 2>&1
    done

    apply_kernel_tuning

    since_ts=$(date '+%Y-%m-%d %H:%M:%S')
    for svc in "${created_units[@]}"; do
        $SUDO systemctl restart "$svc"
    done
    for svc in "${created_units[@]}"; do
        verify_after_install "$svc" "$server_choice" "$since_ts"
    done

    if [ "$preset" == "default" ]; then
        echo -e "${yellow}Preset: Default (RTT)   Mode: $TUNNEL_MODE   IPv${IP_PROTO}   SNI: $DEFAULT_SNI   Password: $DEFAULT_PASSWORD${rest}"
        echo -e "${red}Security note: default password/SNI are NOT secret. Once confirmed working (menu 13), change the password with menu 16.${rest}"
    fi
    show_peer_reminder "$server_choice" "$IP_PROTO"
}

install_default() { run_tunnel_install default; }
install()         { run_tunnel_install advanced; }

configure_arguments2() {
    local server_ip password sni main_ip ip num_ips seen_peers=" " peer_count=0
    local -a conflict=()

    LB_ROLE=""
    LB_ARGS=""
    prompt_ip_protocol

    read -r -p "Which server do you want to use? (1 for Iran, 2 for Kharej): " LB_ROLE
    LB_ROLE=$(trim "$LB_ROLE")
    case "$LB_ROLE" in
        1|2) ;;
        *) echo -e "${red}Invalid choice. Please enter '1' or '2'.${rest}"; exit 1 ;;
    esac

    if [ "$LB_ROLE" == "1" ]; then
        mapfile -t conflict < <(ssh_conflict_ports)
        [ ${#conflict[@]} -gt 0 ] && abort_if_ssh_on_443 "${conflict[@]}"
    fi

    install_selected_version

    prompt_valid "Please enter SNI (default: sheypoor.com): " v_sni \
        "Invalid SNI - use a plain domain such as sheypoor.com" "sheypoor.com"
    sni="$REPLY_VALUE"
    check_sni_dns "$sni"

    prompt_keep_ufw
    compute_common_flags "$IP_PROTO"
    NOISE_FLAG=""
    PARALLEL_FLAG=""

    if [ "$LB_ROLE" == "2" ]; then
        prompt_iran_ip "$IP_PROTO"
        server_ip="$REPLY_VALUE"
        prompt_valid "Please enter password: " v_pass "$PASS_HINT"
        password="$REPLY_VALUE"
        check_iran_reachable "$server_ip" 443

        if confirm "Is this your main server (VPN server)?"; then
            main_ip="127.0.0.1"
        else
            prompt_valid "Enter your main IP (VPN server): " v_host "Invalid IP / hostname."
            main_ip=$(strip_brackets "$REPLY_VALUE")
        fi
        prompt_parallel_cons
        LB_ARGS="--kharej --iran-ip:$server_ip --iran-port:443 --toip:$main_ip --toport:multiport --password:$password --sni:$sni$IPV6_FLAG$PARALLEL_FLAG$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
    else
        prompt_valid "Please enter password: " v_pass "$PASS_HINT"
        password="$REPLY_VALUE"
        choose_lport_range
        check_port_443_free
        prompt_noise
        LB_ARGS="--iran --lport:$LPORT_RANGE --password:$password --sni:$sni$IPV6_FLAG$NOISE_FLAG$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
        open_ufw_range "${LPORT_RANGE/-/:}"
        open_firewalld_range "$LPORT_RANGE"

        num_ips=0
        while true; do
            num_ips=$((num_ips + 1))
            read -r -p "Please enter IP of peer server $num_ips (or type 'done' to finish): " ip || break
            ip=$(trim "$ip")
            if [ "${ip,,}" == "done" ]; then
                if [ "$peer_count" -eq 0 ]; then
                    if confirm "No peer servers added yet. Continue anyway?"; then
                        break
                    fi
                    num_ips=$((num_ips - 1))
                    continue
                fi
                break
            elif v_host "$ip"; then
                ip=$(strip_brackets "$ip")
                if [[ "$seen_peers" == *" $ip "* ]]; then
                    echo -e "${yellow}Peer $ip was already added - skipping duplicate.${rest}"
                    num_ips=$((num_ips - 1))
                    continue
                fi
                seen_peers+="$ip "
                peer_count=$((peer_count + 1))
                LB_ARGS="$LB_ARGS --peer:$ip"
            else
                echo -e "${red}Invalid IP / hostname.${rest}"
                num_ips=$((num_ips - 1))
            fi
        done
    fi
}

load-balancer() {
    local since_ts
    root_access
    check_dependencies
    check_lbinstalled

    configure_arguments2
    cleanup_legacy_watchdog

    write_unit lbtunnel.service "RTT Load-balancer Service (IPv${IP_PROTO})" "$INSTALL_DIR/RTT $LB_ARGS" || {
        echo -e "${red}Failed to write lbtunnel.service.${rest}"; return 1;
    }
    $SUDO systemctl daemon-reload
    $SUDO systemctl enable lbtunnel.service > /dev/null 2>&1

    apply_kernel_tuning

    since_ts=$(date '+%Y-%m-%d %H:%M:%S')
    $SUDO systemctl restart lbtunnel.service
    verify_after_install lbtunnel.service "$LB_ROLE" "$since_ts"
    show_peer_reminder "$LB_ROLE" "$IP_PROTO"
}

# ------------------------------------------------- editing existing services
set_exec_option() {
    local path="$UNIT_DIR/$1" opt="$2" val="$3" mode="${4:-set}"
    local line tok new tmp IFS=' '
    local -a toks=() out=()
    line=$(grep -m1 '^ExecStart=.' "$path") || return 1
    read -r -a toks <<< "${line#ExecStart=}"
    for tok in "${toks[@]}"; do
        [ -n "$tok" ] || continue
        case "$tok" in
            "$opt"|"$opt":*) ;;
            *) out+=("$tok") ;;
        esac
    done
    if [ "$mode" == "set" ]; then
        if [ -n "$val" ]; then out+=("$opt:$val"); else out+=("$opt"); fi
    fi
    new="ExecStart=${out[*]}"
    tmp=$(mktemp "${path}.tmp.XXXXXX") || return 1
    if ! NEWLINE="$new" awk 'BEGIN{d=0} /^ExecStart=./ && !d {print ENVIRON["NEWLINE"]; d=1; next} {print}' "$path" > "$tmp" \
        || [ ! -s "$tmp" ]; then
        rm -f "$tmp"
        return 1
    fi
    chmod 644 "$tmp" && mv -f "$tmp" "$path" || { rm -f "$tmp"; return 1; }
}

apply_exec_change() {   # <unit> <--option> <value|""> <set|remove>
    local svc="$1" path="$UNIT_DIR/$1" bak was_active=0
    mkdir -p "$BACKUP_DIR"
    bak="$BACKUP_DIR/$svc.prev"
    cp -p "$path" "$bak" || return 1
    systemctl is-active --quiet "$svc" 2>/dev/null && was_active=1
    set_exec_option "$svc" "$2" "$3" "${4:-set}" || { rm -f "$bak"; return 1; }
    $SUDO systemctl daemon-reload
    if [ "$was_active" -eq 0 ]; then
        echo -e "${yellow}$svc is currently stopped - change saved, not starting it.${rest}"
        return 0
    fi
    $SUDO systemctl restart "$svc"
    if service_stable "$svc"; then
        return 0
    fi
    echo -e "${red}$svc did not stay up with the new setting - rolling back.${rest}"
    cp -p "$bak" "$path"
    $SUDO systemctl daemon-reload
    $SUDO systemctl restart "$svc"
    return 1
}

sync_prompt() {
    echo -e "${yellow}--connection-age must be set on BOTH servers and the tunnels restarted at about the same time.${rest}"
    echo "Run this same menu option on the other server now, then press Enter on both."
    if ! read -r -t 300 -p "Press Enter to apply and restart the tunnel here (Ctrl+C to cancel)... " _; then
        echo
        echo -e "${yellow}Timed out or cancelled - no changes applied.${rest}"
        return 1
    fi
    echo
    return 0
}

apply_connection_age() {
    local val="$1" svc mode arg_val="" ok=0 bad=0 v
    local -a svcs=()
    v=$(rtt_version)
    if [ "$val" != "0" ] && [ -n "$v" ] && ! version_gt "$v" "5.4"; then
        echo -e "${yellow}RTT $v is older than 5.5 - --connection-age is not supported. Skipping.${rest}"
        return 0
    fi
    if [ "$val" == "0" ]; then
        mode=remove
    else
        mode=set
        arg_val="$val"
    fi
    mapfile -t svcs < <(list_rtt_services)
    for svc in "${svcs[@]}"; do
        [ -n "$svc" ] || continue
        [ "$(service_role "$svc")" == "other" ] && continue
        if apply_exec_change "$svc" --connection-age "$arg_val" "$mode"; then
            ok=$((ok + 1))
        else
            bad=$((bad + 1))
        fi
    done

    if [ "$ok" -gt 0 ] && [ "$bad" -eq 0 ]; then
        if [ "$val" == "0" ]; then
            echo -e "${green}--connection-age removed from $ok service(s).${rest}"
        else
            echo -e "${green}--connection-age:$val is active on $ok service(s).${rest}"
        fi
    fi
    if [ "$bad" -gt 0 ]; then
        echo -e "${red}$bad service(s) rejected the change and were rolled back (this RTT build may not support --connection-age).${rest}"
    fi
}

set_connection_age() {
    root_access
    local val
    if [ -z "$(list_rtt_services)" ]; then
        echo -e "${red}No RTT service installed.${rest}"
        return
    fi
    echo -e "${cyan}Tip: 4800 avoids the 60s default refresh drop. If your ISP drops long TLS flows at a fixed interval (e.g. 15-30m), try 300-600.${rest}"
    prompt_valid "connection-age in seconds (default $CONN_AGE; 0 = remove / RTT default 60s): " v_age \
        "Enter 0 or a number >= 60." "$CONN_AGE"
    val="$REPLY_VALUE"
    sync_prompt || return 1
    apply_connection_age "$val"
    echo -e "${yellow}Now do the same on the other server.${rest}"
}

apply_all_fixes() {
    root_access
    if [ -z "$(list_rtt_services)" ]; then
        echo -e "${red}No RTT service installed - use option 1 (or 7) first.${rest}"
        return
    fi
    echo -e "${cyan}===> 1/3 Remove legacy watchdog (if present)${rest}"
    if legacy_watchdog_present; then
        cleanup_legacy_watchdog
    else
        echo "No legacy watchdog found."
    fi
    echo -e "${cyan}===> 2/3 Kernel profile, IPv4/IPv6 MSS clamp (${TUNNEL_MSS}/${TUNNEL_MSS_V6}), service hardening${rest}"
    apply_kernel_tuning
    echo -e "${cyan}===> 3/3 --connection-age:$CONN_AGE (anti-drop switch)${rest}"
    sync_prompt || return 1
    apply_connection_age "$CONN_AGE"
    echo -e "${green}Done. Run option 11 on the OTHER server too (at the same time), then use option 13 to verify the link.${rest}"
}

change_service_option() {
    root_access
    local opt="$1" label="$2" validator="$3" hint="$4" check_dns="${5:-}"
    local svc cur="" cur_v="" n=0 val diff_vals=0
    local -a svcs=() matched=()
    if [ -z "$(list_rtt_services)" ]; then
        echo -e "${red}No RTT service installed.${rest}"
        return
    fi
    mapfile -t svcs < <(list_rtt_services)
    for svc in "${svcs[@]}"; do
        [ -n "$svc" ] || continue
        cur_v=$(exec_arg "$svc" "$opt")
        [ -n "$cur_v" ] || continue
        matched+=("$svc")
        if [ -z "$cur" ]; then
            cur="$cur_v"
        elif [ "$cur_v" != "$cur" ]; then
            diff_vals=1
        fi
    done
    if [ ${#matched[@]} -eq 0 ]; then
        echo -e "${red}$label is not used by the installed RTT service(s) on this server.${rest}"
        return
    fi
    if [ "$opt" == "--password" ]; then
        echo "Current $label: (hidden) across ${#matched[@]} service(s)"
    elif [ "$diff_vals" -eq 1 ]; then
        echo -e "${yellow}Note: services currently use DIFFERENT values for $label:${rest}"
        for svc in "${matched[@]}"; do
            echo -e "  - $svc : ${cyan}$(exec_arg "$svc" "$opt")${rest}"
        done
    else
        echo -e "Current $label: ${cyan}$cur${rest}"
    fi
    if [ "${#matched[@]}" -gt 1 ] && [ "$diff_vals" -eq 1 ]; then
        confirm "Overwrite $label on ALL ${#matched[@]} services above?" || return 0
    fi

    prompt_valid "Enter new $label: " "$validator" "$hint"
    val="$REPLY_VALUE"
    if [ "$opt" == "--iran-ip" ]; then
        val=$(strip_brackets "$val")
        if v_ipv6 "$val"; then
            check_ipv6_ready
            write_mss_clamp
            $SUDO systemctl restart rtt-mss-clamp.service >/dev/null 2>&1 || true
        fi
    fi
    [ -n "$check_dns" ] && check_sni_dns "$val"

    for svc in "${matched[@]}"; do
        if apply_exec_change "$svc" "$opt" "$val" set; then
            n=$((n + 1))
        elif [ "$opt" == "--iran-ip" ] && v_ipv6 "$val"; then
            echo -e "${yellow}Retrying $svc with bracketed IPv6 [$val]...${rest}"
            if apply_exec_change "$svc" "$opt" "[$val]" set; then
                n=$((n + 1))
            fi
        fi
    done

    if [ "$n" -gt 0 ]; then
        echo -e "${green}$label updated on $n service(s).${rest}"
        if [ "$opt" != "--iran-ip" ]; then
            echo -e "${yellow}The $label must be IDENTICAL on the other server - change it there too.${rest}"
        fi
    fi
}

change_sni()      { change_service_option --sni "SNI" v_sni "Invalid SNI - use a plain domain such as sheypoor.com" dns; }
change_password() { change_service_option --password "password" v_pass "$PASS_HINT"; }
change_iran_ip()  { change_service_option --iran-ip "IRAN IP (IPv4 or IPv6)" v_host "Invalid IPv4 / IPv6 / hostname."; }

# ----------------------------------------------------- diagnostics and logs
diagnose() {
    root_access
    local svc role pid ip raw_ip port lport toip toport sni pcons links est v
    local mode_lbl v4_mss v4_old v6_mss v6_old v6_addrs nofile log_tail
    local -a svcs=()
    mapfile -t svcs < <(list_rtt_services)

    echo -e "${cyan}=============== RTT diagnostics ($(date '+%F %T')) ===============${rest}"
    if legacy_watchdog_present; then
        echo -e "${red}WARNING: legacy rtt-watchdog is still installed on this server (can cause random restarts)!${rest}"
        echo -e "${yellow}Run menu 11 to remove it cleanly.${rest}"
    fi
    if [ ${#svcs[@]} -eq 0 ]; then
        echo -e "${red}No RTT service is installed on this server.${rest}"
        return
    fi
    v=$(rtt_version)
    v6_addrs=$(server_ipv6_addrs | tr '\n' ' ')
    v6_addrs=$(trim "$v6_addrs")
    echo "RTT binary  : ${v:-unknown}    mss-clamp: $(systemctl is-active rtt-mss-clamp.service 2>/dev/null) / $(systemctl is-enabled rtt-mss-clamp.service 2>/dev/null)"
    echo "Server IPv6 : ${v6_addrs:-none}"

    for svc in "${svcs[@]}"; do
        role=$(service_role "$svc")
        pid=$(service_pid "$svc")
        lport=$(exec_arg "$svc" --lport)
        pcons=$(exec_arg "$svc" --parallel-cons)
        if [[ "$svc" == rtt-port-* ]]; then
            mode_lbl="manual-port"
        elif [ "$svc" == "lbtunnel.service" ]; then
            mode_lbl="load-balancer"
        else
            mode_lbl="multiport/custom"
        fi

        echo -e "\n${yellow}--- $svc (role: $role, mode: $mode_lbl) ---${rest}"
        echo "State       : $(systemctl is-active "$svc" 2>/dev/null) / enabled: $(systemctl is-enabled "$svc" 2>/dev/null)"
        if [ "$pid" -gt 0 ]; then
            nofile=$(awk '/^Max open files/ {print $4}' "/proc/$pid/limits" 2>/dev/null)
            echo "Process     : pid $pid, running $(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' '), max open files: ${nofile:-?}"
        fi
        echo "Restarts    : $(systemctl show -p NRestarts "$svc" 2>/dev/null | cut -d= -f2)"
        echo "Command     : $(exec_line_of "$svc" | sed 's/^ExecStart=//' | mask_args)"
        if grep -q -- '--connection-age' "$UNIT_DIR/$svc"; then
            echo -e "conn-age    : ${green}ON ($(exec_arg "$svc" --connection-age))${rest}${pcons:+    parallel-cons: $pcons}"
        else
            echo -e "conn-age    : ${red}OFF${rest}  <-- run menu 11 (on both servers)${pcons:+    parallel-cons: $pcons}"
        fi

        sni=$(exec_arg "$svc" --sni)
        if [ -n "$sni" ]; then
            local sni_out
            if ! sni_out=$(timeout 6 getent ahosts "$sni" 2>/dev/null) || [ -z "$sni_out" ]; then
                echo -e "SNI DNS     : $sni ${red}does NOT resolve${rest}  <-- fix DNS or change SNI (menu 15)"
            elif printf '%s\n' "$sni_out" | awk '{print $1}' | grep -q '^10\.10\.34\.'; then
                echo -e "SNI DNS     : $sni ${yellow}resolves to 10.10.34.x (likely filtered)${rest}  <-- consider menu 15"
            else
                echo -e "SNI DNS     : $sni ${green}resolves${rest}"
            fi
        fi

        case "$role" in
            kharej)
                ip=$(exec_arg "$svc" --iran-ip)
                raw_ip=$(strip_brackets "$ip")
                port=$(exec_arg "$svc" --iran-port)
                port=${port:-443}
                toip=$(exec_arg "$svc" --toip)
                toport=$(exec_arg "$svc" --toport)
                if tcp_probe "$raw_ip" "$port"; then
                    echo -e "Iran ${raw_ip}:${port} : ${green}reachable${rest}"
                else
                    echo -e "Iran ${raw_ip}:${port} : ${red}NOT reachable${rest}  (Iran down? firewall? wrong IP/IPv6?)"
                fi
                if [ "$pid" -gt 0 ]; then
                    links=$(count_links "$pid" "$raw_ip" "$port" "$toip" "$toport")
                    if [ "${links:-0}" -gt 0 ]; then
                        echo -e "Tunnel links: ${green}$links live connection(s)${rest}"
                    else
                        echo -e "Tunnel links: ${red}0 - the tunnel is DOWN${rest}"
                    fi
                fi
                ;;
            iran)
                if [ "$pid" -gt 0 ] && listening_ok "$pid"; then
                    echo -e "Listening   : ${green}yes${rest} (lport: ${lport:-unknown})"
                else
                    echo -e "Listening   : ${red}NO${rest}"
                fi
                if [ "$pid" -gt 0 ]; then
                    est=$(ss -tnp state established 2>/dev/null | grep -c "pid=${pid},")
                else
                    est=0
                fi
                echo "Established : $est live connection(s) handled by this RTT process"
                ;;
        esac

        log_tail=$(journalctl -u "$svc" -n 20 --no-pager 2>/dev/null)
        if printf '%s\n' "$log_tail" | grep -qi 'no peer connected'; then
            echo -e "Log hint    : ${yellow}'no peer connected' seen - check Kharej reachability, SNI, password, or firewall.${rest}"
        elif printf '%s\n' "$log_tail" | grep -qiE 'first record does not look like a TLS|handshake'; then
            echo -e "Log hint    : ${yellow}TLS handshake errors seen - try a cleaner SNI (menu 15).${rest}"
        elif printf '%s\n' "$log_tail" | grep -qi 'Resource temporarily unavailable'; then
            echo -e "Log hint    : ${yellow}DNS error seen - fix /etc/resolv.conf or pick another SNI (menu 15).${rest}"
        fi
        echo "Last log lines:"
        printf '%s\n' "$log_tail" | tail -n 8 | cut -c1-180 | sed 's/^/    /'
    done

    echo -e "\n${yellow}--- kernel / network ---${rest}"
    echo "Congestion control : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)   qdisc: $(sysctl -n net.core.default_qdisc 2>/dev/null)"
    echo "tcp_retries2       : $(sysctl -n net.ipv4.tcp_retries2 2>/dev/null)   (profile: 9)   tcp_ecn: $(sysctl -n net.ipv4.tcp_ecn 2>/dev/null)   (profile: 0)"
    echo "keepalive          : $(sysctl -n net.ipv4.tcp_keepalive_time 2>/dev/null)/$(sysctl -n net.ipv4.tcp_keepalive_intvl 2>/dev/null)/$(sysctl -n net.ipv4.tcp_keepalive_probes 2>/dev/null)   (profile: 30/10/4)"
    echo "tcp_mtu_probing    : $(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null)   (profile: 1)   base_mss: $(sysctl -n net.ipv4.tcp_base_mss 2>/dev/null)"
    if [ -r /proc/sys/net/netfilter/nf_conntrack_count ]; then
        echo "Conntrack          : $(cat /proc/sys/net/netfilter/nf_conntrack_count) / $(cat "$CT_MAX_PATH" 2>/dev/null)   be_liberal: $(sysctl -n net.netfilter.nf_conntrack_tcp_be_liberal 2>/dev/null)"
    fi
    v4_mss=$(timeout 10 iptables -w -t mangle -S 2>/dev/null | grep -c -- "--set-mss $TUNNEL_MSS")
    v4_old=$(timeout 10 iptables -w -t mangle -S 2>/dev/null | grep -c -- "--set-mss 1340")
    echo "MSS clamp (IPv4)   : ${v4_mss}   (expected 3, MSS=$TUNNEL_MSS)$([ "${v4_old:-0}" -gt 0 ] && echo "  [legacy 1340 rules: $v4_old - run menu 12]")"
    if [ -f /proc/net/if_inet6 ] && command -v ip6tables >/dev/null 2>&1; then
        v6_mss=$(timeout 10 ip6tables -w -t mangle -S 2>/dev/null | grep -c -- "--set-mss $TUNNEL_MSS_V6")
        v6_old=$(timeout 10 ip6tables -w -t mangle -S 2>/dev/null | grep -c -- "--set-mss 1220")
        echo "MSS clamp (IPv6)   : ${v6_mss}   (expected 3, MSS=$TUNNEL_MSS_V6)$([ "${v6_old:-0}" -gt 0 ] && echo "  [legacy 1220 rules: $v6_old - run menu 12]")"
    fi
    echo -e "\n${cyan}If the tunnel drops periodically: verify SNI/password/ports on both servers (menus 15/16), confirm firewall allows the port(s), and run menu 11 on BOTH servers.${rest}"
}

show_logs() {
    root_access
    local svc found=0
    while read -r svc; do
        [ -n "$svc" ] || continue
        found=1
        echo -e "${yellow}--- $svc ---${rest}"
        journalctl -u "$svc" -n 60 --no-pager 2>/dev/null
    done < <(list_rtt_services)
    [ "$found" -eq 0 ] && echo -e "${red}No RTT service installed.${rest}"
}

# -------------------------------------------------- start / stop / status
check_tunnel_status() {
    local svc p
    if [ -f "$UNIT_DIR/tunnel.service" ]; then
        if $SUDO systemctl is-active --quiet tunnel.service; then
            echo -e "${yellow}Multiport is: ${green}[running OK]${rest}"
        else
            echo -e "${yellow}Multiport is:${red} [Not running]${rest}"
        fi
    else
        echo -e "${yellow}Multiport is:${white} [Not installed]${rest}"
    fi

    if [ -f "$UNIT_DIR/custom_tunnel.service" ]; then
        if $SUDO systemctl is-active --quiet custom_tunnel.service; then
            echo -e "${yellow}Custom tunnel is: ${green}[running OK]${rest}"
        else
            echo -e "${yellow}Custom tunnel is:${red} [Not running]${rest}"
        fi
    fi

    while read -r svc; do
        [ -n "$svc" ] || continue
        p="${svc#rtt-port-}"
        p="${p%.service}"
        if $SUDO systemctl is-active --quiet "$svc"; then
            echo -e "${yellow}Manual port ${p} is: ${green}[running OK]${rest}"
        else
            echo -e "${yellow}Manual port ${p} is:${red} [Not running]${rest}"
        fi
    done < <(list_manual_port_services)

    while read -r svc; do
        [ -n "$svc" ] || continue
        [[ "$svc" == multisni-*.service ]] || continue
        if $SUDO systemctl is-active --quiet "$svc"; then
            echo -e "${yellow}${svc%.service} is: ${green}[running OK]${rest}"
        else
            echo -e "${yellow}${svc%.service} is:${red} [Not running]${rest}"
        fi
    done < <(list_tunnel_services)
}

check_lb_tunnel_status() {
    if [ -f "$UNIT_DIR/lbtunnel.service" ]; then
        if $SUDO systemctl is-active --quiet lbtunnel.service; then
            echo -e "${yellow}Load balancer is: ${green}[running OK]${rest}"
        else
            echo -e "${yellow}Load balancer is:${red} [Not running]${rest}"
        fi
    else
        echo -e "${yellow}Load balancer is:${white} [Not installed]${rest}"
    fi
}

start_tunnel() {
    root_access
    local svc found=0
    while read -r svc; do
        [ -n "$svc" ] || continue
        found=1
        $SUDO systemctl restart "$svc"
    done < <(list_tunnel_services)
    [ "$found" -eq 0 ] && echo -e "${red}No tunnel service installed.${rest}"
    check_tunnel_status
}

stop_tunnel() {
    root_access
    local svc found=0
    while read -r svc; do
        [ -n "$svc" ] || continue
        found=1
        $SUDO systemctl stop "$svc"
    done < <(list_tunnel_services)
    [ "$found" -eq 0 ] && echo -e "${red}No tunnel service installed.${rest}"
    check_tunnel_status
}

start_lb_tunnel() {
    root_access
    if [ ! -f "$UNIT_DIR/lbtunnel.service" ]; then
        echo -e "${red}The Load-balancer is not installed.${rest}"
        return
    fi
    $SUDO systemctl restart lbtunnel.service
    check_lb_tunnel_status
}

stop_lb_tunnel() {
    root_access
    if [ ! -f "$UNIT_DIR/lbtunnel.service" ]; then
        echo -e "${red}The Load-balancer is not installed.${rest}"
        return
    fi
    $SUDO systemctl stop lbtunnel.service
    check_lb_tunnel_status
}

# ---------------------------------------------------------------- uninstall
remove_rtt_service() {   # <unit>
    local svc="$1"
    $SUDO systemctl stop "$svc" 2>/dev/null
    $SUDO systemctl disable "$svc" 2>/dev/null
    $SUDO rm -f "$UNIT_DIR/$svc"
    $SUDO rm -rf "$UNIT_DIR/${svc}.d"
    $SUDO rm -f "$BACKUP_DIR/$svc.prev"
    $SUDO systemctl daemon-reload
    $SUDO systemctl reset-failed "$svc" 2>/dev/null
}

# Only applies when lport is a multiport range (contains '-'), never single manual ports
nat_leftover_hint() {   # <lport range a-b>
    [[ "$1" == *-* ]] || return 0
    local pat="${1/-/:}" has_v4=0 has_v6=0
    timeout 10 iptables -w -t nat -S 2>/dev/null | grep -Eq -- "--dports? $pat" && has_v4=1
    if [ -f /proc/net/if_inet6 ] && command -v ip6tables >/dev/null 2>&1; then
        timeout 10 ip6tables -w -t nat -S 2>/dev/null | grep -Eq -- "--dports? $pat" && has_v6=1
    fi
    if [ "$has_v4" -eq 1 ] || [ "$has_v6" -eq 1 ]; then
        echo -e "${yellow}NAT redirect rules for ports $1 are still present (RTT could not clean them up).${rest}"
        echo "They keep those ports redirected to a tunnel that no longer exists."
        if confirm "Flush the NAT table now? (WARNING: removes ALL NAT rules on this server, including Docker/WireGuard)"; then
            [ "$has_v4" -eq 1 ] && { iptables -w -t nat -F; iptables -w -t nat -X; }
            [ "$has_v6" -eq 1 ] && { ip6tables -w -t nat -F 2>/dev/null; ip6tables -w -t nat -X 2>/dev/null; }
            echo "NAT table flushed."
        fi
    fi
}

uninstall_one() {   # <unit>
    local svc="$1" role lport
    role=$(service_role "$svc")
    lport=$(exec_arg "$svc" --lport)
    remove_rtt_service "$svc"
    [ "$role" == "iran" ] && nat_leftover_hint "$lport"
    return 0
}

remove_binary_if_unused() {
    if [ -z "$(list_rtt_services)" ]; then
        $SUDO rm -f "$INSTALL_DIR/RTT" "$INSTALL_DIR/RTT.bak" "$INSTALL_DIR/install.sh" 2>/dev/null
        $SUDO rm -rf "$STATE_DIR" 2>/dev/null
        if [ -f "$MSS_CLAMP_SERVICE" ] || [ -f "$SYSCTL_FILE" ] || [ -f "$LEGACY_SYSCTL_FILE" ] || [ -f "$MODULES_FILE" ]; then
            if confirm "No RTT services remain. Also remove RTT kernel tuning & MSS clamp service?"; then
                $SUDO systemctl disable --now rtt-mss-clamp.service >/dev/null 2>&1
                $SUDO rm -f "$MSS_CLAMP_SERVICE" "$MSS_CLAMP_SCRIPT" "$SYSCTL_FILE" "$LEGACY_SYSCTL_FILE" "$MODULES_FILE"
                $SUDO systemctl daemon-reload
                echo "Kernel tuning & MSS clamp removed (active sysctl values revert on reboot)."
            fi
        fi
    fi
}

lb_uninstall() {
    root_access
    if [ ! -f "$UNIT_DIR/lbtunnel.service" ]; then
        echo "The Load-balancer is not installed."
        return
    fi
    uninstall_one lbtunnel.service
    remove_binary_if_unused
    echo "Uninstallation completed successfully."
}

uninstall() {
    root_access
    local svc pick idx
    local -a targets=()
    mapfile -t targets < <(list_tunnel_services)

    if [ ${#targets[@]} -eq 0 ]; then
        echo "No tunnel service (Multiport, Manual Port, or Custom) is installed."
        return
    fi

    if [ ${#targets[@]} -eq 1 ]; then
        confirm "Uninstall ${targets[0]}?" || { echo "Cancelled."; return; }
        uninstall_one "${targets[0]}"
    else
        echo -e "${cyan}Installed tunnel services:${rest}"
        idx=1
        for svc in "${targets[@]}"; do
            echo "  $idx) $svc"
            idx=$((idx + 1))
        done
        echo "  a) Uninstall ALL of the above"
        read -r -p "Choose number or 'a' for all: " pick
        pick=$(trim "$pick")
        if [ "${pick,,}" == "a" ]; then
            for svc in "${targets[@]}"; do
                uninstall_one "$svc"
            done
        elif [[ "$pick" =~ ^[1-9][0-9]*$ ]] && [ "$pick" -le ${#targets[@]} ]; then
            uninstall_one "${targets[$((pick - 1))]}"
        else
            echo -e "${red}Invalid selection.${rest}"
            return
        fi
    fi

    remove_binary_if_unused
    echo "Uninstallation completed successfully."
}

# ------------------------------------------------------------------- update
update_services() {
    root_access
    local installed latest
    installed=$(rtt_version)
    latest=$(curl -fsSL --max-time 20 "$RTT_LATEST_API" \
        | grep -o '"tag_name": *"[^"]*"' | head -n1 | cut -d'"' -f4 | sed 's/^[Vv]//')

    if [ -z "$latest" ] || ! [[ "$latest" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
        echo -e "${red}Could not fetch a valid latest version from GitHub API.${rest}"
        return 1
    fi

    if version_gt "$latest" "${installed:-0}"; then
        echo "Updating from ${installed:-unknown} to $latest..."
        if install_rtt; then
            echo -e "${green}Updated to $latest and restarted active service(s).${rest}"
        else
            echo -e "${red}Update failed - the previous binary (if any) is still in use.${rest}"
        fi
    else
        echo "Already latest version (${installed:-unknown})."
    fi
}

install_haproxy() {
    root_access
    detect_distribution
    if [ "$package_manager" == "apt-get" ]; then
        $SUDO env DEBIAN_FRONTEND=noninteractive apt-get update -qq \
            && $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y haproxy
    else
        $SUDO "${package_manager}" install -y haproxy
    fi
    if command -v haproxy >/dev/null 2>&1; then
        echo -e "${green}HAProxy installed.${rest}"
    else
        echo -e "${red}Failed to install HAProxy.${rest}"
        return 1
    fi
}

# --------------------------------------------------------------------- menu
main() {
    local myip myip6 version choice
    myip=$(hostname -I 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i !~ /:/) {print $i; exit}}')
    myip6=$(server_ipv6_addrs | head -n1)
    version=$(rtt_version)

    clear
    echo -e "${cyan}Radkesvat RTT Installer - v5.4 (No Watchdog + Bugfixes + Anti-Drop)${rest}"
    echo -e "IPv4: ${cyan}${myip:-none}${rest}   IPv6: ${cyan}${myip6:-none}${rest}   RTT version: ${cyan}${version:-not installed}${rest}"
    if legacy_watchdog_present; then
        echo -e "${red}! Legacy rtt-watchdog detected - run option 11 to remove it & stop false restarts !${rest}"
    fi
    echo -e "${yellow}******************************${rest}"
    check_tunnel_status
    check_lb_tunnel_status
    echo -e "${yellow}******************************${rest}"
    echo -e "${green}1)  Install Tunnel (Default - Multiport or Manual Port, IPv4/IPv6)${rest}"
    echo -e "${green}2)  Install Tunnel (Advanced - custom SNI, password, target IP, parallel-cons)${rest}"
    echo -e "${red}3)  Uninstall Tunnel (Multiport / Manual Port / Custom)${rest}"
    echo "4)  Start / Restart Tunnel(s)"
    echo "5)  Stop Tunnel(s)"
    echo "6)  Check Status"
    echo -e "${yellow} ----------------------------${rest}"
    echo -e "${green}7)  Install Load-balancer (IPv4/IPv6)${rest}"
    echo -e "${red}8)  Uninstall Load-balancer${rest}"
    echo "9)  Start / Restart Load-balancer"
    echo "10) Stop Load-balancer"
    echo -e "${yellow} ----------------------------${rest}"
    echo -e "${green}11) Apply ALL stability fixes + remove legacy watchdog (recommended)${rest}"
    echo -e "${purple}12) Re-apply kernel / MSS / service-hardening profile only${rest}"
    echo -e "${cyan}13) Diagnose connection (links, DNS, limits, kernel, logs)${rest}"
    echo "14) Show tunnel logs"
    echo -e "${yellow} ----------------------------${rest}"
    echo -e "${cyan}15) Change Tunnel SNI${rest}"
    echo -e "${cyan}16) Change Tunnel password${rest}"
    echo -e "${cyan}17) Change IRAN IP (Kharej only - IPv4/IPv6)${rest}"
    echo -e "${cyan}18) Set --connection-age (anti-drop switch)${rest}"
    echo -e "${purple}19) Update RTT binary to latest version${rest}"
    echo -e "${purple}20) Install HAProxy (optional)${rest}"
    echo "0)  Exit"
    read -r -p "Please choose: " choice
    choice=$(trim "$choice")

    case "$choice" in
        1)  install_default ;;
        2)  install ;;
        3)  uninstall ;;
        4)  start_tunnel ;;
        5)  stop_tunnel ;;
        6)  check_tunnel_status; check_lb_tunnel_status ;;
        7)  load-balancer ;;
        8)  lb_uninstall ;;
        9)  start_lb_tunnel ;;
        10) stop_lb_tunnel ;;
        11) apply_all_fixes ;;
        12) root_access; apply_kernel_tuning ;;
        13) diagnose ;;
        14) show_logs ;;
        15) change_sni ;;
        16) change_password ;;
        17) change_iran_ip ;;
        18) set_connection_age ;;
        19) update_services ;;
        20) install_haproxy ;;
        0)  exit 0 ;;
        *)  echo -e "${red}Invalid choice.${rest}" ;;
    esac
}

main "$@"
