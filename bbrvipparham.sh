#!/bin/bash
# RTT manager 6.0 | based on the v5.3 installer by Parham Pahlean.
# One-shot changes only. No polling daemon, cron job or scheduled restart.
# Linux, Bash 4.3+, systemd. Run "bash rtt-stable.sh --help".
# The binary, network and remote peer are independent of this manager.

INSTALL_DIR=/root
UNIT_DIR=/etc/systemd/system
DATA_DIR=/var/lib/rtt-manager
SECRET_DIR=/etc/rtt-manager
SYSCTL_FILE=/etc/sysctl.d/99-rtt-tunnel-tuning.conf
SBIN_DIR=/usr/local/sbin
RUN_DIR=/run
DEFAULT_SNI=samsung.com
CONN_AGE=4800
RELEASE=7.1
REPO=https://github.com/radkesvat/ReverseTlsTunnel
API=https://api.github.com/repos/radkesvat/ReverseTlsTunnel/releases/latest
PROFILE=10-rtt-stability.conf
WORK='' TX_OPEN=0 TX_RELOAD=0 TX_RESTART=0 BACKUP='' REPLY_VALUE='' BIN_TMP='' STRICT_LINK=0
declare -a UNITS=() RUNNING=() FRESH=() STARTED=() CHANGED=() ENABLED=() SYS_REVERT=()
declare -a SSH_PORTS=() DISABLED=() NEW_DIRS=()
declare -A PREV_LINK=()
say()  { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
fail() { printf 'ERROR: %s\n' "$*" >&2; return 1; }
has()  { command -v "$1" >/dev/null 2>&1; }
exists() { [[ -e "$1" || -L "$1" ]]; }
confirm() {
    local a
    read -r -p "$1 [y/N] " a && [[ "$a" =~ ^([Yy]|[Yy][Ee][Ss])$ ]]
}
prompt() {
    local value
    while :; do
        read -r -p "$1" value || { fail "No input. Cancelled."; return 1; }
        value=${value:-${4-}}
        if "$2" "$value"; then REPLY_VALUE="$value"; return 0; fi
        warn "$3"
    done
}
read_secret() {
    local a b
    while :; do
        IFS= read -rs -p "Shared password (same on both servers): " a || return 1
        printf '\n'
        if ! v_pass "$a" || [[ "$a" == *:* ]]; then
            warn "Unsupported password. Suggested alphabet: A-Z a-z 0-9 . _ + @ ! -"
            continue
        fi
        if (( ${#a} < 12 )); then
            warn "A long, unique shared password is recommended."
            confirm "Keep this short password for compatibility?" || continue
        fi
        IFS= read -rs -p "Repeat password: " b || return 1
        printf '\n'
        if [[ "$a" == "$b" ]]; then REPLY_VALUE="$a"; return 0; fi
        warn "Passwords differ."
    done
}
sync_start() {
    local ans
    say "Prepare the matching action on the peer first. Active RTT sessions may disconnect briefly."
    read -r -t 300 -p "Press Enter on BOTH servers together to apply, or type q to cancel: " ans &&
        [[ -z "$ans" ]] && return 0
    fail "Cancelled or timed out. No coordinated restart was requested."
}
# Validate decimal numbers before arithmetic, including numbers with leading zeroes.
v_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
v_age()  { [[ "$1" == 0 ]] || { [[ "$1" =~ ^[1-9][0-9]{1,8}$ ]] && (( 10#$1 >= 60 )); }; }
v_ratio(){ [[ "$1" =~ ^[1-9][0-9]{0,5}$ ]]; }
v_range(){
    local lo=${1%-*} hi=${1#*-}
    [[ "$1" == *-* ]] && v_port "$lo" && v_port "$hi" && (( 10#$lo >= 23 && 10#$lo <= 10#$hi ))
}
covers() {
    local lo=${1%-*} hi=${1#*-} p
    shift
    for p do
        v_port "$p" && (( 10#$p >= 10#$lo && 10#$p <= 10#$hi )) && return 0
    done
    return 1
}
v_pass() {
    [[ -n "$1" && ! "$1" =~ [[:space:][:cntrl:]] ]] || return 1
    case "$1" in
        *'$'*|*'%'*|*'\'*|*'"'*|*"'"*|*'`'*|*';'*|*'|'*|*'&'*|*'<'*|*'>'*|*'('*|*')'*|*'{'*|*'}'*|*'*'*|*'?'*) return 1 ;;
    esac
}
v_ipv4() {
    local n
    local -a octets
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a octets <<<"$1"
    for n in "${octets[@]}"; do
        [[ "$n" == 0 || "$n" != 0* ]] && (( 10#$n <= 255 )) || return 1
    done
}
unbracket() {
    local s="$1"
    if [[ "$s" == \[*\] ]]; then s=${s:1:${#s}-2}; fi
    printf '%s\n' "$s"
}
v_ipv6() {
    local addr
    addr=$(unbracket "$1")
    [[ "$addr" == *:* && "$addr" =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
    python3 -I -c 'import ipaddress,sys; ipaddress.IPv6Address(sys.argv[1])' "$addr" 2>/dev/null
}
v_dns() {
    local l
    local -a labels
    [[ ${#1} -le 253 && "$1" =~ ^[A-Za-z0-9.-]+$ && ! "$1" =~ ^[0-9.]+$ &&
       "$1" != .* && "$1" != *. && "$1" != *..* ]] || return 1
    IFS=. read -r -a labels <<<"$1"
    for l in "${labels[@]}"; do
        [[ ${#l} -le 63 && "$l" != -* && "$l" != *- ]] || return 1
    done
}
v_sni()  { v_dns "$1" && [[ "${1##*.}" =~ ^[a-zA-Z]{2,63}$ && "$1" == *.* ]]; }
v_host4(){ v_ipv4 "$1" || v_dns "$1"; }
v_host() { v_host4 "$1" || v_ipv6 "$1"; }
# Normalized pairs are used for duplicate detection, SSH checks and unit names.
parse_ports() {
    local spec="$1" role="$2" item a b
    local -a pieces
    local -A seen=()
    PORT_PAIRS=()
    [[ -n "$spec" && "$spec" != *, ]] || return 1
    IFS=, read -r -a pieces <<<"$spec"
    for item in "${pieces[@]}"; do
        [[ "$item" =~ ^[[:blank:]]*([0-9]{1,5})(:([0-9]{1,5}))?[[:blank:]]*$ ]] || return 1
        a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[3]:-}
        [[ "$role" == kharej || -z "$b" ]] || return 1
        b=${b:-$a}
        v_port "$a" && v_port "$b" || return 1
        a=$((10#$a)); b=$((10#$b))
        (( a >= 23 )) || return 1
        if [[ -n "${seen[$a]:-}" ]]; then
            [[ "${seen[$a]}" == "$b" ]] || return 1
            continue
        fi
        seen[$a]=$b
        PORT_PAIRS+=("$a:$b")
    done
    (( ${#PORT_PAIRS[@]} > 0 ))
}

# Only manage the simple, single-line RTT units from this family of installers.
unit_name() {
    [[ "$1" =~ ^(tunnel|lbtunnel|custom_tunnel|rtt-port-[0-9]{1,5}|multisni-[A-Za-z0-9_.-]+)\.service$ ]]
}
exec_line() {
    local path="$1" line
    [[ -f "$path" && ! -L "$path" ]] || return 1
    line=$(grep -E '^[[:space:]]*ExecStart[[:space:]]*=' "$path") || return 1
    [[ "$line" == "ExecStart=$INSTALL_DIR/RTT "* && "$line" != *$'\n'* && "$line" != *'\' ]] || return 1
    printf '%s\n' "$line"
}
role_of() {
    local l
    l=$(exec_line "$1") || return 1
    case " $l " in
        *" --kharej "*) say kharej ;;
        *" --iran "*) say iran ;;
        *) return 1 ;;
    esac
}
managed() { unit_name "$1" && role_of "$UNIT_DIR/$1" >/dev/null; }
list_units() {
    local path u
    for path in "$UNIT_DIR"/{tunnel,lbtunnel,custom_tunnel}.service \
        "$UNIT_DIR"/rtt-port-*.service "$UNIT_DIR"/multisni-*.service; do
        exists "$path" || continue
        u=${path##*/}
        if managed "$u"; then say "$u"; else warn "Ignoring unrecognized unit $u"; fi
    done
}
arg() {
    local l tok
    local -a args
    l=$(exec_line "$1") || return 1
    read -ra args <<<"${l#ExecStart=}"
    for tok in "${args[@]}"; do
        if [[ "$tok" == "$2:"* ]]; then printf '%s\n' "${tok#*:}"; return 0; fi
    done
    return 1
}
has_flag() { local l; l=$(exec_line "$1") && [[ " $l " == *" $2 "* ]]; }
validate_edit() {
    local line tok role=0
    local -a args
    line=$(exec_line "$1") || return 1
    read -ra args <<<"${line#ExecStart=}"
    for tok in "${args[@]:1}"; do
        [[ "$tok" =~ ^--[A-Za-z0-9_-]+(:[^[:space:]]+)?$ ]] || return 1
        case "$tok" in
            --iran|--kharej) ((role+=1)) ;;
            '--password:${RTT_PASSWORD}') ;;
            *) v_pass "$tok" || return 1 ;;
        esac
    done
    (( role == 1 ))
}
# Never parse units using eval or pass raw command lines to another process.
edit_option() {
    local path="$1" opt="$2" value="$3" mode="${4:-set}" line token new row tmp
    local -a args out=()
    local IFS=' '
    line=$(exec_line "$path") || return 1
    read -ra args <<<"${line#ExecStart=}"
    for token in "${args[@]}"; do
        [[ "$token" == "$opt" || "$token" == "$opt:"* ]] || out+=("$token")
    done
    if [[ "$mode" == set ]]; then out+=("$opt${value:+:$value}"); fi
    new="ExecStart=${out[*]}"
    tmp="$path.edit"
    while IFS= read -r row || [[ -n "$row" ]]; do
        if [[ "$row" == "$line" ]]; then row="$new"; fi
        printf '%s\n' "$row" || return 1
    done < "$path" > "$tmp" && mv -fT -- "$tmp" "$path"
}
stage_password() {
    local u="$1" value="$2" path="$WORK/units/$1" env="$SECRET_DIR/$1.env" row
    v_pass "$value" || return 1
    printf "RTT_PASSWORD='%s'\n" "$value" > "$WORK/secrets/$u.env" || return 1
    if ! grep -Fxq "EnvironmentFile=$env" "$path"; then
        while IFS= read -r row || [[ -n "$row" ]]; do
            if [[ "$row" == ExecStart=* ]]; then printf 'EnvironmentFile=%s\n' "$env" || return 1; fi
            printf '%s\n' "$row" || return 1
        done < "$path" > "$path.tmp" && mv -fT -- "$path.tmp" "$path" || return 1
    fi
    edit_option "$path" --password '${RTT_PASSWORD}'
}
redact() {
    sed -E 's/(--password[=:]|--password[[:space:]]+|RTT_PASSWORD=)[^[:space:]]+/\1********/gi; s/([Pp]assword[[:space:]]*[:=][[:space:]]*)[^[:space:]]+/\1********/g'
}
prop() {
    local pair
    pair=$(systemctl show -p "$2" "$1" --all 2>/dev/null) ||
        [[ "$2" == LoadState && "$pair" == LoadState=not-found ]] || return 1
    [[ "$pair" == "$2="* ]] || return 1
    printf '%s\n' "${pair#*=}"
}
pid_of() {
    local pid
    pid=$(prop "$1" MainPID) && [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null || return 1
    say "$pid"
}
rtt_version() {
    local exe="${1:-${BIN_TMP:-$INSTALL_DIR}/RTT}" v rc=0
    [[ -x "$exe" && -f "$exe" && ! -L "$exe" ]] || return 1
    v=$(timeout -k 1 4 "$exe" -v 2>&1) || rc=$?
    (( rc == 0 || rc == 1 )) || return 1
    if [[ "${v,,}" =~ version[^0-9]*([0-9]+\.[0-9]+(\.[0-9]+)?) ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    elif (( rc == 0 )) && [[ "$v" =~ ([0-9]+\.[0-9]+(\.[0-9]+)?) ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    else
        return 1
    fi
}
version_gt() {
    [[ -n "$1" && -n "$2" && "$1" != "$2" ]] &&
        [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]
}
supports_age() {
    local ver h
    if ver=$(rtt_version); then
        [[ "$ver" == 5.5 ]] || version_gt "$ver" 5.5
        return
    fi
    h=$(timeout -k 1 4 "${BIN_TMP:-$INSTALL_DIR}/RTT" --help 2>&1) || :
    [[ "$h" =~ (^|[[:space:]])--connection-age([[:space:]:=]|$) ]]
}
advertises_ipv6() {
    local help
    help=$(timeout -k 1 4 "${BIN_TMP:-$INSTALL_DIR}/RTT" --help 2>&1) || :
    [[ "$help" =~ (^|[[:space:]])--ipv6([[:space:],]|$) ]]
}

# One socket snapshot. Match the exact PID and peer, including mapped IPv4.
# The port of a multiport listener can be an internal NAT redirect target.
# A listening socket or an ESTABLISHED connection does not prove data delivery.
socket_count() {
    local pid="$1" role="$2" host="$3" port="$4" kind
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    if [[ "$role" == iran ]]; then kind=listen; else kind=established; fi
    if [[ "$kind" == listen ]]; then
        timeout 6 ss -Hltnp 2>/dev/null
    else
        timeout 6 ss -Htnp state established 2>/dev/null
    fi | timeout -k 1 7 python3 -I -c '
import ipaddress as ip, re, socket, sys
pid, role, host, port=sys.argv[1:]
def norm(s):
    v=ip.ip_address(s.strip("[]").split("%")[0])
    return getattr(v, "ipv4_mapped", None) or v
if role=="kharej":
    try:
        try:
            peers={norm(host)}
        except ValueError:
            peers={norm(a[4][0]) for a in socket.getaddrinfo(host, None, type=socket.SOCK_STREAM)}
    except (OSError,ValueError):
        sys.exit(2)
count=0
for row in sys.stdin:
    if "pid="+pid+"," not in row:
        continue
    f=row.split("users:",1)[0].split()
    if len(f)<4:
        continue
    if role=="iran":
        if "-" in port or f[-2].rsplit(":",1)[-1]==port:
            count+=1
    else:
        try:
            h,p=f[-1].rsplit(":",1)
            if p==port and norm(h) in peers:
                count+=1
        except ValueError:
            pass
print(count)' "$pid" "$role" "$host" "$port"
}
socket_evidence() {
    local path="$UNIT_DIR/$1" pid="$2" role h='' p
    role=$(role_of "$path") || return 1
    if [[ "$role" == iran ]]; then
        p=$(arg "$path" --lport) || return 1
        v_range "$p" || v_port "$p" || return 1
    else
        h=$(arg "$path" --iran-ip) || return 1
        h=$(unbracket "$h")
        p=$(arg "$path" --iran-port) || p=443
        v_host "$h" && v_port "$p" || return 1
    fi
    if v_port "$p"; then p=$((10#$p)); fi
    socket_count "$pid" "$role" "$h" "$p"
}
check_dns() {
    if timeout 6 getent ahosts "$1" >/dev/null 2>&1; then
        say "SNI DNS: $1 resolves."
    else
        warn "DNS lookup for $1 failed. Verify the resolver and SNI on both servers."
    fi
}
tcp_probe() {
    timeout -k 1 7 python3 -I -c '
import socket, sys
with socket.create_connection((sys.argv[1],int(sys.argv[2])), timeout=4):
    pass' "$1" "$2" 2>/dev/null
}
ssh_ports() {
    local rows data conn
    rows=$(timeout 6 ss -Hltnp 2>/dev/null) || return 1
    data=$(sshd -T 2>/dev/null) || :
    conn="${SSH_CONNECTION:-}"
    {
        awk '/"sshd"|"sshd-session"|"dropbear"/ {sub(/.*:/,"",$4);print $4}' <<<"$rows"
        awk '$1=="port"{print $2}' <<<"$data"
        awk 'NF==4{print $4}' <<<"$conn"
        systemctl show -p Listen ssh.socket sshd.socket 2>/dev/null |
            sed -En 's/.*:([0-9]+) \(Stream\).*/\1/p' || :
    } | awk '/^[0-9]+$/ && $1>0 && $1<65536 {print $1+0}' | sort -un
}
get_ssh_ports() {
    local found
    found=$(ssh_ports) || { fail "Could not read local TCP listeners."; return 1; }
    SSH_PORTS=(22)
    if [[ -n "$found" ]]; then
        mapfile -t SSH_PORTS <<<"$found"
        SSH_PORTS+=(22)
    else
        warn "SSH port detection was inconclusive."
        prompt "Enter the actual SSH port (22 if local console only): " v_port "Invalid port." || return 1
        SSH_PORTS+=("$((10#$REPLY_VALUE))")
    fi
}
safe_range() {
    local p lo=23 hi=65535
    for p do
        (( p == 443 )) && return 1
        if (( p >= lo && p < 443 )); then lo=$((p+1)); fi
        if (( p <= hi && p > 443 )); then hi=$((p-1)); fi
    done
    say "$lo-$hi"
}
check_listener_free() {
    local rows
    rows=$(timeout 6 ss -Hltn 2>/dev/null) || { fail "Cannot inspect local ports."; return 1; }
    if awk -v p="$1" '$4 ~ (":" p "$"){found=1} END{exit !found}' <<<"$rows"; then
        fail "TCP port $1 already has a listener."
        return 1
    fi
}
check_overlap() {
    local u other lo=${1%-*} hi=${1#*-} a b
    while IFS= read -r u; do
        [[ "$u" == "${2-}" ]] && continue
        [[ "$(role_of "$UNIT_DIR/$u")" == iran ]] || continue
        other=$(arg "$UNIT_DIR/$u" --lport) || { fail "Cannot determine ports of $u"; return 1; }
        v_port "$other" || v_range "$other" || { fail "Unknown port format in $u"; return 1; }
        a=${other%-*}; b=${other#*-}
        if (( 10#$lo <= 10#$b && 10#$hi >= 10#$a )); then
            fail "Port selection $1 overlaps $u ($other)."
            return 1
        fi
    done < <(list_units)
}
# RTT itself can clear NAT when starting or stopping an Iran multiport unit.
nat_notice() {
    warn "Iran multiport uses NAT. Without --keep-iptables, RTT itself may clear unrelated NAT rules on start/stop."
    warn "If this server also runs Docker or other NAT services, review their rules before proceeding."
    confirm "Proceed with this multiport operation on this host?"
}
check_existing_risks() {
    local u p path need=0
    for u do
        path="$UNIT_DIR/$u"
        [[ "$(role_of "$path")" == iran ]] || continue
        p=$(arg "$path" --lport) || return 1
        v_port "$p" || v_range "$p" || { fail "Unsupported port format in $u."; return 1; }
        if [[ "$p" == *-* ]] && ! has_flag "$path" --keep-iptables; then need=1; fi
        if [[ "${ACTION:-}" != stop && "${ACTION:-}" != remove ]]; then
            if (( ${#SSH_PORTS[@]} == 0 )); then get_ssh_ports || return 1; fi
            if covers "$p" "${SSH_PORTS[@]}"; then
                fail "$u conflicts with SSH on this host. Review --lport before restarting."
                return 1
            fi
        fi
    done
    if (( need )); then nat_notice || return 1; fi
    return 0
}

# One-time removal of files shipped by v5.3 only. Keep all old user backups.
cleanup_legacy() {
    local stem=rtt-watchdog timer svc old link
    timer="$UNIT_DIR/$stem.timer"; svc="$UNIT_DIR/$stem.service"
    old="$SBIN_DIR/$stem.sh"; link="$UNIT_DIR/timers.target.wants/$stem.timer"
    if ! exists "$timer" && ! exists "$svc" && ! exists "$old" && ! exists "$link"; then
        return 0
    fi
    if [[ -L "$timer" || -L "$svc" || -L "$old" ]] ||
       { exists "$timer" && ! grep -Fq "Description=Run RTT tunnel watchdog periodically" "$timer"; } ||
       { exists "$svc" && ! grep -Fxq "ExecStart=$old" "$svc"; } ||
       { exists "$old" && ! grep -Eq '^# RTT watchdog v[0-9]' "$old"; }; then
        fail "Unexpected legacy files. Inspect $timer, $svc and $old before removing them."
        return 1
    fi
    if exists "$timer"; then
        systemctl disable --now "$stem.timer" || return 1
    fi
    if [[ -L "$link" && "$(readlink -m "$link")" == "$timer" ]]; then
        rm -f -- "$link" || return 1
    fi
    if exists "$svc"; then systemctl stop "$stem.service" || return 1; fi
    rm -f -- "$timer" "$svc" "$old" || return 1
    systemctl daemon-reload || return 1
    if systemctl is-active --quiet "$stem.timer" 2>/dev/null; then
        fail "The old timer is still active. Inspect systemctl status $stem.timer."; return 1
    fi
    say "Removed the old RTT timer and helper. Old backups were retained."
}

# Transactions are per invocation. Prepare everything before asking for a restart.
open_work() {
    [[ -z "$WORK" ]] || return 0
    exec 9>"$RUN_DIR/rtt-manager.lock" || return 1
    flock -n 9 || { fail "Another RTT change is in progress."; return 1; }
    WORK=$(mktemp -d "$RUN_DIR/rtt-manager.XXXXXXXX") || return 1
    trap 'finish "$?"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    mkdir -p "$WORK"/{units,secrets,profiles,original}
}
atomic_file() {
    local src="$1" dst="$2" perm="$3" tmp
    if [[ -L "$dst" || -L "${dst%/*}" || ( -e "$dst" && ! -f "$dst" ) ]]; then
        fail "Refusing unexpected file type: $dst"; return 1
    fi
    tmp=$(mktemp "${dst%/*}/.rtt.XXXXXXXX") || return 1
    if cat -- "$src" >"$tmp" && chmod "$perm" "$tmp" && mv -fT -- "$tmp" "$dst"; then
        return 0
    fi
    rm -f -- "$tmp"
    fail "Could not publish $dst"
}
tx_begin() {
    [[ ! -L "$DATA_DIR" ]] && mkdir -p "$DATA_DIR/backups" &&
        chmod 700 "$DATA_DIR" "$DATA_DIR/backups" || return 1
    BACKUP=$(mktemp -d "$DATA_DIR/backups/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX") || return 1
    TX_OPEN=1
    say "Rollback files: $BACKUP"
}
publish() {
    local src="$1" dst="$2" perm="$3"
    (( TX_OPEN )) && [[ "$dst" == /* && ! -L "$dst" && ! -L "${dst%/*}" ]] || return 1
    if [[ -e "$dst" ]]; then
        [[ -f "$dst" ]] || return 1
        if cmp -s -- "$src" "$dst" && [[ "$(stat -c %a "$dst")" == "$perm" ]]; then return 0; fi
        mkdir -p "$BACKUP${dst%/*}" && cp -p -- "$dst" "$BACKUP$dst" || return 1
    else
        printf '%s\n' "$dst" >> "$BACKUP/new-files" || return 1
    fi
    CHANGED+=("$dst")
    atomic_file "$src" "$dst" "$perm"
}
rollback() {
    local i dst mode before failed=0
    TX_OPEN=0
    warn "Undoing this change. Previous files are in $BACKUP."
    if (( ${#STARTED[@]} )); then systemctl stop "${STARTED[@]}" || failed=1; fi
    if (( ${#ENABLED[@]} )); then systemctl disable "${ENABLED[@]}" || failed=1; fi
    for ((i=${#CHANGED[@]}-1; i>=0; i--)); do
        dst=${CHANGED[i]}
        if [[ -f "$BACKUP$dst" ]]; then
            mode=$(stat -c %a "$BACKUP$dst") &&
                atomic_file "$BACKUP$dst" "$dst" "$mode" || failed=1
        else
            rm -f -- "$dst" || failed=1
        fi
    done
    for before in "${SYS_REVERT[@]}"; do sysctl -q -w "$before" || failed=1; done
    for dst in "${NEW_DIRS[@]}"; do rmdir -- "$dst" 2>/dev/null || :; done
    if (( TX_RELOAD )); then
        systemctl daemon-reload || failed=1
        if (( ${#DISABLED[@]} )); then systemctl enable "${DISABLED[@]}" || failed=1; fi
        if (( TX_RESTART && ${#RUNNING[@]} )); then
            systemctl restart "${RUNNING[@]}" || failed=1
        fi
    fi
    if (( failed )); then warn "Rollback incomplete. Inspect the backups and systemctl status now."; fi
}
finish() {
    local rc="$1"
    trap - EXIT
    trap '' HUP TERM INT
    if (( TX_OPEN )); then rollback; rc=1; fi
    if [[ -n "$WORK" && "$WORK" == "$RUN_DIR"/rtt-manager.* ]]; then rm -rf -- "$WORK"; fi
    if [[ -n "$BIN_TMP" && "$BIN_TMP" == "$INSTALL_DIR"/.rtt-binary.* ]]; then rm -rf -- "$BIN_TMP"; fi
    exit "$rc"
}
make_profile() {
    local sysver cap
    sysver=$(systemctl --version | awk 'NR==1 {print $2}')
    cap=$(cat /proc/sys/fs/nr_open 2>/dev/null) || cap=1048576
    [[ "$cap" =~ ^[0-9]+$ ]] && (( cap <= 1048576 )) || cap=1048576
    cat <<EOF
# Managed by rtt-manager
[Unit]
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
Restart=always
RestartSec=5s
TimeoutStopSec=25s
LimitNOFILE=$cap
EOF
    if [[ "$sysver" =~ ^[0-9]+$ ]] && (( sysver >= 254 )); then
        printf '%s\n' 'RestartSteps=4' 'RestartMaxDelaySec=30s'
    fi
}
stage_profile() {
    local d="$UNIT_DIR/$1.d" cfg="$UNIT_DIR/$1.d/$PROFILE"
    if [[ -L "$d" || -L "$cfg" ]]; then fail "Unexpected symlink in $d"; return 1; fi
    if [[ -e "$cfg" ]] && ! grep -Fxq '# Managed by rtt-manager' "$cfg" &&
       ! { grep -Fxq 'OOMScoreAdjust=-500' "$cfg" && grep -Fxq 'RestartSec=3' "$cfg" &&
           grep -Fxq 'TasksMax=infinity' "$cfg"; }; then
        fail "Foreign drop-in at $cfg. Leaving it unchanged."; return 1
    fi
    make_profile > "$WORK/profiles/$1" && grep -q '^LimitNOFILE=' "$WORK/profiles/$1"
}
stage_existing() {
    local u="$1" src="$UNIT_DIR/$1" path="$WORK/units/$1" secret extra drop
    local -a drops
    managed "$u" && validate_edit "$src" || { fail "Unsupported ExecStart in $u. Left intact."; return 1; }
    extra=$(prop "$u" DropInPaths) || return 1
    read -ra drops <<<"$extra"
    for drop in "${drops[@]}"; do
        if [[ ! -f "$drop" ]] || grep -Eq '^[[:space:]]*(ExecStart|EnvironmentFile)[[:space:]]*=' "$drop"; then
            fail "Inspect $drop before editing $u. It may override this configuration."; return 1
        fi
    done
    cp -- "$src" "$WORK/original/$u" && cp -- "$WORK/original/$u" "$path" && stage_profile "$u" || return 1
    secret=$(arg "$path" --password) || { fail "$u has no supported --password value."; return 1; }
    if [[ "$secret" == '${RTT_PASSWORD}' ]]; then
        [[ -f "$SECRET_DIR/$u.env" && ! -L "$SECRET_DIR/$u.env" ]] &&
            grep -Fxq "EnvironmentFile=$SECRET_DIR/$u.env" "$path" ||
            { fail "$u is missing its password file."; return 1; }
    else
        if [[ "$secret" == 123 ]]; then warn "$u uses the old public password. Rotate it on both hosts with option 20."; fi
        stage_password "$u" "$secret" || return 1
    fi
    for extra in --keep-ufw --keep-os-limit; do
        has_flag "$path" "$extra" || edit_option "$path" "$extra" "" || return 1
    done
    UNITS+=("$u")
}
stage_new() {
    local u="$1" role="$2" desc="$3" key="$4" path="$WORK/units/$1" state
    shift 4
    unit_name "$u" || return 1
    state=$(prop "$u" LoadState) || return 1
    if exists "$UNIT_DIR/$u" || exists "$UNIT_DIR/$u.d" || exists "$SECRET_DIR/$u.env" ||
       [[ "$state" != not-found ]]; then
        fail "$u or a related configuration already exists. It will not be overwritten."; return 1
    fi
    cat > "$path" <<EOF || return 1
[Unit]
Description=RTT $desc
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
WorkingDirectory=$INSTALL_DIR
ExecStart=$INSTALL_DIR/RTT --$role $* --keep-ufw --keep-os-limit
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    stage_password "$u" "$key" && validate_edit "$path" && stage_profile "$u" || return 1
    UNITS+=("$u")
    FRESH+=("$u")
}
# Use the actual unit state, independent of enabled-at-boot policy.
snapshot_active() {
    local u state pid n
    RUNNING=()
    for u do
        if ! exists "$UNIT_DIR/$u"; then continue; fi
        state=$(prop "$u" ActiveState) || return 1
        case "$state" in
            active)
                RUNNING+=("$u")
                if [[ "${STRICT_LINK:-0}" == 1 && "$(role_of "$UNIT_DIR/$u")" == kharej ]]; then
                    pid=$(pid_of "$u") && n=$(socket_evidence "$u" "$pid") || n=0
                    if (( n > 0 )); then PREV_LINK[$u]=1; fi
                fi ;;
            inactive|failed) say "$u is $state. Its start state will be preserved." ;;
            *) fail "$u is $state. Retry when the service has settled."; return 1 ;;
        esac
    done
}
publish_units() {
    local u
    if [[ -n "$BIN_TMP" ]]; then publish "$BIN_TMP/RTT" "$INSTALL_DIR/RTT" 700 || return 1; fi
    [[ ! -L "$SECRET_DIR" ]] && mkdir -p "$SECRET_DIR" && chmod 700 "$SECRET_DIR" || return 1
    for u in "${UNITS[@]}"; do
        if [[ -f "$WORK/secrets/$u.env" ]]; then
            publish "$WORK/secrets/$u.env" "$SECRET_DIR/$u.env" 600 || return 1
        fi
        if [[ -f "$WORK/units/$u" ]]; then
            publish "$WORK/units/$u" "$UNIT_DIR/$u" 644 || return 1
        fi
        if [[ -f "$WORK/profiles/$u" ]]; then
            if ! exists "$UNIT_DIR/$u.d"; then
                mkdir -m 755 "$UNIT_DIR/$u.d" || return 1
                NEW_DIRS+=("$UNIT_DIR/$u.d")
            fi
            publish "$WORK/profiles/$u" "$UNIT_DIR/$u.d/$PROFILE" 644 || return 1
        fi
    done
}
check_before_commit() {
    local u
    if (( ${#RUNNING[@]} || ${#FRESH[@]} )); then
        if [[ -z "$BIN_TMP" && ( ! -f "$INSTALL_DIR/RTT" || ! -x "$INSTALL_DIR/RTT" || -L "$INSTALL_DIR/RTT" ) ]]; then
            fail "No runnable RTT binary at $INSTALL_DIR/RTT. Existing services were left running."
            return 1
        fi
    fi
    for u in "${RUNNING[@]}"; do
        [[ "$(prop "$u" ActiveState)" == active ]] ||
            { fail "$u changed state while waiting. Please review and retry."; return 1; }
    done
    for u in "${FRESH[@]}"; do
        if exists "$UNIT_DIR/$u" || exists "$UNIT_DIR/$u.d" || exists "$SECRET_DIR/$u.env"; then
            fail "$u appeared while waiting. No changes applied."; return 1
        fi
    done
    for u in "${UNITS[@]}"; do
        if [[ -f "$WORK/original/$u" ]] && ! cmp -s -- "$WORK/original/$u" "$UNIT_DIR/$u"; then
            fail "$u was edited during preparation. Please review and retry."; return 1
        fi
    done
    if [[ -n "$BIN_TMP" && ${#FRESH[@]} -gt 0 ]] && exists "$INSTALL_DIR/RTT"; then
        fail "An RTT binary was installed during preparation. Please review and retry."; return 1
    fi
    if (( ${#KERNEL_PLAN[@]} )); then
        if [[ -f "$WORK/original/sysctl" ]]; then
            cmp -s -- "$WORK/original/sysctl" "$SYSCTL_FILE" ||
                { fail "The TCP policy changed during preparation."; return 1; }
        elif exists "$SYSCTL_FILE"; then
            fail "A new TCP policy appeared during preparation."; return 1
        fi
    fi
    return 0
}
# 0 = local socket evidence, 1 = local failure, 2 = running but unverified peer.
verify_group() {
    (( $# )) || return 0
    local u n pid role i rc=0
    local -A first=() waiting=()
    say "Checking service PIDs and sockets..."
    sleep 1
    for u do
        first[$u]=$(pid_of "$u") || { fail "$u has no live MainPID. See journalctl -u $u."; return 1; }
        waiting[$u]=1
    done
    sleep 5
    for ((i=0; i<7; i++)); do
        for u do
            pid=$(pid_of "$u") && [[ "$pid" == "${first[$u]}" ]] && systemctl is-active --quiet "$u" ||
                { fail "$u exited or changed PID during startup. Check option 10."; return 1; }
            [[ -n "${waiting[$u]:-}" ]] || continue
            n=$(socket_evidence "$u" "$pid") || n='?'
            if [[ "$n" =~ ^[1-9][0-9]*$ ]]; then
                role=$(role_of "$UNIT_DIR/$u")
                if [[ "$role" == iran ]]; then
                    say "$u: listener found. Verify forwarding through the peer."
                else
                    say "$u: $n TCP socket(s) to the configured peer."
                fi
                unset 'waiting[$u]'
            fi
        done
        (( ${#waiting[@]} )) || return 0
        if (( i < 6 )); then sleep 2; fi
    done
    for u in "${!waiting[@]}"; do
        if [[ "$(role_of "$UNIT_DIR/$u")" == iran ]]; then
            fail "$u has no verified local listener."; return 1
        elif [[ "${PREV_LINK[$u]:-}" == 1 ]]; then
            fail "$u lost its previously working peer connection."; return 1
        fi
        warn "$u is running but a peer TCP link is unconfirmed. Verify both ends with option 9."
        rc=2
    done
    return "$rc"
}
activate() {
    local rc=0
    TX_RELOAD=1
    systemctl daemon-reload || return 1
    if (( ${#FRESH[@]} )); then
        STARTED=("${FRESH[@]}")
        systemctl start "${FRESH[@]}" || return 1
    fi
    if (( ${#RUNNING[@]} )); then
        TX_RESTART=1
        systemctl try-restart "${RUNNING[@]}" || return 1
    fi
    verify_group "${RUNNING[@]}" "${FRESH[@]}" || rc=$?
    (( rc == 0 || rc == 2 )) || return 1
    if (( ${#FRESH[@]} )); then
        ENABLED=("${FRESH[@]}")
        systemctl enable "${FRESH[@]}" || return 1
    fi
    TX_OPEN=0
    if (( ${#RUNNING[@]} + ${#FRESH[@]} == 0 )); then
        say "Saved. All managed RTT units remain stopped. Start them explicitly when ready."
    else
        say "Saved. The data path still needs an end-to-end application test."
    fi
    return "$rc"
}

# Tune only values specifically set by the original installer. Do not load a
# whole sysctl file or overwrite unrelated policy, buffers or connection limits.
declare -a KERNEL_PLAN=()
plan_network() {
    local line key prev next current
    local -A old=([tcp_retries2]=8 [tcp_keepalive_probes]=5 [tcp_syn_retries]=3 [tcp_synack_retries]=3)
    local -A new=([tcp_retries2]=15 [tcp_keepalive_probes]=9 [tcp_syn_retries]=6 [tcp_synack_retries]=5)
    KERNEL_PLAN=()
    if ! exists "$SYSCTL_FILE"; then
        current=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null) || return 0
        if [[ "$current" == 0 ]] && confirm "Enable host-wide TCP path MTU probing on black-hole detection?"; then
            printf '%s\n' '# Managed by rtt-manager' 'net.ipv4.tcp_mtu_probing = 1' > "$WORK/sysctl" || return 1
            KERNEL_PLAN+=("tcp_mtu_probing 0 1")
        fi
        return 0
    fi
    if [[ -L "$SYSCTL_FILE" ]] || ! grep -Fxq '# RTT tunnel stability profile (v5.3) - generated by the RTT installer' "$SYSCTL_FILE"; then
        say "Leaving existing sysctl policy unchanged."
        return 0
    fi
    cp -- "$SYSCTL_FILE" "$WORK/original/sysctl" || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^net\.ipv4\.(tcp_retries2|tcp_keepalive_probes|tcp_syn_retries|tcp_synack_retries)[[:space:]]*=[[:space:]]*([0-9]+)$ ]]; then
            key=${BASH_REMATCH[1]}; prev=${BASH_REMATCH[2]}; next=${new[$key]}
            current=$(sysctl -n "net.ipv4.$key" 2>/dev/null) || current=unknown
            if [[ "$prev" == "${old[$key]}" && ( "$current" == "$prev" || "$current" == "$next" ) ]]; then
                line="net.ipv4.$key = $next"
                KERNEL_PLAN+=("$key $prev $next")
            fi
        fi
        printf '%s\n' "$line" || return 1
    done < "$WORK/original/sysctl" > "$WORK/sysctl" || return 1
    if (( ${#KERNEL_PLAN[@]} )); then
        say "Proposed host-wide changes to v5.3 values (name, old, new):"
        printf '  %s\n' "${KERNEL_PLAN[@]}"
        if ! confirm "Apply these TCP retry changes?"; then KERNEL_PLAN=(); fi
    fi
}
apply_network() {
    local item key prev next current
    (( ${#KERNEL_PLAN[@]} )) || return 0
    publish "$WORK/sysctl" "$SYSCTL_FILE" 644 || return 1
    for item in "${KERNEL_PLAN[@]}"; do
        read -r key prev next <<<"$item"
        key="net.ipv4.$key"
        current=$(sysctl -n "$key" 2>/dev/null) || current=unknown
        [[ "$current" == "$next" ]] && continue
        if [[ "$current" != "$prev" ]]; then fail "$key changed during setup."; return 1; fi
        if sysctl -q -w "$key=$next"; then
            SYS_REVERT+=("$key=$prev")
        else
            warn "Could not apply $key. It has only been saved on disk. Check host permissions."
        fi
    done
    return 0
}
mss_status() {
    local tool count rules mss
    for tool in iptables ip6tables; do
        has "$tool" || continue
        if [[ "$tool" == iptables ]]; then mss=1340; else mss=1220; fi
        rules=$(timeout 6 "$tool" -w -t mangle -S 2>/dev/null) || { warn "Could not read $tool mangle rules."; continue; }
        count=$(awk -v m="$mss" '/-j TCPMSS/ && $0 ~ ("--set-mss "m"([[:space:]]|$)"){n++} END{print n+0}' <<<"$rules")
        say "$tool: $count rules with MSS $mss (legacy profile)."
    done
}
legacy_mss() {
    local unit="$UNIT_DIR/rtt-mss-clamp.service" old="$SBIN_DIR/rtt-mss-clamp.sh"
    [[ -f "$unit" && -x "$old" && ! -L "$unit" && ! -L "$old" ]] || return 0
    grep -Fxq "ExecStart=$old" "$unit" && grep -Fxq 'MSS=1340' "$old" || return 0
    if confirm "Reapply the existing host-wide v5.3 MSS rules once? This includes other TCP services."; then
        systemctl restart rtt-mss-clamp.service || return 1
        mss_status
    fi
}
installed_list() {
    mapfile -t SELECTED < <(list_units)
    (( ${#SELECTED[@]} )) || { fail "No supported RTT unit found. Run option 1 or 11 for a new tunnel."; return 1; }
    printf '  %s\n' "${SELECTED[@]}"
}
apply_profile() {
    local u
    cleanup_legacy && installed_list || return 1
    for u in "${SELECTED[@]}"; do stage_profile "$u" || return 1; done
    plan_network && check_before_commit && tx_begin && publish_units && apply_network || return 1
    TX_RELOAD=1
    systemctl daemon-reload || return 1
    TX_OPEN=0
    say "Service policy reloaded without restarting RTT. Process limits take effect at next start."
    legacy_mss
}
adjust_units() {
    local action="$1" u path value='' mode=set opt='--connection-age' old
    if [[ "$action" == migrate ]]; then cleanup_legacy || return 1; fi
    installed_list || return 1
    case "$action" in
        migrate)
            plan_network || return 1
            if supports_age; then
                value="$CONN_AGE"
                say "Setting --connection-age:$value on managed units. Use option 22 for another value."
            else
                opt=''
                warn "Cannot confirm connection-age support. Existing values will be left intact."
            fi ;;
        age)
            prompt "Connection age, seconds (default $CONN_AGE, 0 removes the flag): " v_age \
                "Enter 0 or a whole number >= 60." "$CONN_AGE" || return 1
            value="$REPLY_VALUE"
            if [[ "$value" == 0 ]]; then mode=remove
            elif ! supports_age; then fail "This RTT version does not advertise connection-age support."; return 1; fi ;;
        password)
            opt=--password
            read_secret || return 1
            value="$REPLY_VALUE"; REPLY_VALUE='' ;;
        sni)
            opt=--sni
            prompt "New SNI: " v_sni "Enter a domain such as example.org." || return 1
            value="$REPLY_VALUE"; check_dns "$value" ;;
        ip)
            opt=--iran-ip
            prompt "Iran IP or hostname: " v_host "Invalid IPv4, IPv6 or hostname." || return 1
            value=$(unbracket "$REPLY_VALUE")
            if [[ "$value" == *:* ]]; then ipv6_ready || return 1; fi
            STRICT_LINK=1 ;;
        *) return 1 ;;
    esac
    for u in "${SELECTED[@]}"; do
        path="$WORK/units/$u"
        if [[ "$action" == ip && "$(role_of "$UNIT_DIR/$u")" != kharej ]]; then continue; fi
        stage_existing "$u" || return 1
        if [[ "$action" == migrate ]]; then
            old=$(arg "$path" --terminate) || old=''
            if [[ "$old" == 24 ]] && confirm "Remove the old --terminate:24 setting from $u?"; then
                edit_option "$path" --terminate '' remove || return 1
            fi
        fi
        if [[ "$action" == password ]]; then
            stage_password "$u" "$value" || return 1
        elif [[ -n "$opt" ]]; then
            edit_option "$path" "$opt" "$value" "$mode" || return 1
            if [[ "$action" == ip && "$value" != *:* ]] && has_flag "$path" --ipv6; then
                edit_option "$path" --ipv6 '' remove || return 1
            elif [[ "$action" == ip && "$value" == *:* ]] && advertises_ipv6; then
                edit_option "$path" --ipv6 '' || return 1
            fi
        fi
        validate_edit "$path" || return 1
        say "Prepared $u (connection-age: $(arg "$path" --connection-age || say 'binary default'))."
    done
    (( ${#UNITS[@]} )) || { fail "No matching RTT services."; return 1; }
    snapshot_active "${UNITS[@]}" && check_existing_risks "${RUNNING[@]}" || return 1
    if [[ "$action" == ip ]]; then
        confirm "Apply this address to all listed Kharej units and restart the active ones?" || return 1
    else
        sync_start || return 1
    fi
    check_before_commit && tx_begin && publish_units && apply_network && activate
}

# Standard Linux tools. No downloaded shell script is executed.
install_packages() {
    if has apt-get; then
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
    elif has dnf; then dnf install -y "$@"
    elif has yum; then yum install -y "$@"
    else fail "Install these packages manually: $*"; fi
}
dependencies() {
    local tool pkg
    local -a missing=()
    for tool do
        has "$tool" && continue
        pkg=$tool
        case "$tool" in
            ss) if has apt-get; then pkg=iproute2; else pkg=iproute; fi ;;
            sysctl) if has apt-get; then pkg=procps; else pkg=procps-ng; fi ;;
            flock) pkg=util-linux ;;
        esac
        missing+=("$pkg")
    done
    if (( ${#missing[@]} )); then
        confirm "Install missing packages (${missing[*]})?" && install_packages "${missing[@]}" || return 1
    fi
    for tool do has "$tool" || { fail "Required command missing: $tool."; return 1; }; done
}
fetch() {
    curl -q --proto '=https' --proto-redir '=https' -fLsS --connect-timeout 10 \
        --max-time 60 --max-filesize 67108864 --retry 2 -o "$2" "$1"
}
release_info() {
    local meta="$WORK/release.json" data
    case "$(uname -m)" in
        x86_64) ARCH=amd64 ;;
        aarch64|arm64) ARCH=arm64 ;;
        *) fail "No supported RTT release for $(uname -m)."; return 1 ;;
    esac
    EXPECTED_HASH=''
    if fetch "$API" "$meta"; then
        data=$(python3 -I - "$meta" "$ARCH" <<'PY'
import json,re,sys
x=json.load(open(sys.argv[1]))
v=x["tag_name"].lstrip("vV")
if not re.fullmatch(r"\d+\.\d+(?:\.\d+)?",v):
    sys.exit(1)
name="v%s_linux_%s.zip"%(v,sys.argv[2])
for a in x["assets"]:
    if a["name"]==name:
        print(v,a.get("digest") or "-")
        break
else:
    sys.exit(1)
PY
        ) || { fail "Unexpected release metadata or missing ZIP asset."; return 1; }
        read -r RELEASE EXPECTED_HASH <<<"$data"
    else
        warn "GitHub API unavailable. Falling back to the documented V$RELEASE package."
    fi
    [[ "$RELEASE" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]
}
stage_binary() {
    local url="$REPO/releases/download/V$RELEASE/v${RELEASE}_linux_$ARCH.zip"
    local zip="$WORK/release.zip" digest version
    say "Fetching RTT $RELEASE ($ARCH). Running tunnels are untouched."
    fetch "$url" "$zip" || return 1
    digest=$(sha256sum "$zip") || return 1
    digest=${digest%% *}
    if [[ -n "${RTT_SHA256:-}" && "$digest" != "$RTT_SHA256" ]]; then
        fail "The pinned ZIP SHA-256 does not match."; return 1
    fi
    if [[ -n "$EXPECTED_HASH" && "$EXPECTED_HASH" != - ]]; then
        [[ "$EXPECTED_HASH" == "sha256:$digest" ]] || { fail "Release digest mismatch."; return 1; }
    elif [[ -z "${RTT_SHA256:-}" ]]; then
        warn "No published digest found. ZIP SHA-256: $digest"
        confirm "Trust this download from the upstream GitHub release?" || return 1
    fi
    # /run may be mounted noexec. Test the candidate on the target filesystem.
    BIN_TMP=$(mktemp -d "$INSTALL_DIR/.rtt-binary.XXXXXXXX") || return 1
    python3 -I - "$zip" "$BIN_TMP/RTT" "$ARCH" <<'PY' || return 1
import sys,zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    entries=[i for i in z.infolist() if i.filename in ("RTT","./RTT")]
    if len(entries)!=1 or not 64<=entries[0].file_size<=128*1024*1024:
        sys.exit("Unexpected RTT archive layout")
    b=z.read(entries[0])
    if b[:6]!=b"\x7fELF\x02\x01" or int.from_bytes(b[18:20],"little")!={"amd64":62,"arm64":183}[sys.argv[3]]:
        sys.exit("Wrong architecture or invalid ELF header")
    with open(sys.argv[2],"xb") as f:
        f.write(b)
PY
    chmod 700 "$BIN_TMP/RTT" || return 1
    version=$(rtt_version "$BIN_TMP/RTT") && [[ "$version" == "$RELEASE" || "$version" == "$RELEASE.0" ]] ||
        { fail "Candidate failed its version check. Installed binary was left intact."; return 1; }
}
ensure_binary() {
    if exists "$INSTALL_DIR/RTT"; then
        rtt_version >/dev/null || { fail "Cannot verify the installed $INSTALL_DIR/RTT. Check the trusted binary and permissions."; return 1; }
        return 0
    fi
    dependencies curl python3 && release_info && stage_binary
}
update_binary() {
    local current
    dependencies curl python3 ss && release_info || return 1
    current=$(rtt_version) || { fail "No recognized installation. Use the install menu first."; return 1; }
    if ! version_gt "$RELEASE" "$current"; then say "Installed $current. No newer release selected."; return 0; fi
    confirm "Stage RTT $RELEASE to replace $current?" && stage_binary || return 1
    mapfile -t UNITS < <(list_units)
    STRICT_LINK=1
    snapshot_active "${UNITS[@]}" && check_existing_risks "${RUNNING[@]}" || return 1
    confirm "Replace the binary and restart only active managed services?" || return 1
    check_before_commit && tx_begin && publish "$BIN_TMP/RTT" "$INSTALL_DIR/RTT" 700 && activate
}

ipv6_ready() {
    local f=/etc/sysctl.d/99-zz-rtt-ipv6.conf prev
    prev=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null) || { fail "IPv6 unavailable."; return 1; }
    if [[ "$prev" == 1 ]]; then
        confirm "IPv6 is disabled. Enable IPv6 now and at boot on this host?" || return 1
        if exists "$f" && ! grep -Fxq 'net.ipv6.conf.all.disable_ipv6 = 0' "$f"; then
            fail "Inspect $f first."; return 1
        fi
        printf '%s\n' 'net.ipv6.conf.all.disable_ipv6 = 0' 'net.ipv6.conf.default.disable_ipv6 = 0' > "$WORK/ipv6" &&
            sysctl -q -p "$WORK/ipv6" && atomic_file "$WORK/ipv6" "$f" 644 || return 1
    fi
    if ! ip -6 -o addr show scope global 2>/dev/null | grep -q 'inet6'; then
        warn "No global IPv6 address found. Check IPv6 configuration and routing."
    fi
}
read_role() {
    local n
    read -r -p "Server role: 1) Iran  2) Kharej: " n || return 1
    case "$n" in
        1) ROLE=iran ;;
        2) ROLE=kharej ;;
        *) fail "Invalid server role."; return 1 ;;
    esac
}
select_range() {
    local safe
    safe=$(safe_range "${SSH_PORTS[@]}") || { fail "SSH occupies 443. Use manual ports."; return 1; }
    say "Use a TCP port range containing 443 and excluding SSH (${SSH_PORTS[*]})."
    prompt "Forward range [$safe]: " v_range "Example: 400-9000 (minimum port 23)." "$safe" || return 1
    RANGE="$REPLY_VALUE"
    covers "$RANGE" 443 && ! covers "$RANGE" "${SSH_PORTS[@]}" ||
        { fail "Range would intercept SSH or exclude 443."; return 1; }
    RANGE="$((10#${RANGE%-*}))-$((10#${RANGE#*-}))"
    check_overlap "$RANGE" && check_listener_free 443 || return 1
    warn "All matching inbound ports in $RANGE may be redirected, including ports used by other applications."
    nat_notice || return 1
}
ask_port_list() {
    local input
    say "Enter Iran ports 23-65535, e.g. 443,2087,8443."
    if [[ "$ROLE" == kharej ]]; then say "Mappings are also supported, e.g. 8443:2087 (Iran:target)."; fi
    while :; do
        read -r -p "Port list: " input || return 1
        parse_ports "$input" "$ROLE" && return 0
        warn "Invalid or conflicting mappings. Only Kharej accepts Iran:target."
    done
}
# Explicitly opt in to adding firewall rules. Never reload or disable the firewall.
offer_firewall() {
    local port frontend='' bad=0
    if has firewall-cmd && systemctl is-active --quiet firewalld; then frontend=firewalld
    elif has ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then frontend=ufw
    fi
    say "Verify incoming TCP access for ${*}, including the provider firewall."
    [[ -n "$frontend" ]] || return 0
    confirm "Open TCP ${*} to all sources using $frontend? Rules persist until you remove them." || return 0
    for port do
        if [[ "$frontend" == ufw ]]; then
            ufw allow "${port/-/:}/tcp" || bad=1
        else
            firewall-cmd --add-port="$port/tcp" && firewall-cmd --permanent --add-port="$port/tcp" || bad=1
        fi
    done
    if (( bad )); then warn "Some firewall changes failed. Review them manually."; return 2; fi
}
stage_manual() {
    local u="$1" key="$2" item opt val path="$WORK/units/$1"
    shift 2
    if ! exists "$UNIT_DIR/$u"; then
        stage_new "$u" "$ROLE" "manual ($PROTO, $ROLE)" "$key" "$@"
        return
    fi
    managed "$u" && [[ "$(role_of "$UNIT_DIR/$u")" == "$ROLE" ]] ||
        { fail "Cannot overwrite $u (different role or owner)."; return 1; }
    confirm "Change existing manual unit $u? Its active/stopped state will be preserved." || return 1
    stage_existing "$u" && stage_password "$u" "$key" || return 1
    for opt in --noise --ipv6 --connection-age; do edit_option "$path" "$opt" '' remove || return 1; done
    for item do
        opt=${item%%:*}; val=''
        [[ "$item" == *:* ]] && val=${item#*:}
        edit_option "$path" "$opt" "$val" || return 1
    done
    validate_edit "$path"
}
install_tunnel() {
    local preset="$1" mode=1 n sni key server='' target=127.0.0.1 ratio peer pair p to u rc=0
    local -a common=() allowed=() peers=()
    local -A seen=()
    dependencies python3 ss sysctl lsof || return 1
    if [[ "$preset" != lb ]]; then
        read -r -p "1) Multiport (includes 443)  2) Manual ports  [1]: " mode || return 1
        mode=${mode:-1}
        [[ "$mode" == 1 || "$mode" == 2 ]] || { fail "Invalid mode."; return 1; }
    fi
    read -r -p "Tunnel IP family: 1) IPv4  2) IPv6  [1]: " n || return 1
    case "${n:-1}" in
        1) PROTO=IPv4 ;;
        2) PROTO=IPv6; ipv6_ready || return 1 ;;
        *) fail "Invalid IP family."; return 1 ;;
    esac
    read_role || return 1
    if [[ "$preset" == default ]]; then
        sni="$DEFAULT_SNI"
    else
        prompt "SNI [sheypoor.com]: " v_sni "Enter a plain domain name." sheypoor.com || return 1
        sni="$REPLY_VALUE"
    fi
    say "Both peers need the same SNI ($sni), password and connection-age."
    read_secret || return 1
    key=$REPLY_VALUE; REPLY_VALUE=''
    check_dns "$sni"
    common=("--sni:$sni")
    if [[ "$ROLE" == kharej ]]; then
        if [[ "$PROTO" == IPv6 ]]; then
            prompt "Iran IPv6: " v_ipv6 "Invalid IPv6." || return 1
        else
            prompt "Iran IPv4 or hostname: " v_host4 "Invalid IPv4 or hostname." || return 1
        fi
        server=$(unbracket "$REPLY_VALUE")
        if [[ "$preset" != default ]]; then
            prompt "Target IP or hostname [127.0.0.1]: " v_host "Invalid target." 127.0.0.1 || return 1
            target=$(unbracket "$REPLY_VALUE")
        fi
        common+=("--iran-ip:$server" "--toip:$target")
    else
        get_ssh_ports || return 1
        if [[ "$mode" == 1 ]]; then dependencies iptables && select_range || return 1; fi
        if [[ "$preset" != default ]] && confirm "Use the existing optional upload ratio setting?"; then
            prompt "Upload ratio (1 = off): " v_ratio "Enter a positive integer." || return 1
            ratio="$REPLY_VALUE"
            if (( ratio > 1 )); then common+=("--noise:$((ratio-1))"); fi
        fi
        if [[ "$preset" == lb ]]; then
            while :; do
                read -r -p "Peer IP address ('done' to finish): " peer || return 1
                [[ "$peer" == done ]] && break
                v_ipv4 "$peer" || v_ipv6 "$peer" || { warn "Invalid IP."; continue; }
                peer=$(unbracket "$peer")
                [[ -n "${seen[$peer]:-}" ]] && continue
                peers+=("--peer:$peer"); seen[$peer]=1
            done
            (( ${#peers[@]} )) || { fail "No peers configured."; return 1; }
            common+=("${peers[@]}")
        fi
    fi
    if [[ "$mode" == 2 ]]; then ask_port_list || return 1; fi
    ensure_binary || return 1
    if [[ "$PROTO" == IPv6 ]] && advertises_ipv6; then common+=(--ipv6); fi
    if supports_age; then
        common+=("--connection-age:$CONN_AGE")
    else
        warn "connection-age support unverified. It will be omitted. Match the other side."
    fi
    if [[ "$mode" == 1 ]]; then
        u=tunnel.service
        [[ "$preset" == lb ]] && u=lbtunnel.service
        if [[ "$ROLE" == iran ]]; then
            common+=("--lport:$RANGE"); allowed+=("$RANGE")
        else
            common+=(--iran-port:443 --toport:multiport)
        fi
        stage_new "$u" "$ROLE" "$preset multiport ($PROTO, $ROLE)" "$key" "${common[@]}" || return 1
    else
        for pair in "${PORT_PAIRS[@]}"; do
            p=${pair%:*}; to=${pair#*:}; u="rtt-port-$p.service"
            if [[ "$ROLE" == iran ]]; then
                if covers "$p" "${SSH_PORTS[@]}"; then fail "$p is reserved for SSH."; return 1; fi
                check_overlap "$p" "$u" || return 1
                if ! managed "$u"; then check_listener_free "$p" || return 1; fi
                stage_manual "$u" "$key" "--lport:$p" "${common[@]}" || return 1
                allowed+=("$p")
            else
                stage_manual "$u" "$key" "--iran-port:$p" "--toport:$to" "${common[@]}" || return 1
            fi
        done
    fi
    say "Prepared ${UNITS[*]}. UFW configuration is retained."
    snapshot_active "${UNITS[@]}" || return 1
    sync_start && cleanup_legacy && check_before_commit && tx_begin && publish_units || return 1
    activate || rc=$?
    (( rc == 0 || rc == 2 )) || return 1
    if [[ "$ROLE" == iran ]]; then offer_firewall "${allowed[@]}" || rc=2; fi
    return "$rc"
}

status() {
    local u found=0 state enabled
    while IFS= read -r u; do
        found=1
        state=$(prop "$u" ActiveState) || state=unknown
        enabled=$(systemctl is-enabled "$u" 2>/dev/null) || :
        printf '%-32s %-7s process=%-12s boot=%s\n' "$u" "$(role_of "$UNIT_DIR/$u")" "$state" "${enabled:-unknown}"
    done < <(list_units)
    if (( ! found )); then say "No managed units."; fi
}
logs_for() {
    journalctl -u "$1" -n "$2" --no-pager -o short-iso 2>/dev/null |
        redact | sed -E '/[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]/c\    [line containing password omitted]' | cut -c1-240
}
show_logs() {
    local u
    installed_list || return 1
    for u in "${SELECTED[@]}"; do
        say "---- $u ----"
        logs_for "$u" 60 || warn "Journal not available."
    done
}
diagnose() {
    local u path role pid n h p v sni key state
    say "RTT diagnostic snapshot $(date -Is)"
    v=$(rtt_version) || v=unknown
    say "RTT version: $v"
    status
    installed_list || return 1
    for u in "${SELECTED[@]}"; do
        path="$UNIT_DIR/$u"; role=$(role_of "$path")
        say ""; say "---- $u ($role) ----"
        systemctl show "$u" -p MainPID -p NRestarts -p Result -p ExecMainStatus \
            -p ActiveEnterTimestamp -p ExecMainStartTimestamp -p Restart -p RestartUSec -p NeedDaemonReload || :
        say "connection-age: $(arg "$path" --connection-age || say 'binary default')"
        if arg "$path" --terminate >/dev/null; then warn "Explicit --terminate setting in $u. Review it for periodic exits."; fi
        if [[ "$(arg "$path" --password)" == 123 ]]; then warn "Legacy default password. Change it on both hosts (20)."; fi
        sni=$(arg "$path" --sni) || sni=''
        if v_sni "$sni"; then check_dns "$sni"; else warn "Missing or non-standard SNI."; fi
        pid=$(pid_of "$u") || pid=''
        n=unknown
        if [[ -n "$pid" ]]; then
            say "Uptime: $(ps -o etime= -p "$pid" 2>/dev/null)   File descriptors: $(ls -1 "/proc/$pid/fd" 2>/dev/null | wc -l)"
            n=$(socket_evidence "$u" "$pid") || n=unknown
        fi
        if [[ "$role" == iran ]]; then
            p=$(arg "$path" --lport) || p=unknown
            say "Configured ports: $p / matching process listeners: $n"
            if [[ "$p" == *-* ]]; then
                say "Multiport listener count includes internal ports. Test a forwarded port from a client."
                if ! has_flag "$path" --keep-iptables; then warn "Review existing NAT rules before stopping or restarting $u."; fi
            fi
        else
            h=$(arg "$path" --iran-ip) || h=''
            h=$(unbracket "$h")
            p=$(arg "$path" --iran-port) || p=443
            say "Iran peer: $h  TCP port: $p  Established sockets to this peer: $n"
            say "Target: $(arg "$path" --toip || say unknown)  Port: $(arg "$path" --toport || say unknown)"
            if [[ "$n" == 0 ]] && v_host "$h" && v_port "$p"; then
                if tcp_probe "$h" "$p"; then
                    say "TCP is reachable. Compare RTT versions, password, SNI, mode and connection-age."
                else
                    warn "A TCP connection to the configured endpoint failed. Check route, DNS, Iran listener and firewall."
                fi
            fi
        fi
        if [[ "$n" == unknown ]]; then warn "Socket state unavailable or process stopped."; fi
        logs_for "$u" 10 || warn "Journal not available."
    done
    say ""; say "---- Host TCP settings ----"
    for key in tcp_retries2 tcp_syn_retries tcp_synack_retries tcp_mtu_probing tcp_keepalive_time tcp_keepalive_intvl tcp_keepalive_probes tcp_congestion_control; do
        state=$(sysctl -n "net.ipv4.$key" 2>/dev/null) || state=unknown
        say "$key=$state"
    done
    if [[ -r /proc/sys/net/netfilter/nf_conntrack_count ]]; then
        say "Conntrack: $(sysctl -n net.netfilter.nf_conntrack_count) / $(sysctl -n net.netfilter.nf_conntrack_max)"
    fi
    if [[ -f "$UNIT_DIR/rtt-mss-clamp.service" ]]; then mss_status; fi
    say "These are snapshots. A running PID or a TCP handshake alone does not confirm application traffic."
    say "Compare both hosts around the time of a drop. Review logs and remove sensitive details before sharing."
}
select_group() {
    local u
    TARGETS=()
    while IFS= read -r u; do
        case "$1/$u" in
            tunnel/tunnel.service|tunnel/rtt-port-*.service|lb/lbtunnel.service) TARGETS+=("$u") ;;
        esac
    done < <(list_units)
    (( ${#TARGETS[@]} )) || { fail "No matching RTT units."; return 1; }
}
control_group() {
    local ACTION="$1" rc=0
    select_group "$2" && check_existing_risks "${TARGETS[@]}" || return 1
    systemctl "$ACTION" "${TARGETS[@]}" || return 1
    if [[ "$ACTION" == start ]]; then verify_group "${TARGETS[@]}" || rc=$?; fi
    status
    return "$rc"
}
uninstall_group() {
    local ACTION=remove u file pick i cfg
    local -a files=()
    select_group "$1" || return 1
    if (( ${#TARGETS[@]} > 1 )); then
        for ((i=0;i<${#TARGETS[@]};i++)); do say "$((i+1))) ${TARGETS[i]}"; done
        read -r -p "Select a number, or a for all: " pick || return 1
        if [[ "$pick" != [Aa] ]]; then
            [[ "$pick" =~ ^[0-9]{1,5}$ ]] && (( 10#$pick >= 1 && 10#$pick <= ${#TARGETS[@]} )) ||
                { fail "Invalid choice."; return 1; }
            TARGETS=("${TARGETS[10#$pick-1]}")
        fi
    fi
    confirm "Stop, disable and remove ${TARGETS[*]}? Shared binary and firewall rules will remain." || return 1
    check_existing_risks "${TARGETS[@]}" && cleanup_legacy || return 1
    for u in "${TARGETS[@]}"; do
        managed "$u" || return 1
        files+=("$UNIT_DIR/$u")
        cfg="$UNIT_DIR/$u.d/$PROFILE"
        if [[ -f "$cfg" ]] && { grep -Fxq '# Managed by rtt-manager' "$cfg" ||
            { grep -Fxq 'OOMScoreAdjust=-500' "$cfg" && grep -Fxq 'TasksMax=infinity' "$cfg"; }; }; then
            files+=("$cfg")
        fi
        if grep -Fxq "EnvironmentFile=$SECRET_DIR/$u.env" "$UNIT_DIR/$u" && exists "$SECRET_DIR/$u.env"; then
            files+=("$SECRET_DIR/$u.env")
        fi
    done
    tx_begin || return 1
    for file in "${files[@]}"; do
        [[ -f "$file" && ! -L "$file" && ! -L "${file%/*}" ]] &&
            mkdir -p "$BACKUP${file%/*}" && cp -p -- "$file" "$BACKUP$file" || return 1
    done
    snapshot_active "${TARGETS[@]}" || return 1
    for u in "${TARGETS[@]}"; do
        if [[ "$(systemctl is-enabled "$u" 2>/dev/null)" == enabled ]]; then DISABLED+=("$u"); fi
    done
    TX_RELOAD=1
    TX_RESTART=1
    systemctl stop "${TARGETS[@]}" && systemctl disable "${TARGETS[@]}" || return 1
    for file in "${files[@]}"; do
        CHANGED+=("$file")
        rm -f -- "$file" || return 1
    done
    systemctl daemon-reload || return 1
    TX_OPEN=0
    for u in "${TARGETS[@]}"; do rmdir -- "$UNIT_DIR/$u.d" 2>/dev/null || :; done
    say "Removed ${TARGETS[*]}. Review any remaining NAT and firewall rules. No firewall tables were flushed by this manager."
}

usage() {
    cat <<'HELP'
RTT manager 6.0 | Linux + systemd
  sudo bash rtt-stable.sh                 interactive menu
  sudo bash rtt-stable.sh --diagnose      one-time diagnostics (menu 9)
  sudo bash rtt-stable.sh --cleanup-legacy  remove only the v5.3 timer and helper
  sudo bash rtt-stable.sh --migrate       coordinated migration (menu 8)
  sudo bash rtt-stable.sh --profile       policy only, no RTT restart (menu 18)
  bash rtt-stable.sh --self-test          offline checks, no root or services
  bash rtt-stable.sh --help

Migration keeps your ports, peer, SNI and password. Review the proposed host TCP
settings first. Option 8 sets age 4800 on supported versions, then restarts only
active units after Enter. Run on both peers. To use a different age, choose 18
then 22. Options 8 and 18 retire the old timer even if you later cancel tuning.
Exit 0 = completed, 1 = cancelled/error, 2 = running but further checks needed.
HELP
}
menu() {
    say "RTT manager 6.0    Binary: $(rtt_version || say 'not detected')"
    status
    cat <<'MENU'

  1  Install default tunnel             11  Install advanced tunnel
  2  Uninstall tunnel(s)                 6  Install load balancer
  3  Start tunnel(s)                     7  Uninstall load balancer
  4  Stop tunnel(s)                     12  Start load balancer
  5  Process status                     13  Stop load balancer

  8  Migrate existing RTT and synchronize active tunnels
  9  Diagnose connection                10  Recent RTT logs
 18  Apply service/TCP policy without restarting RTT
 19  Change SNI                         20  Change shared password
 21  Change Iran address (Kharej)       22  Set/remove connection-age
 27  Update the RTT binary              28  Install HAProxy
  0  Exit
MENU
}
self_test() {
    local count=0 cmd
    local -a good=('v_ipv4 192.0.2.1' 'v_ipv6 2001:db8::1' 'v_sni test.example'
        'v_port 65535' 'v_age 4800' 'v_age 0' 'v_range 23-65535' 'v_pass abC_9!z' 'covers 23-900 443')
    local -a bad=('v_ipv4 127.0.0.256' 'v_host 999.0.0.1' 'v_ipv6 2001:::1' 'v_sni x..net'
        'v_port 65536' 'v_port 0' 'v_age 59' 'v_range 65535-23' 'v_pass abc%1' 'safe_range 443' 'covers 23-900 22')
    local -a args
    for cmd in "${good[@]}"; do
        read -ra args <<<"$cmd"
        "${args[@]}" || { fail "Self-test failed: $cmd"; return 1; }
        ((count+=1))
    done
    for cmd in "${bad[@]}"; do
        read -ra args <<<"$cmd"
        if "${args[@]}" >/dev/null; then fail "Self-test accepted: $cmd"; return 1; fi
        ((count+=1))
    done
    [[ "$(safe_range 22 80 2222 50222)" == 81-2221 ]] &&
        parse_ports '00443, 443, 8443:2087' kharej && [[ "${PORT_PAIRS[*]}" == '443:443 8443:2087' ]] &&
        ! parse_ports '443:80,0443:8080' kharej && ! parse_ports '443,' iran &&
        ! parse_ports '8443:2087' iran && ! parse_ports '022' iran &&
        [[ "$(say 'RTT --password:secret' | redact)" == 'RTT --password:********' ]] ||
        { fail "Port or redaction test failed."; return 1; }
    say "$((count+7)) offline checks passed."
}
main() {
    set +x
    set -o pipefail
    umask 077
    export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    local choice="${1-}"
    if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3) )); then
        fail "Bash 4.3 or later is required."; return 1
    fi
    case "$choice" in
        --help|-h) usage; return ;;
        --self-test) self_test; return ;;
        --diagnose) choice=9 ;;
        --migrate) choice=8 ;;
        --profile) choice=18 ;;
        --cleanup-legacy|'') ;;
        *) fail "Unknown option. See --help."; return 1 ;;
    esac
    (( EUID == 0 )) || { fail "Run as root, for example: sudo bash rtt-stable.sh"; return 1; }
    has systemctl && [[ -d /run/systemd/system ]] || { fail "A booted systemd host is required."; return 1; }
    if [[ -z "$choice" ]]; then menu; read -r -p "Choose: " choice || return 1; fi
    case "$choice" in
        0) return 0 ;;
        5) status; return ;;
        9) diagnose; return ;;
        10) show_logs; return ;;
        28) install_packages haproxy; return ;;
        1|2|3|4|6|7|8|11|12|13|18|19|20|21|22|27|--cleanup-legacy) ;;
        *) fail "Invalid choice."; return 1 ;;
    esac
    dependencies flock && open_work || return 1
    case "$choice" in 3|4|12|13|19|20|21|22|27) cleanup_legacy || return 1 ;; esac
    case "$choice" in
        --cleanup-legacy) cleanup_legacy; return ;;
        2) uninstall_group tunnel; return ;;
        7) uninstall_group lb; return ;;
        4) control_group stop tunnel; return ;;
        13) control_group stop lb; return ;;
        18) dependencies sysctl && apply_profile; return ;;
    esac
    dependencies ss python3 || return 1
    case "$choice" in
        1) install_tunnel default ;;
        3) control_group start tunnel ;;
        6) install_tunnel lb ;;
        8) dependencies sysctl && adjust_units migrate ;;
        11) install_tunnel advanced ;;
        12) control_group start lb ;;
        19) adjust_units sni ;;
        20) adjust_units password ;;
        21) adjust_units ip ;;
        22) adjust_units age ;;
        27) update_binary ;;
    esac
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
    result=$?
    if (( result == 1 )); then warn "Action did not complete. Check the messages above."; fi
    exit "$result"
fi
