#!/usr/bin/env bash
set -euo pipefail

state=${1:?Pass the rolling state directory}
project=${2:-kowrk-rolling}
exec 9<>"$state/rollout.lock"
flock -n -E 75 9 || { code=$?; if [[ $code == 75 ]]; then exit 0; fi; exit "$code"; }

slot=$(cat "$state/control/active")
case "$slot" in blue|green) ;; *) echo 'Invalid active API slot' >&2; exit 1;; esac
grep -Eq "^[[:space:]]*reverse_proxy api-$slot:8080([[:space:]]|$)" "$state/control/Caddyfile" ||
    { echo 'Active API slot and proxy route disagree' >&2; exit 1; }

container="$project-api-$slot-1"
case "$(docker inspect --format '{{.State.Status}}' "$container")" in
    created|exited) docker start "$container" ;;
    running|restarting) ;;
    *) exit 1 ;;
esac
