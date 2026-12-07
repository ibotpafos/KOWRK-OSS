#!/usr/bin/env bash
set -euo pipefail
umask 077

mode=${1:?Usage: rollout.sh init|update IMAGE}
image=${2:?Provide an already-built, versioned API image}
[[ "$image" =~ ^[a-zA-Z0-9_./:@-]+$ ]]
api_env=${KOWRK_ENV_FILE:?Point to the environment file}
dir=${KOWRK_ROLLING_DIR:?Point to a private deployment directory}
[[ "$dir" = /* && "$api_env" = /* && -f "$api_env" ]]
export KOWRK_ROLLING_DIR="$dir"
mkdir -p "$dir/control"
chmod 755 "$dir/control"
control="$dir/control"
exec 9>"$dir/rollout.lock"
if command -v flock >/dev/null; then
    flock -n 9
else
    python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)'
fi
here=$(cd "$(dirname "$0")" && pwd)

compose() {
    docker compose -p "${KOWRK_ROLLING_PROJECT:-kowrk-rolling}" -f "$here/compose.yaml" \
        --env-file "$api_env" --env-file "$dir/images.env" "$@"
}
emit_route() {
    case "$1" in blue|green) ;; *) exit 2;; esac
    cat <<CADDY
{
    auto_https off
}
:8080 {
    @legacy path /ws/*
    handle @legacy {
        reverse_proxy legacy:8080 {
            stream_close_delay 168h
        }
    }
    handle {
        reverse_proxy api-$1:8080 {
            header_down X-KOWRK-API-Slot $1
            stream_close_delay 20s
        }
    }
}
CADDY
}
publish_route() {
    emit_route "$1" > "$control/Caddyfile.next"
    chmod 644 "$control/Caddyfile.next"
    mv "$control/Caddyfile.next" "$control/Caddyfile"
}
save_slot() {
    printf '%s\n' "$1" > "$control/active.next"
    chmod 644 "$control/active.next"
    mv "$control/active.next" "$control/active"
}
check_edge() {
    local output
    output=$(compose exec -T edge wget -S -q -O - http://127.0.0.1:8080/healthz 2>&1) || return 1
    grep -Eiq "X-KOWRK-API-Slot:[[:space:]]*$1[[:space:]]*$" <<< "$output" || return 1
    grep -Eq '^ok$' <<< "$output"
}

await_edge() {
    for _ in {1..20}; do
        if check_edge "$1"; then return 0; fi
        sleep 1
    done
    return 1
}

case "$mode" in
    init)
        test ! -e "$control/active"
        printf 'KOWRK_IMAGE_BLUE=%s\nKOWRK_IMAGE_GREEN=%s\n' "$image" "$image" > "$dir/images.env"
        compose config -q
        publish_route blue
        compose up -d --no-deps --wait --wait-timeout 90 api-blue legacy edge
        await_edge blue
        compose kill -s SIGUSR2 api-blue
        save_slot blue
        echo 'Initial API: blue (switch the external tunnel to the edge port once)'
        ;;
    update)
        old=$(cat "$control/active")
        case "$old" in
            blue) next=green; next_var=KOWRK_IMAGE_GREEN;;
            green) next=blue; next_var=KOWRK_IMAGE_BLUE;;
            *) exit 2;;
        esac
        awk -v key="$next_var" -v image="$image" -F= '$1==key {$0=key "=" image} 1' "$dir/images.env" > "$dir/images.next"
        mv "$dir/images.next" "$dir/images.env"

        # The candidate shares the workspace database, but standby suppresses old-generation timers.
        compose up -d --no-deps --wait --wait-timeout 90 "api-$next"
        test "$(compose exec -T edge wget -q -O - "http://api-$next:8080/healthz")" = ok

        switched=0
        restore() {
            local rc=$?
            trap - ERR
            if test "$switched" = 1; then
                compose kill -s SIGUSR2 "api-$old" || true
                save_slot "$old"
                publish_route "$old"
                compose exec -T edge caddy reload --config /control/Caddyfile --adapter caddyfile || true
                compose kill -s SIGUSR1 "api-$next" || true
            fi
            echo "API switch failed (exit $rc); verify the edge and original slot" >&2
            exit "$rc"
        }
        trap restore ERR
        switched=1
        save_slot "$next"
        publish_route "$next"
        compose exec -T edge caddy reload --config /control/Caddyfile --adapter caddyfile
        await_edge "$next"
        # The new edge is healthy; retirement errors must not send traffic back to a stopped slot.
        trap - ERR
        trap 'compose kill -s SIGUSR2 "api-$next" >/dev/null 2>&1 || true' EXIT
        compose kill -s SIGUSR1 "api-$old"
        # Keep the new workspace socket in standby until any last old HTTP writes are committed.
        compose stop "api-$old"
        compose kill -s SIGUSR2 "api-$next"
        trap - EXIT
        printf 'API: %s -> %s; LiveKit and legacy signaling were not restarted\n' "$old" "$next"
        ;;
    *) echo "Usage: rollout.sh init|update IMAGE" >&2; exit 2;;
esac
