#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT
mkdir "$work/control" "$work/bin"
touch "$work/rollout.lock" "$work/started"
printf 'green\n' >"$work/control/active"
printf '  reverse_proxy api-green:8080 {\n' >"$work/control/Caddyfile"

export FIXTURE="$work" PATH="$work/bin:$PATH"
cat >"$work/bin/docker" <<'FAKE'
#!/usr/bin/env bash
set -eu
case "$1" in
    inspect) cat "$FIXTURE/status" ;;
    start) printf '%s\n' "$2" >>"$FIXTURE/started" ;;
    *) exit 2 ;;
esac
FAKE
chmod +x "$work/bin/docker"
recover() { bash "$root/deploy/rolling/recover-active-api.sh" "$work" fixture; }

printf 'exited\n' >"$work/status"
recover
test "$(cat "$work/started")" = fixture-api-green-1
printf 'running\n' >"$work/status"
recover
test "$(wc -l <"$work/started")" -eq 1

printf 'exited\n' >"$work/status"
(flock -x 9; recover) 9<>"$work/rollout.lock"
test "$(wc -l <"$work/started")" -eq 1

printf 'blue\n' >"$work/control/active"
if recover; then echo 'Unexpected start for inconsistent route'; exit 1; fi
test "$(wc -l <"$work/started")" -eq 1
printf '  reverse_proxy api-blue:8080 {\n' >"$work/control/Caddyfile"
recover
test "$(tail -1 "$work/started")" = fixture-api-blue-1
echo 'Rolling recovery: active slot only, healthy slot untouched, rollout lock respected, mismatched route rejected'
