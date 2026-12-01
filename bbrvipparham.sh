#!/bin/bash
# =========================================================================
# RTT (ReverseTlsTunnel) Installer - v5.2 (IPv6 + Manual Port + Bugfixes)
# =========================================================================
# Goal: a fast, light and stable Iran <-> Kharej tunnel without random drops.
#
#  v5.2 changes
#   * Added IPv6 tunnel support across Install (Default & Advanced),
#     Load-balancer, Change IRAN IP, Diagnostics, Watchdog, and ip6tables
#     MSS clamping (MSS=1220 for IPv6, MSS=1340 for IPv4).
#   * Added Manual Port Forwarding (non-multiport) mode inside the tunnel
#     install menus: supports single port (2087), multiple ports
#     (443,2087,8443), or mapped ports on Kharej (iran_port:local_port,
#     e.g. 8443:2087). Each manual port runs as rtt-port-<port>.service.
#   * Fixed connection & script bugs:
#       - IPv6 & hostname link counting in verify/diagnose/watchdog via
#         canonical IPv6 matching on the exact Peer column of ss.
#       - Multi-port & systemd-socket (Ubuntu 22.10+) SSH port detection
#         and safe range calculation excluding ALL SSH ports.
#       - Binary backup/restore and graceful stop in install_rtt() to avoid
#         corrupt binaries or "Text file busy" failures.
#       - Auto-detection of --ipv6 flag and automatic IPv6 bracket fallback
#         if an RTT build expects [IPv6] vs raw IPv6.
#       - Persist tcp_bbr in modules-load.d on BOTH Iran and Kharej, plus
#         net.ipv6.bindv6only = 0 for reliable dual-stack binding.
#       - Diagnose counts connections by service PID (not hardcoded :443).
#       - NAT cleanup prompt only triggers for multiport ranges.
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
TUNNEL_MSS=1340
TUNNEL_MSS_V6=1220
CONN_AGE=4800
DEFAULT_SNI="samsung.com"
DEFAULT_PASSWORD="123"
RTT_INSTALLER_URL="https://raw.githubusercontent.com/radkesvat/ReverseTlsTunnel/master/scripts/install.sh"
RTT_LATEST_API="https://api.github.com/repos/radkesvat/ReverseTlsTunnel/releases/latest"

STATE_DIR="/var/lib/rtt-watchdog"
BACKUP_DIR="$STATE_DIR/backup"
MANUAL_DIR="/run/rtt-watchdog"          # "stopped on purpose" markers (cleared at boot)
SYSCTL_FILE="/etc/sysctl.d/99-rtt-tunnel-tuning.conf"
MODULES_FILE="/etc/modules-load.d/rtt-tunnel.conf"
CT_MAX_PATH="/proc/sys/net/netfilter/nf_conntrack_max"
MSS_CLAMP_SCRIPT="/usr/local/sbin/rtt-mss-clamp.sh"
MSS_CLAMP_SERVICE="$UNIT_DIR/rtt-mss-clamp.service"
WATCHDOG_SCRIPT="/usr/local/sbin/rtt-watchdog.sh"
WATCHDOG_SERVICE="$UNIT_DIR/rtt-watchdog.service"
WATCHDOG_TIMER="$UNIT_DIR/rtt-watchdog.timer"

KEEP_UFW_FLAG=""
KEEP_OS_LIMIT_FLAG=""
CONN_AGE_FLAG=""
IPV6_FLAG=""
LPORT_RANGE="23-65535"
REPLY_VALUE=""
PASS_HINT="Password must not contain spaces or any of: \$ % \\ ' \" \` ; | & < > ( ) { } * ?"

if [ "$EUID" -eq 0 ]; then
    SUDO=""
else
    SUDO="sudo"
fi

root_access() {
    if [ "$EUID" -ne 0 ]; then
        echo "This script requires root access. Please run as root."
        exit 1
    fi
}

# ------------------------------------------------------------------ helpers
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

list_manual_port_services() {
    local f
    for f in "$UNIT_DIR"/rtt-port-*.service; do
        [ -e "$f" ] && basename "$f"
    done
    return 0
}

other_rtt_services_installed() {
    local ex svc skip
    while read -r svc; do
        [ -n "$svc" ] || continue
        skip=0
        for ex in "$@"; do
            [ "$svc" == "$ex" ] && skip=1
        done
        [ "$skip" -eq 0 ] && return 0
    done < <(list_rtt_services)
    return 1
}

exec_line_of() { grep -m1 '^ExecStart=' "$UNIT_DIR/$1" 2>/dev/null; }

# exec_arg <unit> <--option>  ->  value of --option:value in the ExecStart line
exec_arg() { exec_line_of "$1" | tr ' ' '\n' | sed -n "s/^$2://p" | head -n1; }

service_role() {
    local l
    l=$(exec_line_of "$1")
    if   [[ "$l" == *" --kharej"* ]]; then echo kharej
    elif [[ "$l" == *" --iran"*   ]]; then echo iran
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

# true when the SAME pid is still alive ~8s after (re)start => no crash loop
service_stable() {
    local p1 p2
    sleep 3; p1=$(service_pid "$1")
    sleep 5; p2=$(service_pid "$1")
    [ "$p1" -gt 0 ] && [ "$p1" = "$p2" ] && kill -0 "$p2" 2>/dev/null
}

mask_args() { sed -E 's/(--password:)[^ ]+/\1********/g'; }

strip_brackets() {
    local s="$1"
    s="${s#\[}"
    s="${s%\]}"
    echo "$s"
}

rtt_version() {
    [ -x "$INSTALL_DIR/RTT" ] || return 0
    timeout 3 "$INSTALL_DIR/RTT" -v 2>&1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1
}

rtt_supports_flag() {
    [ -x "$INSTALL_DIR/RTT" ] || return 1
    timeout 3 "$INSTALL_DIR/RTT" --help 2>&1 | grep -q -- "$1"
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
    echo "${ip,,}"
}

# count_links <pid> <ip_or_host> <port> : established sockets of <pid> towards peer ip:port
count_links() {
    local pid="$1" raw_ip port="$3" target
    raw_ip=$(strip_brackets "$2")
    [ "${pid:-0}" -gt 0 ] 2>/dev/null || { echo 0; return; }
    if v_ipv6 "$raw_ip"; then
        target=$(canon_ipv6 "$raw_ip")
        ss -Htnp state established 2>/dev/null | awk -v pid="pid=${pid}," -v ip="$target" -v port="$port" '
            index($0, pid) > 0 {
                p = tolower($4)
                if (p == "[" ip "]:" port || p == ip ":" port) c++
            }
            END { print c + 0 }
        '
    elif v_ipv4 "$raw_ip"; then
        ss -Htnp state established 2>/dev/null | awk -v pid="pid=${pid}," -v ip="$raw_ip" -v port="$port" '
            index($0, pid) > 0 {
                if ($4 == ip ":" port || $4 == "[::ffff:" ip "]:" port) c++
            }
            END { print c + 0 }
        '
    else
        ss -Htnp state established 2>/dev/null | awk -v pid="pid=${pid}," -v suffix=":${port}" '
            index($0, pid) > 0 {
                if (substr($4, length($4) - length(suffix) + 1) == suffix && $4 !~ /^(127\.|\[::1\]|::1:)/) c++
            }
            END { print c + 0 }
        '
    fi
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
    local ip dbl part
    ip=$(strip_brackets "$1")
    [[ "$ip" == *:* ]] || return 1
    [[ "$ip" =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
    dbl="${ip#*::}"
    if [ "$dbl" != "$ip" ] && [[ "$dbl" == *::* ]]; then
        return 1
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import ipaddress, sys; ipaddress.IPv6Address(sys.argv[1])' "$ip" 2>/dev/null
        return $?
    fi
    local IFS=':'
    local -a arr=()
    read -r -a arr <<< "$ip"
    [ "${#arr[@]}" -le 8 ] || return 1
    for part in "${arr[@]}"; do
        [ -z "$part" ] && continue
        if [[ "$part" == *.* ]]; then
            v_ipv4 "$part" || return 1
        else
            [[ "$part" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
        fi
    done
    return 0
}

v_host() {
    v_ipv4 "$1" || v_ipv6 "$1" || [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}
v_sni()  { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]]; }
v_pass() {
    [ -n "$1" ] || return 1
    [[ "$1" =~ [[:space:]] ]] && return 1
    case "$1" in
        *'$'*|*'%'*|*'\'*|*'"'*|*"'"*|*'`'*|*';'*|*'|'*|*'&'*|*'<'*|*'>'*|*'('*|*')'*|*'{'*|*'}'*|*'*'*|*'?'*) return 1 ;;
    esac
    return 0
}
v_posint() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ]; }
v_age()    { [[ "$1" =~ ^[0-9]+$ ]] && { [ "$1" -eq 0 ] || [ "$1" -ge 60 ]; }; }
v_port()   { [[ "$1" =~ ^[0-9]{1,5}$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
v_range() {
    local a b
    [[ "$1" =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]] || return 1
    a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}
    [ "$a" -ge 23 ] && [ "$b" -le 65535 ] && [ "$a" -le "$b" ]
}

# Validates comma-separated ports: "2087", "443,2087,8443", or "8443:2087,443"
v_manual_ports() {
    local spec="${1// /}" item a b
    [ -n "$spec" ] || return 1
    local IFS=','
    for item in $spec; do
        [ -n "$item" ] || return 1
        if [[ "$item" == *:* ]]; then
            [[ "$item" =~ ^([0-9]{1,5}):([0-9]{1,5})$ ]] || return 1
            a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}
            v_port "$a" && v_port "$b" || return 1
        else
            v_port "$item" || return 1
        fi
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
        v="${v:-$4}"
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
    [[ "$a" =~ ^[Yy] ]]
}

# -------------------------------------------------------------- system prep
detect_distribution() {
    local supported_distributions=("ubuntu" "debian" "centos" "fedora" "rocky" "almalinux" "rhel")

    if [ -f /etc/os-release ]; then
        source /etc/os-release
        if [[ " ${supported_distributions[*]} " == *" ${ID} "* ]]; then
            package_manager="apt-get"
            case "${ID}" in
                centos|rocky|almalinux|rhel) package_manager="yum" ;;
                fedora) package_manager="dnf" ;;
            esac
        else
            echo "Unsupported distribution!"
            exit 1
        fi
    else
        echo "Unsupported distribution!"
        exit 1
    fi
}

check_dependencies() {
    detect_distribution

    local missing=() dep
    for dep in wget curl unzip iptables lsof; do
        command -v "$dep" > /dev/null 2>&1 || missing+=("$dep")
    done
    if ! command -v ss > /dev/null 2>&1; then
        if [ "$package_manager" == "apt-get" ]; then missing+=("iproute2"); else missing+=("iproute"); fi
    fi

    if [ ${#missing[@]} -gt 0 ]; then
        echo -e "${yellow}Installing missing packages: ${missing[*]}${rest}"
        if [ "$package_manager" == "apt-get" ]; then
            $SUDO env DEBIAN_FRONTEND=noninteractive apt-get update -qq > /dev/null 2>&1
            $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"
        else
            $SUDO "${package_manager}" install -y "${missing[@]}"
        fi
    fi

    for dep in wget curl unzip iptables ss; do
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
        $SUDO firewall-cmd --permanent --add-port="${1}/tcp" > /dev/null 2>&1
        $SUDO firewall-cmd --reload > /dev/null 2>&1
    fi
}

prompt_keep_ufw() {
    KEEP_UFW_FLAG=""
    if command -v ufw &> /dev/null && $SUDO ufw status 2>/dev/null | grep -q "Status: active"; then
        echo -e "${yellow}UFW is active on this server. By default RTT disables UFW when it starts.${rest}"
        read -r -p "Keep UFW active instead (adds --keep-ufw)? [yes/no] (default: no): " keep_ufw_choice
        if [ "$keep_ufw_choice" == "yes" ]; then
            KEEP_UFW_FLAG=" --keep-ufw"
        fi
    fi
}

# open_ufw_range <port_or_a:b>
open_ufw_range() {
    if [ -n "$KEEP_UFW_FLAG" ]; then
        $SUDO ufw allow "${1}/tcp" > /dev/null 2>&1
    fi
}

# ---------------------------------------------------------------- pre-checks
ssh_ports() {
    {
        ss -tlnp 2>/dev/null | grep -E '"sshd"|"ssh"' | awk '{print $4}' | sed 's/.*://'
        sshd -T 2>/dev/null | awk '$1 == "port" {print $2}'
        [ -n "$SSH_CONNECTION" ] && echo "$SSH_CONNECTION" | awk '{print $4}'
    } | grep -E '^[0-9]+$' | sort -un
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
    local p conflict=() in sug
    for p in $(ssh_ports); do
        [ "$p" -ge 23 ] && conflict+=("$p")
    done
    [ ${#conflict[@]} -eq 0 ] && return 0

    sug=$(compute_safe_lport_range "${conflict[@]}")
    echo -e "${red}WARNING: sshd listens on port(s): ${conflict[*]} - inside the forwarded range 23-65535.${rest}"
    echo -e "${yellow}RTT would redirect SSH into the tunnel and you would lose access to this server.${rest}"
    echo "Enter a range that includes 443 but excludes your SSH port(s), e.g. ${sug}, or type 'force' to keep 23-65535."
    while true; do
        read -r -p "Forward port range: " in || exit 1
        [ "$in" == "force" ] && return 0
        if v_range "$in" && range_has "$in" 443 && ! range_has "$in" "${conflict[@]}"; then
            LPORT_RANGE="$in"
            return 0
        fi
        echo -e "${red}Invalid. Use a range such as ${sug} that includes 443 and excludes: ${conflict[*]}${rest}"
    done
}

check_port_free() {   # <port>
    local port="$1" who
    who=$(ss -tlnp 2>/dev/null | awk -v p="$port" '$4 ~ ("[:.]" p "$")' | grep -oE '"[^"]+"' | head -n1)
    [ -n "$who" ] || return 0
    echo -e "${yellow}Port $port is already in use by ${who}.${rest}"
    echo "Nothing else may listen on port $port on this Iran server."
    confirm "Continue anyway?" || { echo "Aborted."; exit 1; }
}

check_port_443_free() { check_port_free 443; }

check_sni_dns() {
    if ! timeout 6 getent ahosts "$1" > /dev/null 2>&1; then
        echo -e "${yellow}Warning: this server cannot resolve '$1'.${rest}"
        echo -e "${yellow}RTT fails with 'Resource temporarily unavailable' when the SNI domain has no IP. Pick another SNI or fix the DNS resolvers (e.g. 1.1.1.1 / 8.8.8.8).${rest}"
    fi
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
    timeout 5 bash -c "exec 3<>/dev/tcp/$raw_ip/$port" 2>/dev/null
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

server_ipv6_addrs() {
    ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1
}

check_ipv6_ready() {
    local dis addrs
    dis=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null)
    if [ "$dis" == "1" ]; then
        echo -e "${red}WARNING: IPv6 is currently disabled in sysctl (net.ipv6.conf.all.disable_ipv6 = 1).${rest}"
        if confirm "Enable IPv6 in sysctl now?"; then
            $SUDO sysctl -w net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1
        fi
    fi
    addrs=$(server_ipv6_addrs | tr '\n' ' ')
    if [ -n "$addrs" ]; then
        echo -e "${green}Detected IPv6 on this server: ${addrs}${rest}"
    else
        echo -e "${yellow}Warning: no global IPv6 address detected on this server (ip -6 addr show scope global). Make sure IPv6 is configured on your VPS/interface.${rest}"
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
    {
        echo '#!/bin/bash'
        echo "MSS=$TUNNEL_MSS"
        echo "MSS_V6=$TUNNEL_MSS_V6"
        cat <<'EOF'
# Clamp the MSS of TCP SYN packets so tunnel traffic never needs fragmentation
# (PMTU black holes are a classic cause of "connected but stalled" tunnels).
# Loopback is skipped: Kharej -> 127.0.0.1 / ::1 traffic keeps its large MSS.
ipt()  { timeout 15 iptables  -w "$@"; }
ip6t() { timeout 15 ip6tables -w "$@"; }

# remove rules written by older versions (they had no interface match)
for ch in INPUT OUTPUT; do
    while ipt -t mangle -D "$ch" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS" 2>/dev/null; do :; done
done

ensure_v4() {
    local chain="$1"
    shift
    ipt -t mangle -C "$chain" "$@" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS" 2>/dev/null \
        || ipt -t mangle -A "$chain" "$@" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS"
}
ensure_v4 INPUT  ! -i lo
ensure_v4 OUTPUT ! -o lo
ensure_v4 FORWARD

# IPv6 MSS clamp (if IPv6 and ip6tables are available)
if [ -f /proc/net/if_inet6 ] && command -v ip6tables >/dev/null 2>&1; then
    ensure_v6() {
        local chain="$1"
        shift
        ip6t -t mangle -C "$chain" "$@" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS_V6" 2>/dev/null \
            || ip6t -t mangle -A "$chain" "$@" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS_V6"
    }
    ensure_v6 INPUT  ! -i lo
    ensure_v6 OUTPUT ! -o lo
    ensure_v6 FORWARD
fi
exit 0
EOF
    } > "$MSS_CLAMP_SCRIPT"
    chmod +x "$MSS_CLAMP_SCRIPT"

    cat <<EOF > "$MSS_CLAMP_SERVICE"
[Unit]
Description=RTT tunnel MSS clamp (IPv4 + IPv6)
After=network.target

[Service]
Type=oneshot
ExecStart=$MSS_CLAMP_SCRIPT
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
}

harden_services() {
    local svc d pid
    while read -r svc; do
        [ -n "$svc" ] || continue
        d="$UNIT_DIR/${svc}.d"
        mkdir -p "$d"
        cat > "$d/10-rtt-stability.conf" <<'EOF'
[Unit]
StartLimitIntervalSec=0

[Service]
Restart=always
RestartSec=3
LimitNOFILE=1048576
TasksMax=infinity
OOMScoreAdjust=-500
EOF
        pid=$(service_pid "$svc")
        if [ "$pid" -gt 0 ]; then
            { echo -500 > "/proc/$pid/oom_score_adj"; } 2>/dev/null
        fi
    done < <(list_rtt_services)
    $SUDO systemctl daemon-reload
}

apply_kernel_tuning() {
    echo -e "${cyan}===> Applying kernel/network stability profile...${rest}"

    local cc="bbr" qdisc="fq" mem_mb ct_max ct_block="" v6_block=""
    if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null \
        && ! modprobe tcp_bbr 2>/dev/null; then
        echo -e "${yellow}BBR module not available, falling back to cubic + fq_codel.${rest}"
        cc="cubic"
        qdisc="fq_codel"
    fi

    mem_mb=$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
    if   [ "${mem_mb:-0}" -ge 3500 ]; then ct_max=524288
    elif [ "${mem_mb:-0}" -ge 1500 ]; then ct_max=262144
    else ct_max=131072
    fi

    # Persist required modules at boot on BOTH Iran and Kharej
    mkdir -p "$(dirname "$MODULES_FILE")"
    : > "$MODULES_FILE"
    [ "$cc" == "bbr" ] && printf 'tcp_bbr\n' >> "$MODULES_FILE"
    if is_iran_role; then
        modprobe nf_conntrack 2>/dev/null
        printf 'nf_conntrack\n' >> "$MODULES_FILE"
    fi

    if [ -e "$CT_MAX_PATH" ]; then
        ct_block="# Conntrack: bigger table; silently dead entries expire after 1 day instead of 5
net.netfilter.nf_conntrack_max = $ct_max
net.netfilter.nf_conntrack_tcp_timeout_established = 86400"
    fi

    if [ -e /proc/sys/net/ipv6/bindv6only ]; then
        v6_block="# Ensure dual-stack IPv6 sockets also accept IPv4 connections
net.ipv6.bindv6only = 0"
    fi

    cat <<EOF > "$SYSCTL_FILE"
# RTT tunnel stability profile (v5.2) - generated by the RTT installer

# Congestion control
net.core.default_qdisc = $qdisc
net.ipv4.tcp_congestion_control = $cc

# Buffers: enough for a 100+ Mbit/s long-RTT path, small enough for tiny VPSes
net.core.netdev_max_backlog = 10000
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 212992
net.core.wmem_default = 212992
net.ipv4.tcp_rmem = 4096 131072 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.tcp_moderate_rcvbuf = 1

# Tunnel responsiveness
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_no_metrics_save = 1

# Disable TCP FastOpen (prevents DPI drops in Iran)
net.ipv4.tcp_fastopen = 0

# Probe the path MTU when ICMP is filtered (PMTU black hole => stalled tunnel)
net.ipv4.tcp_mtu_probing = 1

# Dead-connection detection: silently dropped connections recover faster
net.ipv4.tcp_retries2 = 8
net.ipv4.tcp_keepalive_time = 60
net.ipv4.tcp_keepalive_intvl = 10
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.tcp_syn_retries = 3
net.ipv4.tcp_synack_retries = 3
net.ipv4.tcp_fin_timeout = 20
net.ipv4.tcp_tw_reuse = 1

# Listen / SYN backlog
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.ip_local_port_range = 10000 65535

# Standard reordering handling
net.ipv4.tcp_reordering = 3
net.ipv4.tcp_max_reordering = 300
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1

fs.file-max = 2097152
$v6_block
$ct_block
EOF

    if ! $SUDO sysctl -e -q -p "$SYSCTL_FILE" > /dev/null 2>&1; then
        echo -e "${yellow}Some kernel parameters could not be applied (normal on containers / OpenVZ).${rest}"
    fi

    write_mss_clamp
    $SUDO systemctl daemon-reload
    $SUDO systemctl enable rtt-mss-clamp.service > /dev/null 2>&1
    $SUDO systemctl restart rtt-mss-clamp.service > /dev/null 2>&1

    harden_services

    echo -e "${green}===> Tuning applied. Congestion control=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null), tcp_retries2=$(sysctl -n net.ipv4.tcp_retries2 2>/dev/null)${rest}"
}

# ------------------------------------------------------ RTT binary handling
stop_all_rtt_services() {
    local svc i
    while read -r svc; do
        [ -n "$svc" ] && $SUDO systemctl stop "$svc" 2>/dev/null
    done < <(list_rtt_services)
    pkill -x RTT 2>/dev/null
    for i in 1 2 3 4 5; do
        pgrep -x RTT >/dev/null 2>&1 || break
        sleep 1
    done
    pgrep -x RTT >/dev/null 2>&1 && pkill -9 -x RTT 2>/dev/null && sleep 1
}

restart_all_rtt_services() {
    local svc
    while read -r svc; do
        [ -n "$svc" ] || continue
        [ -f "$MANUAL_DIR/$svc.manual_stop" ] && continue
        $SUDO systemctl restart "$svc" 2>/dev/null
    done < <(list_rtt_services)
}

install_rtt() {
    local rc=0 had_bak=0
    cd "$INSTALL_DIR" || { echo "Cannot cd to $INSTALL_DIR"; return 1; }
    stop_all_rtt_services

    if [ -s "$INSTALL_DIR/RTT" ]; then
        cp -p "$INSTALL_DIR/RTT" "$INSTALL_DIR/RTT.bak" 2>/dev/null && had_bak=1
    fi

    if ! wget --timeout=20 --tries=3 "$RTT_INSTALLER_URL" -O install.sh; then
        echo -e "${red}Failed to download install.sh (is GitHub reachable from this server?).${rest}"
        rc=1
    else
        chmod +x install.sh
        if ! timeout 90 bash install.sh; then
            echo -e "${red}install.sh failed or timed out.${rest}"
            rc=1
        fi
    fi

    if [ -s "$INSTALL_DIR/RTT" ]; then
        chmod +x "$INSTALL_DIR/RTT"
        rm -f "$INSTALL_DIR/RTT.bak"
    else
        echo -e "${red}RTT binary missing or empty after install.${rest}"
        if [ "$had_bak" -eq 1 ] && [ -s "$INSTALL_DIR/RTT.bak" ]; then
            mv -f "$INSTALL_DIR/RTT.bak" "$INSTALL_DIR/RTT"
            chmod +x "$INSTALL_DIR/RTT"
            echo -e "${yellow}Restored previous working RTT binary.${rest}"
        fi
        rc=1
    fi

    restart_all_rtt_services
    return $rc
}

install_rtt_custom() {
    local version arch URL OUT_FILE rc=0 had_bak=0
    read -r -p "Please enter your custom version (e.g. 7.1): " version
    if ! [[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
        echo -e "${red}Invalid version.${rest}"
        return 1
    fi
    case "$(uname -m)" in
        x86_64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *) echo "Unsupported architecture: $(uname -m)"; return 1 ;;
    esac
    URL="https://github.com/radkesvat/ReverseTlsTunnel/releases/download/V${version}/v${version}_linux_${arch}.zip"
    OUT_FILE="v${version}_linux_${arch}.zip"

    cd "$INSTALL_DIR" || { echo "Cannot cd to $INSTALL_DIR"; return 1; }
    stop_all_rtt_services
    [ -s "$INSTALL_DIR/RTT" ] && cp -p "$INSTALL_DIR/RTT" "$INSTALL_DIR/RTT.bak" 2>/dev/null && had_bak=1

    if ! wget --timeout=20 --tries=3 "$URL" -O "$OUT_FILE"; then
        echo -e "${red}Failed to download RTT version $version.${rest}"
        rc=1
    elif ! unzip -o "$OUT_FILE"; then
        echo -e "${red}Failed to unzip $OUT_FILE.${rest}"
        rc=1
    fi
    rm -f "$OUT_FILE"

    if [ -s "$INSTALL_DIR/RTT" ]; then
        chmod +x "$INSTALL_DIR/RTT"
        rm -f "$INSTALL_DIR/RTT.bak"
    elif [ "$had_bak" -eq 1 ] && [ -s "$INSTALL_DIR/RTT.bak" ]; then
        mv -f "$INSTALL_DIR/RTT.bak" "$INSTALL_DIR/RTT"
        chmod +x "$INSTALL_DIR/RTT"
    fi

    restart_all_rtt_services
    return $rc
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
        echo -e "${red}Multiport tunnel.service is already installed. Uninstall it first (menu 2).${rest}"
        exit 1
    fi
    if [ -n "$(list_manual_port_services)" ]; then
        echo -e "${yellow}Note: manual-port tunnel service(s) are already installed; multiport intercepts ports 23-65535 and may conflict with them.${rest}"
        confirm "Continue installing Multiport anyway?" || exit 1
    fi
}

check_lbinstalled() {
    if [ -f "$UNIT_DIR/lbtunnel.service" ]; then
        echo "The Load-balancer is already installed."
        exit 1
    fi
}

# ------------------------------------------------- mode & IPv4/IPv6 prompts
# Sets $TUNNEL_MODE ("multiport" | "manual")
prompt_tunnel_mode() {
    local m
    echo -e "${cyan}Select tunnel forwarding mode:${rest}"
    echo "  1) Multiport (forwards ports 23-65535, tunnel on port 443)"
    echo "  2) Manual Port Forwarding (select specific port(s) - no multiport)"
    read -r -p "Choose [1/2] (default: 1): " m
    m="${m:-1}"
    case "$m" in
        1) TUNNEL_MODE="multiport" ;;
        2) TUNNEL_MODE="manual" ;;
        *) echo -e "${red}Invalid choice.${rest}"; exit 1 ;;
    esac
}

# Sets $IP_PROTO ("4" | "6")
prompt_ip_protocol() {
    local p
    echo -e "${cyan}Select tunnel connection IP version (Iran <-> Kharej):${rest}"
    echo "  1) IPv4 (default)"
    echo "  2) IPv6"
    read -r -p "Choose [1/2] (default: 1): " p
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

# -------------------------------------------------- systemd unit & verify
write_unit() {
    cat <<EOL > "$UNIT_DIR/$1"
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
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOL
}

# verify_after_install <unit> <1=Iran|2=Kharej>
verify_after_install() {
    local svc="$1" role="$2" pid i ip port raw_ip logs
    echo -e "${cyan}===> Checking that $svc stays up...${rest}"

    if ! service_stable "$svc"; then
        echo -e "${red}$svc is not staying up.${rest}"

        # Fallback 1: remove --ipv6 if unsupported by this RTT binary
        if grep -q -- ' --ipv6' "$UNIT_DIR/$svc"; then
            echo -e "${yellow}Retrying without --ipv6 (this RTT build may bind dual-stack automatically)...${rest}"
            set_exec_option "$svc" --ipv6 "" remove
            $SUDO systemctl daemon-reload
            $SUDO systemctl restart "$svc"
        fi

        # Fallback 2: toggle IPv6 brackets on --iran-ip if Go reports "too many colons"
        if ! service_stable "$svc" && [ "$role" == "2" ]; then
            ip=$(exec_arg "$svc" --iran-ip)
            raw_ip=$(strip_brackets "$ip")
            logs=$(journalctl -u "$svc" -n 20 --no-pager 2>/dev/null)
            if v_ipv6 "$raw_ip" && [[ "$ip" != \[*\] ]] && echo "$logs" | grep -qiE 'too many colons|missing port'; then
                echo -e "${yellow}Retrying with bracketed IPv6 --iran-ip:[$raw_ip]...${rest}"
                set_exec_option "$svc" --iran-ip "[$raw_ip]" set
                $SUDO systemctl daemon-reload
                $SUDO systemctl restart "$svc"
            fi
        fi

        # Fallback 3: remove --connection-age if unsupported
        if ! service_stable "$svc" && grep -q -- '--connection-age' "$UNIT_DIR/$svc"; then
            echo -e "${yellow}Retrying without --connection-age (this RTT build may not support it)...${rest}"
            set_exec_option "$svc" --connection-age "" remove
            $SUDO systemctl daemon-reload
            $SUDO systemctl restart "$svc"
        fi

        if ! service_stable "$svc"; then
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
    else
        ip=$(exec_arg "$svc" --iran-ip)
        raw_ip=$(strip_brackets "$ip")
        port=$(exec_arg "$svc" --iran-port)
        port=${port:-443}
        for i in $(seq 1 15); do
            pid=$(service_pid "$svc")
            [ "$(count_links "$pid" "$raw_ip" "$port")" -gt 0 ] && break
            sleep 2
        done
        pid=$(service_pid "$svc")
        if [ "$(count_links "$pid" "$raw_ip" "$port")" -gt 0 ]; then
            echo -e "${green}$svc is UP: live connection to ${raw_ip}:${port}.${rest}"
        else
            # Check if logs indicate bracket format issue even when process stayed alive
            logs=$(journalctl -u "$svc" -n 20 --no-pager 2>/dev/null)
            if v_ipv6 "$raw_ip" && [[ "$ip" != \[*\] ]] && echo "$logs" | grep -qiE 'too many colons|missing port'; then
                echo -e "${yellow}Detected IPv6 address formatting issue in logs - retrying with [${raw_ip}]...${rest}"
                set_exec_option "$svc" --iran-ip "[$raw_ip]" set
                $SUDO systemctl daemon-reload
                $SUDO systemctl restart "$svc"
                for i in $(seq 1 10); do
                    pid=$(service_pid "$svc")
                    [ "$(count_links "$pid" "$raw_ip" "$port")" -gt 0 ] && break
                    sleep 2
                done
                pid=$(service_pid "$svc")
                if [ "$(count_links "$pid" "$raw_ip" "$port")" -gt 0 ]; then
                    echo -e "${green}$svc is UP: live IPv6 connection to [${raw_ip}]:${port}.${rest}"
                    return 0
                fi
            fi
            echo -e "${yellow}No live connection to ${raw_ip}:${port} yet. Most common causes:${rest}"
            echo -e "${yellow}  1) the Iran side is not installed/started yet, or its firewall blocks port $port${rest}"
            echo -e "${yellow}  2) password or SNI differ between the two servers${rest}"
            echo -e "${yellow}  3) IPv6 routing between Iran and Kharej is blocked or not configured${rest}"
            echo -e "${yellow}  4) the SNI domain cannot be resolved (menu 9 shows it)${rest}"
            echo -e "${yellow}Logs: journalctl -u $svc -n 50${rest}"
        fi
    fi
}

show_peer_reminder() {
    local role="$1" proto="$2" addrs
    if [ "$role" == "1" ] && [ "$proto" == "6" ]; then
        addrs=$(server_ipv6_addrs | tr '\n' ' ')
        if [ -n "$addrs" ]; then
            echo -e "${cyan}Use this Iran IPv6 on your Kharej server: ${green}${addrs}${rest}"
        fi
    fi
    echo -e "${yellow}Reminder: the OTHER server must use the SAME password, SNI, and matching port(s), and --connection-age on BOTH sides.${rest}"
}

# ------------------------------------------------------------- install flows
# Unified installer for both Default preset (preset=default) and Advanced (preset=advanced)
# Supports: Multiport + Manual Port Forwarding, IPv4 + IPv6
run_tunnel_install() {
    local preset="$1"    # default | advanced
    local server_choice sni password server_ip target_ip="127.0.0.1"
    local use_fake ratio noise_flag="" port_spec item iran_p local_p
    local created_units=() svc ssh_list

    root_access
    check_dependencies

    prompt_tunnel_mode
    prompt_ip_protocol

    if [ "$TUNNEL_MODE" == "multiport" ]; then
        check_multiport_installed
    elif [ -f "$UNIT_DIR/tunnel.service" ]; then
        echo -e "${yellow}Warning: Multiport tunnel.service is currently installed (intercepts 23-65535). Manual port tunnels may conflict unless Multiport is uninstalled.${rest}"
        confirm "Continue adding manual port tunnel anyway?" || exit 1
    fi

    install_selected_version

    read -r -p "Which server do you want to use? (1 for Iran, 2 for Kharej): " server_choice
    case "$server_choice" in
        1|2) ;;
        *) echo "Invalid choice. Please enter '1' or '2'."; exit 1 ;;
    esac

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

    if [ "$TUNNEL_MODE" == "multiport" ]; then
        # ------------------------ MULTIPORT MODE ------------------------
        if [ "$server_choice" == "2" ]; then
            prompt_iran_ip "$IP_PROTO"
            server_ip="$REPLY_VALUE"
            if [ "$preset" == "advanced" ]; then
                prompt_valid "Enter Kharej local target IP (default: 127.0.0.1, or ::1): " v_host \
                    "Invalid IP / hostname." "127.0.0.1"
                target_ip=$(strip_brackets "$REPLY_VALUE")
            fi
            check_iran_reachable "$server_ip" 443
            arguments="--kharej --iran-ip:$server_ip --iran-port:443 --toip:$target_ip --toport:multiport --password:$password --sni:$sni$IPV6_FLAG$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
        else
            if [ "$preset" == "default" ]; then
                LPORT_RANGE="23-65535"
                local p conflict=()
                for p in $(ssh_ports); do
                    [ "$p" -ge 23 ] && conflict+=("$p")
                done
                if [ ${#conflict[@]} -gt 0 ]; then
                    LPORT_RANGE=$(compute_safe_lport_range "${conflict[@]}")
                    echo -e "${yellow}sshd detected on port(s) ${conflict[*]} - auto-adjusted forward range to $LPORT_RANGE so SSH stays reachable.${rest}"
                fi
            else
                choose_lport_range
                read -r -p "Do you want to use fake upload? (yes/no): " use_fake
                if [ "$use_fake" == "yes" ]; then
                    prompt_valid "Enter upload-to-download ratio (e.g. 5 for 5:1): " v_posint "Enter a whole number >= 1."
                    ratio="$REPLY_VALUE"
                    [ "$ratio" -gt 1 ] && noise_flag=" --noise:$((ratio - 1))"
                fi
            fi
            check_port_443_free
            arguments="--iran --lport:$LPORT_RANGE --sni:$sni --password:$password$IPV6_FLAG$noise_flag$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
            open_ufw_range "${LPORT_RANGE/-/:}"
            open_firewalld_range "$LPORT_RANGE"
        fi

        write_unit tunnel.service "RTT Tunnel Service (${preset}, IPv${IP_PROTO}, Multiport)" "$INSTALL_DIR/RTT $arguments"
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
            fi
            echo -e "${cyan}Enter forward port(s) separated by commas.${rest}"
            echo "  Examples: 2087   |   443,2087,8443   |   8443:2087 (IranPort:LocalPort)"
            prompt_valid "Port(s): " v_manual_ports \
                "Invalid port specification. Use numbers 1-65535 like 2087, 443,2087 or 8443:2087."
            port_spec="${REPLY_VALUE// /}"

            local IFS=','
            for item in $port_spec; do
                if [[ "$item" == *:* ]]; then
                    iran_p="${item%%:*}"
                    local_p="${item##*:}"
                else
                    iran_p="$item"
                    local_p="$item"
                fi
                svc="rtt-port-${iran_p}.service"
                if [ -f "$UNIT_DIR/$svc" ]; then
                    echo -e "${yellow}$svc already exists and will be updated.${rest}"
                fi
                check_iran_reachable "$server_ip" "$iran_p"
                arguments="--kharej --iran-ip:$server_ip --iran-port:$iran_p --toip:$target_ip --toport:$local_p --password:$password --sni:$sni$IPV6_FLAG$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
                write_unit "$svc" "RTT Manual Port Tunnel (IPv${IP_PROTO}, Iran:${iran_p} -> ${target_ip}:${local_p})" "$INSTALL_DIR/RTT $arguments"
                created_units+=("$svc")
            done
        else
            if [ "$preset" == "advanced" ]; then
                read -r -p "Do you want to use fake upload? (yes/no): " use_fake
                if [ "$use_fake" == "yes" ]; then
                    prompt_valid "Enter upload-to-download ratio (e.g. 5 for 5:1): " v_posint "Enter a whole number >= 1."
                    ratio="$REPLY_VALUE"
                    [ "$ratio" -gt 1 ] && noise_flag=" --noise:$((ratio - 1))"
                fi
            fi
            echo -e "${cyan}Enter Iran listening/forward port(s) separated by commas (no multiport).${rest}"
            echo "  Examples: 2087   |   443,2087,8443"
            prompt_valid "Port(s): " v_manual_ports \
                "Invalid port specification. Use port numbers 1-65535 like 2087 or 443,2087,8443."
            port_spec="${REPLY_VALUE// /}"
            ssh_list=" $(ssh_ports | tr '\n' ' ') "

            local IFS=','
            for item in $port_spec; do
                iran_p="${item%%:*}"
                if [[ "$ssh_list" == *" $iran_p "* ]]; then
                    echo -e "${red}WARNING: port $iran_p is used by sshd! Skipping to protect SSH access.${rest}"
                    continue
                fi
                check_port_free "$iran_p"
                svc="rtt-port-${iran_p}.service"
                if [ -f "$UNIT_DIR/$svc" ]; then
                    echo -e "${yellow}$svc already exists and will be updated.${rest}"
                fi
                arguments="--iran --lport:$iran_p --sni:$sni --password:$password$IPV6_FLAG$noise_flag$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
                write_unit "$svc" "RTT Manual Port Tunnel (IPv${IP_PROTO}, Port ${iran_p})" "$INSTALL_DIR/RTT $arguments"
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

    $SUDO systemctl daemon-reload
    for svc in "${created_units[@]}"; do
        $SUDO systemctl enable "$svc" > /dev/null 2>&1
        rm -f "$MANUAL_DIR/$svc.manual_stop"
    done

    apply_kernel_tuning
    install_watchdog

    for svc in "${created_units[@]}"; do
        $SUDO systemctl restart "$svc"
        verify_after_install "$svc" "$server_choice"
    done

    if [ "$preset" == "default" ]; then
        echo -e "${yellow}Preset: Default (RTT)   Mode: $TUNNEL_MODE   IPv${IP_PROTO}   SNI: $DEFAULT_SNI   Password: $DEFAULT_PASSWORD${rest}"
        echo -e "${red}Security note: default password/SNI are NOT secret. Once confirmed working (menu 9), change the password with menu 20.${rest}"
    fi
    show_peer_reminder "$server_choice" "$IP_PROTO"
}

install_default() { run_tunnel_install default; }
install()         { run_tunnel_install advanced; }

configure_arguments2() {
    local server_ip password sni is_main_server main_ip ip num_ips use_fake ratio noise_flag=""
    prompt_ip_protocol

    read -r -p "Which server do you want to use? (1 for Iran, 2 for Kharej): " server_choice
    case "$server_choice" in
        1|2) ;;
        *) echo "Invalid choice. Please enter '1' or '2'."; exit 1 ;;
    esac

    prompt_valid "Please enter SNI (default: sheypoor.com): " v_sni \
        "Invalid SNI - use a plain domain such as sheypoor.com" "sheypoor.com"
    sni="$REPLY_VALUE"
    check_sni_dns "$sni"

    prompt_keep_ufw
    compute_common_flags "$IP_PROTO"

    if [ "$server_choice" == "2" ]; then
        read -r -p "Is this your main server (VPN server)? (yes/no): " is_main_server
        prompt_iran_ip "$IP_PROTO"
        server_ip="$REPLY_VALUE"
        prompt_valid "Please enter password: " v_pass "$PASS_HINT"
        password="$REPLY_VALUE"
        check_iran_reachable "$server_ip" 443

        if [ "$is_main_server" == "yes" ]; then
            main_ip="127.0.0.1"
        else
            prompt_valid "Enter your main IP (VPN server): " v_host "Invalid IP / hostname."
            main_ip=$(strip_brackets "$REPLY_VALUE")
        fi
        arguments="--kharej --iran-ip:$server_ip --iran-port:443 --toip:$main_ip --toport:multiport --password:$password --sni:$sni$IPV6_FLAG$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
    else
        prompt_valid "Please enter password: " v_pass "$PASS_HINT"
        password="$REPLY_VALUE"
        choose_lport_range
        check_port_443_free
        read -r -p "Do you want to use fake upload? (yes/no): " use_fake
        if [ "$use_fake" == "yes" ]; then
            prompt_valid "Enter upload-to-download ratio (e.g. 5 for 5:1): " v_posint "Enter a whole number >= 1."
            ratio="$REPLY_VALUE"
            [ "$ratio" -gt 1 ] && noise_flag=" --noise:$((ratio - 1))"
        fi
        arguments="--iran --lport:$LPORT_RANGE --password:$password --sni:$sni$IPV6_FLAG$noise_flag$KEEP_UFW_FLAG$KEEP_OS_LIMIT_FLAG$CONN_AGE_FLAG"
        open_ufw_range "${LPORT_RANGE/-/:}"
        open_firewalld_range "$LPORT_RANGE"

        num_ips=0
        while true; do
            num_ips=$((num_ips + 1))
            read -r -p "Please enter IP of peer server $num_ips (or type 'done' to finish): " ip || break
            if [ "$ip" == "done" ]; then
                break
            elif v_host "$ip"; then
                ip=$(strip_brackets "$ip")
                arguments="$arguments --peer:$ip"
            else
                echo -e "${red}Invalid IP / hostname.${rest}"
                num_ips=$((num_ips - 1))
            fi
        done
    fi
}

load-balancer() {
    root_access
    check_dependencies
    check_lbinstalled
    install_selected_version

    configure_arguments2

    write_unit lbtunnel.service "RTT Load-balancer Service (IPv${IP_PROTO})" "$INSTALL_DIR/RTT $arguments"
    $SUDO systemctl daemon-reload
    $SUDO systemctl enable lbtunnel.service > /dev/null 2>&1
    rm -f "$MANUAL_DIR/lbtunnel.service.manual_stop"

    apply_kernel_tuning
    install_watchdog

    $SUDO systemctl restart lbtunnel.service
    verify_after_install lbtunnel.service "$server_choice"
    show_peer_reminder "$server_choice" "$IP_PROTO"
}

install_custom() {
    root_access
    check_dependencies
    install_selected_version
    read -r -p "Enter RTT arguments: " arguments

    write_unit custom_tunnel.service "RTT Custom Tunnel Service" "$INSTALL_DIR/$arguments"
    $SUDO systemctl daemon-reload
    $SUDO systemctl enable custom_tunnel.service > /dev/null 2>&1
    apply_kernel_tuning
    install_watchdog
    $SUDO systemctl restart custom_tunnel.service
}

# ------------------------------------------------- editing existing services
set_exec_option() {
    local path="$UNIT_DIR/$1" opt="$2" val="$3" mode="${4:-set}"
    local line tok new tmp
    local -a toks out=()
    line=$(grep -m1 '^ExecStart=' "$path") || return 1
    IFS=' ' read -r -a toks <<< "${line#ExecStart=}"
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
    tmp=$(mktemp) || return 1
    NEWLINE="$new" awk 'BEGIN{d=0} /^ExecStart=/ && !d {print ENVIRON["NEWLINE"]; d=1; next} {print}' "$path" > "$tmp" \
        && cat "$tmp" > "$path"
    rm -f "$tmp"
}

apply_exec_change() {   # <unit> <--option> <value|""> <set|remove>
    local svc="$1" path="$UNIT_DIR/$1" bak
    mkdir -p "$BACKUP_DIR"
    bak="$BACKUP_DIR/$svc.prev"
    cp -p "$path" "$bak" || return 1
    set_exec_option "$svc" "$2" "$3" "${4:-set}" || return 1
    $SUDO systemctl daemon-reload
    if [ -f "$MANUAL_DIR/$svc.manual_stop" ]; then
        echo -e "${yellow}$svc is stopped on purpose - change saved, not starting it.${rest}"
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
    read -r -t 300 -p "Press Enter to apply and restart the tunnel here (Ctrl+C to cancel)... " _ || true
    echo
}

apply_connection_age() {
    local val="$1" svc mode arg_val="" ok=0 bad=0 v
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
    while read -r svc; do
        [ -n "$svc" ] || continue
        [ "$(service_role "$svc")" == "other" ] && continue
        if apply_exec_change "$svc" --connection-age "$arg_val" "$mode"; then
            ok=$((ok + 1))
        else
            bad=$((bad + 1))
        fi
    done < <(list_rtt_services)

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
    prompt_valid "connection-age in seconds (default $CONN_AGE, 0 = remove the switch): " v_age \
        "Enter 0 or a number >= 60." "$CONN_AGE"
    val="$REPLY_VALUE"
    sync_prompt
    apply_connection_age "$val"
    echo -e "${yellow}Now do the same on the other server.${rest}"
}

apply_all_fixes() {
    root_access
    if [ -z "$(list_rtt_services)" ]; then
        echo -e "${red}No RTT service installed - use option 1 (or 6) first.${rest}"
        return
    fi
    echo -e "${cyan}===> 1/3 Kernel profile, IPv4/IPv6 MSS clamp, service hardening${rest}"
    apply_kernel_tuning
    echo -e "${cyan}===> 2/3 Watchdog${rest}"
    install_watchdog
    echo -e "${cyan}===> 3/3 --connection-age:$CONN_AGE (RTT author's fix for random drops)${rest}"
    sync_prompt
    apply_connection_age "$CONN_AGE"
    echo -e "${green}Done. Run the same option on the OTHER server (at the same time), then use option 9 to verify the link.${rest}"
}

change_service_option() {
    root_access
    local opt="$1" label="$2" validator="$3" hint="$4" check_dns="$5"
    local svc cur="" n=0 val
    if [ -z "$(list_rtt_services)" ]; then
        echo -e "${red}No RTT service installed.${rest}"
        return
    fi
    while read -r svc; do
        [ -n "$svc" ] || continue
        cur=$(exec_arg "$svc" "$opt")
        [ -n "$cur" ] && break
    done < <(list_rtt_services)
    if [ -z "$cur" ]; then
        echo -e "${red}$label is not used by the installed RTT service(s) on this server.${rest}"
        return
    fi
    if [ "$opt" == "--password" ]; then
        echo "Current $label: (hidden)"
    else
        echo -e "Current $label: ${cyan}$cur${rest}"
    fi
    prompt_valid "Enter new $label: " "$validator" "$hint"
    val="$REPLY_VALUE"
    if [ "$opt" == "--iran-ip" ]; then
        val=$(strip_brackets "$val")
        if v_ipv6 "$val"; then
            check_ipv6_ready
            write_mss_clamp
            $SUDO systemctl restart rtt-mss-clamp.service >/dev/null 2>&1
        fi
    fi
    [ -n "$check_dns" ] && check_sni_dns "$val"

    while read -r svc; do
        [ -n "$svc" ] || continue
        [ -n "$(exec_arg "$svc" "$opt")" ] || continue
        if apply_exec_change "$svc" "$opt" "$val" set; then
            n=$((n + 1))
        elif [ "$opt" == "--iran-ip" ] && v_ipv6 "$val"; then
            echo -e "${yellow}Retrying $svc with bracketed IPv6 [$val]...${rest}"
            if apply_exec_change "$svc" "$opt" "[$val]" set; then
                n=$((n + 1))
            fi
        fi
    done < <(list_rtt_services)

    if [ "$n" -gt 0 ]; then
        echo -e "${green}$label updated on $n service(s) and restarted.${rest}"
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
    local svc role pid ip raw_ip port lport sni links est v mode_lbl v6_mss
    local -a svcs=()
    mapfile -t svcs < <(list_rtt_services)

    echo -e "${cyan}=============== RTT diagnostics ($(date '+%F %T')) ===============${rest}"
    if [ ${#svcs[@]} -eq 0 ]; then
        echo -e "${red}No RTT service is installed on this server.${rest}"
        return
    fi
    v=$(rtt_version)
    echo "RTT binary  : ${v:-unknown}    watchdog timer: $(systemctl is-active rtt-watchdog.timer 2>/dev/null)"
    echo "Server IPv6 : $(server_ipv6_addrs | tr '\n' ' ' | sed 's/ $//'; [ -z "$(server_ipv6_addrs)" ] && echo 'none')"

    for svc in "${svcs[@]}"; do
        role=$(service_role "$svc")
        pid=$(service_pid "$svc")
        lport=$(exec_arg "$svc" --lport)
        if [[ "$svc" == rtt-port-* ]]; then
            mode_lbl="manual-port"
        else
            mode_lbl="multiport/custom"
        fi

        echo -e "\n${yellow}--- $svc (role: $role, mode: $mode_lbl) ---${rest}"
        echo "State       : $(systemctl is-active "$svc" 2>/dev/null) / enabled: $(systemctl is-enabled "$svc" 2>/dev/null)"
        if [ "$pid" -gt 0 ]; then
            echo "Process     : pid $pid, running $(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ')"
        fi
        echo "Restarts    : $(systemctl show -p NRestarts "$svc" 2>/dev/null | cut -d= -f2)"
        echo "Command     : $(exec_line_of "$svc" | sed 's/^ExecStart=//' | mask_args)"
        if grep -q -- '--connection-age' "$UNIT_DIR/$svc"; then
            echo -e "connection-age: ${green}ON${rest}"
        else
            echo -e "connection-age: ${red}OFF${rest}  <-- run menu 8 (on both servers)"
        fi

        sni=$(exec_arg "$svc" --sni)
        if [ -n "$sni" ]; then
            if timeout 6 getent ahosts "$sni" > /dev/null 2>&1; then
                echo -e "SNI DNS     : $sni ${green}resolves${rest}"
            else
                echo -e "SNI DNS     : $sni ${red}does NOT resolve${rest}  <-- fix DNS or change the SNI (menu 19)"
            fi
        fi

        case "$role" in
            kharej)
                ip=$(exec_arg "$svc" --iran-ip)
                raw_ip=$(strip_brackets "$ip")
                port=$(exec_arg "$svc" --iran-port)
                port=${port:-443}
                if tcp_probe "$raw_ip" "$port"; then
                    echo -e "Iran ${raw_ip}:${port} : ${green}reachable${rest}"
                else
                    echo -e "Iran ${raw_ip}:${port} : ${red}NOT reachable${rest}  (Iran down? firewall? wrong IP/IPv6?)"
                fi
                if [ "$pid" -gt 0 ]; then
                    links=$(count_links "$pid" "$raw_ip" "$port")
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
                    est=$(ss -Htnp state established 2>/dev/null | grep -c "pid=${pid},")
                else
                    est=0
                fi
                echo "Established : $est live connection(s) handled by this RTT process"
                ;;
        esac

        echo "Last log lines:"
        journalctl -u "$svc" -n 8 --no-pager 2>/dev/null | cut -c1-180 | sed 's/^/    /'
    done

    echo -e "\n${yellow}--- kernel / network ---${rest}"
    echo "Congestion control : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)   qdisc: $(sysctl -n net.core.default_qdisc 2>/dev/null)"
    echo "tcp_retries2       : $(sysctl -n net.ipv4.tcp_retries2 2>/dev/null)   (profile: 8)"
    echo "tcp_mtu_probing    : $(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null)   (profile: 1)"
    if [ -r /proc/sys/net/netfilter/nf_conntrack_count ]; then
        echo "Conntrack          : $(cat /proc/sys/net/netfilter/nf_conntrack_count) / $(cat "$CT_MAX_PATH" 2>/dev/null)"
    fi
    echo "MSS clamp (IPv4)   : $(iptables -t mangle -S 2>/dev/null | grep -c -- "--set-mss $TUNNEL_MSS")   (expected 3)"
    if [ -f /proc/net/if_inet6 ] && command -v ip6tables >/dev/null 2>&1; then
        v6_mss=$(ip6tables -t mangle -S 2>/dev/null | grep -c -- "--set-mss $TUNNEL_MSS_V6")
        echo "MSS clamp (IPv6)   : $v6_mss   (expected 3)"
    fi
    echo -e "\n${cyan}If the tunnel is DOWN: compare password + SNI + port(s) on both servers (menus 19/20), make sure Iran firewall allows the port, then run menu 8 on BOTH servers.${rest}"
}

show_logs() {
    local svc found=0
    while read -r svc; do
        [ -n "$svc" ] || continue
        found=1
        echo -e "${yellow}--- $svc ---${rest}"
        journalctl -u "$svc" -n 60 --no-pager 2>/dev/null
    done < <(list_rtt_services)
    [ "$found" -eq 0 ] && echo -e "${red}No RTT service installed.${rest}"
}

# ------------------------------------------------------------------ watchdog
install_watchdog() {
    root_access
    echo -e "${cyan}===> Installing the connection watchdog (v6 - IPv4/IPv6 + Manual Ports)...${rest}"
    mkdir -p "$STATE_DIR" "$MANUAL_DIR"

    cat <<'WDEOF' > "$WATCHDOG_SCRIPT"
#!/bin/bash
# RTT watchdog v6 - conservative self-healing for all RTT services (IPv4/IPv6 + manual ports).

UNIT_DIR="/etc/systemd/system"
STATE_DIR="/var/lib/rtt-watchdog"
MANUAL_DIR="/run/rtt-watchdog"
MSS_CLAMP_SCRIPT="/usr/local/sbin/rtt-mss-clamp.sh"
MIN_RESTART_GAP=120
SETTLE_TIME=45
LINK_FAIL_LIMIT=5
DSTATE_LIMIT=3
NOLISTEN_LIMIT=2

mkdir -p "$STATE_DIR"

log()  { logger -t rtt-watchdog -- "$1"; }
prop() { systemctl show -p "$2" "$1" 2>/dev/null | cut -d= -f2-; }

strip_brackets() {
    local s="$1"
    s="${s#\[}"
    s="${s%\]}"
    echo "$s"
}

canon_ipv6() {
    local ip
    ip=$(strip_brackets "$1")
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import ipaddress, sys; print(ipaddress.IPv6Address(sys.argv[1]).compressed)' "$ip" 2>/dev/null && return 0
    fi
    echo "${ip,,}"
}

bump() {
    local f="$STATE_DIR/$1.$2" n=0
    [ -f "$f" ] && n=$(cat "$f" 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    n=$((n + 1))
    echo "$n" > "$f"
    echo "$n"
}
clear_count() { rm -f "$STATE_DIR/$1.$2"; }

restart_service() {
    local svc="$1" reason="$2" last_file="$STATE_DIR/$1.last_restart" now last diff
    now=$(date +%s)
    if [ -f "$last_file" ]; then
        last=$(cat "$last_file" 2>/dev/null)
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
        diff=$((now - last))
        if [ "$diff" -lt "$MIN_RESTART_GAP" ]; then
            log "$svc: needs restart ($reason) but only ${diff}s since the last one - skipping."
            return
        fi
    fi
    log "$svc: restarting - $reason"
    systemctl reset-failed "$svc" 2>/dev/null
    systemctl restart "$svc" 2>/dev/null
    echo "$now" > "$last_file"
}

# established sockets of <pid> towards peer <ip_or_host>:<port> (IPv4, IPv6, hostname)
count_links() {
    local pid="$1" raw_ip port="$3" target
    raw_ip=$(strip_brackets "$2")
    if [[ "$raw_ip" == *:* ]]; then
        target=$(canon_ipv6 "$raw_ip")
        ss -Htnp state established 2>/dev/null | awk -v pid="pid=${pid}," -v ip="$target" -v port="$port" '
            index($0, pid) > 0 {
                p = tolower($4)
                if (p == "[" ip "]:" port || p == ip ":" port) c++
            }
            END { print c + 0 }
        '
    elif [[ "$raw_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ss -Htnp state established 2>/dev/null | awk -v pid="pid=${pid}," -v ip="$raw_ip" -v port="$port" '
            index($0, pid) > 0 {
                if ($4 == ip ":" port || $4 == "[::ffff:" ip "]:" port) c++
            }
            END { print c + 0 }
        '
    else
        ss -Htnp state established 2>/dev/null | awk -v pid="pid=${pid}," -v suffix=":${port}" '
            index($0, pid) > 0 {
                if (substr($4, length($4) - length(suffix) + 1) == suffix && $4 !~ /^(127\.|\[::1\]|::1:)/) c++
            }
            END { print c + 0 }
        '
    fi
}

check_iran() {
    local svc="$1" pid="$2"
    if ss -tlnp 2>/dev/null | grep -q "pid=${pid},"; then
        clear_count "$svc" nolisten
    elif [ "$(bump "$svc" nolisten)" -ge "$NOLISTEN_LIMIT" ]; then
        clear_count "$svc" nolisten
        restart_service "$svc" "Iran process is running but not listening ($NOLISTEN_LIMIT checks in a row)"
    fi
}

check_kharej() {
    local svc="$1" pid="$2" line="$3" ip raw_ip port links n
    ip=$(printf '%s\n' "$line" | tr ' ' '\n' | sed -n 's/^--iran-ip://p' | head -n1)
    port=$(printf '%s\n' "$line" | tr ' ' '\n' | sed -n 's/^--iran-port://p' | head -n1)
    [[ "$port" =~ ^[0-9]+$ ]] || port=443
    raw_ip=$(strip_brackets "$ip")
    [ -n "$raw_ip" ] || return
    links=$(count_links "$pid" "$raw_ip" "$port")
    if [ "${links:-0}" -gt 0 ]; then
        clear_count "$svc" nolink
    else
        n=$(bump "$svc" nolink)
        if [ "$n" -ge "$LINK_FAIL_LIMIT" ]; then
            clear_count "$svc" nolink
            restart_service "$svc" "no live tunnel connection to ${raw_ip}:${port} for $n checks in a row"
        fi
    fi
}

check_service() {
    local svc="$1" path="$UNIT_DIR/$1" state pid etime line
    [ -f "$path" ] || return
    systemctl is-enabled --quiet "$svc" 2>/dev/null || return
    [ -f "$MANUAL_DIR/$svc.manual_stop" ] && return

    state=$(systemctl is-active "$svc" 2>/dev/null)
    case "$state" in
        active) ;;
        activating|reloading|deactivating) return ;;
        *) restart_service "$svc" "service state is '$state'"; return ;;
    esac

    pid=$(prop "$svc" MainPID)
    if ! [[ "$pid" =~ ^[0-9]+$ ]] || [ "$pid" -le 0 ] || ! kill -0 "$pid" 2>/dev/null; then
        restart_service "$svc" "main process (pid '$pid') is gone"
        return
    fi

    etime=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')
    [[ "$etime" =~ ^[0-9]+$ ]] || etime=999999
    [ "$etime" -lt "$SETTLE_TIME" ] && return

    if [ "$(ps -o state= -p "$pid" 2>/dev/null | tr -d ' ')" == "D" ]; then
        if [ "$(bump "$svc" dstate)" -ge "$DSTATE_LIMIT" ]; then
            clear_count "$svc" dstate
            restart_service "$svc" "process stuck in D-state for $DSTATE_LIMIT checks in a row"
            return
        fi
    else
        clear_count "$svc" dstate
    fi

    line=$(grep -m1 '^ExecStart=' "$path")
    if   [[ "$line" == *" --kharej"* ]]; then check_kharej "$svc" "$pid" "$line"
    elif [[ "$line" == *" --iran"*   ]]; then check_iran "$svc" "$pid"
    fi
}

ensure_mss_clamp() {
    [ -x "$MSS_CLAMP_SCRIPT" ] || return
    command -v iptables > /dev/null 2>&1 || return
    local mss mss6 n n6 need=0 n2 now last
    mss=$(sed -n 's/^MSS=//p' "$MSS_CLAMP_SCRIPT" | head -n1)
    mss6=$(sed -n 's/^MSS_V6=//p' "$MSS_CLAMP_SCRIPT" | head -n1)
    [[ "$mss" =~ ^[0-9]+$ ]] || return

    n=$(timeout 10 iptables -w -t mangle -S 2>/dev/null | grep -c -- "--set-mss $mss")
    [ "${n:-0}" -lt 3 ] && need=1

    if [ -n "$mss6" ] && [ -f /proc/net/if_inet6 ] && command -v ip6tables >/dev/null 2>&1; then
        n6=$(timeout 10 ip6tables -w -t mangle -S 2>/dev/null | grep -c -- "--set-mss $mss6")
        [ "${n6:-0}" -lt 3 ] && need=1
    fi

    [ "$need" -eq 0 ] && { rm -f "$STATE_DIR/mss.fail"; return; }

    "$MSS_CLAMP_SCRIPT" > /dev/null 2>&1
    n2=$(timeout 10 iptables -w -t mangle -S 2>/dev/null | grep -c -- "--set-mss $mss")
    if [ "${n2:-0}" -ge 3 ]; then
        log "MSS clamp rules (IPv4/IPv6) were missing - re-applied."
        rm -f "$STATE_DIR/mss.fail"
    else
        now=$(date +%s)
        last=$(cat "$STATE_DIR/mss.fail" 2>/dev/null)
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
        if [ $((now - last)) -ge 3600 ]; then
            log "MSS clamp could not be applied (iptables / xt_TCPMSS problem?) - tunnel itself is not affected."
            echo "$now" > "$STATE_DIR/mss.fail"
        fi
    fi
}

found=0
for svc in tunnel.service lbtunnel.service custom_tunnel.service; do
    if [ -f "$UNIT_DIR/$svc" ]; then
        found=1
        check_service "$svc"
    fi
done
for f in "$UNIT_DIR"/rtt-port-*.service "$UNIT_DIR"/multisni-*.service; do
    [ -e "$f" ] || continue
    found=1
    check_service "$(basename "$f")"
done
[ "$found" -eq 1 ] && ensure_mss_clamp
exit 0
WDEOF
    chmod +x "$WATCHDOG_SCRIPT"

    cat <<EOF > "$WATCHDOG_SERVICE"
[Unit]
Description=RTT tunnel watchdog
After=network.target

[Service]
Type=oneshot
ExecStart=$WATCHDOG_SCRIPT
TimeoutStartSec=45
Nice=10
EOF

    cat <<EOF > "$WATCHDOG_TIMER"
[Unit]
Description=Run RTT tunnel watchdog periodically

[Timer]
OnBootSec=60s
OnUnitActiveSec=60s
AccuracySec=10s

[Install]
WantedBy=timers.target
EOF

    $SUDO systemctl daemon-reload
    $SUDO systemctl enable --now rtt-watchdog.timer > /dev/null 2>&1
    echo -e "${green}Watchdog v6 installed (checks every 60s; supports IPv4, IPv6, Multiport & Manual Ports).${rest}"
}

uninstall_watchdog() {
    root_access
    $SUDO systemctl disable --now rtt-watchdog.timer 2>/dev/null
    $SUDO systemctl stop rtt-watchdog.service 2>/dev/null
    $SUDO rm -f "$WATCHDOG_TIMER" "$WATCHDOG_SERVICE" "$WATCHDOG_SCRIPT"
    $SUDO systemctl daemon-reload
    echo "Watchdog removed."
}

show_watchdog_log() {
    journalctl -t rtt-watchdog -n 50 --no-pager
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
    local svc found=0
    if [ -f "$UNIT_DIR/tunnel.service" ]; then
        found=1
        rm -f "$MANUAL_DIR/tunnel.service.manual_stop"
        $SUDO systemctl restart tunnel.service
    fi
    while read -r svc; do
        [ -n "$svc" ] || continue
        found=1
        rm -f "$MANUAL_DIR/$svc.manual_stop"
        $SUDO systemctl restart "$svc"
    done < <(list_manual_port_services)
    [ "$found" -eq 0 ] && echo -e "${red}No tunnel service installed.${rest}"
    check_tunnel_status
}

stop_tunnel() {
    local svc found=0
    mkdir -p "$MANUAL_DIR"
    if [ -f "$UNIT_DIR/tunnel.service" ]; then
        found=1
        touch "$MANUAL_DIR/tunnel.service.manual_stop"
        $SUDO systemctl stop tunnel.service
    fi
    while read -r svc; do
        [ -n "$svc" ] || continue
        found=1
        touch "$MANUAL_DIR/$svc.manual_stop"
        $SUDO systemctl stop "$svc"
    done < <(list_manual_port_services)
    [ "$found" -eq 0 ] && echo -e "${red}No tunnel service installed.${rest}"
    check_tunnel_status
}

start_lb_tunnel() {
    rm -f "$MANUAL_DIR/lbtunnel.service.manual_stop"
    $SUDO systemctl restart lbtunnel.service
    check_lb_tunnel_status
}

stop_lb_tunnel() {
    mkdir -p "$MANUAL_DIR"
    touch "$MANUAL_DIR/lbtunnel.service.manual_stop"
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
    $SUDO rm -f "$MANUAL_DIR/$svc.manual_stop" "$BACKUP_DIR/$svc.prev"
    $SUDO rm -f "$STATE_DIR/$svc".*
    $SUDO systemctl daemon-reload
    $SUDO systemctl reset-failed 2>/dev/null
}

# Only applies when lport is a multiport range (contains '-'), never single manual ports
nat_leftover_hint() {   # <lport range a-b>
    [[ "$1" == *-* ]] || return 0
    local pat="${1/-/:}"
    if iptables -t nat -S 2>/dev/null | grep -Eq -- "--dports? $pat"; then
        echo -e "${yellow}NAT redirect rules for ports $1 are still present (RTT could not clean them up).${rest}"
        echo "They keep those ports redirected to a tunnel that no longer exists."
        if confirm "Flush the NAT table now? (this removes ALL NAT rules on this server)"; then
            iptables -t nat -F
            iptables -t nat -X
            ip6tables -t nat -F 2>/dev/null
            ip6tables -t nat -X 2>/dev/null
            echo "NAT table flushed."
        fi
    fi
}

lb_uninstall() {
    root_access
    local role lport
    if [ ! -f "$UNIT_DIR/lbtunnel.service" ]; then
        echo "The Load-balancer is not installed."
        return
    fi
    role=$(service_role lbtunnel.service)
    lport=$(exec_arg lbtunnel.service --lport)
    remove_rtt_service lbtunnel.service
    [ "$role" == "iran" ] && nat_leftover_hint "$lport"
    if ! other_rtt_services_installed "lbtunnel.service"; then
        $SUDO rm -f "$INSTALL_DIR/RTT" "$INSTALL_DIR/install.sh" 2>/dev/null
    fi
    echo "Uninstallation completed successfully."
}

uninstall() {
    root_access
    local role lport svc pick
    local -a targets=() manual_svcs=()
    [ -f "$UNIT_DIR/tunnel.service" ] && targets+=("tunnel.service")
    mapfile -t manual_svcs < <(list_manual_port_services)
    for svc in "${manual_svcs[@]}"; do
        [ -n "$svc" ] && targets+=("$svc")
    done

    if [ ${#targets[@]} -eq 0 ]; then
        echo "No tunnel service (Multiport or Manual Port) is installed."
        return
    fi

    if [ ${#targets[@]} -eq 1 ]; then
        svc="${targets[0]}"
        role=$(service_role "$svc")
        lport=$(exec_arg "$svc" --lport)
        remove_rtt_service "$svc"
        [ "$role" == "iran" ] && nat_leftover_hint "$lport"
    else
        echo -e "${cyan}Installed tunnel services:${rest}"
        local idx=1
        for svc in "${targets[@]}"; do
            echo "  $idx) $svc"
            idx=$((idx + 1))
        done
        echo "  a) Uninstall ALL of the above"
        read -r -p "Choose number or 'a' for all: " pick
        if [ "$pick" == "a" ] || [ "$pick" == "A" ]; then
            for svc in "${targets[@]}"; do
                role=$(service_role "$svc")
                lport=$(exec_arg "$svc" --lport)
                remove_rtt_service "$svc"
                [ "$role" == "iran" ] && nat_leftover_hint "$lport"
            done
        elif [[ "$pick" =~ ^[0-9]+$ ]] && [ "$pick" -ge 1 ] && [ "$pick" -le ${#targets[@]} ]; then
            svc="${targets[$((pick - 1))]}"
            role=$(service_role "$svc")
            lport=$(exec_arg "$svc" --lport)
            remove_rtt_service "$svc"
            [ "$role" == "iran" ] && nat_leftover_hint "$lport"
        else
            echo "Invalid selection."
            return
        fi
    fi

    if [ -z "$(list_rtt_services)" ]; then
        $SUDO rm -f "$INSTALL_DIR/RTT" "$INSTALL_DIR/install.sh" 2>/dev/null
    fi
    echo "Uninstallation completed successfully."
}

# ------------------------------------------------------------------- update
update_services() {
    root_access
    local installed latest
    cd "$INSTALL_DIR" || exit 1
    installed=$(rtt_version)
    latest=$(curl -fsSL --max-time 20 "$RTT_LATEST_API" \
        | grep -o '"tag_name": *"[^"]*"' | cut -d'"' -f4 | sed 's/^[Vv]//')

    if [ -z "$latest" ]; then
        echo -e "${red}Could not fetch latest version from GitHub API.${rest}"
        return 1
    fi

    if version_gt "$latest" "${installed:-0}"; then
        echo "Updating from ${installed:-unknown} to $latest..."
        if install_rtt; then
            echo -e "${green}Updated to $latest and restarted.${rest}"
        else
            echo -e "${red}Update failed - the previous binary (if any) is still in use.${rest}"
        fi
    else
        echo "Already latest version ($installed)."
    fi
}

install_haproxy() {
    root_access
    detect_distribution
    $SUDO "${package_manager}" install -y haproxy
    echo -e "${green}HAProxy installed.${rest}"
}

# --------------------------------------------------------------------- menu
main() {
    local myip myip6 version choice
    myip=$(hostname -I 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i !~ /:/) {print $i; exit}}')
    myip6=$(server_ipv6_addrs | head -n1)
    version=$(rtt_version)

    clear
    echo -e "${cyan}Radkesvat Fixed By Parham Pahlean (v5.2 IPv6 + Manual Port + Anti-Drop)${rest}"
    echo -e "IPv4: ${cyan}${myip:-none}${rest}   IPv6: ${cyan}${myip6:-none}${rest}   RTT version: ${cyan}${version:-not installed}${rest}"
    echo -e "${yellow}******************************${rest}"
    check_tunnel_status
    check_lb_tunnel_status
    echo -e "${yellow}******************************${rest}"
    echo -e "${green}1) Install Tunnel (Default - Multiport or Manual Port, IPv4/IPv6)${rest}"
    echo -e "${red}2) Uninstall Tunnel (Multiport / Manual Port)${rest}"
    echo "3) Start Tunnel(s)"
    echo "4) Stop Tunnel(s)"
    echo "5) Check Status"
    echo -e "${yellow} ----------------------------${rest}"
    echo -e "${green}6) Install Load-balancer (IPv4/IPv6)${rest}"
    echo -e "${red}7) Uninstall Load-balancer${rest}"
    echo -e "${yellow} ----------------------------${rest}"
    echo -e "${green}8) Apply ALL stability fixes to the installed tunnel (recommended)${rest}"
    echo -e "${cyan}9) Diagnose connection (links, DNS, kernel, logs)${rest}"
    echo "10) Show tunnel logs"
    echo -e "${green}11) Install Tunnel (Advanced - custom SNI, password, target IP)${rest}"
    echo -e "${purple}18) Re-apply kernel / MSS / service-hardening profile only${rest}"
    echo -e "${cyan}19) Change Tunnel SNI${rest}"
    echo -e "${cyan}20) Change tunnel password${rest}"
    echo -e "${cyan}21) Change IRAN IP (Kharej only - IPv4/IPv6)${rest}"
    echo -e "${cyan}22) Set --connection-age (anti-drop switch)${rest}"
    echo -e "${green}24) Reinstall fixed watchdog${rest}"
    echo -e "${cyan}25) Show watchdog log${rest}"
    echo -e "${red}26) Uninstall watchdog${rest}"
    echo -e "${purple}27) Update RTT binary to latest version${rest}"
    echo -e "${purple}28) Install HAProxy (optional)${rest}"
    echo "0) Exit"
    read -r -p "Please choose: " choice

    case $choice in
        1) install_default ;;
        2) uninstall ;;
        3) start_tunnel ;;
        4) stop_tunnel ;;
        5) check_tunnel_status ;;
        6) load-balancer ;;
        7) lb_uninstall ;;
        8) apply_all_fixes ;;
        9) diagnose ;;
        10) show_logs ;;
        11) install ;;
        18) root_access; apply_kernel_tuning ;;
        19) change_sni ;;
        20) change_password ;;
        21) change_iran_ip ;;
        22) set_connection_age ;;
        24) install_watchdog ;;
        25) show_watchdog_log ;;
        26) uninstall_watchdog ;;
        27) update_services ;;
        28) install_haproxy ;;
        0) exit ;;
        *) echo "Invalid choice." ;;
    esac
}

main "$@"
