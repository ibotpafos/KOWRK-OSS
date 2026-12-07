#!/bin/sh
# Read-only inspection of an explicitly selected KOWRK node; no sudo or writes.
set -eu
if [ "$#" -ne 1 ]; then
  echo "usage: $0 SSH_HOST_ALIAS" >&2
  exit 2
fi
case "$1" in -*|*[!a-zA-Z0-9_.@-]*) echo "invalid SSH host alias" >&2; exit 2;; esac
exec ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=8 "$1" '
  uname -s
  id
  if command -v docker >/dev/null; then
    docker version --format "{{.Server.Version}}"
    docker ps --format "{{.Names}} {{.Image}} {{.Ports}}"
  fi
  if command -v ss >/dev/null; then
    ss -lntu | awk "NR == 1 || /:(7880|7881|7882|3478|5349)[[:space:]]/"
  fi
  if command -v systemctl >/dev/null; then
    systemctl is-active coturn cloudflared || true
  fi
'
