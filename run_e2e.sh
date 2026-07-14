#!/bin/bash
# NodeTunnel end-to-end test orchestrator.
#
# Starts a local relay-server, then runs two headless Godot processes
# (a "host" and a "client") that use the NodeTunnelPeer GDExtension to
# connect to the relay, authenticate, host/join a room, and exchange a
# ping/pong over the high-level multiplayer RPC API. Exits 0 if both
# roles report success, non-zero otherwise.
#
# Usage: ./run_e2e.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

RELAY_BIN="$REPO_ROOT/relay-server/target/release/relay-server"
GODOT_BIN="$REPO_ROOT/tmp/godot-bin/Godot_v4.7-stable_linux.x86_64"
ENV_FILE="$SCRIPT_DIR/relay.env"
PROJECT_DIR="$SCRIPT_DIR"

RUN_DIR="$SCRIPT_DIR/run"
rm -rf "$RUN_DIR"
mkdir -p "$RUN_DIR"

RELAY_LOG="$RUN_DIR/relay.log"
HOST_LOG="$RUN_DIR/host.log"
CLIENT_LOG="$RUN_DIR/client.log"
HOST_RESULT="$RUN_DIR/host_result.json"
CLIENT_RESULT="$RUN_DIR/client_result.json"
ROOM_FILE="$RUN_DIR/room_id.txt"

RELAY_ADDR="127.0.0.1:8080"
APP_ID="e2e_test"

RELAY_PID=""
HOST_PID=""
CLIENT_PID=""

cleanup() {
	for pid in "$CLIENT_PID" "$HOST_PID" "$RELAY_PID"; do
		if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
			kill "$pid" 2>/dev/null
			wait "$pid" 2>/dev/null
		fi
	done
}
trap cleanup EXIT

fail() {
	echo "FAIL: $1" >&2
	exit 1
}

[[ -x "$RELAY_BIN" ]] || fail "relay-server binary not found/executable at $RELAY_BIN (build it first)"
[[ -x "$GODOT_BIN" ]] || fail "Godot binary not found/executable at $GODOT_BIN"
[[ -f "$PROJECT_DIR/project.godot" ]] || fail "project.godot not found in $PROJECT_DIR"

echo "== Starting relay-server =="
(
	cd "$SCRIPT_DIR"
	set -a
	# shellcheck disable=SC1090
	source "$ENV_FILE"
	set +a
	exec "$RELAY_BIN"
) >"$RELAY_LOG" 2>&1 &
RELAY_PID=$!

# Wait for the relay to bind its UDP port before launching clients.
READY=0
for i in $(seq 1 50); do
	if ! kill -0 "$RELAY_PID" 2>/dev/null; then
		break
	fi
	if grep -q "relay server started" "$RELAY_LOG" 2>/dev/null; then
		READY=1
		break
	fi
	sleep 0.1
done

if ! kill -0 "$RELAY_PID" 2>/dev/null; then
	echo "---- relay.log ----"
	cat "$RELAY_LOG"
	fail "relay-server exited before becoming ready"
fi
if [[ "$READY" -ne 1 ]]; then
	echo "---- relay.log ----"
	cat "$RELAY_LOG"
	fail "relay-server did not report ready within timeout"
fi
echo "relay-server ready (pid $RELAY_PID)"

echo "== Starting host peer =="
(
	cd "$PROJECT_DIR"
	exec "$GODOT_BIN" --headless --path "$PROJECT_DIR" -- \
		--role=host --relay="$RELAY_ADDR" --app_id="$APP_ID" \
		--result="$HOST_RESULT" --room_file="$ROOM_FILE"
) >"$HOST_LOG" 2>&1 &
HOST_PID=$!

# Give the host a brief head start so it authenticates/hosts before the
# client tries to join (client also polls for the room file, so this is
# a soft optimization, not a hard requirement).
sleep 1

echo "== Starting client peer =="
(
	cd "$PROJECT_DIR"
	exec "$GODOT_BIN" --headless --path "$PROJECT_DIR" -- \
		--role=client --relay="$RELAY_ADDR" --app_id="$APP_ID" \
		--result="$CLIENT_RESULT" --room_file="$ROOM_FILE"
) >"$CLIENT_LOG" 2>&1 &
CLIENT_PID=$!

echo "== Waiting for host and client to finish =="
HOST_EXIT=0
CLIENT_EXIT=0
wait "$HOST_PID" || HOST_EXIT=$?
wait "$CLIENT_PID" || CLIENT_EXIT=$?
HOST_PID=""
CLIENT_PID=""

echo
echo "== host.log =="
cat "$HOST_LOG"
echo
echo "== client.log =="
cat "$CLIENT_LOG"
echo
echo "== relay.log =="
cat "$RELAY_LOG"
echo

PASS=1

if [[ "$HOST_EXIT" -ne 0 ]]; then
	echo "FAIL: host process exited with code $HOST_EXIT"
	PASS=0
fi
if [[ "$CLIENT_EXIT" -ne 0 ]]; then
	echo "FAIL: client process exited with code $CLIENT_EXIT"
	PASS=0
fi

if [[ -f "$HOST_RESULT" ]]; then
	echo "== host_result.json =="
	cat "$HOST_RESULT"
	echo
	HOST_SUCCESS=$(grep -o '"success": *[a-z]*' "$HOST_RESULT" | grep -o '[a-z]*$')
	[[ "$HOST_SUCCESS" == "true" ]] || { echo "FAIL: host result reports failure"; PASS=0; }
else
	echo "FAIL: host result file missing ($HOST_RESULT)"
	PASS=0
fi

if [[ -f "$CLIENT_RESULT" ]]; then
	echo "== client_result.json =="
	cat "$CLIENT_RESULT"
	echo
	CLIENT_SUCCESS=$(grep -o '"success": *[a-z]*' "$CLIENT_RESULT" | grep -o '[a-z]*$')
	[[ "$CLIENT_SUCCESS" == "true" ]] || { echo "FAIL: client result reports failure"; PASS=0; }
else
	echo "FAIL: client result file missing ($CLIENT_RESULT)"
	PASS=0
fi

if [[ "$PASS" -eq 1 ]]; then
	echo "== E2E TEST PASSED =="
	exit 0
else
	echo "== E2E TEST FAILED =="
	exit 1
fi
