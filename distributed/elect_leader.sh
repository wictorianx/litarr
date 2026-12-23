#!/usr/bin/env bash
# litarr — distributed / elect_leader.sh
# Leader election without a daemon.
#
# All nodes share the same NODE_HOSTS list and NODE_PRIORITY map in config.sh.
# The leader is the responsive node with the lowest priority number.
# Responsiveness = SSH port open (or localhost if checking self).
#
# Usage: ./distributed/elect_leader.sh   # prints leader hostname to stdout
#
# All nodes compute the same leader because they share the same config.
set -uo pipefail

source "$(dirname "$0")/../config.sh"

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

# Default: self is priority 100 if not listed.
NODE_PRIORITY_DEFAULT="${NODE_PRIORITY_DEFAULT:-100}"

# Build list of "host priority" pairs from config.
# NODE_HOSTS="pi1 pi2 pi3"
# NODE_PRIORITY_pi1=10   NODE_PRIORITY_pi2=20   NODE_PRIORITY_pi3=30
# If a host isn't in the map, use default.

candidates=()
for host in $NODE_HOSTS; do
  prio="${NODE_PRIORITY_DEFAULT}"
  var_name="NODE_PRIORITY_$(printf '%s' "$host" | tr '[:lower:]' '[:upper:]' | tr '-' '_')"
  if [[ -n "${!var_name:-}" ]]; then
    prio="${!var_name}"
  fi
  candidates+=("$prio $host")
done

# Always include self as a candidate.
self_prio="${NODE_PRIORITY_DEFAULT}"
self_var="NODE_PRIORITY_$(printf '%s' "$HOSTNAME" | tr '[:lower:]' '[:upper:]' | tr '-' '_')"
if [[ -n "${!self_var:-}" ]]; then
  self_prio="${!self_var}"
fi
candidates+=("$self_prio $HOSTNAME")

# Sort by priority (lowest first), pick the first responsive host.
leader=""
IFS=$'\n' sorted=($(printf '%s\n' "${candidates[@]}" | sort -n | uniq)); unset IFS

for entry in "${sorted[@]}"; do
  [[ -z "$entry" ]] && continue
  host="$(printf '%s' "$entry" | awk '{print $2}')"

  if [[ "$host" == "$HOSTNAME" ]]; then
    leader="$HOSTNAME"
    break
  fi

  # Check if host responds (SSH port, 2s timeout).
  if timeout 2 bash -c "exec 3<>/dev/tcp/${host}/22" 2>/dev/null; then
    leader="$host"
    break
  fi
done

if [[ -z "$leader" ]]; then
  echo "[$(now_ts)] elect_leader: no responsive nodes found" >&2
  exit 1
fi

printf '%s\n' "$leader"
