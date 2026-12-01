#!/bin/bash
# =========================================================================
# RTT (ReverseTlsTunnel) Installer - v5.3 (Virtual IP 10.0.0.1 <-> 10.0.0.2)
# =========================================================================
# Goal: a fast, light and stable Iran <-> Kharej tunnel without random drops.
#
#  v5.3 changes
#   * Added Virtual/Local IP transport (Iran: 10.0.0.1 <-> Kharej: 10.0.0.2):
#       - During tunnel install (menus 1, 11, 6), prompts whether to route
#         Iran <-> Kharej tunnel traffic through 10.0.0.1 and 10.0.0.2.
#       - Can auto-create a persistent virtual tunnel interface (rtt-vlink0)
#         using GRE (gre/ip6gre) or IPIP (ipip/ip6tnl) over IPv4 or IPv6,
#         OR use an already-existing 10.0.0.1 / 10.0.0.2 link (e.g. GRETAP/WG).
#       - Configures rp_filter=0, explicit /32 host routes with src IP,
#         MTU tuning, dedicated MSS clamp (1240) on rtt-vlink0, systemd boot
#         ordering, watchdog self-healing, diagnostics ping test, and
#         standalone menu 12 to manage the virtual link.
#
#  v5.2 changes
#   * IPv6 tunnel support + Manual Port Forwarding (non-multiport) + bugfixes.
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
VLINK_MSS=1240
CONN_AGE=4800
DEFAULT_SNI="samsung.com"
DEFAULT_PASSWORD="123"
RTT_INSTALLER_URL="https://raw.githubusercontent.com/radkesvat/ReverseTlsTunnel/master/scripts/install.sh"
RTT_LATEST_API="https://api.github.com/repos/radkesvat/ReverseTlsTunnel/releases/latest"

VLINK_IF="rtt-vlink0"
VLINK_IRAN_IP="10.0.0.1"
VLINK_KHAREJ_IP="10.0.0.2"
VLINK_SCRIPT="/usr/local/sbin/rtt-vlink.sh"
VLINK_SERVICE="$UNIT_DIR/rtt-vlink.service"

STATE_DIR="/var/lib/rtt-watchdog"
BACKUP_DIR="$STATE_DIR/backup"
VLINK_CONF="$STATE_DIR/vlink.conf"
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
USE_VIRTUAL_IP=0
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

exec_arg() { exec_line_of "$1" | tr ' ' '\n' | sed -n "s/^$2://p" | head -n1; }

service_role() {
    local l
    l=$(exec_line_of "$1")
    if   [[ "$l" == *" --kharej"* ]]; then echo kharej
    elif [[ "$l" == *" --iran"*   ]]; then echo iran
    else echo other
    fi
}

service_pid() {
    local p
    p=$(systemctl show -p MainPID "$1" 2>/dev/null | cut -d= -f2)
    [[ "$p" =~ ^[0-9]+$ ]] || p=0
    echo "$p"
}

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

range_has() {
    local a=${1%-*} b=${1#*-} p
    shift
    for p in "$@"; do
        [ "$p" -ge "$a" ] && [ "$p" -le "$b" ] && return 0
    done
    return 1
}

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

confirm() {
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
    if ! command -v ss > /dev/null 2>&1 || ! command -v ip > /dev/null 2>&1; then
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

    for dep in wget curl unzip iptables ss ip; do
        if ! command -v "$dep" > /dev/null 2>&1; then
            echo -e "${red}Required command '$dep' is still missing. Install it manually and run the script again.${rest}"
            exit 1
        fi
    done
}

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

check_port_free() {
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

tcp_probe() {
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

check_iran_reachable() {
    local raw_ip
    raw_ip=$(strip_brackets "$1")
    if tcp_probe "$raw_ip" "$2"; then
        echo -e "${green}Iran server ${raw_ip}:${2} is reachable.${rest}"
    else
        echo -e "${yellow}Cannot reach ${raw_ip}:${2} right now. Expected if the Iran side is not installed/started yet; otherwise check the IP, routing, and Iran firewall (port $2).${rest}"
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

# compute_common_flags [ip_proto: 4|6] [use_virtual_ip: 0|1]
compute_common_flags() {
    local proto="${1:-4}" use_vip="${2:-0}" v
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
    # When virtual IP mode (10.0.0.1 <-> 10.0.0.2) is active, RTT itself talks
    # IPv4 inside the virtual link even if the outer tunnel uses IPv6.
    if [ "$use_vip" != "1" ] && [ "$proto" == "6" ] && rtt_supports_flag "--ipv6"; then
        IPV6_FLAG=" --ipv6"
    fi
}

# -------------------------------------- virtual local IP (10.0.0.1 <-> 10.0.0.2)
vlink_has_ip() {
    ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$1"
}

detect_local_ip_for_peer() {   # <peer_ip> <proto: 4|6>
    local peer="$1" proto="$2" src=""
    if [ "$proto" == "6" ]; then
        src=$(ip -6 route get "$peer" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')
        [ -z "$src" ] && src=$(server_ipv6_addrs | head -n1)
    else
        src=$(ip -4 route get "$peer" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')
        [ -z "$src" ] && src=$(hostname -I 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i !~ /:/) {print $i; exit}}')
    fi
    echo "$src"
}

open_vlink_firewall() {
    local encap="$1" proto="$2"
    # Allow all traffic on the virtual link interface if UFW/firewalld is active
    if command -v ufw >/dev/null 2>&1 && $SUDO ufw status 2>/dev/null | grep -q "Status: active"; then
        $SUDO ufw allow in on "$VLINK_IF" >/dev/null 2>&1
        $SUDO ufw allow out on "$VLINK_IF" >/dev/null 2>&1
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && $SUDO systemctl is-active --quiet firewalld; then
        $SUDO firewall-cmd --permanent --zone=trusted --add-interface="$VLINK_IF" >/dev/null 2>&1
        if [ "$encap" == "gre" ]; then
            $SUDO firewall-cmd --permanent --add-protocol=gre >/dev/null 2>&1
        else
            $SUDO firewall-cmd --permanent --add-protocol=ipencap >/dev/null 2>&1
        fi
        $SUDO firewall-cmd --reload >/dev/null 2>&1
    fi
    # Ensure protocol 47 (GRE) or 4 (IPIP) is accepted in iptables/ip6tables if default policy drops
    if [ "$proto" == "4" ]; then
        local pnum="47"
        [ "$encap" == "ipip" ] && pnum="4"
        iptables -C INPUT -p "$pnum" -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p "$pnum" -j ACCEPT 2>/dev/null
    elif [ "$proto" == "6" ] && command -v ip6tables >/dev/null 2>&1; then
        local pnum="47"
        [ "$encap" == "ipip" ] && pnum="4"
        ip6tables -C INPUT -p "$pnum" -j ACCEPT 2>/dev/null || ip6tables -I INPUT 1 -p "$pnum" -j ACCEPT 2>/dev/null
    fi
}

# create_vlink_service <role: 1=Iran|2=Kharej> <proto: 4|6> <encap: gre|ipip> <local_pub> <remote_pub>
create_vlink_service() {
    local role="$1" proto="$2" encap="$3" local_pub="$4" remote_pub="$5"
    local local_vip peer_vip mtu kmod
    if [ "$role" == "1" ]; then
        local_vip="$VLINK_IRAN_IP"
        peer_vip="$VLINK_KHAREJ_IP"
    else
        local_vip="$VLINK_KHAREJ_IP"
        peer_vip="$VLINK_IRAN_IP"
    fi

    if [ "$proto" == "6" ]; then
        mtu=1400
        if [ "$encap" == "gre" ]; then kmod="ip6_gre"; else kmod="ip6_tunnel"; fi
    else
        if [ "$encap" == "gre" ]; then mtu=1420; kmod="ip_gre"; else mtu=1440; kmod="ipip"; fi
    fi

    mkdir -p "$STATE_DIR"
    cat > "$VLINK_CONF" <<EOF
VLINK_ROLE=$role
VLINK_PROTO=$proto
VLINK_ENCAP=$encap
VLINK_LOCAL_PUB=$local_pub
VLINK_REMOTE_PUB=$remote_pub
VLINK_LOCAL_VIP=$local_vip
VLINK_PEER_VIP=$peer_vip
VLINK_MTU=$mtu
VLINK_KMOD=$kmod
EOF

    cat > "$VLINK_SCRIPT" <<EOF
#!/bin/bash
# Persistent Virtual Local IP Tunnel ($VLINK_IRAN_IP <-> $VLINK_KHAREJ_IP) for RTT
IFACE="$VLINK_IF"
PROTO="$proto"
ENCAP="$encap"
LOCAL_PUB="$local_pub"
REMOTE_PUB="$remote_pub"
LOCAL_VIP="$local_vip"
PEER_VIP="$peer_vip"
MTU="$mtu"
MSS="$VLINK_MSS"
KMOD="$kmod"

modprobe "\$KMOD" 2>/dev/null || true

# Clean any old interface with the same name
ip link set "\$IFACE" down 2>/dev/null || true
ip -6 tunnel del "\$IFACE" 2>/dev/null || true
ip tunnel del "\$IFACE" 2>/dev/null || true
ip link del "\$IFACE" 2>/dev/null || true

if [ "\$PROTO" == "6" ]; then
    if [ "\$ENCAP" == "gre" ]; then
        ip -6 tunnel add "\$IFACE" mode ip6gre local "\$LOCAL_PUB" remote "\$REMOTE_PUB" hoplimit 64 || exit 1
    else
        ip -6 tunnel add "\$IFACE" mode ip6tnl local "\$LOCAL_PUB" remote "\$REMOTE_PUB" mode any hoplimit 64 || exit 1
    fi
else
    if [ "\$ENCAP" == "gre" ]; then
        ip tunnel add "\$IFACE" mode gre local "\$LOCAL_PUB" remote "\$REMOTE_PUB" ttl 255 || exit 1
    else
        ip tunnel add "\$IFACE" mode ipip local "\$LOCAL_PUB" remote "\$REMOTE_PUB" ttl 255 || exit 1
    fi
fi

ip addr replace "\${LOCAL_VIP}/30" dev "\$IFACE"
ip link set "\$IFACE" mtu "\$MTU" up

# Disable rp_filter so tunneled packets on 10.0.0.1 / 10.0.0.2 are never dropped
sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1 || true
sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null 2>&1 || true
sysctl -w "net.ipv4.conf.\${IFACE}.rp_filter=0" >/dev/null 2>&1 || true

# Explicit host route ensuring traffic to peer virtual IP always uses local virtual IP
ip route replace "\${PEER_VIP}/32" dev "\$IFACE" src "\$LOCAL_VIP"

# Dedicated MSS clamp on virtual interface to avoid fragmentation over GRE/IPIP
ipt() { timeout 15 iptables -w "\$@"; }
ipt -t mangle -C INPUT   -i "\$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "\$MSS" 2>/dev/null \
    || ipt -t mangle -A INPUT   -i "\$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "\$MSS"
ipt -t mangle -C OUTPUT  -o "\$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "\$MSS" 2>/dev/null \
    || ipt -t mangle -A OUTPUT  -o "\$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "\$MSS"
ipt -t mangle -C FORWARD -o "\$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "\$MSS" 2>/dev/null \
    || ipt -t mangle -A FORWARD -o "\$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "\$MSS"
ipt -t mangle -C FORWARD -i "\$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "\$MSS" 2>/dev/null \
    || ipt -t mangle -A FORWARD -i "\$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "\$MSS"
exit 0
EOF
    chmod +x "$VLINK_SCRIPT"

    cat > "$VLINK_SERVICE" <<EOF
[Unit]
Description=RTT Virtual Local IP Tunnel ($VLINK_IRAN_IP <-> $VLINK_KHAREJ_IP)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$VLINK_SCRIPT
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

    open_vlink_firewall "$encap" "$proto"
    $SUDO systemctl daemon-reload
    $SUDO systemctl enable "$VLINK_SERVICE" >/dev/null 2>&1

    echo -e "${cyan}===> Bringing up virtual local interface $VLINK_IF ($local_vip <-> $peer_vip)...${rest}"
    if ! $SUDO systemctl restart rtt-vlink.service; then
        echo -e "${red}Failed to start rtt-vlink.service (kernel may not support $kmod / $encap).${rest}"
        echo -e "${yellow}Try running: journalctl -u rtt-vlink.service -n 20${rest}"
        return 1
    fi

    echo -e "${green}Virtual interface $VLINK_IF is UP: Local=$local_vip  Peer=$peer_vip  (mode: $encap / IPv$proto)${rest}"
    if ping -c 2 -W 2 -I "$local_vip" "$peer_vip" >/dev/null 2>&1; then
        echo -e "${green}Ping test OK: $local_vip -> $peer_vip is REACHABLE!${rest}"
    else
        echo -e "${yellow}No ping reply from $peer_vip yet. Expected if the other server hasn't created $VLINK_IF yet; otherwise verify the remote public IP and that $encap is allowed.${rest}"
    fi
    return 0
}

remove_vlink_service() {
    $SUDO systemctl disable --now rtt-vlink.service 2>/dev/null
    ip link set "$VLINK_IF" down 2>/dev/null || true
    ip -6 tunnel del "$VLINK_IF" 2>/dev/null || true
    ip tunnel del "$VLINK_IF" 2>/dev/null || true
    ip link del "$VLINK_IF" 2>/dev/null || true
    $SUDO rm -f "$VLINK_SERVICE" "$VLINK_SCRIPT" "$VLINK_CONF"
    $SUDO systemctl daemon-reload
    echo -e "${green}Virtual local IP tunnel ($VLINK_IF) removed.${rest}"
}

# Interactive prompt during tunnel installation
# prompt_virtual_ip_mode <role: 1=Iran|2=Kharej> <proto: 4|6>
# Sets $USE_VIRTUAL_IP (0 or 1)
prompt_virtual_ip_mode() {
    local role="$1" proto="$2" vmode encap local_vip peer_vip remote_pub local_pub auto_local
    USE_VIRTUAL_IP=0

    echo -e "${cyan}--- Virtual / Local IP Transport ($VLINK_IRAN_IP <-> $VLINK_KHAREJ_IP) ---${rest}"
    if ! confirm "Do you want Iran <-> Kharej tunnel traffic to pass through virtual local IPs (Iran: $VLINK_IRAN_IP <-> Kharej: $VLINK_KHAREJ_IP)?"; then
        return 0
    fi

    USE_VIRTUAL_IP=1
    if [ "$role" == "1" ]; then
        local_vip="$VLINK_IRAN_IP"
        peer_vip="$VLINK_KHAREJ_IP"
    else
        local_vip="$VLINK_KHAREJ_IP"
        peer_vip="$VLINK_IRAN_IP"
    fi

    echo "How should the $VLINK_IRAN_IP <-> $VLINK_KHAREJ_IP link be established?"
    echo "  1) Auto-create virtual tunnel via GRE (recommended - IPv4 gre / IPv6 ip6gre)"
    echo "  2) Auto-create virtual tunnel via IPIP / IP6TNL (if GRE is blocked)"
    echo "  3) Use existing $VLINK_IRAN_IP / $VLINK_KHAREJ_IP interface (already configured on this server)"
    read -r -p "Choose [1/2/3] (default: 1): " vmode
    vmode="${vmode:-1}"

    case "$vmode" in
        1|2)
            if [ "$vmode" == "1" ]; then encap="gre"; else encap="ipip"; fi
            if [ "$role" == "1" ]; then
                if [ "$proto" == "6" ]; then
                    prompt_valid "Enter KHAREJ server public IPv6 (for $VLINK_IF peer): " v_ipv6 "Invalid IPv6 address."
                else
                    prompt_valid "Enter KHAREJ server public IPv4 (for $VLINK_IF peer): " v_ipv4 "Invalid IPv4 address."
                fi
            else
                if [ "$proto" == "6" ]; then
                    prompt_valid "Enter IRAN server public IPv6 (for $VLINK_IF peer): " v_ipv6 "Invalid IPv6 address."
                else
                    prompt_valid "Enter IRAN server public IPv4 (for $VLINK_IF peer): " v_ipv4 "Invalid IPv4 address."
                fi
            fi
            remote_pub=$(strip_brackets "$REPLY_VALUE")

            auto_local=$(detect_local_ip_for_peer "$remote_pub" "$proto")
            if [ -n "$auto_local" ]; then
                echo -e "Auto-detected this server's local source IP: ${cyan}$auto_local${rest}"
                read -r -p "Press Enter to use '$auto_local' or type another local IP: " local_pub
                local_pub="${local_pub:-$auto_local}"
            else
                if [ "$proto" == "6" ]; then
                    prompt_valid "Enter THIS server's local IPv6 address: " v_ipv6 "Invalid IPv6 address."
                else
                    prompt_valid "Enter THIS server's local IPv4 address: " v_ipv4 "Invalid IPv4 address."
                fi
                local_pub=$(strip_brackets "$REPLY_VALUE")
            fi

            create_vlink_service "$role" "$proto" "$encap" "$local_pub" "$remote_pub" || {
                echo -e "${red}Virtual tunnel setup failed. Aborting install.${rest}"
                exit 1
            }
            ;;
        3)
            if vlink_has_ip "$local_vip"; then
                echo -e "${green}Detected existing local IP $local_vip on this server.${rest}"
            else
                echo -e "${yellow}Warning: $local_vip is not currently assigned to any interface on this server.${rest}"
                echo -e "${yellow}Make sure your existing tunnel assigns $VLINK_IRAN_IP on Iran and $VLINK_KHAREJ_IP on Kharej.${rest}"
            fi
            if ping -c 2 -W 2 "$peer_vip" >/dev/null 2>&1; then
                echo -e "${green}Existing virtual peer $peer_vip is reachable!${rest}"
            else
                echo -e "${yellow}Cannot ping $peer_vip right now (make sure both ends of your existing tunnel are up).${rest}"
            fi
            ;;
        *)
            echo -e "${red}Invalid choice.${rest}"
            exit 1
            ;;
    esac
}

# Menu 12: Standalone management for 10.0.0.1 <-> 10.0.0.2 virtual link
manage_vlink() {
    root_access
    local act role proto encap remote_pub local_pub auto_local
    echo -e "${cyan}=== Manage Virtual Local IP Tunnel ($VLINK_IRAN_IP <-> $VLINK_KHAREJ_IP) ===${rest}"
    echo "  1) Setup / Recreate virtual tunnel ($VLINK_IF)"
    echo "  2) Check status & ping test"
    echo "  3) Restart $VLINK_IF"
    echo "  4) Remove $VLINK_IF"
    echo "  0) Back"
    read -r -p "Choose: " act
    case "$act" in
        1)
            read -r -p "Server role? (1 for Iran [$VLINK_IRAN_IP], 2 for Kharej [$VLINK_KHAREJ_IP]): " role
            [[ "$role" == "1" || "$role" == "2" ]] || { echo "Invalid role."; return; }
            prompt_ip_protocol
            proto="$IP_PROTO"
            read -r -p "Encapsulation? (1 for GRE [default], 2 for IPIP/IP6TNL): " encap
            if [ "$encap" == "2" ]; then encap="ipip"; else encap="gre"; fi
            if [ "$role" == "1" ]; then
                if [ "$proto" == "6" ]; then
                    prompt_valid "Enter KHAREJ public IPv6: " v_ipv6 "Invalid IPv6."
                else
                    prompt_valid "Enter KHAREJ public IPv4: " v_ipv4 "Invalid IPv4."
                fi
            else
                if [ "$proto" == "6" ]; then
                    prompt_valid "Enter IRAN public IPv6: " v_ipv6 "Invalid IPv6."
                else
                    prompt_valid "Enter IRAN public IPv4: " v_ipv4 "Invalid IPv4."
                fi
            fi
            remote_pub=$(strip_brackets "$REPLY_VALUE")
            auto_local=$(detect_local_ip_for_peer "$remote_pub" "$proto")
            read -r -p "Local source IP (default: ${auto_local:-none}): " local_pub
            local_pub="${local_pub:-$auto_local}"
            [ -n "$local_pub" ] || { echo -e "${red}Local IP is required.${rest}"; return; }
            create_vlink_service "$role" "$proto" "$encap" "$local_pub" "$remote_pub"
            ;;
        2)
            if ip link show "$VLINK_IF" >/dev/null 2>&1; then
                ip -4 addr show dev "$VLINK_IF"
                if [ -f "$VLINK_CONF" ]; then
                    # shellcheck disable=SC1090
                    source "$VLINK_CONF"
                    echo -e "${cyan}Pinging peer $VLINK_PEER_VIP from $VLINK_LOCAL_VIP...${rest}"
                    ping -c 4 -W 2 -I "$VLINK_LOCAL_VIP" "$VLINK_PEER_VIP"
                fi
            elif vlink_has_ip "$VLINK_IRAN_IP"; then
                echo -e "${green}Existing $VLINK_IRAN_IP detected. Pinging $VLINK_KHAREJ_IP...${rest}"
                ping -c 4 -W 2 "$VLINK_KHAREJ_IP"
            elif vlink_has_ip "$VLINK_KHAREJ_IP"; then
                echo -e "${green}Existing $VLINK_KHAREJ_IP detected. Pinging $VLINK_IRAN_IP...${rest}"
                ping -c 4 -W 2 "$VLINK_IRAN_IP"
            else
                echo -e "${yellow}No virtual local IP ($VLINK_IRAN_IP / $VLINK_KHAREJ_IP) is configured on this server.${rest}"
            fi
            ;;
        3)
            if [ -f "$VLINK_SERVICE" ]; then
                $SUDO systemctl restart rtt-vlink.service && echo -e "${green}$VLINK_IF restarted.${rest}"
            else
                echo -e "${red}$VLINK_SERVICE is not installed.${rest}"
            fi
            ;;
        4)
            remove_vlink_service
            ;;
        0) return ;;
        *) echo "Invalid option." ;;
    esac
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
        echo "VLINK_IF=$VLINK_IF"
        echo "VLINK_MSS=$VLINK_MSS"
        cat <<'EOF'
# Clamp the MSS of TCP SYN packets so tunnel traffic never needs fragmentation.
# Loopback is skipped: Kharej -> 127.0.0.1 / ::1 keeps its large MSS.
ipt()  { timeout 15 iptables  -w "$@"; }
ip6t() { timeout 15 ip6tables -w "$@"; }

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

# Tighter MSS clamp on the virtual GRE/IPIP interface (10.0.0.1 <-> 10.0.0.2)
if ip link show "$VLINK_IF" >/dev/null 2>&1; then
    ipt -t mangle -C INPUT   -i "$VLINK_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$VLINK_MSS" 2>/dev/null \
        || ipt -t mangle -A INPUT   -i "$VLINK_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$VLINK_MSS"
    ipt -t mangle -C OUTPUT  -o "$VLINK_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$VLINK_MSS" 2>/dev/null \
        || ipt -t mangle -A OUTPUT  -o "$VLINK_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$VLINK_MSS"
    ipt -t mangle -C FORWARD -o "$VLINK_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$VLINK_MSS" 2>/dev/null \
        || ipt -t mangle -A FORWARD -o "$VLINK_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$VLINK_MSS"
    ipt -t mangle -C FORWARD -i "$VLINK_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$VLINK_MSS" 2>/dev/null \
        || ipt -t mangle -A FORWARD -i "$VLINK_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$VLINK_MSS"
fi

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
Description=RTT tunnel MSS clamp (IPv4 + IPv6 + Virtual Link)
After=network.target rtt-vlink.service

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

    mkdir -p "$(dirname "$MODULES_FILE")"
    : > "$MODULES_FILE"
    [ "$cc" == "bbr" ] && printf 'tcp_bbr\n' >> "$MODULES_FILE"
    if is_iran_role; then
        modprobe nf_conntrack 2>/dev/null
        printf 'nf_conntrack\n' >> "$MODULES_FILE"
    fi
    if [ -f "$VLINK_CONF" ]; then
        local kmod
        kmod=$(sed -n 's/^VLINK_KMOD=//p' "$VLINK_CONF")
        [ -n "$kmod" ] && printf '%s\n' "$kmod" >> "$MODULES_FILE"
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
# RTT tunnel stability profile (v5.3) - generated by the RTT installer

# Congestion control
net.core.default_qdisc = $qdisc
net.ipv4.tcp_congestion_control = $cc

# Forwarding & loose reverse-path filtering (required for virtual IP 10.0.0.1 <-> 10.0.0.2)
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0

# Buffers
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

# Probe path MTU when ICMP is filtered
net.ipv4.tcp_mtu_probing = 1

# Dead-connection detection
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

# Reordering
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

prompt_iran_ip() {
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
    local extra_wants=""
    [ -f "$VLINK_SERVICE" ] && extra_wants=" rtt-vlink.service"
    cat <<EOL > "$UNIT_DIR/$1"
[Unit]
Description=$2
After=network-online.target rtt-vlink.service
Wants=network-online.target${extra_wants}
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

verify_after_install() {
    local svc="$1" role="$2" pid i ip port raw_ip logs
    echo -e "${cyan}===> Checking that $svc stays up...${rest}"

    if ! service_stable "$svc"; then
        echo -e "${red}$svc is not staying up.${rest}"

        if grep -q -- ' --ipv6' "$UNIT_DIR/$svc"; then
            echo -e "${yellow}Retrying without --ipv6 (this RTT build may bind dual-stack automatically)...${rest}"
            set_exec_option "$svc" --ipv6 "" remove
            $SUDO systemctl daemon-reload
            $SUDO systemctl restart "$svc"
        fi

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
            if [ "$raw_ip" == "$VLINK_IRAN_IP" ]; then
                echo -e "${yellow}  3) virtual link $VLINK_KHAREJ_IP <-> $VLINK_IRAN_IP is not up on both servers (check menu 12)${rest}"
            else
                echo -e "${yellow}  3) IPv6/IPv4 routing between Iran and Kharej is blocked${rest}"
            fi
            echo -e "${yellow}  4) the SNI domain cannot be resolved (menu 9 shows it)${rest}"
            echo -e "${yellow}Logs: journalctl -u $svc -n 50${rest}"
        fi
    fi
}

show_peer_reminder() {
    local role="$1" proto="$2" use_vip="${3:-0}" addrs
    if [ "$use_vip" == "1" ]; then
        echo -e "${cyan}Virtual Local IP mode is ACTIVE: Iran=${green}$VLINK_IRAN_IP${cyan} <-> Kharej=${green}$VLINK_KHAREJ_IP${rest}"
        echo -e "${yellow}Make sure you also enable Virtual Local IP mode (10.0.0.1 <-> 10.0.0.2) with the SAME encapsulation on the OTHER server.${rest}"
    elif [ "$role" == "1" ] && [ "$proto" == "6" ]; then
        addrs=$(server_ipv6_addrs | tr '\n' ' ')
        if [ -n "$addrs" ]; then
            echo -e "${cyan}Use this Iran IPv6 on your Kharej server: ${green}${addrs}${rest}"
        fi
    fi
    echo -e "${yellow}Reminder: the OTHER server must use the SAME password, SNI, and matching port(s), and --connection-age on BOTH sides.${rest}"
}

# ------------------------------------------------------------- install flows
run_tunnel_install() {
    local preset="$1"
    local server_choice sni password server_ip target_ip="127.0.0.1"
    local use_fake ratio noise_flag="" port_spec item iran_p local_p
    local created_units=() svc ssh_list vip_tag=""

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

    # Ask whether to route Iran <-> Kharej tunnel traffic via virtual IPs 10.0.0.1 <-> 10.0.0.2
    prompt_virtual_ip_mode "$server_choice" "$IP_PROTO"
    [ "$USE_VIRTUAL_IP" -eq 1 ] && vip_tag=", VirtualIP 10.0.0.1-2"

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
    compute_common_flags "$IP_PROTO" "$USE_VIRTUAL_IP"

    if [ "$TUNNEL_MODE" == "multiport" ]; then
        # ------------------------ MULTIPORT MODE ------------------------
        if [ "$server_choice" == "2" ]; then
            if [ "$USE_VIRTUAL_IP" -eq 1 ]; then
                server_ip="$VLINK_IRAN_IP"
                echo -e "${cyan}Using Iran Virtual IP: ${green}$server_ip${cyan} (via local $VLINK_KHAREJ_IP)${rest}"
            else
                prompt_iran_ip "$IP_PROTO"
                server_ip="$REPLY_VALUE"
            fi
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

        write_unit tunnel.service "RTT Tunnel Service (${preset}, IPv${IP_PROTO}, Multiport${vip_tag})" "$INSTALL_DIR/RTT $arguments"
        created_units+=("tunnel.service")

    else
        # ---------------------- MANUAL PORT MODE ------------------------
        if [ "$server_choice" == "2" ]; then
            if [ "$USE_VIRTUAL_IP" -eq 1 ]; then
                server_ip="$VLINK_IRAN_IP"
                echo -e "${cyan}Using Iran Virtual IP: ${green}$server_ip${cyan} (via local $VLINK_KHAREJ_IP)${rest}"
            else
                prompt_iran_ip "$IP_PROTO"
                server_ip="$REPLY_VALUE"
            fi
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
                write_unit "$svc" "RTT Manual Port Tunnel (IPv${IP_PROTO}${vip_tag}, Iran:${iran_p} -> ${target_ip}:${local_p})" "$INSTALL_DIR/RTT $arguments"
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
                write_unit "$svc" "RTT Manual Port Tunnel (IPv${IP_PROTO}${vip_tag}, Port ${iran_p})" "$INSTALL_DIR/RTT $arguments"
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
        echo -e "${yellow}Preset: Default (RTT)   Mode: $TUNNEL_MODE   IPv${IP_PROTO}${vip_tag}   SNI: $DEFAULT_SNI   Password: $DEFAULT_PASSWORD${rest}"
        echo -e "${red}Security note: default password/SNI are NOT secret. Once confirmed working (menu 9), change the password with menu 20.${rest}"
    fi
    show_peer_reminder "$server_choice" "$IP_PROTO" "$USE_VIRTUAL_IP"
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

    prompt_virtual_ip_mode "$server_choice" "$IP_PROTO"

    prompt_valid "Please enter SNI (default: sheypoor.com): " v_sni \
        "Invalid SNI - use a plain domain such as sheypoor.com" "sheypoor.com"
    sni="$REPLY_VALUE"
    check_sni_dns "$sni"

    prompt_keep_ufw
    compute_common_flags "$IP_PROTO" "$USE_VIRTUAL_IP"

    if [ "$server_choice" == "2" ]; then
        read -r -p "Is this your main server (VPN server)? (yes/no): " is_main_server
        if [ "$USE_VIRTUAL_IP" -eq 1 ]; then
            server_ip="$VLINK_IRAN_IP"
            echo -e "${cyan}Using Iran Virtual IP: ${green}$server_ip${cyan} (via local $VLINK_KHAREJ_IP)${rest}"
        else
            prompt_iran_ip "$IP_PROTO"
            server_ip="$REPLY_VALUE"
        fi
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
    show_peer_reminder "$server_choice" "$IP_PROTO" "$USE_VIRTUAL_IP"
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

apply_exec_change() {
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
    echo -e "${cyan}===> 1/3 Kernel profile, IPv4/IPv6/VirtualLink MSS clamp, service hardening${rest}"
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
change_iran_ip()  { change_service_option --iran-ip "IRAN IP (IPv4, IPv6, or 10.0.0.1)" v_host "Invalid IPv4 / IPv6 / hostname."; }

# ----------------------------------------------------- diagnostics and logs
diagnose() {
    root_access
    local svc role pid ip raw_ip port lport sni links est v mode_lbl v6_mss
    local -a svcs=()
    mapfile -t svcs < <(list_rtt_services)

    echo -e "${cyan}=============== RTT diagnostics ($(date '+%F %T')) ===============${rest}"
    v=$(rtt_version)
    echo "RTT binary  : ${v:-unknown}    watchdog timer: $(systemctl is-active rtt-watchdog.timer 2>/dev/null)"
    echo "Server IPv6 : $(server_ipv6_addrs | tr '\n' ' ' | sed 's/ $//'; [ -z "$(server_ipv6_addrs)" ] && echo 'none')"

    # Virtual Local IP status
    if [ -f "$VLINK_SERVICE" ] || vlink_has_ip "$VLINK_IRAN_IP" || vlink_has_ip "$VLINK_KHAREJ_IP"; then
        echo -e "\n${yellow}--- Virtual Local IP Link ($VLINK_IRAN_IP <-> $VLINK_KHAREJ_IP) ---${rest}"
        if [ -f "$VLINK_SERVICE" ]; then
            echo "Service     : $(systemctl is-active rtt-vlink.service 2>/dev/null) / enabled: $(systemctl is-enabled rtt-vlink.service 2>/dev/null)"
        fi
        if ip link show "$VLINK_IF" >/dev/null 2>&1; then
            echo "Interface   : $VLINK_IF ($(ip -4 -o addr show dev "$VLINK_IF" 2>/dev/null | awk '{print $4}' | tr '\n' ' '))"
        fi
        if [ -f "$VLINK_CONF" ]; then
            # shellcheck disable=SC1090
            source "$VLINK_CONF"
            echo "Encap/Outer : $VLINK_ENCAP (IPv$VLINK_PROTO)  $VLINK_LOCAL_PUB <-> $VLINK_REMOTE_PUB"
            if ping -c 2 -W 2 -I "$VLINK_LOCAL_VIP" "$VLINK_PEER_VIP" >/dev/null 2>&1; then
                local rtt_ms
                rtt_ms=$(ping -c 2 -W 2 -I "$VLINK_LOCAL_VIP" "$VLINK_PEER_VIP" 2>/dev/null | awk -F'/' 'END{print $5}')
                echo -e "Virtual Ping: ${green}$VLINK_LOCAL_VIP -> $VLINK_PEER_VIP OK (avg ${rtt_ms:-?} ms)${rest}"
            else
                echo -e "Virtual Ping: ${red}$VLINK_LOCAL_VIP -> $VLINK_PEER_VIP FAILED${rest}  <-- check menu 12 on both servers"
            fi
        elif vlink_has_ip "$VLINK_IRAN_IP"; then
            if ping -c 2 -W 2 "$VLINK_KHAREJ_IP" >/dev/null 2>&1; then
                echo -e "Virtual Ping: ${green}$VLINK_IRAN_IP -> $VLINK_KHAREJ_IP OK${rest}"
            else
                echo -e "Virtual Ping: ${red}$VLINK_IRAN_IP -> $VLINK_KHAREJ_IP FAILED${rest}"
            fi
        elif vlink_has_ip "$VLINK_KHAREJ_IP"; then
            if ping -c 2 -W 2 "$VLINK_IRAN_IP" >/dev/null 2>&1; then
                echo -e "Virtual Ping: ${green}$VLINK_KHAREJ_IP -> $VLINK_IRAN_IP OK${rest}"
            else
                echo -e "Virtual Ping: ${red}$VLINK_KHAREJ_IP -> $VLINK_IRAN_IP FAILED${rest}"
            fi
        fi
    fi

    if [ ${#svcs[@]} -eq 0 ]; then
        echo -e "\n${red}No RTT service is installed on this server.${rest}"
        return
    fi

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
                    echo -e "Iran ${raw_ip}:${port} : ${red}NOT reachable${rest}  (Iran down? firewall? virtual link down?)"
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
    if ip link show "$VLINK_IF" >/dev/null 2>&1; then
        echo "MSS clamp (VLink)  : $(iptables -t mangle -S 2>/dev/null | grep -c -- "--set-mss $VLINK_MSS")   (expected 4)"
    fi
    if [ -f /proc/net/if_inet6 ] && command -v ip6tables >/dev/null 2>&1; then
        v6_mss=$(ip6tables -t mangle -S 2>/dev/null | grep -c -- "--set-mss $TUNNEL_MSS_V6")
        echo "MSS clamp (IPv6)   : $v6_mss   (expected 3)"
    fi
    echo -e "\n${cyan}If the tunnel is DOWN: check Virtual Ping (if enabled), compare password + SNI + port(s) on both servers, then run menu 8 on BOTH servers.${rest}"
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
    echo -e "${cyan}===> Installing the connection watchdog (v6.1 - IPv4/IPv6 + Manual Ports + Virtual IP)...${rest}"
    mkdir -p "$STATE_DIR" "$MANUAL_DIR"

    cat <<'WDEOF' > "$WATCHDOG_SCRIPT"
#!/bin/bash
# RTT watchdog v6.1 - conservative self-healing for all RTT services & rtt-vlink0.

UNIT_DIR="/etc/systemd/system"
STATE_DIR="/var/lib/rtt-watchdog"
MANUAL_DIR="/run/rtt-watchdog"
MSS_CLAMP_SCRIPT="/usr/local/sbin/rtt-mss-clamp.sh"
VLINK_IF="rtt-vlink0"
VLINK_SERVICE="/etc/systemd/system/rtt-vlink.service"
VLINK_CONF="/var/lib/rtt-watchdog/vlink.conf"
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

ensure_vlink() {
    [ -f "$VLINK_SERVICE" ] || return
    systemctl is-enabled --quiet rtt-vlink.service 2>/dev/null || return
    local expected_ip=""
    [ -f "$VLINK_CONF" ] && expected_ip=$(sed -n 's/^VLINK_LOCAL_VIP=//p' "$VLINK_CONF")
    if ! ip link show "$VLINK_IF" >/dev/null 2>&1 \
        || { [ -n "$expected_ip" ] && ! ip -4 -o addr show dev "$VLINK_IF" 2>/dev/null | grep -q "${expected_ip}/"; }; then
        log "Virtual interface $VLINK_IF is missing or lost IP ($expected_ip) - restoring rtt-vlink.service."
        systemctl restart rtt-vlink.service 2>/dev/null
    fi
}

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
    local mss mss6 vmss n n6 nv need=0 n2 now last
    mss=$(sed -n 's/^MSS=//p' "$MSS_CLAMP_SCRIPT" | head -n1)
    mss6=$(sed -n 's/^MSS_V6=//p' "$MSS_CLAMP_SCRIPT" | head -n1)
    vmss=$(sed -n 's/^VLINK_MSS=//p' "$MSS_CLAMP_SCRIPT" | head -n1)
    [[ "$mss" =~ ^[0-9]+$ ]] || return

    n=$(timeout 10 iptables -w -t mangle -S 2>/dev/null | grep -c -- "--set-mss $mss")
    [ "${n:-0}" -lt 3 ] && need=1

    if [ -n "$vmss" ] && ip link show "$VLINK_IF" >/dev/null 2>&1; then
        nv=$(timeout 10 iptables -w -t mangle -S 2>/dev/null | grep -c -- "--set-mss $vmss")
        [ "${nv:-0}" -lt 4 ] && need=1
    fi

    if [ -n "$mss6" ] && [ -f /proc/net/if_inet6 ] && command -v ip6tables >/dev/null 2>&1; then
        n6=$(timeout 10 ip6tables -w -t mangle -S 2>/dev/null | grep -c -- "--set-mss $mss6")
        [ "${n6:-0}" -lt 3 ] && need=1
    fi

    [ "$need" -eq 0 ] && { rm -f "$STATE_DIR/mss.fail"; return; }

    "$MSS_CLAMP_SCRIPT" > /dev/null 2>&1
    n2=$(timeout 10 iptables -w -t mangle -S 2>/dev/null | grep -c -- "--set-mss $mss")
    if [ "${n2:-0}" -ge 3 ]; then
        log "MSS clamp rules (IPv4/IPv6/VLink) were missing - re-applied."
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

ensure_vlink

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
    echo -e "${green}Watchdog v6.1 installed (monitors RTT services, IPv4/IPv6, Manual Ports & Virtual Link).${rest}"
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
    local svc p vip_ip=""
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

    if ip link show "$VLINK_IF" >/dev/null 2>&1; then
        vip_ip=$(ip -4 -o addr show dev "$VLINK_IF" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)
        echo -e "${yellow}Virtual IP ($VLINK_IF): ${green}[UP - ${vip_ip:-no ip}]${rest}"
    elif vlink_has_ip "$VLINK_IRAN_IP"; then
        echo -e "${yellow}Virtual IP (external): ${green}[UP - $VLINK_IRAN_IP]${rest}"
    elif vlink_has_ip "$VLINK_KHAREJ_IP"; then
        echo -e "${yellow}Virtual IP (external): ${green}[UP - $VLINK_KHAREJ_IP]${rest}"
    fi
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
    [ -f "$VLINK_SERVICE" ] && $SUDO systemctl restart rtt-vlink.service 2>/dev/null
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
    [ -f "$VLINK_SERVICE" ] && $SUDO systemctl restart rtt-vlink.service 2>/dev/null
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
remove_rtt_service() {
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

nat_leftover_hint() {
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
        if [ -f "$VLINK_SERVICE" ] && confirm "Also remove Virtual Local IP tunnel ($VLINK_IF)?"; then
            remove_vlink_service
        fi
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
        if [ -f "$VLINK_SERVICE" ] && confirm "Also remove Virtual Local IP tunnel ($VLINK_IF)?"; then
            remove_vlink_service
        fi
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
    echo -e "${cyan}Radkesvat Fixed By Parham Pahlean (v5.3 Virtual IP + IPv6 + Manual Port)${rest}"
    echo -e "IPv4: ${cyan}${myip:-none}${rest}   IPv6: ${cyan}${myip6:-none}${rest}   RTT version: ${cyan}${version:-not installed}${rest}"
    echo -e "${yellow}******************************${rest}"
    check_tunnel_status
    check_lb_tunnel_status
    echo -e "${yellow}******************************${rest}"
    echo -e "${green}1) Install Tunnel (Default - Multiport/Manual, IPv4/IPv6, Virtual IP 10.0.0.1-2)${rest}"
    echo -e "${red}2) Uninstall Tunnel (Multiport / Manual Port)${rest}"
    echo "3) Start Tunnel(s)"
    echo "4) Stop Tunnel(s)"
    echo "5) Check Status"
    echo -e "${yellow} ----------------------------${rest}"
    echo -e "${green}6) Install Load-balancer (IPv4/IPv6 + Virtual IP)${rest}"
    echo -e "${red}7) Uninstall Load-balancer${rest}"
    echo -e "${yellow} ----------------------------${rest}"
    echo -e "${green}8) Apply ALL stability fixes to the installed tunnel (recommended)${rest}"
    echo -e "${cyan}9) Diagnose connection (links, virtual ping, DNS, kernel, logs)${rest}"
    echo "10) Show tunnel logs"
    echo -e "${green}11) Install Tunnel (Advanced - custom SNI, password, target IP)${rest}"
    echo -e "${cyan}12) Manage Virtual Local IP Tunnel (10.0.0.1 <-> 10.0.0.2)${rest}"
    echo -e "${purple}18) Re-apply kernel / MSS / service-hardening profile only${rest}"
    echo -e "${cyan}19) Change Tunnel SNI${rest}"
    echo -e "${cyan}20) Change tunnel password${rest}"
    echo -e "${cyan}21) Change IRAN IP (Kharej only - IPv4/IPv6/10.0.0.1)${rest}"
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
        12) manage_vlink ;;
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
