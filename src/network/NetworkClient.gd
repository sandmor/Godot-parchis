extends Node
## WebSocket client for the Python game server (server/PROTOCOL.md).
## Registered as the NetClient autoload. It owns the connection, the session
## (account, room, seat), the Berkeley clock offset, and turns server messages
## into signals. It never decides anything about the game: the server does.

signal connection_changed(connected: bool)
signal connect_failed(url: String)
signal server_error(code: String, message: String)
signal auth_changed
signal room_changed
signal room_left
signal game_message(message: Dictionary)
signal chat_received(sender: Dictionary, text: String)
signal room_list_received(rooms: Array)
signal stats_received(stats: Dictionary)
signal leaderboard_received(players: Array)
signal win_probability_received(estimate: Dictionary)
signal recommendation_received(recommendation: Dictionary)
signal clock_synced(adjust: float, rtt: float)

const CONFIG_PATH := "user://network.cfg"
const DEFAULT_URL := "wss://parques-backend.sandmor.dev"
const PING_EVERY := 15.0
const RECONNECT_EVERY := 2.0
const RECONNECT_FOR := 60.0

var server_url := DEFAULT_URL
var is_connected_to_server := false
var player_id := ""
var user: Dictionary = {}
var auth_required := true
var accounts_enabled := true
var room: Dictionary = {}
var my_seat := -1
var last_game_state: Dictionary = {}
var last_room_code := ""
var last_guest_name := ""
var turn_deadline := -1.0
var turn_timeout := 60.0
## Game messages received since the match started, until the match scene takes over
## (the scene needs a moment to load and must not miss a bot's first move).
var match_log: Array[Dictionary] = []
## Seconds to add to the local clock to get the room's synchronized time (Berkeley).
var clock_offset := 0.0
var last_rtt := 0.0
## True while the 3D match scene runs an online game (set by MatchConfig/GameController).
var in_online_match := false

var _peer := WebSocketPeer.new()
var _wanted := false
var _leaving := false # left a room; ignore its late updates until the server confirms
var _was_open := false
var _token := ""
var _resume_token := ""
var _since_ping := 0.0
var _reconnect_timer := 0.0
var _reconnect_budget := 0.0
var _ping_sent_at := 0.0
var _polling := false

func _ready() -> void:
	var config := ConfigFile.new()
	if config.load(CONFIG_PATH) == OK:
		server_url = str(config.get_value("server", "url", DEFAULT_URL))
		last_room_code = str(config.get_value("profile", "last_room_code", "")).strip_edges().to_upper()
		last_guest_name = str(config.get_value("profile", "guest_name", "")).strip_edges()
	elif OS.has_feature("web"):
		server_url = _page_origin_url()
	if OS.has_feature("web"):
		var requested: Variant = JavaScriptBridge.eval("new URLSearchParams(window.location.search).get('server')")
		if typeof(requested) == TYPE_STRING and not str(requested).is_empty():
			server_url = str(requested)

## A web build with no saved address assumes a reverse proxy serving the page and the server.
func _page_origin_url() -> String:
	var host: Variant = JavaScriptBridge.eval("window.location.host")
	var secure: Variant = JavaScriptBridge.eval("window.location.protocol === 'https:'")
	if typeof(host) != TYPE_STRING or str(host).is_empty():
		return DEFAULT_URL
	return ("wss://" if secure == true else "ws://") + str(host)

func _save_config() -> void:
	var config := ConfigFile.new()
	config.set_value("server", "url", server_url)
	config.set_value("profile", "last_room_code", last_room_code)
	config.set_value("profile", "guest_name", last_guest_name)
	config.save(CONFIG_PATH)

func save_server_url(url: String) -> void:
	server_url = url.strip_edges()
	_save_config()

func save_guest_name(nickname: String) -> void:
	var clean := nickname.strip_edges().left(20)
	if not clean.is_empty():
		last_guest_name = clean
		_save_config()

# ------------------------------------------------------------------ connection
func connect_to_server(url: String = "") -> void:
	if not url.is_empty():
		server_url = url.strip_edges()
	_wanted = true
	_resume_token = ""
	_open()

func _open() -> void:
	_peer.close()
	_peer = WebSocketPeer.new()
	_was_open = false
	var error := _peer.connect_to_url(server_url)
	if error != OK:
		_wanted = false
		connect_failed.emit(server_url)

func disconnect_from_server() -> void:
	_wanted = false
	_resume_token = ""
	_peer.close()
	_reset_session()
	if is_connected_to_server:
		is_connected_to_server = false
		connection_changed.emit(false)

func _reset_session() -> void:
	_leaving = false
	_token = ""
	player_id = ""
	user = {}
	room = {}
	my_seat = -1
	last_game_state = {}
	match_log.clear()
	clock_offset = 0.0
	in_online_match = false

func _process(delta: float) -> void:
	if _wanted or _peer.get_ready_state() != WebSocketPeer.STATE_CLOSED:
		_polling = true
		_peer.poll()
		_polling = false
	match _peer.get_ready_state():
		WebSocketPeer.STATE_OPEN:
			_was_open = true
			_polling = true
			while _peer.get_available_packet_count() > 0:
				handle_text(_peer.get_packet().get_string_from_utf8())
			_polling = false
			_since_ping += delta
			if _since_ping >= PING_EVERY:
				_since_ping = 0.0
				_ping_sent_at = Time.get_unix_time_from_system()
				send("ping", {"t": _ping_sent_at})
		WebSocketPeer.STATE_CLOSED:
			if _was_open:
				_was_open = false
				_on_connection_lost()
			elif _wanted:
				_retry_or_fail(delta)

func _on_connection_lost() -> void:
	var had_session := not _token.is_empty() and not room.is_empty()
	if is_connected_to_server:
		is_connected_to_server = false
		connection_changed.emit(false)
	if _wanted and had_session:
		# Keep the seat: the server holds it for a grace period (see --grace).
		_resume_token = _token
		_reconnect_budget = RECONNECT_FOR
		_reconnect_timer = 0.0
	else:
		_wanted = false
		_reset_session()

func _retry_or_fail(delta: float) -> void:
	if _resume_token.is_empty():
		_wanted = false
		connect_failed.emit(server_url)
		return
	_reconnect_budget -= delta
	if _reconnect_budget <= 0.0:
		_wanted = false
		_resume_token = ""
		_reset_session()
		room_left.emit()
		connect_failed.emit(server_url)
		return
	_reconnect_timer -= delta
	if _reconnect_timer <= 0.0:
		_reconnect_timer = RECONNECT_EVERY
		_open()

## Leaves the current room. The room is forgotten at once: updates the server sent before it
## processed the leave are ignored, so the menus cannot be pulled back into the match.
func leave_room() -> void:
	send("leave_room")
	_leaving = true
	room = {}
	my_seat = -1
	last_game_state = {}
	turn_deadline = -1.0
	match_log.clear()
	in_online_match = false

func send(type: String, fields: Dictionary = {}) -> bool:
	if type in ["create_room", "join_room", "reclaim"]:
		_leaving = false
	if _peer.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return false
	var message := fields.duplicate()
	message["type"] = type
	if _peer.send_text(JSON.stringify(message)) != OK:
		return false
	if not _polling:
		_peer.poll()
	return true

# ------------------------------------------------------------------ session helpers
func now() -> float:
	return Time.get_unix_time_from_system() + clock_offset

func turn_remaining() -> float:
	if turn_deadline <= 0.0:
		return -1.0
	return maxf(0.0, turn_deadline - now())

func request_sync() -> void:
	send("sync")

func reclaim_seat(code: String, guest_name: String = "") -> void:
	var fallback_name: String = str(user.get("username", guest_name if not guest_name.is_empty() else last_guest_name))
	if fallback_name.is_empty():
		fallback_name = "Jugador 1"
	send("reclaim", {"code": code.strip_edges().to_upper(), "name": fallback_name})

## Waits until the room's synchronized clock reaches `timestamp` (all clients start together).
func wait_until(timestamp: float, max_wait: float = 1.5) -> void:
	var remaining := clampf(timestamp - now(), 0.0, max_wait)
	if remaining > 0.0:
		await get_tree().create_timer(remaining).timeout

func is_host() -> bool:
	return not room.is_empty() and str(room.get("host_id", "")) == player_id

func members() -> Array:
	return room.get("members", [])

func is_logged_in() -> bool:
	return not user.is_empty()

## A server error code in the player's language, or the server's own text if untranslated.
func error_text(code: String, message: String) -> String:
	var key := "NET_ERR_" + code.to_upper()
	var text := tr(key)
	return message if text == key else text

# ------------------------------------------------------------------ incoming
func handle_text(text: String) -> void:
	var json := JSON.new()
	if json.parse(text) != OK: # Not an error worth logging: ignore garbage frames.
		return
	var parsed: Variant = json.data
	if typeof(parsed) != TYPE_DICTIONARY or not parsed.has("type"):
		return
	handle_message(parsed)

func handle_message(message: Dictionary) -> void:
	match str(message.type):
		"welcome":
			player_id = str(message.get("player_id", ""))
			_token = str(message.get("token", ""))
			auth_required = bool(message.get("auth_required", true))
			accounts_enabled = bool(message.get("accounts", true))
			if message.get("user") is Dictionary:
				user = message.user
			if not is_connected_to_server:
				is_connected_to_server = true
				connection_changed.emit(true)
			if not _resume_token.is_empty() and not bool(message.get("resumed", false)):
				var old := _resume_token
				_resume_token = ""
				send("resume", {"token": old})
		"auth_ok":
			user = message.user
			auth_changed.emit()
		"room_state":
			if _leaving:
				return
			room = message.room
			var r_code: String = str(room.get("code", "")).strip_edges().to_upper()
			if not r_code.is_empty():
				last_room_code = r_code
				_save_config()
			var seat: Variant = message.you.get("seat")
			my_seat = int(seat) if seat != null else -1
			room_changed.emit()
		"left_room":
			_leaving = false
			_resume_token = ""
			room = {}
			my_seat = -1
			last_game_state = {}
			turn_deadline = -1.0
			match_log.clear()
			room_left.emit()
		"game_state":
			if _leaving:
				return
			last_game_state = message
			var td: Variant = message.get("turn_deadline")
			turn_deadline = float(td) if td != null else -1.0
			turn_timeout = float(message.get("turn_timeout", 60.0))
			var event: Variant = message.get("event")
			if event is Dictionary and str(event.get("type")) in ["started", "rejoined"]:
				match_log.clear()
			elif not in_online_match:
				match_log.append(message)
			game_message.emit(message)
		"chat":
			chat_received.emit(message.get("from", {}), str(message.get("text", "")))
		"room_list":
			room_list_received.emit(message.get("rooms", []))
		"stats":
			stats_received.emit(message.get("stats", {}))
		"leaderboard":
			leaderboard_received.emit(message.get("players", []))
		"win_probability":
			win_probability_received.emit(message.get("estimate", {}))
		"recommendation":
			recommendation_received.emit(message)
		"error":
			var code := str(message.get("code", ""))
			if code == "not_in_room":
				_leaving = false # The server already had us out of the room.
			if code == "bad_token":
				# The seat expired while we were away: this is a fresh, logged-out session.
				user = {}
				room = {}
				my_seat = -1
				last_game_state = {}
				match_log.clear()
				room_left.emit()
			server_error.emit(code, str(message.get("message", "")))
		"time_request":
			# Berkeley: answer at once with the raw local clock; the server replies with our adjustment.
			clock_offset = 0.0
			send("time_response", {"round": message.round, "t": Time.get_unix_time_from_system()})
		"time_adjust":
			clock_offset += float(message.adjust)
			last_rtt = float(message.get("rtt", 0.0))
			clock_synced.emit(float(message.adjust), last_rtt)
		"pong":
			last_rtt = Time.get_unix_time_from_system() - float(message.get("t", _ping_sent_at))
