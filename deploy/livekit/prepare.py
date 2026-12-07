#!/usr/bin/env python3
"""Render private configuration on the target node; never starts services."""
import argparse
import ipaddress
import json
import os
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--public-ip", required=True)
    parser.add_argument("--turn-host", required=True)
    parser.add_argument("--turn-port", type=int, default=5349)
    parser.add_argument("--turn-protocol", choices=["tls", "tcp", "udp"], default="tls")
    parser.add_argument("--turn-secret-file", type=Path, required=True)
    parser.add_argument("--api-key", required=True)
    parser.add_argument("--api-secret-file", type=Path, required=True)
    args = parser.parse_args()
    ip = ipaddress.ip_address(args.public_ip)
    if not ip.is_global:
        parser.error("--public-ip must be globally routable")
    if not args.turn_host or any(c.isspace() or c in '/:@?#' for c in args.turn_host):
        parser.error("--turn-host must be a DNS hostname, without scheme or port")
    if not 1 <= args.turn_port <= 65535:
        parser.error("--turn-port must be between 1 and 65535")
    secret = args.api_secret_file.read_text().strip()
    turn_file = args.turn_secret_file.resolve(strict=True)
    if not args.api_key.strip() or len(secret.encode()) < 32 or len(turn_file.read_text().strip().encode()) < 32:
        parser.error("API key required; API and TURN secrets must be at least 32 bytes")
    # LiveKit refuses world-readable key and TURN secret files.
    if turn_file.stat().st_mode & 0o007:
        parser.error("existing TURN secret must have no permissions for others (e.g. 0600 or 0640)")
    config = Path(__file__).with_name("public.yaml").read_text()
    config = config.replace('"PUBLIC_IP"', json.dumps(str(ip)))
    config = config.replace('"TURN_HOST"', json.dumps(args.turn_host))
    config = config.replace("TURN_PORT", str(args.turn_port))
    config = config.replace('"TURN_PROTOCOL"', json.dumps(args.turn_protocol))
    output = args.output.resolve()
    output.mkdir(mode=0o700, parents=True, exist_ok=True)
    files = {
        "livekit.yaml": config,
        "keys.yaml": json.dumps({args.api_key: secret}) + "\n",
    }
    if any((output / name).exists() for name in files):
        parser.error("output files already exist; use a fresh directory to avoid overwriting keys")
    for name, content in files.items():
        fd = os.open(output / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as stream:
            stream.write(content)
    print(f"Prepared {output}/livekit.yaml and keys.yaml; no services changed.")
    print("For compose.public.yaml set LIVEKIT_CONFIG_FILE, LIVEKIT_KEYS_FILE, TURN_SECRET_FILE to absolute paths.")


if __name__ == "__main__":
    main()
