extends Node
## Headless E2E test runner for NodeTunnel.
##
## Runs as either "host" or "client" role, selected via CLI user args:
##   --role=host   --relay=127.0.0.1:8080 --app_id=e2e_test --result=/path/host_result.json
##   --role=client --relay=127.0.0.1:8080 --app_id=e2e_test --result=/path/client_result.json --room=<room_id_file>
##
## Each role exits the process with code 0 on success, 1 on failure/timeout,
## and writes a small JSON result file describing what happened for the
## orchestration script to inspect.

const TIMEOUT_SECONDS := 20.0
const PING_MESSAGE := "ping-from-client"
const PONG_MESSAGE := "pong-from-host"

var peer: NodeTunnelPeer
var role: String = ""
var relay_address: String = "127.0.0.1:8080"
var app_id: String = "e2e_test"
var result_path: String = ""
var room_file_path: String = ""

var elapsed: float = 0.0
var finished: bool = false
var quit_at: float = -1.0
var quit_code: int = 0

# Grace period after "success"/"failure" is determined, to allow the
# NodeTunnelPeer's poll() to flush any outgoing packets (e.g. the host's
# pong reply) before the process tears down its socket.
const QUIT_GRACE_SECONDS := 1.0

var log_lines: Array = []
var events := {
	"authenticated": false,
	"room_connected": false,
	"peer_connected": false,
	"data_exchanged": false,
	"error": "",
}
var ping_sent: bool = false

func _ready() -> void:
	_parse_args()
	_log("role=%s relay=%s app_id=%s" % [role, relay_address, app_id])

	multiplayer.peer_connected.connect(_on_peer_connected)
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)

	peer = NodeTunnelPeer.new()
	peer.error.connect(_on_error)
	peer.authenticated.connect(_on_authenticated)
	peer.room_connected.connect(_on_room_connected)
	peer.rooms_received.connect(_on_rooms_received)

	var err := peer.connect_to_relay(relay_address, app_id)
	if err != OK:
		_fail("connect_to_relay returned error code %d" % err)
		return

	multiplayer.multiplayer_peer = peer

func _parse_args() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--role="):
			role = arg.substr(len("--role="))
		elif arg.begins_with("--relay="):
			relay_address = arg.substr(len("--relay="))
		elif arg.begins_with("--app_id="):
			app_id = arg.substr(len("--app_id="))
		elif arg.begins_with("--result="):
			result_path = arg.substr(len("--result="))
		elif arg.begins_with("--room_file="):
			room_file_path = arg.substr(len("--room_file="))

func _log(msg: String) -> void:
	var line := "[%.2fs][%s] %s" % [elapsed, role, msg]
	print(line)
	log_lines.append(line)

func _process(delta: float) -> void:
	elapsed += delta

	if quit_at >= 0.0:
		if elapsed >= quit_at:
			get_tree().quit(quit_code)
		return

	if finished:
		return

	if elapsed >= TIMEOUT_SECONDS:
		_fail("timed out after %.1fs waiting for test to complete" % TIMEOUT_SECONDS)
		return

	# Client: once room is connected, send a ping via RPC to the host.
	if role == "client" and events.room_connected and not ping_sent:
		if multiplayer.multiplayer_peer.get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTED:
			ping_sent = true
			_log("sending ping to host")
			rpc_id(1, "receive_ping", PING_MESSAGE)

func _on_authenticated() -> void:
	_log("authenticated")
	events.authenticated = true

	if role == "host":
		var err := peer.host_room(true, "e2e-test-room")
		if err != OK:
			_fail("host_room returned error code %d" % err)
	elif role == "client":
		var room_id := _wait_for_room_id()
		if room_id == "":
			_fail("no room id available to join")
			return
		var err := peer.join_room(room_id, "")
		if err != OK:
			_fail("join_room returned error code %d" % err)

func _wait_for_room_id() -> String:
	# Room id is written by the host process to room_file_path once it hosts.
	# Poll briefly for the file to appear (host may not have written yet).
	if room_file_path == "":
		return ""
	for i in range(50):
		if FileAccess.file_exists(room_file_path):
			var f := FileAccess.open(room_file_path, FileAccess.READ)
			var content := f.get_as_text().strip_edges()
			f.close()
			if content != "":
				return content
		OS.delay_msec(100)
	return ""

func _on_room_connected() -> void:
	_log("room_connected room_id=%s is_server=%s" % [peer.room_id, multiplayer.is_server()])
	events.room_connected = true

	if role == "host" and room_file_path != "":
		var f := FileAccess.open(room_file_path, FileAccess.WRITE)
		f.store_string(String(peer.room_id))
		f.close()
		_log("wrote room id to %s" % room_file_path)

func _on_rooms_received(_rooms) -> void:
	pass

func _on_peer_connected(id: int) -> void:
	_log("peer_connected id=%d" % id)
	events.peer_connected = true

func _on_peer_disconnected(id: int) -> void:
	_log("peer_disconnected id=%d" % id)

func _on_error(msg: String) -> void:
	_fail("relay error: %s" % msg)

@rpc("any_peer", "reliable", "call_remote")
func receive_ping(msg: String) -> void:
	_log("host received ping: %s" % msg)
	var sender_id := multiplayer.get_remote_sender_id()
	rpc_id(sender_id, "receive_pong", PONG_MESSAGE)
	events.data_exchanged = true
	_maybe_succeed()

@rpc("any_peer", "reliable", "call_remote")
func receive_pong(msg: String) -> void:
	_log("client received pong: %s" % msg)
	events.data_exchanged = true
	_maybe_succeed()

func _maybe_succeed() -> void:
	if events.authenticated and events.room_connected and events.data_exchanged:
		# Host also needs peer_connected to have fired to prove the
		# high-level multiplayer API recognized the joined peer.
		if role == "client" or events.peer_connected:
			_succeed()

func _succeed() -> void:
	if finished:
		return
	finished = true
	_log("SUCCESS")
	_write_result(true, "")
	quit_code = 0
	quit_at = elapsed + QUIT_GRACE_SECONDS

func _fail(reason: String) -> void:
	if finished:
		return
	finished = true
	events.error = reason
	_log("FAILURE: %s" % reason)
	_write_result(false, reason)
	quit_code = 1
	quit_at = elapsed + QUIT_GRACE_SECONDS

func _write_result(success: bool, error_message: String) -> void:
	if result_path == "":
		return
	var data := {
		"role": role,
		"success": success,
		"error": error_message,
		"events": events,
		"elapsed": elapsed,
		"log": log_lines,
	}
	var f := FileAccess.open(result_path, FileAccess.WRITE)
	f.store_string(JSON.stringify(data, "  "))
	f.close()
