#!/usr/bin/env bash
# Monitor outbound sockets owned by Cursor (desktop, helpers, private workers).
# Samples ss(8). Needs no root for your own processes.
#
# Usage:
#   cursor_netmon.sh              # live unique remotes, 2s interval
#   cursor_netmon.sh --once       # one snapshot
#   cursor_netmon.sh -i 1 -o /tmp/cursor-net.log
#   cursor_netmon.sh --all        # print every sample, not only new remotes

set -euo pipefail

INTERVAL=2
ONCE=0
ALL=0
OUT=""

usage() {
    sed -n '2,11p' "$0" | sed 's/^# \?//'
    exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -i|--interval) INTERVAL="${2:?}"; shift 2 ;;
        -o|--output) OUT="${2:?}"; shift 2 ;;
        --once) ONCE=1; shift ;;
        --all) ALL=1; shift ;;
        -h|--help) usage 0 ;;
        *) echo "unknown arg: $1" >&2; usage 1 ;;
    esac
done

log() {
    local line="$1"
    if [[ -n $OUT ]]; then
        printf '%s\n' "$line" >>"$OUT"
    fi
    printf '%s\n' "$line"
}

is_cursor_pid() {
    local pid=$1 cmdline="" exe=""
    [[ -r /proc/$pid/cmdline ]] || return 1
    cmdline=$(tr '\0' ' ' </proc/$pid/cmdline)
    exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)

    [[ $cmdline == *'/usr/share/cursor/'* ]] && return 0
    [[ $cmdline == *'user-data-dir='*'/Cursor'* ]] && return 0
    [[ $cmdline == *'cursor-agent'* ]] && return 0
    [[ $cmdline == *'anysphere.cursor-agent-worker'* ]] && return 0
    [[ $cmdline == *'cursorsandbox'* ]] && return 0
    [[ $exe == */electron* && $cmdline == *Cursor* ]] && return 0
    [[ $exe == */cursor ]] && return 0
    return 1
}

collect_cursor_pids() {
    local pid
    for pid in /proc/[0-9]*; do
        pid=${pid#/proc/}
        is_cursor_pid "$pid" && printf '%s\n' "$pid"
    done
}

# Print: proto pid comm local -> remote
sample_sockets() {
    local pids=$1
    [[ -n $pids ]] || return 0

    # established + syn-sent outbound-ish TCP; UDP connected peers
    ss -H -tnp state established state syn-sent 2>/dev/null
    ss -H -unp 2>/dev/null
}

parse_and_emit() {
    local pids=$1
    local now line proto laddr raddr pid comm key
    local -a addrs=()
    now=$(date -Iseconds)
    declare -A pidset=()
    local p
    for p in $pids; do pidset[$p]=1; done

    while IFS= read -r line; do
        [[ -n $line ]] || continue
        [[ $line =~ pid=([0-9]+) ]] || continue
        pid=${BASH_REMATCH[1]}
        [[ -n ${pidset[$pid]+x} ]] || continue

        if [[ $line == tcp* || $line == TCP* ]]; then
            proto=tcp
        elif [[ $line == udp* || $line == UDP* ]]; then
            proto=udp
        elif [[ $line == *users:\(\(\"electron\"* ]] || [[ $line == *users:\(\(\"cursor\"* ]]; then
            proto=tcp
        else
            proto=tcp
        fi
        # Prefer explicit netid when present
        case ${line%% *} in
            tcp|TCP) proto=tcp ;;
            udp|UDP) proto=udp ;;
        esac

        mapfile -t addrs < <(grep -oE '(\[[0-9a-fA-F:]+\]|[0-9.]+):[0-9]+|\*:[0-9*]+' <<<"$line")
        [[ ${#addrs[@]} -ge 2 ]] || continue
        laddr=${addrs[0]}
        raddr=${addrs[1]}
        [[ $raddr == *:* ]] || continue
        [[ $raddr == '*:*' || $raddr == '0.0.0.0:*' || $raddr == '[::]:*' ]] && continue

        comm=$(tr '\0' ' ' </proc/$pid/comm 2>/dev/null || echo '?')
        if [[ $line =~ users:\(\(\"([^\"]+)\" ]]; then
            comm=${BASH_REMATCH[1]}
        fi

        key="$proto $raddr"
        printf '%s\t%s\n' "$key" "$now|$proto|pid=$pid|$comm|$laddr->$raddr"
    done
}

declare -A SEEN=()

scan() {
    local pids pid_list raw
    mapfile -t pids < <(collect_cursor_pids | sort -u)
    if [[ ${#pids[@]} -eq 0 ]]; then
        log "$(date -Iseconds)  no Cursor processes"
        return 0
    fi
    pid_list="${pids[*]}"

    raw=$(sample_sockets "$pid_list" || true)
    [[ -n $raw ]] || {
        log "$(date -Iseconds)  Cursor pids=${#pids[@]}  no sockets"
        return 0
    }

    while IFS=$'\t' read -r key payload; do
        [[ -n ${key:-} ]] || continue
        if [[ $ALL -eq 1 ]]; then
            log "$payload"
            continue
        fi
        if [[ -z ${SEEN[$key]+x} ]]; then
            SEEN[$key]=1
            log "NEW  $payload"
        fi
    done < <(parse_and_emit "$pid_list" <<<"$raw")
}

log "$(date -Iseconds)  cursor_netmon start interval=${INTERVAL}s once=$ONCE all=$ALL"
scan
[[ $ONCE -eq 1 ]] && exit 0

while true; do
    sleep "$INTERVAL"
    scan
done
