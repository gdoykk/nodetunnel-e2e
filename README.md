# NodeTunnel E2E Test

Headless Godot 4.7 end-to-end test that exercises the full NodeTunnel stack:
`relay-server` (Rust/Tokio, UDP) + `godot-plugin` (GDExtension `NodeTunnelPeer`)
talking Godot's high-level multiplayer API over a relay.

## What it tests

Two separate headless Godot processes (host + client) are launched against a
single local relay-server instance:

1. Both processes load the `nodetunnel` GDExtension and connect to the relay
   (`NodeTunnelPeer.connect_to_relay`).
2. Both authenticate (`authenticated` signal) with app id `e2e_test`.
3. The host calls `host_room(...)`, gets a `room_connected` signal, and writes
   its assigned room id to a shared file.
4. The client polls for that file, then calls `join_room(room_id)`.
5. Both sides get `room_connected`; `multiplayer.peer_connected` fires on
   both ends (host sees the client join, client sees the host as peer 1).
6. The client sends a `ping` to the host via `rpc_id(1, ...)`; the host
   replies with a `pong` via the same high-level RPC mechanism.
7. Each process writes a JSON result file and exits 0 (success) or 1
   (failure/timeout).

The orchestration script checks both exit codes and both result files'
`success` field, and fails loud with logs if anything is wrong.

## Prerequisites

Both are already built as part of setting this test up. To rebuild from a
clean checkout:

```bash
# from repo root
cd relay-server && cargo build --release && cd ..
cd godot-plugin/src && cargo build --release && cd ../..
cp godot-plugin/src/target/release/libnodetunnel.so godot-plugin/addons/nodetunnel/bin/
```

A Godot 4.7 headless Linux binary is expected at
`tmp/godot-bin/Godot_v4.7-stable_linux.x86_64`. If missing, download it:

```bash
mkdir -p tmp/godot-bin && cd tmp/godot-bin
curl -fL -o godot.zip \
  https://github.com/godotengine/godot/releases/download/4.7-stable/Godot_v4.7-stable_linux.x86_64.zip
unzip -q godot.zip && rm godot.zip
chmod +x Godot_v4.7-stable_linux.x86_64
```

## Running the test

```bash
cd tmp/e2e_test
./run_e2e.sh
```

Exit code 0 and a trailing `== E2E TEST PASSED ==` line mean success. The
script prints the host, client, and relay logs inline, and also writes them
under `run/` (recreated on every invocation, gitignored):

- `run/relay.log` — relay-server stdout/stderr
- `run/host.log`, `run/client.log` — Godot process stdout/stderr
- `run/host_result.json`, `run/client_result.json` — structured pass/fail +
  event timeline written by `test_runner.gd`
- `run/room_id.txt` — room id handoff file between host and client processes

The script starts the relay-server and both Godot processes in the
background and installs a cleanup trap, so relay-server/Godot processes are
always killed on exit (including on failure or Ctrl-C) — no manual process
cleanup should be needed. Sockets are bound to `127.0.0.1:8080` by default
(see `relay.env`); no host networking dependency beyond loopback.

## Project layout

- `project.godot` — minimal headless-friendly project (gl_compatibility
  renderer, nodetunnel plugin enabled).
- `addons/nodetunnel` — **symlink** to `../../godot-plugin/addons/nodetunnel`
  (the actual addon + compiled `.so`). Rebuilding the plugin and re-copying
  the `.so` there is picked up automatically by this project.
- `test_runner.gd` / `test_runner.tscn` — the test harness (see "What it
  tests" above). Role and parameters are passed as CLI user args after `--`
  (`--role=host|client`, `--relay=host:port`, `--app_id=...`, `--result=path`,
  `--room_file=path`).
- `relay.env` — env vars for the relay-server instance used only by this
  test (local bind address, test app id in the whitelist, matches
  `protocol::version::PROTOCOL_VERSION`).
- `run_e2e.sh` — orchestrator: starts relay-server, waits for it to log
  "relay server started", launches host then client, waits for both, checks
  results, tears everything down.

## Known gotchas (already worked around in `test_runner.gd`)

- `NodeTunnelPeer.is_server()` is a Rust-side `IMultiplayerPeerExtension`
  override, **not** a `#[func]` exposed to GDScript — calling it directly on
  the peer instance raises "Nonexistent function". Use `multiplayer.is_server()`
  on the `SceneTree`'s `MultiplayerAPI` instead.
- The host must not call `get_tree().quit()` immediately after determining
  success/failure — `NodeTunnelPeer.poll()` (which flushes queued outgoing
  RPC packets to the UDP socket) needs at least one more `_process` frame to
  run first, or the final packet (e.g. the pong reply) never leaves the
  process. `test_runner.gd` adds a 1s grace period between "done" and
  actually quitting.

## Extending this test

To cover more of the protocol surface (e.g. `get_rooms()`/`rooms_received`,
`update_room()`, forced disconnect / relay error handling, more than 2
peers), extend `test_runner.gd`'s per-role state machine and add the new
expectation(s) to the `events` dict so the result JSON documents whether the
new behavior was exercised.
