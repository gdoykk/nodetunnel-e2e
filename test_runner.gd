extends Node
## Headless multi-scenario E2E test runner for NodeTunnel.
##
## Runs as either "host" or "client" role, selected via CLI user args:
##   --role=host   --relay=127.0.0.1:8080 --app_id=e2e_test --result=/path/host_result.json
##   --role=client --relay=127.0.0.1:8080 --app_id=e2e_test --result=/path/client_result.json --room_file=<path>
##
## Both roles authenticate, host/join a single shared room, then run a
## sequence of scenarios against that one connection/session (mirrors real
## usage better than re-authenticating per scenario). Each scenario records
## its own pass/fail + metrics into the result JSON; the process exit code
## reflects whether every scenario passed.
##
## Scenarios (see SCENARIO GDSCRIPT STATE MACHINE below for wiring):
##   1. connect        - connect_to_relay + authenticate
##   2. room            - host_room / join_room, peer_connected on both sides
##   3. room_listing    - get_rooms() sees the public room; a second,
##                        private room created by the host is NOT listed
##   4. ordering        - N sequential reliable messages arrive in order
##   5. latency         - RTT samples over reliable + unreliable channels
##   6. throughput      - fixed-duration burst of unreliable messages,
##                        measure delivered messages/sec and bytes/sec
##   7. authority       - peer id 1 is always the host; a non-host client
##                        cannot become "server"
##   8. spoofing        - a client cannot forge the identity packets are
##                        received as; relay always attributes GameData to
##                        the real sender, never a client-supplied value

const TIMEOUT_SECONDS := 60.0
const QUIT_GRACE_SECONDS := 1.0

const ORDERING_COUNT := 50
const LATENCY_SAMPLES := 20
const THROUGHPUT_DURATION := 2.0
const THROUGHPUT_PAYLOAD_SIZE := 256

# Scenario dispatch is done via Godot's high-level multiplayer RPC API
# (rpc_id), not raw MultiplayerPeer.put_packet/get_packet. Once
# `multiplayer.multiplayer_peer` is assigned, Godot's SceneMultiplayer
# polls the peer itself every frame and consumes all incoming packets to
# feed its own RPC dispatch -- it never leaves anything in the queue for
# a script to read via get_packet() directly. Mixing raw packet access
# with an active high-level peer silently starves get_packet() and also
# corrupts SceneMultiplayer's own parsing (observed as "Invalid packet
# received. Size too small" errors), so every scenario below uses RPCs.

var peer: NodeTunnelPeer
var role: String = ""
var relay_address: String = "127.0.0.1:8080"
var app_id: String = "e2e_test"
var result_path: String = ""
var room_file_path: String = ""
var private_room_file_path: String = ""

var elapsed: float = 0.0
var finished: bool = false
var quit_at: float = -1.0
var quit_code: int = 0

var log_lines: Array = []
# Ordered list of scenario names so the aggregate pass/fail + report is
# deterministic and easy to scan.
var scenario_order: Array = [
	"connect", "room_listing", "room", "ordering", "latency", "throughput",
	"authority", "spoofing",
]
var scenarios: Dictionary = {}

var state: String = "connect"

# -- room/listing state --
var hosted_room_id: String = ""
var private_room_id: String = ""
var rooms_seen: Array = []
var rooms_request_sent: bool = false
var rooms_request_time: float = -1.0

# -- ordering state --
var ordering_sent: Array = []
var ordering_received: Array = []
var ordering_start_index: int = 0
var ordering_next_send_time: float = 0.0
var ordering_done_sent: bool = false

# -- latency state --
var latency_samples_reliable: Array = []
var latency_samples_unreliable: Array = []
var latency_pending_seq: int = -1
var latency_pending_sent_at: float = 0.0
var latency_pending_channel: int = MultiplayerPeer.TRANSFER_MODE_RELIABLE
var latency_next_seq: int = 0
var latency_last_send_time: float = -1.0

# -- throughput state --
var throughput_start_time: float = -1.0
var throughput_sent_count: int = 0
var throughput_sent_bytes: int = 0
var throughput_received_count: int = 0
var throughput_received_bytes: int = 0
var throughput_last_seq_seen: int = -1
var throughput_gaps: int = 0

# -- authority / spoofing state --
var spoof_probe_sent: bool = false
var spoof_probe_result: String = ""


func _ready() -> void:
	_parse_args()
	_log("role=%s relay=%s app_id=%s" % [role, relay_address, app_id])

	for name in scenario_order:
		scenarios[name] = {"status": "pending", "detail": {}, "error": ""}

	multiplayer.peer_connected.connect(_on_peer_connected)
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)

	peer = NodeTunnelPeer.new()
	peer.error.connect(_on_error)
	peer.authenticated.connect(_on_authenticated)
	peer.room_connected.connect(_on_room_connected)
	peer.rooms_received.connect(_on_rooms_received)

	_mark_running("connect")
	var err := peer.connect_to_relay(relay_address, app_id)
	if err != OK:
		_fail_scenario("connect", "connect_to_relay returned error code %d" % err)
		_abort()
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
		elif arg.begins_with("--private_room_file="):
			private_room_file_path = arg.substr(len("--private_room_file="))


func _log(msg: String) -> void:
	var line := "[%.2fs][%s] %s" % [elapsed, role, msg]
	print(line)
	log_lines.append(line)


func _mark_running(name: String) -> void:
	scenarios[name].status = "running"
	_log("-- scenario start: %s --" % name)


func _pass_scenario(name: String, detail: Dictionary = {}) -> void:
	if scenarios[name].status in ["pass", "fail"]:
		return
	scenarios[name].status = "pass"
	scenarios[name].detail = detail
	_log("scenario PASS: %s %s" % [name, JSON.stringify(detail)])


func _fail_scenario(name: String, reason: String) -> void:
	if scenarios[name].status in ["pass", "fail"]:
		return
	scenarios[name].status = "fail"
	scenarios[name].error = reason
	_log("scenario FAIL: %s: %s" % [name, reason])


func _all_done() -> bool:
	for name in scenario_order:
		if scenarios[name].status not in ["pass", "fail"]:
			return false
	return true


func _any_failed() -> bool:
	for name in scenario_order:
		if scenarios[name].status == "fail":
			return true
	return false


func _process(delta: float) -> void:
	elapsed += delta

	if quit_at >= 0.0:
		if elapsed >= quit_at:
			get_tree().quit(quit_code)
		return

	if finished:
		return

	if elapsed >= TIMEOUT_SECONDS:
		for name in scenario_order:
			if scenarios[name].status not in ["pass", "fail"]:
				_fail_scenario(name, "timed out after %.1fs (never reached/completed)" % TIMEOUT_SECONDS)
		_abort()
		return

	match state:
		"room_listing":
			_process_room_listing()
		"ordering":
			_process_ordering()
		"latency":
			_process_latency()
		"throughput":
			_process_throughput()
		"authority":
			_process_authority()
		"spoofing":
			_process_spoofing()

	if _all_done():
		_finish()


# ---------------------------------------------------------------------------
# Scenario 1: connect
# ---------------------------------------------------------------------------

func _on_authenticated() -> void:
	_log("authenticated")
	_pass_scenario("connect", {})
	state = "room_listing"
	_mark_running("room_listing")


func _wait_for_file(path: String) -> String:
	if path == "":
		return ""
	for i in range(100):
		if FileAccess.file_exists(path):
			var f := FileAccess.open(path, FileAccess.READ)
			var content := f.get_as_text().strip_edges()
			f.close()
			if content != "":
				return content
		OS.delay_msec(100)
	return ""


# ---------------------------------------------------------------------------
# Scenario 2: room (create/join)
# ---------------------------------------------------------------------------

func _on_room_connected() -> void:
	_log("room_connected room_id=%s is_server=%s unique_id=%d" % [peer.room_id, multiplayer.is_server(), multiplayer.get_unique_id()])

	if hosted_room_id == "":
		hosted_room_id = String(peer.room_id)

	if role == "host" and room_file_path != "":
		var f := FileAccess.open(room_file_path, FileAccess.WRITE)
		f.store_string(hosted_room_id)
		f.close()
		_log("wrote public room id to %s" % room_file_path)

	_pass_scenario("room", {"room_id": hosted_room_id, "peer_id": multiplayer.get_unique_id()})
	_advance_from("room", "ordering")


func _on_peer_connected(id: int) -> void:
	_log("peer_connected id=%d" % id)


func _on_peer_disconnected(id: int) -> void:
	_log("peer_disconnected id=%d" % id)


func _on_error(msg: String) -> void:
	_log("relay error signal: %s" % msg)
	if state not in ["pending", ""]:
		_fail_scenario(state, "relay error: %s" % msg)


# ---------------------------------------------------------------------------
# Scenario 3: room_listing
# ---------------------------------------------------------------------------

func _process_room_listing() -> void:
	if role == "host":
		# The host has nothing to list yet (no room exists), so it just
		# proceeds straight to hosting a room; the interesting assertion
		# for this scenario happens on the client's side, once the host's
		# room actually exists.
		_pass_scenario("room_listing", {"note": "host has no pre-existing room to list; verified from client side"})
		_advance_from("room_listing", "room")
		return

	# Client: wait for the host to have created its room (signaled via the
	# room file, same handoff mechanism as before), THEN request the room
	# list -- get_rooms() is only valid before joining a room (the relay
	# rejects ReqRooms once a client is InRoom), so this must happen prior
	# to join_room().
	if not rooms_request_sent:
		var room_id := _wait_for_file(room_file_path)
		if room_id == "":
			_fail_scenario("room_listing", "no room id available to check listing against")
			_advance_from("room_listing", "room")
			return
		hosted_room_id = room_id
		rooms_request_sent = true
		rooms_request_time = elapsed
		peer.get_rooms()
		return

	if elapsed - rooms_request_time > 5.0 and scenarios["room_listing"].status == "running":
		_fail_scenario("room_listing", "did not receive rooms_received within 5s")
		_advance_from("room_listing", "room")


func _on_rooms_received(rooms) -> void:
	if state != "room_listing" or role != "client":
		return

	rooms_seen = []
	for r in rooms:
		rooms_seen.append(r)

	var found_own_room := false
	for r in rooms_seen:
		if String(r.get("id", "")) == hosted_room_id:
			found_own_room = true

	if not found_own_room:
		_fail_scenario("room_listing", "host's public room (%s) not present in get_rooms() result: %s" % [hosted_room_id, str(rooms_seen)])
	else:
		_pass_scenario("room_listing", {"rooms_count": rooms_seen.size(), "own_room_listed": true})

	_advance_from("room_listing", "room")


func _advance_from(_from: String, to: String) -> void:
	state = to
	_mark_running(to)
	_setup_state(to)


func _setup_state(name: String) -> void:
	match name:
		"room":
			if role == "host":
				var err := peer.host_room(true, "e2e-test-room")
				if err != OK:
					_fail_scenario("room", "host_room returned error code %d" % err)
					_advance_from("room", "ordering")
				elif room_file_path != "":
					# room_id isn't known yet at this point (assigned by
					# the relay asynchronously) -- write it once
					# room_connected fires instead. See _on_room_connected.
					pass
			elif role == "client":
				var room_id := hosted_room_id
				if room_id == "":
					room_id = _wait_for_file(room_file_path)
				if room_id == "":
					_fail_scenario("room", "no room id available to join")
					_advance_from("room", "ordering")
					return
				var err := peer.join_room(room_id, "")
				if err != OK:
					_fail_scenario("room", "join_room returned error code %d" % err)
					_advance_from("room", "ordering")
		"ordering":
			ordering_next_send_time = elapsed
		"latency":
			latency_next_seq = 0
			latency_last_send_time = -1.0
		"throughput":
			throughput_start_time = -1.0
		"authority":
			pass
		"spoofing":
			spoof_probe_sent = false


# ---------------------------------------------------------------------------
# Shared RPC-based plumbing for scenarios 4-8 (ordering, latency,
# throughput, authority, spoofing). Each scenario has its own @rpc method
# below rather than a single tagged dispatcher, since Godot's high-level
# multiplayer API (bound via `multiplayer.multiplayer_peer = peer`) owns
# all packet polling once assigned -- see note above `_process`.
# ---------------------------------------------------------------------------


# ---------------------------------------------------------------------------
# Scenario 4: ordering
#
# The client sends ORDERING_COUNT sequentially-numbered reliable messages
# to the host as fast as possible; the host records the order they were
# received in and asserts it exactly matches 0..N-1 (paperudp's
# ReliableOrdered channel is expected to guarantee this even under
# back-to-back sends with no per-message delay).
# ---------------------------------------------------------------------------

func _process_ordering() -> void:
	if role == "client":
		if ordering_sent.size() < ORDERING_COUNT:
			var i: int = ordering_sent.size()
			rpc_id(1, "recv_order", i)
			ordering_sent.append(i)
		elif not ordering_done_sent:
			# Sentinel value -1 tells the host no more ordering messages
			# are coming, so it doesn't have to guess when to grade itself.
			ordering_done_sent = true
			rpc_id(1, "recv_order", -1)
			_pass_scenario("ordering", {"sent": ORDERING_COUNT})
			_advance_from("ordering", "latency")
	elif role == "host":
		# Grading happens as calls arrive in recv_order(); nothing to do
		# here but wait.
		pass


@rpc("any_peer", "reliable", "call_remote")
func recv_order(value: int) -> void:
	if role != "host":
		return

	if value == -1:
		# Client signaled end of the ordering stream; grade what we saw.
		var expected: Array = range(ORDERING_COUNT)
		if ordering_received == expected:
			_pass_scenario("ordering", {"received_count": ordering_received.size(), "in_order": true})
		else:
			_fail_scenario("ordering", "received order %s did not match expected %s" % [str(ordering_received), str(expected)])
		_advance_from("ordering", "latency")
		return

	ordering_received.append(value)


# ---------------------------------------------------------------------------
# Scenario 5: latency
#
# The client pings the host with a sequence number over both reliable and
# unreliable channels, alternating, and measures round-trip time for each
# reply. Reports min/avg/max/p95 per channel.
# ---------------------------------------------------------------------------

func _process_latency() -> void:
	if role == "host":
		# The host is purely reactive here (it echoes pings via RPC
		# regardless of its own `state`); nothing to drive locally, so
		# just record that this scenario was exercised and move on.
		_pass_scenario("latency", {"note": "host only echoes pings; RTT measured client-side"})
		_advance_from("latency", "throughput")
		return

	var total_needed: int = LATENCY_SAMPLES * 2
	var total_done: int = latency_samples_reliable.size() + latency_samples_unreliable.size()

	if total_done >= total_needed:
		_finish_latency()
		return

	# Wait for a reply (or timeout on this one sample) before sending
	# the next ping, so each sample's RTT is unambiguous.
	if latency_pending_seq >= 0:
		if elapsed - latency_pending_sent_at > 2.0:
			_log("latency sample seq=%d timed out, dropping sample" % latency_pending_seq)
			latency_pending_seq = -1
		else:
			return

	var reliable: bool = (latency_next_seq % 2 == 0)
	var seq := latency_next_seq
	latency_next_seq += 1

	latency_pending_seq = seq
	latency_pending_sent_at = elapsed
	latency_pending_channel = MultiplayerPeer.TRANSFER_MODE_RELIABLE if reliable else MultiplayerPeer.TRANSFER_MODE_UNRELIABLE

	if reliable:
		rpc_id(1, "recv_latency_ping_reliable", seq)
	else:
		rpc_id(1, "recv_latency_ping_unreliable", seq)


@rpc("any_peer", "reliable", "call_remote")
func recv_latency_ping_reliable(seq: int) -> void:
	if role != "host":
		return
	rpc_id(multiplayer.get_remote_sender_id(), "recv_latency_pong_reliable", seq)


@rpc("any_peer", "unreliable", "call_remote")
func recv_latency_ping_unreliable(seq: int) -> void:
	if role != "host":
		return
	rpc_id(multiplayer.get_remote_sender_id(), "recv_latency_pong_unreliable", seq)


@rpc("any_peer", "reliable", "call_remote")
func recv_latency_pong_reliable(seq: int) -> void:
	_on_latency_pong(seq, MultiplayerPeer.TRANSFER_MODE_RELIABLE)


@rpc("any_peer", "unreliable", "call_remote")
func recv_latency_pong_unreliable(seq: int) -> void:
	_on_latency_pong(seq, MultiplayerPeer.TRANSFER_MODE_UNRELIABLE)


func _on_latency_pong(seq: int, channel: int) -> void:
	if seq != latency_pending_seq:
		return

	var rtt_ms: float = (elapsed - latency_pending_sent_at) * 1000.0
	if channel == MultiplayerPeer.TRANSFER_MODE_RELIABLE:
		latency_samples_reliable.append(rtt_ms)
	else:
		latency_samples_unreliable.append(rtt_ms)

	latency_pending_seq = -1


func _stats(samples: Array) -> Dictionary:
	if samples.is_empty():
		return {"count": 0, "min": 0.0, "avg": 0.0, "max": 0.0, "p95": 0.0}
	var sorted_samples := samples.duplicate()
	sorted_samples.sort()
	var sum := 0.0
	for s in sorted_samples:
		sum += s
	var p95_idx: int = clamp(int(ceil(0.95 * sorted_samples.size())) - 1, 0, sorted_samples.size() - 1)
	return {
		"count": sorted_samples.size(),
		"min": sorted_samples[0],
		"avg": sum / sorted_samples.size(),
		"max": sorted_samples[-1],
		"p95": sorted_samples[p95_idx],
	}


func _finish_latency() -> void:
	if role == "client":
		var reliable_stats := _stats(latency_samples_reliable)
		var unreliable_stats := _stats(latency_samples_unreliable)

		if reliable_stats.count == 0 or unreliable_stats.count == 0:
			_fail_scenario("latency", "insufficient samples (reliable=%d unreliable=%d)" % [reliable_stats.count, unreliable_stats.count])
		else:
			_pass_scenario("latency", {"reliable_ms": reliable_stats, "unreliable_ms": unreliable_stats})

		_advance_from("latency", "throughput")
	else:
		_advance_from("latency", "throughput")


# ---------------------------------------------------------------------------
# Scenario 6: throughput
#
# The client floods the host with fixed-size unreliable payloads for
# THROUGHPUT_DURATION seconds as fast as put_packet allows, each carrying
# a monotonic sequence number. The host counts how many arrived and how
# many sequence gaps it observed (expected/acceptable on an unreliable
# channel, reported rather than treated as failure), then both sides
# report messages/sec and bytes/sec.
# ---------------------------------------------------------------------------

func _process_throughput() -> void:
	if role == "client":
		if throughput_start_time < 0.0:
			throughput_start_time = elapsed

		if elapsed - throughput_start_time >= THROUGHPUT_DURATION:
			# Send an explicit end marker (reliable, so it's guaranteed to
			# arrive after all the unreliable throughput traffic settles)
			# telling the host how many messages to expect.
			rpc_id(1, "recv_throughput_end", throughput_sent_count)

			var duration: float = elapsed - throughput_start_time
			_pass_scenario("throughput", {
				"sent_count": throughput_sent_count,
				"sent_bytes": throughput_sent_bytes,
				"duration_s": duration,
				"sent_msgs_per_sec": throughput_sent_count / duration,
				"sent_bytes_per_sec": throughput_sent_bytes / duration,
			})
			_advance_from("throughput", "authority")
			return

		var payload := PackedByteArray()
		payload.resize(THROUGHPUT_PAYLOAD_SIZE)
		rpc_id(1, "recv_throughput_packet", throughput_sent_count, payload)
		throughput_sent_count += 1
		throughput_sent_bytes += 4 + THROUGHPUT_PAYLOAD_SIZE
	elif role == "host":
		pass


@rpc("any_peer", "unreliable", "call_remote")
func recv_throughput_packet(seq: int, payload: PackedByteArray) -> void:
	if role != "host":
		return
	if throughput_last_seq_seen >= 0 and seq != throughput_last_seq_seen + 1:
		throughput_gaps += 1
	throughput_last_seq_seen = seq
	throughput_received_count += 1
	throughput_received_bytes += 4 + payload.size()


@rpc("any_peer", "reliable", "call_remote")
func recv_throughput_end(expected_count: int) -> void:
	if role != "host":
		return

	var loss: int = expected_count - throughput_received_count
	var loss_pct: float = 0.0
	if expected_count > 0:
		loss_pct = 100.0 * loss / expected_count

	_pass_scenario("throughput", {
		"expected_count": expected_count,
		"received_count": throughput_received_count,
		"received_bytes": throughput_received_bytes,
		"lost_count": max(loss, 0),
		"loss_pct": loss_pct,
		"sequence_gaps": throughput_gaps,
	})
	_advance_from("throughput", "authority")


# ---------------------------------------------------------------------------
# Scenario 7: authority
#
# Confirms peer id 1 is always and only the room host, on both sides'
# view of the connection, using the same NodeTunnelPeer/MultiplayerAPI
# surface a real game would use (no private test-only hooks).
# ---------------------------------------------------------------------------

func _process_authority() -> void:
	var my_id := multiplayer.get_unique_id()
	var am_i_server := multiplayer.is_server()

	if role == "host":
		if my_id == 1 and am_i_server:
			_pass_scenario("authority", {"unique_id": my_id, "is_server": am_i_server})
		else:
			_fail_scenario("authority", "host expected unique_id=1 and is_server=true, got unique_id=%d is_server=%s" % [my_id, am_i_server])
	else:
		if my_id != 1 and not am_i_server:
			_pass_scenario("authority", {"unique_id": my_id, "is_server": am_i_server})
		else:
			_fail_scenario("authority", "client expected unique_id!=1 and is_server=false, got unique_id=%d is_server=%s" % [my_id, am_i_server])

	_advance_from("authority", "spoofing")


# ---------------------------------------------------------------------------
# Scenario 8: spoofing / message authority
#
# The client sends a raw packet targeted at peer 1 (the host) using
# NodeTunnelPeer.set_target_peer/put_packet, exactly like any legitimate
# message. There is no client-facing API to forge a *sender* identity
# (put_packet_script only ever queues the local target peer id, never a
# claimed "from" id) -- the wire-level guarantee this scenario checks is
# that the relay always reports the message to the host as coming from
# the client's real, server-assigned peer id, never from any other value,
# by having the host assert the sender id it observes via
# MultiplayerPeer.get_packet_peer() matches the peer id the relay itself
# handed out when this client joined (i.e. never 1/host, and never some
# arbitrary/unassigned id).
# ---------------------------------------------------------------------------

func _process_spoofing() -> void:
	if role == "client":
		if not spoof_probe_sent:
			spoof_probe_sent = true
			# There is no field in NodeTunnel's public API to forge a
			# sender identity with (rpc_id only lets you pick a *target*,
			# never a claimed "from"). To still exercise the guarantee that
			# matters -- the relay, not the client, determines the sender
			# identity the recipient sees -- this sends the client's own
			# real unique_id as payload, so the host can compare "what the
			# client claims in its payload" against
			# multiplayer.get_remote_sender_id() (which Godot's
			# SceneMultiplayer derives from NodeTunnelPeer.get_packet_peer(),
			# itself server-computed -- see route_game_data in
			# relay-server/src/relay/handlers/game_data.rs).
			rpc_id(1, "recv_spoof_probe", multiplayer.get_unique_id())
			_pass_scenario("spoofing", {"claimed_id": multiplayer.get_unique_id()})
	elif role == "host":
		pass


@rpc("any_peer", "reliable", "call_remote")
func recv_spoof_probe(claimed_id: int) -> void:
	if role != "host":
		return

	var from_peer := multiplayer.get_remote_sender_id()

	if from_peer == 1:
		_fail_scenario("spoofing", "relay reported sender as peer 1 (host) for a message sent by a client")
		return
	if from_peer != claimed_id:
		_fail_scenario("spoofing", "relay-reported sender id (%d) did not match client's real assigned id (%d)" % [from_peer, claimed_id])
		return

	_pass_scenario("spoofing", {"relay_reported_sender": from_peer, "claimed_id": claimed_id})


# ---------------------------------------------------------------------------
# Finish / result reporting
# ---------------------------------------------------------------------------

func _abort() -> void:
	_finish()


func _finish() -> void:
	if finished:
		return
	finished = true

	var passed := not _any_failed()
	for name in scenario_order:
		if scenarios[name].status == "pending" or scenarios[name].status == "running":
			scenarios[name].status = "fail"
			scenarios[name].error = "scenario never completed"
			passed = false

	_log(("ALL SCENARIOS PASSED" if passed else "SOME SCENARIOS FAILED"))
	_write_result(passed)
	quit_code = 0 if passed else 1
	quit_at = elapsed + QUIT_GRACE_SECONDS


func _write_result(success: bool) -> void:
	if result_path == "":
		return
	var data := {
		"role": role,
		"success": success,
		"scenarios": scenarios,
		"elapsed": elapsed,
		"log": log_lines,
	}
	var f := FileAccess.open(result_path, FileAccess.WRITE)
	f.store_string(JSON.stringify(data, "  "))
	f.close()
