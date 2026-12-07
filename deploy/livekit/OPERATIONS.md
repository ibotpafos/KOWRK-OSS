# LiveKit для KOWRK

No `LIVEKIT_*` variables means disabled; partial configuration is an error.
Set `LIVEKIT_URL=wss://your-public-signaling-host`, `LIVEKIT_API_KEY`, and either
`LIVEKIT_API_SECRET` or `LIVEKIT_API_SECRET_FILE` (not both; minimum 32 bytes).
`LIVEKIT_API_URL` defaults to the HTTPS equivalent of the public WSS origin.
Use an internal HTTP origin only when reachable from the application container.
Origins cannot contain credentials, paths, query strings, or fragments.

`join(..., start=false)` only queries; `None` means the room is absent.
`start=true` queries first, then uses LiveKit's idempotent CreateRoom by name.
Existing rooms retain their original participant cap and timeouts. Creation uses
30-second empty/departure timeouts and the requested positive participant cap.
`active` means an existing room, including its empty/departure grace period.
Join JWTs expire after 90 seconds, carry the identity and display name, and grant
join/publish/subscribe only to the named room. Capacity is enforced by LiveKit.
For each access check, KOWRK reads the room and validates direct-call
participants in one SQLite statement.
On revocation KOWRK retires affected active room IDs and deletes the rooms.
New calls get unique room IDs. Keep room auto-creation disabled so an old JWT
cannot recreate a retired room.

The refresh requests eligible room statuses in one `ListRooms` call. SQLite
uses partial indexes by start time for background refresh and by room name
for redial. Startup adds the indexes to existing databases automatically.
Before redialing, one SQLite query selects eligible rooms for the participants,
then KOWRK waits up to two seconds for LiveKit. A failed or invalid response
leaves those rooms active. A separate worker retries deleting retired rooms
with at most four concurrent LiveKit requests. A slow deletion leaves the
active-room status cycle free to run.

Direct call actions serialize per conversation across API generations using
the shared `call-locks` directory. Waiting for its file lock leaves the
blocking executor available for SQLite and unrelated calls. The ring expiry
worker skips busy locks and retries on its next tick.

## Isolated local checks

```sh
cargo test --manifest-path deploy/livekit/check/Cargo.toml
docker compose -p kowrk-livekit-test -f deploy/livekit/compose.local.yaml up -d
LIVEKIT_URL=ws://127.0.0.1:17880 LIVEKIT_API_URL=http://127.0.0.1:17880 \
LIVEKIT_API_KEY=localkey \
LIVEKIT_API_SECRET=local-development-secret-32-bytes-minimum \
cargo run --manifest-path deploy/livekit/check/Cargo.toml --example smoke
docker compose -p kowrk-livekit-test -f deploy/livekit/compose.local.yaml down
```

The API smoke checks absence, concurrent starts, joining an existing room and
idempotent deletion. Local signaling uses plain `ws://127.0.0.1:17880`.
Public signaling requires WSS.

## Self-hosted Linux node

Configure coturn separately. Use the same shared secret in coturn and LiveKit
and substitute its protocol and port (TLS/5349 below is an example).

```sh
python3 deploy/livekit/prepare.py --output /srv/kowrk-livekit \
  --public-ip PUBLIC_NODE_IP --turn-host turn.example.com \
  --turn-port 5349 --turn-protocol tls \
  --turn-secret-file /existing/coturn/secret \
  --api-key YOUR_API_KEY --api-secret-file /private/livekit-api-secret
```

Preparation writes only two private files and refuses to overwrite existing ones.
The coturn file must have no permissions for others (0600/0640); the tool does
not change it. Both services must use exactly the same TURN secret.

For Compose, set `LIVEKIT_CONFIG_FILE=/srv/kowrk-livekit/livekit.yaml`,
`LIVEKIT_KEYS_FILE=/srv/kowrk-livekit/keys.yaml`, and `TURN_SECRET_FILE` to its
existing absolute path. Validate with `docker compose -f
deploy/livekit/compose.public.yaml config --quiet`. Starting that Compose file is
a deployment and is deliberately not performed by these preparation tools.

The public Compose uses Linux host networking. Signaling binds only to
127.0.0.1:7880; the existing host tunnel must route the chosen WSS hostname there.
UDP 7882 and TCP 7881 go directly to the node's public IP, outside the tunnel.
Existing firewall rules must permit those media ports and coturn's listener and
relay range. These files do not modify firewall, routing, DNS, coturn or tunnels.
Room auto-creation is disabled so a join token cannot recreate an expired room.
The LiveKit image is pinned to v1.13.11, which supports TURN `secret_file`.

Read-only SSH inspection: `sh deploy/livekit/preflight-ssh.sh KOWRK_HOST_ALIAS`.
It uses existing trusted host keys and prints only identity, versions, service
names, published ports and listeners, without reading environment or secrets.
