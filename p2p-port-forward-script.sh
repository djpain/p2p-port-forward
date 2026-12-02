#!/bin/bash

# Run a copy per client. Both copies can use the same WireGuard interface.
CLIENT_TYPE="${CLIENT_TYPE:-qbittorrent}"               # qbittorrent or transmission
CONTAINER="${CONTAINER:-$CLIENT_TYPE}"                   # exact Docker container name
if [[ "$CLIENT_TYPE" == transmission ]]; then
    LISTENING_PORT="${LISTENING_PORT:-51413}"            # distinct fixed NAT-PMP internal port
    WEBUI_PORT="${WEBUI_PORT:-9091}"                     # inside the container
else
    LISTENING_PORT="${LISTENING_PORT:-6881}"
    WEBUI_PORT="${WEBUI_PORT:-8080}"
fi
WGINTERFACE="${WGINTERFACE:-wg0}"                        # WireGuard interface AND Docker network
WGTUNNEL="${WGTUNNEL:-10.2.0.1}"                         # Proton NAT-PMP gateway
TRANSMISSION_NETRC="${TRANSMISSION_NETRC:-}"             # optional netrc path inside container
LOGFILE="${LOGFILE:-/var/log/natpmp_forward_${CONTAINER}.log}"
LOG_MAX_BYTES="${LOG_MAX_BYTES:-5000000}"
LOCK_DIR="${LOCK_DIR:-/var/run}"
INTERVAL="${INTERVAL:-35}"                               # seconds between renewal attempts

valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }
valid_ip() {
    local a b c d
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r a b c d <<< "$1"
    (( 10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255 ))
}
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
case "$CLIENT_TYPE" in qbittorrent|transmission) ;; *) fail 'CLIENT_TYPE must be qbittorrent or transmission.' ;; esac
[[ "$CONTAINER" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || fail 'Invalid CONTAINER name.'
[[ "$WGINTERFACE" =~ ^wg[0-9]{1,13}$ ]] || fail 'WGINTERFACE must be an Unraid WireGuard network, e.g. wg0.'
valid_port "$LISTENING_PORT" && valid_port "$WEBUI_PORT" || fail 'LISTENING_PORT and WEBUI_PORT must be 1–65535.'
[[ "$LISTENING_PORT" != "$WEBUI_PORT" ]] || fail 'LISTENING_PORT must not be the management port.'
valid_ip "$WGTUNNEL" || fail 'WGTUNNEL must be an IPv4 address.'
[[ "$INTERVAL" =~ ^[0-9]{1,2}$ ]] && (( 10#$INTERVAL >= 10 && 10#$INTERVAL <= 45 )) || fail 'INTERVAL must be 10–45 seconds.'
[[ "$LOG_MAX_BYTES" =~ ^[1-9][0-9]{0,9}$ ]] || fail 'LOG_MAX_BYTES must be a positive number (up to 10 digits).'
[[ -z "$TRANSMISSION_NETRC" || "$TRANSMISSION_NETRC" == /* ]] || fail 'TRANSMISSION_NETRC must be an absolute container path.'
ONCE=0
case "${1:-}" in '') ;; --once) ONCE=1 ;; *) fail 'Usage: p2p-port-forward-script.sh [--once]' ;; esac
mkdir -p -- "$(dirname -- "$LOGFILE")" || fail 'Could not create log directory.'
touch -- "$LOGFILE" || fail 'Could not open log file.'
log() { printf '%s [%s] %s\n' "$(date '+%F %T')" "$CONTAINER" "$*" | tee -a -- "$LOGFILE"; }

TAG="p2p-port-forward:$CONTAINER"
# Keep the upstream per-container lock and also reject reuse of an internal port on the tunnel.
exec 9>"$LOCK_DIR/natpmp_forward_${CONTAINER}.lock" || fail 'Could not open container lock.'
flock -n 9 || fail "Another copy is running for $CONTAINER."
exec 8>"$LOCK_DIR/natpmp_forward_${WGINTERFACE}_${LISTENING_PORT}.lock" || fail 'Could not open port lock.'
flock -n 8 || fail "Port $LISTENING_PORT on $WGINTERFACE is already in use by a script."

fw() { iptables -w 2 "$@" 8>&- 9>&-; }
# Delete exact tagged rules (not line numbers that can change when the other copy or Docker edits a chain).
remove_rules() {
    local table chain output line word found i status=0
    local -a args
    for table in nat filter; do
        if [[ "$table" == nat ]]; then chain=PREROUTING; else chain=DOCKER-USER; fi
        output=$(fw -t "$table" -S "$chain") || { status=1; continue; }
        while IFS= read -r line; do
            read -r -a args <<< "$line"
            [[ "${args[0]:-}" == -A ]] || continue
            found=0
            for ((i=2; i+1<${#args[@]}; i++)); do
                [[ "${args[i]}" == --comment ]] || continue
                word=${args[i+1]#\"}
                word=${word%\"}
                [[ "$word" == "$TAG" ]] || break
                args[i+1]=$word
                found=1
                break
            done
            (( found )) || continue
            fw -t "$table" -D "${args[@]:1}" || status=1
        done <<< "$output"
    done
    return "$status"
}

forward_rules() {
    local action=$1 ip=$2 public=$3 proto
    for proto in tcp udp; do
        # Match only tunnel ingress and a local host address, before Docker's published-port DNAT.
        fw -t nat "$action" PREROUTING -i "$WGINTERFACE" -p "$proto" --dport "$LISTENING_PORT" \
            -m addrtype --dst-type LOCAL -m comment --comment "$TAG" -j DNAT --to-destination "$ip:$public" || return 1
        fw -t filter "$action" DOCKER-USER -i "$WGINTERFACE" -d "$ip" -p "$proto" --dport "$public" \
            -m conntrack --ctdir ORIGINAL --ctorigdstport "$LISTENING_PORT" \
            -m comment --comment "$TAG" -j ACCEPT || return 1
    done
}

docker_cmd() { local limit=$1; shift; timeout "$limit" docker "$@" 8>&- 9>&-; }
container_exec() { local limit=$1; shift; docker_cmd "$limit" exec "$CONTAINER" "$@"; }

get_qbit_port() {
    container_exec 4 curl -fsS --max-time 3 "http://127.0.0.1:$WEBUI_PORT/api/v2/app/preferences" |
        sed -nE 's/.*"listen_port"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p'
}

transmission_rpc() {
    local -a auth=()
    [[ -z "$TRANSMISSION_NETRC" ]] || auth=(--netrc "$TRANSMISSION_NETRC")
    container_exec 4 transmission-remote "127.0.0.1:$WEBUI_PORT" "${auth[@]}" "$@"
}

get_transmission_port() {
    LC_ALL=C transmission_rpc --session-info | awk '/^[[:space:]]*Listen ?[pP]ort: [0-9]+[[:space:]]*$/ {print $NF}'
}

set_client_port() {
    local current want=$1 endpoint
    if [[ "$CLIENT_TYPE" == transmission ]]; then
        current=$(get_transmission_port)
        valid_port "$current" || { log 'Could not read Transmission RPC. Check WEBUI_PORT and RPC auth/localhost access.'; return 1; }
        [[ "$current" == "$want" ]] && return 0
        transmission_rpc --port "$want" >> "$LOGFILE" 2>&1 || return 1
        [[ "$(get_transmission_port)" == "$want" ]] || return 1
    else
        current=$(get_qbit_port)
        if [[ "$current" != 0 ]] && ! valid_port "$current"; then
            log 'Could not read qBittorrent API. Check WEBUI_PORT and localhost authentication bypass.'
            return 1
        fi
        [[ "$current" == "$want" ]] && return 0
        endpoint="http://127.0.0.1:$WEBUI_PORT/api/v2/app/setPreferences"
        container_exec 4 curl -fsS --max-time 3 --data-urlencode "json={\"listen_port\":$want}" "$endpoint" >> "$LOGFILE" 2>&1 || return 1
        [[ "$(get_qbit_port)" == "$want" ]] || return 1
    fi
    log "Peer port changed from $current to $want."
}

request_port() {
    local proto=$1 requested=$2 output port local_port lifetime
    output=$(container_exec 5 natpmpc -a "$requested" "$LISTENING_PORT" "$proto" 60 -g "$WGTUNNEL" 2>&1) || {
        printf 'NAT-PMP %s request failed: %s\n' "$proto" "$output" >> "$LOGFILE"
        return 1
    }
    printf '%s\n' "$output" >> "$LOGFILE"
    [[ "$output" =~ Mapped\ public\ port\ ([0-9]+)\ protocol\ ${proto^^}\ to\ local\ port\ ([0-9]+)\ lifetime\ ([0-9]+) ]] || return 1
    port=${BASH_REMATCH[1]} local_port=${BASH_REMATCH[2]} lifetime=${BASH_REMATCH[3]}
    valid_port "$port" && [[ "$local_port" == "$LISTENING_PORT" && "$lifetime" == 60 ]] || return 1
    printf '%s\n' "$port"
}

requested=0
run_cycle() {
    local ip tcp udp api_tool format
    if [[ "$(docker_cmd 4 inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" != true ]]; then
        log 'Container is not running, or Docker is not ready.'
        return 1
    fi
    format="{{if eq (len .NetworkSettings.Networks) 1}}{{with index .NetworkSettings.Networks \"$WGINTERFACE\"}}{{.IPAddress}}{{end}}{{end}}"
    ip=$(docker_cmd 4 inspect -f "$format" "$CONTAINER" 2>/dev/null) || return 1
    valid_ip "$ip" && [[ "$ip" != 0.0.0.0 ]] || { log "Container must be attached only to Custom: $WGINTERFACE and have an IPv4 address."; return 1; }

    if [[ "$CLIENT_TYPE" == transmission ]]; then api_tool=transmission-remote; else api_tool=curl; fi
    if ! container_exec 4 which natpmpc >/dev/null 2>&1 || ! container_exec 4 which "$api_tool" >/dev/null 2>&1; then
        local -a packages=(libnatpmp)
        if [[ "$CLIENT_TYPE" == qbittorrent ]]; then
            packages+=(curl)
        elif ! container_exec 4 which transmission-remote >/dev/null 2>&1; then
            log 'transmission-remote is missing; use a compatible image such as LinuxServer Transmission.'
            return 1
        fi
        container_exec 90 apk add --no-cache "${packages[@]}" >> "$LOGFILE" 2>&1 || {
            log 'Could not install dependencies. Use an Alpine-based image or supply the required tools.'
            return 1
        }
    fi
    udp=$(request_port udp "$requested") && tcp=$(request_port tcp "$requested") || {
        log "Could not get valid TCP and UDP NAT-PMP leases for internal port $LISTENING_PORT. See NAT-PMP output in $LOGFILE."
        return 1
    }
    [[ "$tcp" == "$udp" ]] || { log "TCP and UDP public ports differ ($tcp vs. $udp); not forwarding."; return 1; }
    [[ "$tcp" != "$WEBUI_PORT" ]] || { log "VPN assigned the management port $WEBUI_PORT; not forwarding."; return 1; }
    requested=$tcp

    if ! set_client_port "$tcp"; then
        log "Could not confirm peer port $tcp in $CLIENT_TYPE."
        return 1
    fi
    if ! forward_rules -C "$ip" "$tcp" 2>/dev/null; then
        if ! remove_rules 2>> "$LOGFILE" || ! forward_rules -I "$ip" "$tcp" 2>> "$LOGFILE"; then
            log 'Could not install iptables rules. See log for details.'
            return 1
        fi
    fi
    log "VPN lease active: TCP/UDP $tcp -> $WGINTERFACE:$LISTENING_PORT -> $ip:$tcp."
}

# Clean up while the locks are still held, including after a one-shot diagnostic.
cleanup() {
    remove_rules 2>> "$LOGFILE" && return 0
    log 'Could not remove all tagged firewall rules; see log.'
    return 1
}
trap 'exit 130' INT
trap 'exit 143' TERM
trap cleanup EXIT
if (( ! ONCE )); then sleep 15 8>&- 9>&-; fi
while true; do
    if (( $(stat -c %s -- "$LOGFILE") > LOG_MAX_BYTES )); then : > "$LOGFILE"; fi
    started=$SECONDS
    if run_cycle; then
        if (( ONCE )); then
            cleanup || exit 1
            trap - EXIT
            exit 0
        fi
    else
        requested=0
        cleanup
        if (( ONCE )); then trap - EXIT; exit 1; fi
    fi
    delay=$((10#$INTERVAL - (SECONDS - started)))
    if (( delay < 1 )); then delay=1; fi
    sleep "$delay" 8>&- 9>&-
done
