#!/bin/bash

# QuickShell dev server widget: list dev servers and their listening ports.

set -euo pipefail

collect_descendants() {
	local pid="$1"
	echo "$pid"
	local child
	for child in $(pgrep -P "$pid" 2>/dev/null || true); do
		collect_descendants "$child"
	done
}

short_path() {
	local cwd="$1"
	local parent
	parent="$(basename "$(dirname "$cwd")")"
	echo "${parent}/$(basename "$cwd")"
}

port_from_addr() {
	local addr="$1"
	addr="${addr##*:}"
	addr="${addr%%]*}"
	echo "$addr"
}

kill_server() {
	local pid="$1"
	[[ "$pid" =~ ^[0-9]+$ ]] || return 1
	[[ -d "/proc/$pid" ]] || return 0

	local pgid
	pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')
	if [[ -n "$pgid" ]]; then
		kill -TERM -- "-$pgid" 2>/dev/null || true
	fi

	sleep 0.2
	while IFS= read -r p; do
		kill -KILL "$p" 2>/dev/null || true
	done < <(collect_descendants "$pid")
}

if [[ "${1:-}" == "kill" ]]; then
	kill_server "${2:-}"
	exit 0
fi

# Dev server tools, matched as a path segment or command token.
DEV_TOOL_RE='(^|[/@])(astro|vite|eleventy|next|nuxt|svelte-kit|remix|parcel|webpack-dev-server|gatsby|vitepress|docusaurus|browser-sync|http-server|live-server|uvicorn|gunicorn|trunk)([ . /]|$)|(^|/)serve([[:space:]]|$)|-m[[:space:]]http\.server|runserver'

is_dev_server() {
	local args="$1"
	# Helper processes spawned by real dev servers; never list these themselves.
	[[ "$args" == *workerd* ]] && return 1
	# Build and check commands are not servers.
	[[ "$args" =~ [[:space:]](build|test|lint|typecheck)([[:space:]]|$) ]] && return 1
	[[ "$args" =~ $DEV_TOOL_RE ]] && return 0
	# Package manager scripts such as npm run dev / npm start / bun dev.
	if [[ "$args" =~ (^|/)(npm|npx|pnpm|yarn|bun)([[:space:]]|$) ]] &&
		[[ "$args" =~ [[:space:]](run[[:space:]]+|exec[[:space:]]+|start[[:space:]]+)?(dev|start|serve)([[:space:]]|$) ]]; then
		return 0
	fi
	return 1
}

declare -A args_by_pid
declare -A is_dev

while IFS= read -r line; do
	[[ -n "${line// /}" ]] || continue
	read -r pid args <<<"$line"
	[[ "$pid" =~ ^[0-9]+$ ]] || continue
	args_by_pid["$pid"]="$args"
	if is_dev_server "$args"; then
		is_dev["$pid"]=1
	fi
done < <(ps ax -o pid=,args= 2>/dev/null || true)

declare -A parent_of

while read -r pid ppid; do
	[[ "$pid" =~ ^[0-9]+$ ]] || continue
	parent_of["$pid"]="$ppid"
done < <(ps -e -o pid=,ppid= 2>/dev/null || true)

declare -A pid_ports

while IFS= read -r line; do
	[[ "$line" == LISTEN* ]] || continue

	local_addr="$(awk '{print $4}' <<<"$line")"
	port="$(port_from_addr "$local_addr")"
	[[ "$port" =~ ^[0-9]+$ ]] || continue

	# Skip node inspector ports and the ephemeral range used by internal
	# helpers (workerd proxies, debug sockets) rather than the actual server.
	[[ "$port" == "9229" || "$port" == "9230" ]] && continue
	((port >= 32768)) && continue

	rest="${line#*users:(}"
	while [[ "$rest" =~ pid=([0-9]+) ]]; do
		pid="${BASH_REMATCH[1]}"
		rest="${rest#*pid=${pid}}"

		listener_args="${args_by_pid[$pid]:-}"
		[[ "$listener_args" != *workerd* ]] || continue
		[[ "$listener_args" != *--inspect* ]] || continue

		if [[ -z "${pid_ports[$pid]:-}" ]]; then
			pid_ports[$pid]="$port"
		elif [[ "${pid_ports[$pid]}" != *",$port"* && "${pid_ports[$pid]}" != "$port" ]]; then
			pid_ports[$pid]="${pid_ports[$pid]},$port"
		fi
	done
done < <(ss -tlnp 2>/dev/null || true)

is_root() {
	local pid="$1" ppid="${parent_of[$1]:-}"
	while [[ "$ppid" =~ ^[0-9]+$ ]] && ((ppid > 1)); do
		[[ -z "${is_dev[$ppid]:-}" ]] || return 1
		ppid="${parent_of[$ppid]:-}"
	done
	return 0
}

for pid in "${!is_dev[@]}"; do
	is_root "$pid" || continue

	cwd=$(readlink -f "/proc/$pid/cwd" 2>/dev/null || echo "?")
	label=$(short_path "$cwd")

	ports=""
	while IFS= read -r p; do
		p_ports="${pid_ports[$p]:-}"
		[[ -n "$p_ports" ]] || continue
		ports="${ports:+$ports,}$p_ports"
	done < <(collect_descendants "$pid")

	if [[ -n "$ports" ]]; then
		ports=$(tr ',' '\n' <<<"$ports" | sort -nu | paste -sd, -)
	fi

	echo "${label}|${ports}|${pid}"
done | sort -t'|' -k1,1
