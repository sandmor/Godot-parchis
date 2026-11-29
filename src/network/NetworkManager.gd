extends Node
class_name NetworkManagerClass
## Gestor de red centralizado para Godot, sincronizado con el protocolo de parques_server.
## Maneja conexión WebSocket, sesiones, creación/unión a salas y eventos de partida.

# Señales de conexión y sesión
signal connected_to_server()
signal disconnected_from_server()
signal reconnecting(attempt: int, max_attempts: int)
signal session_welcomed(player_id: String, resumed: bool)
signal error_received(code: String, message: String)
signal latency_updated(ms: int)
signal clock_synced(offset_seconds: float)

# Señales de lobby / salas
signal room_state_updated(room: Dictionary, you: Dictionary)
signal room_list_received(rooms: Array)
signal left_room()
signal chat_received(entry: Dictionary)

# Señales de partida
signal game_state_updated(state: Dictionary, event: Dictionary)

const DEFAULT_SERVER_URL := "ws://127.0.0.1:8765"
const RECONNECT_INTERVAL := 2.0
const MAX_RECONNECT_ATTEMPTS := 25
const CONNECT_TIMEOUT := 7.0
const PING_INTERVAL := 10.0
const SESSION_FILE := "user://network_session.cfg"

var socket := WebSocketPeer.new()
var is_connected := false
var is_connecting_attempt := false

# Datos de la sesión actual
var player_id: String = ""
var session_token: String = ""
var current_room: Dictionary = {}
var you: Dictionary = {}
var game_state: Dictionary = {}
var latest_event: Dictionary = {}
var chat_history: Array[Dictionary] = []
var latency_ms: int = -1
var clock_offset: float = 0.0
var saved_player_name: String = ""
var saved_server_url: String = ""
var saved_last_room_code: String = ""

var _server_url: String = DEFAULT_SERVER_URL
var _auto_reconnect: bool = true
var _should_reconnect: bool = false
var _reconnect_timer: float = 0.0
var _reconnect_attempts: int = 0
var _connect_timer: float = 0.0
var _ping_timer: float = 0.0
var _pending_resume_token: String = ""
var _fallback_player_id: String = ""
var _fallback_token: String = ""

func _ready() -> void:
	_load_saved_session()
	set_process(true)

func _process(delta: float) -> void:
	socket.poll()
	var state := socket.get_ready_state()

	match state:
		WebSocketPeer.STATE_OPEN:
			if not is_connected:
				is_connected = true
				is_connecting_attempt = false
				_connect_timer = 0.0
				_ping_timer = 0.0
				_reconnect_timer = 0.0
				_reconnect_attempts = 0
				print("[NetworkManager] Conectado a %s" % _server_url)
				# Reportar reloj del cliente para sincronización estilo Berkeley
				_send({"type": "clock_report", "client_time": Time.get_unix_time_from_system()})
				# Si teníamos una sesión activa en este proceso antes de caer, enviamos resume primero
				if not _pending_resume_token.is_empty():
					_send({"type": "resume", "token": _pending_resume_token})
				connected_to_server.emit()

			_ping_timer += delta
			if _ping_timer >= PING_INTERVAL:
				_ping_timer = 0.0
				send_ping()

			while socket.get_available_packet_count() > 0:
				var packet := socket.get_packet()
				var text := packet.get_string_from_utf8()
				_handle_message(text)

		WebSocketPeer.STATE_CLOSED:
			if is_connected:
				is_connected = false
				is_connecting_attempt = false
				if _should_reconnect and not session_token.is_empty():
					_pending_resume_token = session_token
					_save_session_state()
				disconnected_from_server.emit()
				print("[NetworkManager] Conexión cerrada con el servidor.")
			elif is_connecting_attempt and _reconnect_attempts == 0:
				is_connecting_attempt = false
				_should_reconnect = false
				error_received.emit("connect_failed", "No fue posible conectar con el servidor %s." % _server_url)

			if _auto_reconnect and _should_reconnect and _reconnect_attempts < MAX_RECONNECT_ATTEMPTS:
				_reconnect_timer += delta
				if _reconnect_timer >= RECONNECT_INTERVAL:
					_reconnect_timer = 0.0
					_reconnect_attempts += 1
					is_connecting_attempt = true
					_connect_timer = 0.0
					reconnecting.emit(_reconnect_attempts, MAX_RECONNECT_ATTEMPTS)
					print("[NetworkManager] Reintentando conexión (%d/%d) a %s..." % [_reconnect_attempts, MAX_RECONNECT_ATTEMPTS, _server_url])
					socket = WebSocketPeer.new()
					var err := socket.connect_to_url(_server_url)
					if err != OK:
						push_warning("[NetworkManager] Error al reintentar conexión: %d" % err)

		WebSocketPeer.STATE_CLOSING:
			pass

		WebSocketPeer.STATE_CONNECTING:
			if is_connecting_attempt:
				_connect_timer += delta
				if _connect_timer >= CONNECT_TIMEOUT:
					is_connecting_attempt = false
					_connect_timer = 0.0
					socket.close()
					socket = WebSocketPeer.new()
					if _reconnect_attempts == 0:
						_should_reconnect = false
						error_received.emit("connect_timeout", "Tiempo de espera agotado al conectar con %s." % _server_url)

# ==============================================================================
# CONEXIÓN Y SESIÓN
# ==============================================================================

## Conecta al servidor en la URL especificada (ej: "ws://127.0.0.1:8765" o "wss://mi-servidor.com")
func connect_to_server(url: String = DEFAULT_SERVER_URL) -> void:
	if is_connected and _server_url == url and socket.get_ready_state() == WebSocketPeer.STATE_OPEN:
		connected_to_server.emit()
		return
	if _server_url != url:
		# Cambiar de servidor invalida cualquier token previo
		session_token = ""
		_pending_resume_token = ""
		clear_local_room_state()
	if socket.get_ready_state() != WebSocketPeer.STATE_CLOSED:
		socket.close()
	socket = WebSocketPeer.new()
	_server_url = url
	saved_server_url = url
	_save_session_state()
	_should_reconnect = true
	_reconnect_timer = 0.0
	_reconnect_attempts = 0
	_connect_timer = 0.0
	is_connected = false
	is_connecting_attempt = true
	print("[NetworkManager] Conectando a: %s..." % url)
	var err := socket.connect_to_url(url)
	if err != OK:
		is_connecting_attempt = false
		_should_reconnect = false
		error_received.emit("connect_failed", "No se pudo iniciar conexión WebSocket: %d" % err)

func cancel_connection() -> void:
	is_connecting_attempt = false
	_should_reconnect = false
	_reconnect_timer = 0.0
	_reconnect_attempts = 0
	_connect_timer = 0.0
	if socket.get_ready_state() != WebSocketPeer.STATE_CLOSED:
		socket.close()
	socket = WebSocketPeer.new()
	if is_connected:
		is_connected = false
		disconnected_from_server.emit()

func disconnect_from_server() -> void:
	is_connecting_attempt = false
	_should_reconnect = false
	_reconnect_timer = 0.0
	_reconnect_attempts = 0
	_connect_timer = 0.0
	_pending_resume_token = ""
	session_token = ""
	player_id = ""
	clear_local_room_state()
	_save_session_state()
	if socket.get_ready_state() != WebSocketPeer.STATE_CLOSED:
		socket.close()
	if is_connected:
		is_connected = false
		disconnected_from_server.emit()

func clear_local_room_state() -> void:
	current_room.clear()
	you.clear()
	game_state.clear()
	latest_event.clear()
	chat_history.clear()

func has_active_room() -> bool:
	return not current_room.is_empty()

func send_ping() -> void:
	_send({"type": "ping", "t": Time.get_unix_time_from_system()})

func save_player_name(new_name: String) -> void:
	var clean := new_name.strip_edges().left(20)
	if not clean.is_empty():
		saved_player_name = clean
		_save_session_state()

func get_saved_player_name() -> String:
	return saved_player_name

func get_saved_last_room_code() -> String:
	return saved_last_room_code

func is_resuming() -> bool:
	return not _pending_resume_token.is_empty()

func get_synchronized_time() -> float:
	return Time.get_unix_time_from_system() + clock_offset

func get_turn_remaining_seconds() -> float:
	if game_state.is_empty():
		return -1.0
	var deadline = game_state.get("turn_deadline", null)
	if deadline == null:
		return -1.0
	return maxf(0.0, float(deadline) - get_synchronized_time())

func _load_saved_session() -> void:
	var cfg := ConfigFile.new()
	if cfg.load(SESSION_FILE) != OK:
		return
	saved_player_name = str(cfg.get_value("profile", "player_name", "")).strip_edges().left(20)
	saved_server_url = str(cfg.get_value("profile", "server_url", ""))
	saved_last_room_code = str(cfg.get_value("profile", "last_room_code", "")).strip_edges().to_upper()
	# Nota: No cargamos session_token en _pending_resume_token al arrancar para evitar que dos
	# ventanas de Godot abiertas en la misma PC se roben la sesión WebSocket entre sí.
	# Para reconexiones en vivo se usa el token en memoria, y para reabrir el juego se retoma
	# el asiento limpiamente mediante join_room / reclaim con saved_last_room_code.

func _save_session_state() -> void:
	var cfg := ConfigFile.new()
	cfg.set_value("profile", "player_name", saved_player_name)
	cfg.set_value("profile", "server_url", saved_server_url)
	cfg.set_value("profile", "last_room_code", saved_last_room_code)
	cfg.save(SESSION_FILE)

## Intenta reanudar la sesión previa tras una reconexión utilizando el token
func resume_session() -> void:
	var tok := _pending_resume_token if not _pending_resume_token.is_empty() else session_token
	if tok.is_empty():
		return
	_pending_resume_token = tok
	_send({"type": "resume", "token": tok})

# ==============================================================================
# ACCIONES DE LOBBY / SALAS
# ==============================================================================

## Solicita la lista de salas públicas disponibles
func list_rooms() -> void:
	_send({"type": "list_rooms"})

## Crea una nueva sala con el nombre del anfitrión, color inicial opcional (0-3) y capacidad (2-4)
func create_room(player_name: String, color: int = 0, max_players: int = 4) -> void:
	var clean := player_name.strip_edges().left(20)
	save_player_name(clean)
	_send({
		"type": "create_room",
		"name": clean,
		"color": color,
		"max_players": max_players
	})

## Se une a una sala existente mediante su código de 5 caracteres
func join_room(room_code: String, player_name: String, color: int = -1) -> void:
	var clean := player_name.strip_edges().left(20)
	save_player_name(clean)
	var payload: Dictionary = {
		"type": "join_room",
		"code": room_code.strip_edges().to_upper(),
		"name": clean
	}
	if color >= 0 and color <= 3:
		payload["color"] = color
	_send(payload)

## Cambia el nombre del jugador dentro del lobby antes de iniciar
func set_player_name(new_name: String) -> void:
	var clean := new_name.strip_edges().left(20)
	save_player_name(clean)
	_send({
		"type": "set_name",
		"name": clean
	})

## Expulsa a un jugador o Bot del lobby (solo anfitrión)
func kick_player(target_player_id: String) -> void:
	_send({
		"type": "kick",
		"player_id": target_player_id
	})

## Agrega un Bot inteligente con personalidad propia al lobby (solo anfitrión)
func add_bot(color_id: int = -1) -> void:
	var payload: Dictionary = {"type": "add_bot"}
	if color_id >= 0 and color_id <= 3:
		payload["color"] = color_id
	_send(payload)

## Envía un mensaje de chat a la sala (los Bots también responden e interactúan)
func send_chat(message_text: String) -> void:
	var clean := message_text.strip_edges().left(140)
	if clean.is_empty():
		return
	_send({
		"type": "chat",
		"text": clean
	})

## Cambia el color/facción del jugador dentro del lobby antes de iniciar
func set_color(color_id: int) -> void:
	_send({
		"type": "set_color",
		"color": color_id
	})

## Cambia la capacidad máxima de la sala en el lobby (solo anfitrión, 2-4)
func set_max_players(max_players: int) -> void:
	_send({
		"type": "set_max_players",
		"max_players": max_players
	})

## El anfitrión inicia la partida (requiere al menos 2 jugadores)
func start_game() -> void:
	_send({"type": "start_game"})

## Abandona la sala actual (si estamos en una)
func leave_room() -> void:
	_pending_resume_token = ""
	if current_room.is_empty():
		return
	_send({"type": "leave_room"})

## Solicita sincronización autoritativa de estado y reactivación de control humano
func request_sync() -> void:
	_send({"type": "sync"})

## Retoma un asiento desconectado o en modo automático dentro de una partida en curso
func reclaim_seat(room_code: String, player_name: String) -> void:
	var clean_code: String = room_code.strip_edges().to_upper()
	var clean_name: String = player_name.strip_edges().left(20)
	if clean_name.is_empty():
		clean_name = saved_player_name if not saved_player_name.is_empty() else "Jugador 1"
	save_player_name(clean_name)
	_send({
		"type": "reclaim",
		"code": clean_code,
		"name": clean_name
	})

## Tras terminar la partida, el anfitrión reinicia la sala al lobby
func back_to_lobby() -> void:
	_send({"type": "back_to_lobby"})

# ==============================================================================
# ACCIONES DE PARTIDA
# ==============================================================================

## Solicita lanzar los dados en fase 'opening' o 'await_roll'
func roll_dice() -> void:
	_send({"type": "roll"})

## Solicita mover una ficha.
## pawn: índice de la ficha (0 a 3)
## mask: 1 = dado 1, 2 = dado 2, 3 = ambos dados (o liberar ficha con pares)
func move_pawn(pawn: int, mask: int) -> void:
	_send({
		"type": "move",
		"pawn": pawn,
		"mask": mask
	})

## Solicita enviar una ficha directamente a la meta tras 3 pares consecutivos (fase 'bonus')
func claim_bonus(pawn: int) -> void:
	_send({
		"type": "bonus",
		"pawn": pawn
	})

# ==============================================================================
# MÉTODOS DE CONSULTA Y ESTADO LOCAL
# ==============================================================================

func is_host() -> bool:
	if current_room.is_empty():
		return false
	return current_room.get("host_id", "") == player_id

func get_my_seat() -> int:
	var s = you.get("seat", null)
	return int(s) if s != null else -1

func is_my_turn() -> bool:
	if game_state.is_empty():
		return false
	var current_player: int = int(game_state.get("current_player", -1))
	return current_player >= 0 and current_player == get_my_seat()

func get_room_code() -> String:
	return current_room.get("code", "")

func get_legal_moves() -> Array:
	return game_state.get("legal_moves", [])

# ==============================================================================
# PARSEO INTERNO Y MENSAJERÍA
# ==============================================================================

func _send(dict_msg: Dictionary) -> void:
	if not is_connected:
		push_warning("[NetworkManager] No hay conexión activa con el servidor.")
		return
	var text := JSON.stringify(dict_msg)
	socket.send_text(text)

func _handle_message(raw_text: String) -> void:
	var parsed = JSON.parse_string(raw_text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return

	var msg_type: String = parsed.get("type", "")

	match msg_type:
		"welcome":
			var incoming_id: String = str(parsed.get("player_id", ""))
			var incoming_token: String = str(parsed.get("token", ""))
			var resumed: bool = bool(parsed.get("resumed", false))
			if parsed.has("server_time") and is_zero_approx(clock_offset):
				clock_offset = float(parsed["server_time"]) - Time.get_unix_time_from_system()
			if resumed:
				_pending_resume_token = ""
				_fallback_player_id = ""
				_fallback_token = ""
				player_id = incoming_id
				session_token = incoming_token
				_save_session_state()
				print("[NetworkManager] Sesión reanudada. Player ID: %s" % player_id)
				session_welcomed.emit(player_id, true)
			elif not _pending_resume_token.is_empty():
				# Primer welcome temporal mientras el servidor procesa nuestro resume
				_fallback_player_id = incoming_id
				_fallback_token = incoming_token
			else:
				player_id = incoming_id
				session_token = incoming_token
				_save_session_state()
				print("[NetworkManager] Bienvenida recibida. Player ID: %s" % player_id)
				session_welcomed.emit(player_id, false)

		"room_state":
			var raw_room = parsed.get("room", {})
			var raw_you = parsed.get("you", {})
			current_room = raw_room if raw_room is Dictionary else {}
			you = raw_you if raw_you is Dictionary else {}
			var r_code: String = str(current_room.get("code", "")).strip_edges().to_upper()
			if not r_code.is_empty():
				saved_last_room_code = r_code
				_save_session_state()
			if current_room.get("status", "") == "lobby":
				game_state.clear()
				latest_event.clear()
			room_state_updated.emit(current_room, you)

		"room_list":
			var rooms: Array = parsed.get("rooms", [])
			room_list_received.emit(rooms)

		"left_room":
			clear_local_room_state()
			left_room.emit()

		"chat":
			var entry: Dictionary = {
				"sender_id": str(parsed.get("sender_id", "")),
				"sender_name": str(parsed.get("sender_name", "Jugador")),
				"color": int(parsed.get("color", 0)),
				"is_bot": bool(parsed.get("is_bot", false)),
				"text": str(parsed.get("text", "")),
			}
			chat_history.append(entry)
			while chat_history.size() > 30:
				chat_history.pop_front()
			chat_received.emit(entry)

		"game_state":
			var raw_state = parsed.get("state", {})
			var raw_event = parsed.get("event", {})
			if parsed.has("sync_time") and latency_ms < 0:
				clock_offset = float(parsed["sync_time"]) - Time.get_unix_time_from_system()
			game_state = raw_state if raw_state is Dictionary else {}
			latest_event = raw_event if raw_event is Dictionary else {}
			game_state_updated.emit(game_state, latest_event)

		"clock_sync":
			var local_now := Time.get_unix_time_from_system()
			if parsed.has("adjustment"):
				clock_offset = float(parsed["adjustment"])
			elif parsed.has("sync_time"):
				clock_offset = float(parsed["sync_time"]) - local_now
			clock_synced.emit(clock_offset)

		"pong":
			var local_now := Time.get_unix_time_from_system()
			var sent_t = parsed.get("t", null)
			if sent_t is float or sent_t is int:
				var rtt := maxf(0.0, local_now - float(sent_t))
				latency_ms = int(round(rtt * 1000.0))
				if parsed.has("sync_time"):
					clock_offset = float(parsed["sync_time"]) + (rtt * 0.5) - local_now
				latency_updated.emit(latency_ms)

		"error":
			var code: String = str(parsed.get("code", ""))
			var msg: String = str(parsed.get("message", ""))
			if code == "bad_token" and not _pending_resume_token.is_empty():
				_pending_resume_token = ""
				if not _fallback_token.is_empty():
					player_id = _fallback_player_id
					session_token = _fallback_token
					_fallback_player_id = ""
					_fallback_token = ""
					_save_session_state()
				clear_local_room_state()
				session_welcomed.emit(player_id, false)
			print("[NetworkManager] Error del servidor [%s]: %s" % [code, msg])
			error_received.emit(code, msg)

		_:
			print("[NetworkManager] Mensaje no reconocido: %s" % msg_type)
