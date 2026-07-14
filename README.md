# NodeTunnel E2E Test

Headless Godot 4.7 end-to-end test suite that exercises the full NodeTunnel
stack: `relay-server` (Rust/Tokio, UDP) + `godot-plugin` (GDExtension
`NodeTunnelPeer`) talking Godot's high-level multiplayer API over a relay.

## What it tests

Two separate headless Godot processes (host + client) run against a single
local relay-server instance, both authenticate, then run through 8
scenarios **sequentially in one shared session** (mirrors real usage better
than reconnecting per scenario):

1. **connect** — `connect_to_relay` + `authenticated` signal.
2. **room_listing** — `get_rooms()` / `rooms_received`. The relay only
   accepts `ReqRooms` while a client is authenticated but *not yet in a
   room* (see `relay-server/src/relay/server.rs::handle_in_room_packet`,
   which has no arm for it) — so this scenario runs before joining/hosting:
   the host creates its room first, then the client calls `get_rooms()`
   and asserts the host's public room is listed, before calling
   `join_room()`.
3. **room** — `host_room` / `join_room`, `room_connected` +
   `peer_connected` firing on both sides.
4. **ordering** — the client fires 50 sequentially-numbered reliable RPCs
   at the host as fast as possible; the host asserts they arrive in exact
   order (`paperudp`'s `ReliableOrdered` channel guarantee).
5. **latency** — 20 RTT samples each over the reliable and unreliable
   channels (alternating), reported as min/avg/max/p95 milliseconds.
6. **throughput** — the client floods the host with 256-byte unreliable
   messages for 2 seconds, then sends a reliable end marker with the true
   sent count; the host reports messages/sec, bytes/sec, loss %, and
   sequence gaps.
7. **authority** — asserts peer id 1 is always and only the room host
   (`multiplayer.get_unique_id() == 1` and `multiplayer.is_server()`),
   using the same public API a real game would.
8. **spoofing** — a client cannot forge its sender identity: there is no
   API to set a "from" id (only a target), and this scenario proves the
   relay computes the real sender server-side — the host checks
   `multiplayer.get_remote_sender_id()` is never `1` (host) and always
   matches the client's real relay-assigned id, per
   `relay-server/src/relay/handlers/game_data.rs::route_game_data`, which
   looks up the sender's godot id from its own session state rather than
   trusting anything client-supplied.

Each process writes a JSON result file with per-scenario `status`
(`pass`/`fail`), `detail` (metrics), and `error`, and exits 0 only if every
scenario passed. `run_e2e.sh` checks both exit codes and both result files,
and prints a `jq`-based per-scenario summary.

### Why RPCs, not raw packets

Scenarios 4–8 originally used `MultiplayerPeer.put_packet`/`get_packet`
directly for full control over payload/timing. This breaks once
`multiplayer.multiplayer_peer` is assigned: Godot's `SceneMultiplayer` polls
the peer itself every frame to feed its own RPC dispatch, so a script's own
`get_packet()` calls never see anything (starved), and the raw tagged bytes
get mis-parsed by `SceneMultiplayer` as corrupt RPC packets ("Invalid packet
received. Size too small"). All data-plane scenarios now use `rpc_id()`
instead, which is also how `NodeTunnelPeer` is meant to be used per the
plugin's own README.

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

Exit code 0 and a trailing `== E2E TEST PASSED ==` line mean every scenario
passed on both roles. The script prints the host, client, and relay logs
inline, followed by a `jq`-based per-scenario `[PASS]`/`[FAIL]` summary with
metrics, and also writes everything under `run/` (recreated on every
invocation, gitignored):

- `run/relay.log` — relay-server stdout/stderr
- `run/host.log`, `run/client.log` — Godot process stdout/stderr
- `run/host_result.json`, `run/client_result.json` — structured
  scenario-by-scenario pass/fail + metrics + event log written by
  `test_runner.gd`
- `run/room_id.txt` — room id handoff file between host and client processes

The script starts the relay-server and both Godot processes in the
background and installs a cleanup trap, so relay-server/Godot processes are
always killed on exit (including on failure or Ctrl-C) — no manual process
cleanup should be needed. There's also a 90s hard wall-clock backstop in the
wait loop, on top of each Godot process's own internal 60s scenario timeout.
Sockets are bound to `127.0.0.1:8080` by default (see `relay.env`); no host
networking dependency beyond loopback.

## Example results (localhost, single machine)

From a representative passing run:

- **ordering**: 50/50 messages received in exact sent order.
- **latency**: ~14–21ms RTT avg on both reliable and unreliable channels
  (loopback + relay round trip; run-to-run variance is scheduling noise,
  not a protocol issue), p95 within ~0.1ms of avg.
- **throughput**: ~290 unreliable 256-byte messages in a 2s burst (~145
  msgs/sec, ~37.7 KB/sec), 0 lost / 0 sequence gaps on loopback.
- **authority**: host always `unique_id=1` + `is_server()=true`; client
  always a different id + `is_server()=false`.
- **spoofing**: relay-reported sender id always matched the client's real
  relay-assigned id, never reported as peer 1.

These numbers are loopback-only and not representative of real-world
latency/throughput over the internet — re-run against a deployed relay and
real clients for production capacity planning.

## Project layout

- `project.godot` — minimal headless-friendly project (gl_compatibility
  renderer, nodetunnel plugin enabled).
- `addons/nodetunnel` — **symlink** to `../../godot-plugin/addons/nodetunnel`
  (the actual addon + compiled `.so`). Rebuilding the plugin and re-copying
  the `.so` there is picked up automatically by this project.
- `test_runner.gd` / `test_runner.tscn` — the test harness: a per-role
  (`host`/`client`) sequential scenario state machine (see "What it tests").
  Role and parameters are passed as CLI user args after `--`
  (`--role=host|client`, `--relay=host:port`, `--app_id=...`,
  `--result=path`, `--room_file=path`).
- `relay.env` — env vars for the relay-server instance used only by this
  test (local bind address, test app id in the whitelist, matches
  `protocol::version::PROTOCOL_VERSION`).
- `run_e2e.sh` — orchestrator: starts relay-server, waits for it to log
  "relay server started", launches host then client, waits for both
  (with a 90s backstop timeout), prints a per-scenario summary via `jq`,
  tears everything down.

## Known gotchas (already worked around in `test_runner.gd`)

- `NodeTunnelPeer.is_server()` is a Rust-side `IMultiplayerPeerExtension`
  override, **not** a `#[func]` exposed to GDScript — calling it directly on
  the peer instance raises "Nonexistent function". Use `multiplayer.is_server()`
  on the `SceneTree`'s `MultiplayerAPI` instead.
- The host must not call `get_tree().quit()` immediately after determining
  pass/fail for the whole run — `NodeTunnelPeer.poll()` (which flushes
  queued outgoing RPC packets to the UDP socket) needs at least one more
  `_process` frame to run first, or the final packet never leaves the
  process. `test_runner.gd` adds a 1s grace period between "done" and
  actually quitting.
- `get_rooms()` only works while authenticated-but-not-in-a-room; calling
  it after joining/hosting gets rejected by the relay with a
  `Packet::Error` (`"Unexpected packet for current state"`). Request the
  room list before calling `host_room`/`join_room`.
- Don't mix raw `MultiplayerPeer.put_packet`/`get_packet` with an active
  `multiplayer.multiplayer_peer` — use `rpc_id()` for all custom data-plane
  traffic once the high-level API owns the peer (see "Why RPCs, not raw
  packets" above).
- A scenario that has nothing for one role to actively do (e.g. the host in
  `latency`, which only echoes pings via RPC) still needs to explicitly
  mark itself pass/fail and advance its own `state` — it won't happen
  implicitly just because RPC handlers keep responding.

## Extending this test

To cover more of the protocol surface (e.g. `update_room()`, forced
disconnect / relay error handling, more than 2 peers, private-room
exclusion from listing with a second concurrently-hosted room), add a new
entry to `scenario_order` and a `_process_<name>()` handler following the
existing pattern: mark running, do work, call `_pass_scenario`/
`_fail_scenario`, then `_advance_from` to the next state.
