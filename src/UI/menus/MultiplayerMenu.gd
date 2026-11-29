extends Control
class_name MultiplayerMenu

signal back_to_main_requested
signal host_started(config: Dictionary)
signal join_requested(room_code: String, player_data: Dictionary)

# Views
@onready var mode_select_view: VBoxContainer = %ModeSelectView
@onready var host_view: VBoxContainer = %HostView
@onready var join_view: VBoxContainer = %JoinView

# Network setup
@onready var network_type_row: HBoxContainer = %NetworkTypeRow
@onready var server_row: HBoxContainer = %ServerRow
@onready var network_type_option: OptionButton = %NetworkTypeOption
@onready var server_address_input: LineEdit = %ServerAddressInput
@onready var server_hint_label: Label = %ServerHintLabel

# Mode selection controls
@onready var host_name_input: LineEdit = %HostNameInput
@onready var mode_status_label: Label = %ModeStatusLabel
@onready var btn_choose_host: Button = %BtnChooseHost
@onready var btn_choose_join: Button = %BtnChooseJoin
@onready var btn_back_to_main: Button = %BtnBackToMain

# Lobby / Host controls
@onready var room_code_display: LineEdit = %RoomCodeDisplay
@onready var btn_copy_code: Button = %BtnCopyCode
@onready var host_player_count: OptionButton = %HostPlayerCount
@onready var host_notice_label: Label = %HostNoticeLabel
@onready var host_slots_container: VBoxContainer = %HostSlotsContainer
@onready var host_status_label: Label = %HostStatusLabel
@onready var btn_simulate_player: Button = %BtnSimulatePlayer
@onready var lobby_chat_log: RichTextLabel = %LobbyChatLog
@onready var lobby_chat_input: LineEdit = %LobbyChatInput
@onready var btn_lobby_send_chat: Button = %BtnLobbySendChat
@onready var btn_host_back: Button = %BtnHostBack
@onready var btn_host_start: Button = %BtnHostStart

# Join controls
@onready var btn_refresh_rooms: Button = %BtnRefreshRooms
@onready var open_rooms_list: VBoxContainer = %OpenRoomsList
@onready var join_name_input: LineEdit = %JoinNameInput
@onready var join_faction_option: OptionButton = %JoinFactionOption
@onready var join_code_input: LineEdit = %JoinCodeInput
@onready var join_status_label: Label = %JoinStatusLabel
@onready var btn_join_back: Button = %BtnJoinBack
@onready var btn_connect: Button = %BtnConnect

const PlayerSlotScene := preload("res://src/UI/menus/PlayerSlot.tscn")
const DEFAULT_COLORS: Array[int] = [0, 2, 1, 3]
const AUTO_COLOR_ID := 99

var host_slot_instances: Array[PlayerSlot] = []
var _pending_create_room: bool = false
var _pending_list_rooms: bool = false
var _pending_join_code: String = ""
var _pending_join_name: String = ""
var _pending_join_faction: int = -1

func _ready() -> void:
	_setup_network_presets()
	_setup_profile_names()
	_setup_mode_buttons()
	_setup_host_view()
	_setup_join_view()
	_connect_network_signals()
	show_view("mode")

func _setup_profile_names() -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	var saved_name: String = str(nm.get_saved_player_name()) if nm else ""
	if saved_name.is_empty():
		saved_name = "Jugador 1"
	if is_instance_valid(host_name_input):
		host_name_input.text = saved_name
		host_name_input.text_changed.connect(func(txt: String) -> void:
			if is_instance_valid(mode_status_label):
				mode_status_label.visible = false
			if is_instance_valid(join_name_input) and join_name_input.text != txt:
				join_name_input.text = txt
		)
	if is_instance_valid(join_name_input):
		join_name_input.text = saved_name
		join_name_input.text_changed.connect(func(txt: String) -> void:
			if is_instance_valid(host_name_input) and host_name_input.text != txt:
				host_name_input.text = txt
		)

func _setup_network_presets() -> void:
	if is_instance_valid(network_type_option):
		network_type_option.clear()
		network_type_option.add_item("Red Local (LAN)", 0)
		network_type_option.add_item("Servidor Remoto (Nube)", 1)
		network_type_option.select(0)
		network_type_option.item_selected.connect(_on_network_type_selected)
		_update_network_hints(0)

func _on_network_type_selected(index: int) -> void:
	_update_network_hints(index)
	if index == 0:
		server_address_input.text = "127.0.0.1:8765"
	else:
		server_address_input.text = "wss://parques-backend.onrender.com"

func _update_network_hints(index: int) -> void:
	if not is_instance_valid(server_hint_label):
		return
	if index == 0:
		server_hint_label.text = "Modo LAN: Para invitar a otros en tu red Wi-Fi, comparte tu dirección IP local."
		server_hint_label.set("theme_override_colors/font_color", Color(0.48, 0.78, 0.65, 1.0))
	else:
		server_hint_label.text = "Modo Nube: Conecta jugadores en distintas redes a través de internet (WSS)."
		server_hint_label.set("theme_override_colors/font_color", Color(0.48, 0.72, 0.95, 1.0))

func _connect_network_signals() -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm:
		return
	nm.connected_to_server.connect(_on_network_connected)
	nm.session_welcomed.connect(_on_session_welcomed)
	nm.disconnected_from_server.connect(_on_network_disconnected)
	nm.reconnecting.connect(_on_network_reconnecting)
	nm.error_received.connect(_on_network_error)
	nm.room_state_updated.connect(_on_room_state_updated)
	nm.room_list_received.connect(_on_room_list_received)
	nm.left_room.connect(_on_left_room)
	nm.chat_received.connect(_on_chat_received)
	nm.game_state_updated.connect(_on_game_state_updated)

func show_view(view_name: String) -> void:
	var in_lobby := (view_name == "host")
	if is_instance_valid(network_type_row):
		network_type_row.visible = not in_lobby
	if is_instance_valid(server_row):
		server_row.visible = not in_lobby
	if is_instance_valid(server_hint_label):
		server_hint_label.visible = not in_lobby
	mode_select_view.visible = (view_name == "mode")
	host_view.visible = (view_name == "host")
	join_view.visible = (view_name == "join")

func _get_server_url() -> String:
	var addr: String = "127.0.0.1:8765"
	if is_instance_valid(server_address_input):
		var raw: String = server_address_input.text.strip_edges()
		if not raw.is_empty():
			addr = raw
	if not addr.begins_with("ws://") and not addr.begins_with("wss://"):
		if network_type_option and network_type_option.selected == 1:
			addr = "wss://" + addr
		else:
			addr = "ws://" + addr
	return addr

# ----------------- Mode Selection -----------------
func _setup_mode_buttons() -> void:
	btn_choose_host.pressed.connect(func() -> void:
		var chosen_name := host_name_input.text.strip_edges() if is_instance_valid(host_name_input) else "Anfitrión"
		if chosen_name.is_empty():
			if is_instance_valid(mode_status_label):
				mode_status_label.text = "Ingresa tu nombre de jugador antes de crear la sala."
				mode_status_label.visible = true
			return
		show_view("host")
		_start_hosting(chosen_name)
	)
	btn_choose_join.pressed.connect(func() -> void:
		show_view("join")
		join_status_label.text = ""
		btn_connect.disabled = false
		btn_connect.text = "Conectar"
		var nm_join := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm_join and is_instance_valid(join_code_input) and join_code_input.text.strip_edges().is_empty():
			var last_code: String = nm_join.get_saved_last_room_code()
			if not last_code.is_empty():
				join_code_input.text = last_code
		_request_room_list()
	)
	btn_back_to_main.pressed.connect(func() -> void:
		_pending_create_room = false
		_pending_list_rooms = false
		_pending_join_code = ""
		var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm:
			if nm.has_active_room():
				nm.leave_room()
			elif nm.is_connecting_attempt:
				nm.cancel_connection()
		back_to_main_requested.emit()
	)

# ----------------- Host / Lobby View -----------------
func _setup_host_view() -> void:
	room_code_display.text = "CREANDO..."
	btn_copy_code.pressed.connect(_on_copy_code_pressed)
	
	host_player_count.clear()
	host_player_count.add_item("2 Jugadores", 2)
	host_player_count.add_item("3 Jugadores", 3)
	host_player_count.add_item("4 Jugadores", 4)
	host_player_count.select(2) # Default 4
	host_player_count.item_selected.connect(func(_idx: int) -> void:
		var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm and nm.is_connected and nm.has_active_room() and nm.is_host():
			var desired := host_player_count.get_selected_id()
			if desired != int(nm.current_room.get("max_players", 4)):
				nm.set_max_players(desired)
				return
		_refresh_host_slots_from_state()
	)
	
	btn_simulate_player.visible = false
	btn_simulate_player.pressed.connect(func() -> void:
		var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm and nm.is_host() and nm.has_active_room():
			nm.add_bot()
	)
	if is_instance_valid(btn_lobby_send_chat):
		btn_lobby_send_chat.pressed.connect(_send_lobby_chat)
	if is_instance_valid(lobby_chat_input):
		lobby_chat_input.text_submitted.connect(func(_t: String) -> void: _send_lobby_chat())
	btn_host_back.pressed.connect(func() -> void:
		_pending_create_room = false
		var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm:
			if nm.has_active_room():
				nm.leave_room()
			elif nm.is_connecting_attempt:
				nm.cancel_connection()
		show_view("mode")
	)
	btn_host_start.pressed.connect(_on_host_start_pressed)
	btn_host_start.disabled = true
	_ensure_slot_pool()

func _ensure_slot_pool() -> void:
	if host_slot_instances.size() == 4:
		return
	for child in host_slots_container.get_children():
		child.queue_free()
	host_slot_instances.clear()
	for i in range(4):
		var slot: PlayerSlot = PlayerSlotScene.instantiate()
		host_slots_container.add_child(slot)
		slot.name_submitted.connect(_on_local_slot_name_submitted)
		slot.faction_selected.connect(_on_local_slot_faction_selected)
		slot.kick_requested.connect(_on_slot_kick_requested)
		host_slot_instances.append(slot)

func _on_local_slot_name_submitted(new_name: String) -> void:
	var clean := new_name.strip_edges()
	if clean.is_empty():
		return
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm or not nm.has_active_room():
		return
	for m in nm.current_room.get("members", []):
		if m.get("player_id", "") == nm.player_id:
			if str(m.get("name", "")) != clean:
				nm.set_player_name(clean)
			break

func _on_local_slot_faction_selected(new_faction: int) -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm or not nm.has_active_room():
		return
	for m in nm.current_room.get("members", []):
		if m.get("player_id", "") == nm.player_id:
			if int(m.get("color", -1)) != new_faction:
				nm.set_color(new_faction)
			break

func _on_slot_kick_requested(target_player_id: String) -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if nm and nm.is_host() and not target_player_id.is_empty():
		nm.kick_player(target_player_id)

func sync_from_active_room() -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if nm and nm.has_active_room():
		room_code_display.text = nm.get_room_code()
		show_view("host")
		_refresh_host_slots_from_state()
		_rebuild_lobby_chat_from_history()
	else:
		show_view("mode")

func _send_lobby_chat() -> void:
	if not is_instance_valid(lobby_chat_input):
		return
	var txt := lobby_chat_input.text.strip_edges()
	if txt.is_empty():
		return
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if nm and nm.has_active_room():
		nm.send_chat(txt)
		lobby_chat_input.text = ""

func _on_chat_received(entry: Dictionary) -> void:
	if not is_instance_valid(lobby_chat_log):
		return
	_append_lobby_chat_line(entry)

func _rebuild_lobby_chat_from_history() -> void:
	if not is_instance_valid(lobby_chat_log):
		return
	lobby_chat_log.clear()
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm or nm.chat_history.is_empty():
		lobby_chat_log.append_text("[color=#7fa6b8]Canal de sala activo. Escribe para conversar con jugadores o Bots.[/color]")
		return
	for entry in nm.chat_history:
		_append_lobby_chat_line(entry)

func _append_lobby_chat_line(entry: Dictionary) -> void:
	if not is_instance_valid(lobby_chat_log):
		return
	var hex_colors := ["#ff6378", "#57eba8", "#6aa8ff", "#ffd466"]
	var c_idx := clampi(int(entry.get("color", 0)), 0, 3)
	var sender := str(entry.get("sender_name", "Jugador")).replace("[", "(").replace("]", ")")
	var body := str(entry.get("text", "")).replace("[", "(").replace("]", ")")
	if lobby_chat_log.get_parsed_text().begins_with("Canal de sala activo"):
		lobby_chat_log.clear()
	lobby_chat_log.append_text("[color=%s][b]%s:[/b][/color] %s\n" % [hex_colors[c_idx], sender, body])

func _start_hosting(player_name: String) -> void:
	room_code_display.text = "CREANDO..."
	btn_copy_code.disabled = true
	btn_host_start.disabled = true
	host_status_label.text = "Conectando al servidor %s..." % _get_server_url()
	host_status_label.set("theme_override_colors/font_color", Color(0.38, 0.75, 0.79, 1.0))
	_pending_create_room = true
	_pending_join_name = player_name
	
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if nm:
		var target_url := _get_server_url()
		if nm.is_connected and nm._server_url == target_url:
			_request_create_room_on_server()
		else:
			nm.connect_to_server(target_url)

func _request_create_room_on_server() -> void:
	_pending_create_room = false
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm:
		return
	var capacity: int = host_player_count.get_selected_id()
	var host_name := _pending_join_name.strip_edges()
	if host_name.is_empty():
		host_name = host_name_input.text.strip_edges() if is_instance_valid(host_name_input) else "Jugador 1"
	if host_name.is_empty():
		host_name = "Jugador 1"
	nm.create_room(host_name, 0, capacity)

func _refresh_host_slots_from_state() -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm or nm.current_room.is_empty():
		return
	_ensure_slot_pool()
	
	var room: Dictionary = nm.current_room
	var members: Array = room.get("members", [])
	var max_capacity: int = clampi(int(room.get("max_players", host_player_count.get_selected_id())), 2, 4)
	var is_room_host: bool = nm.is_host()
	btn_copy_code.disabled = false
	
	if is_instance_valid(host_notice_label):
		if is_room_host:
			host_notice_label.text = "Eres el anfitrión: puedes ajustar la capacidad, tu nombre/facción e iniciar con mínimo 2 jugadores."
		else:
			host_notice_label.text = "Sala conectada: puedes editar tu propio nombre y facción mientras el anfitrión inicia la partida."
	
	host_player_count.disabled = not is_room_host
	for idx in range(host_player_count.item_count):
		if host_player_count.get_item_id(idx) == max_capacity:
			host_player_count.select(idx)
			break

	var taken_colors: Array[int] = []
	for m in members:
		if m is Dictionary:
			taken_colors.append(int(m.get("color", -1)))
	
	for i in range(4):
		var slot: PlayerSlot = host_slot_instances[i]
		slot.visible = (i < max_capacity)
		if not slot.visible:
			continue
		if i < members.size():
			var member_data: Dictionary = members[i]
			var m_id: String = str(member_data.get("player_id", ""))
			var m_name: String = str(member_data.get("name", "Jugador %d" % (i + 1)))
			var m_color: int = int(member_data.get("color", DEFAULT_COLORS[i % DEFAULT_COLORS.size()]))
			var m_connected: bool = bool(member_data.get("connected", true))
			var m_is_bot: bool = bool(member_data.get("is_bot", false))
			var is_me: bool = (m_id == nm.player_id)
			var is_host_member: bool = (m_id == str(room.get("host_id", "")))
			var can_kick: bool = is_room_host and not is_me
			slot.update_network_member(i, m_id, m_name, m_color, is_me, is_host_member, m_connected, taken_colors, can_kick, m_is_bot)
		else:
			slot.set_waiting_state(i)
	
	if is_instance_valid(btn_simulate_player):
		btn_simulate_player.visible = is_room_host and (members.size() < max_capacity)
		btn_simulate_player.disabled = not nm.is_connected
	
	var net_mode := "NUBE" if _get_server_url().begins_with("wss://") else "LAN"
	host_status_label.set("theme_override_colors/font_color", Color(0.48, 0.88, 0.72, 1.0))
	host_status_label.text = "SALA %s [%s]  ·  %d/%d jugadores conectados" % [room.get("code", ""), net_mode, members.size(), max_capacity]
	
	if is_room_host:
		btn_host_start.disabled = (members.size() < 2)
		btn_host_start.text = "Iniciar Partida (%d/%d)" % [members.size(), max_capacity] if members.size() >= 2 else "Esperando mínimo 2 jugadores (%d/%d)..." % [members.size(), max_capacity]
	else:
		btn_host_start.disabled = true
		btn_host_start.text = "Esperando al anfitrión para iniciar (%d/%d)..." % [members.size(), max_capacity]

func _on_copy_code_pressed() -> void:
	DisplayServer.clipboard_set(room_code_display.text)
	btn_copy_code.text = "Copiado"
	get_tree().create_timer(1.8).timeout.connect(func() -> void:
		if is_instance_valid(btn_copy_code):
			btn_copy_code.text = "Copiar"
	)

func _on_host_start_pressed() -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if nm and nm.is_host():
		host_status_label.text = "Sincronizando relojes e iniciando partida en el servidor..."
		btn_host_start.disabled = true
		nm.start_game()

# ----------------- Join View & Room Browser -----------------
func _setup_join_view() -> void:
	join_name_input.placeholder_text = "Tu nombre (máx. 20)"
	join_name_input.text_submitted.connect(func(_t: String) -> void: _on_connect_pressed())
	join_code_input.text_submitted.connect(func(_t: String) -> void: _on_connect_pressed())
	
	join_faction_option.clear()
	join_faction_option.add_item("Automática (Color disponible)", AUTO_COLOR_ID)
	var factions := [
		"Crimson Vanguard (Rojo)",
		"Viridian Accord (Verde)",
		"Azure Continuum (Azul)",
		"Solar Corsairs (Amarillo)"
	]
	for i in range(factions.size()):
		join_faction_option.add_item(factions[i], i)
	join_faction_option.select(0) # Default: automatic free color
	
	if is_instance_valid(btn_refresh_rooms):
		btn_refresh_rooms.pressed.connect(_request_room_list)
	_render_open_rooms([], "Pulsa Actualizar para buscar salas abiertas o ingresa un código.")
	
	btn_join_back.pressed.connect(func() -> void:
		_pending_join_code = ""
		_pending_list_rooms = false
		join_status_label.text = ""
		var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm:
			if nm.has_active_room():
				nm.leave_room()
			elif nm.is_connecting_attempt:
				nm.cancel_connection()
		btn_connect.disabled = false
		btn_connect.text = "Conectar"
		show_view("mode")
	)
	btn_connect.pressed.connect(_on_connect_pressed)

func _request_room_list() -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm:
		return
	var target_url := _get_server_url()
	_render_open_rooms([], "Consultando salas disponibles en %s..." % target_url)
	if nm.is_connected and nm._server_url == target_url:
		nm.list_rooms()
	else:
		_pending_list_rooms = true
		nm.connect_to_server(target_url)

func _render_open_rooms(rooms: Array, empty_hint: String = "No hay salas abiertas en este momento. Crea una o ingresa un código.") -> void:
	if not is_instance_valid(open_rooms_list):
		return
	for child in open_rooms_list.get_children():
		child.queue_free()
	if rooms.is_empty():
		var lbl := Label.new()
		lbl.text = empty_hint
		lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		lbl.add_theme_font_size_override("font_size", 13)
		lbl.add_theme_color_override("font_color", Color(0.55, 0.72, 0.8, 1.0))
		open_rooms_list.add_child(lbl)
		return
	for r in rooms:
		if not (r is Dictionary):
			continue
		var code: String = str(r.get("code", ""))
		var host_n: String = str(r.get("host_name", "Anfitrión"))
		var cur_p: int = int(r.get("players", 1))
		var max_p: int = int(r.get("max_players", 4))
		var is_reclaim: bool = bool(r.get("reclaimable", false)) or str(r.get("status", "lobby")) == "playing"
		var reclaim_names: Array = r.get("reclaim_names", []) if r.get("reclaim_names", []) is Array else []
		var row_btn := Button.new()
		row_btn.custom_minimum_size = Vector2(0, 38)
		row_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		row_btn.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
		if is_reclaim:
			var seat_label: String = str(reclaim_names[0]) if not reclaim_names.is_empty() else host_n
			row_btn.text = "SALA %s   ·   EN CURSO   ·   Retomar asiento: %s   [Retomar Partida]" % [code, seat_label]
			var rec_style := StyleBoxFlat.new()
			rec_style.bg_color = Color(0.08, 0.22, 0.18, 0.92)
			rec_style.border_color = Color(0.45, 0.95, 0.68, 0.9)
			rec_style.set_border_width_all(1)
			rec_style.set_corner_radius_all(5)
			rec_style.content_margin_left = 10
			rec_style.content_margin_right = 10
			row_btn.add_theme_stylebox_override("normal", rec_style)
			row_btn.add_theme_color_override("font_color", Color("b9ffcf"))
		else:
			row_btn.text = "SALA %s   ·   Anfitrión: %s   ·   %d/%d jugadores   [Unirse]" % [code, host_n, cur_p, max_p]
		row_btn.pressed.connect(func() -> void:
			join_code_input.text = code
			if is_reclaim and not reclaim_names.is_empty():
				var cur_typed: String = join_name_input.text.strip_edges()
				if cur_typed.is_empty() or cur_typed == "Jugador 1":
					join_name_input.text = str(reclaim_names[0])
			_on_connect_pressed()
		)
		open_rooms_list.add_child(row_btn)

func _on_room_list_received(rooms: Array) -> void:
	_render_open_rooms(rooms)

func _on_connect_pressed() -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	# Si estaba conectando y pulsa Cancelar:
	if nm and nm.is_connecting_attempt and not _pending_join_code.is_empty():
		_pending_join_code = ""
		nm.cancel_connection()
		btn_connect.text = "Conectar"
		btn_connect.disabled = false
		join_status_label.text = "Conexión cancelada."
		return

	var code := join_code_input.text.strip_edges().to_upper()
	var player_name := join_name_input.text.strip_edges()
	var selected_id := join_faction_option.get_selected_id()
	var faction := -1 if selected_id == AUTO_COLOR_ID else selected_id
	
	if player_name.is_empty():
		_show_join_error("Debes ingresar tu nombre de jugador.")
		return
	if code.is_empty():
		_show_join_error("Selecciona una sala de la lista o escribe un código de 5 caracteres.")
		return
	
	join_status_label.text = "Conectando a la sala %s en %s..." % [code, _get_server_url()]
	join_status_label.set("theme_override_colors/font_color", Color(0.4, 0.9, 1.0, 1.0))
	btn_connect.text = "Cancelar"
	btn_connect.disabled = false
	
	_pending_join_code = code
	_pending_join_name = player_name
	_pending_join_faction = faction
	
	if nm:
		var target_url := _get_server_url()
		if nm.is_connected and nm._server_url == target_url:
			_request_join_room_on_server()
		else:
			nm.connect_to_server(target_url)

func _request_join_room_on_server() -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm or _pending_join_code.is_empty():
		return
	var code := _pending_join_code
	var pname := _pending_join_name
	var pfaction := _pending_join_faction
	_pending_join_code = ""
	btn_connect.text = "Entrando..."
	btn_connect.disabled = true
	nm.join_room(code, pname, pfaction)

func _show_join_error(message: String) -> void:
	btn_connect.text = "Conectar"
	btn_connect.disabled = false
	join_status_label.text = message
	join_status_label.set("theme_override_colors/font_color", Color(1.0, 0.45, 0.5, 1.0))

# ----------------- Respuestas del Servidor -----------------
func _on_network_connected() -> void:
	print("[MultiplayerMenu] Conectado con éxito al WebSocket.")
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if nm and nm.is_resuming():
		return
	_dispatch_pending_after_connect()

func _on_session_welcomed(_player_id: String, _resumed: bool) -> void:
	_dispatch_pending_after_connect()

func _dispatch_pending_after_connect() -> void:
	if _pending_create_room:
		_request_create_room_on_server()
	elif not _pending_join_code.is_empty():
		_request_join_room_on_server()
	elif _pending_list_rooms:
		_pending_list_rooms = false
		var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm:
			nm.list_rooms()

func _on_network_reconnecting(attempt: int, max_attempts: int) -> void:
	var msg := "Reconectando con el servidor (%d/%d)..." % [attempt, max_attempts]
	if host_view.visible:
		host_status_label.text = msg
		host_status_label.set("theme_override_colors/font_color", Color(1.0, 0.8, 0.4, 1.0))
	elif join_view.visible:
		join_status_label.text = msg

func _on_network_disconnected() -> void:
	btn_connect.text = "Conectar"
	btn_connect.disabled = false
	btn_host_start.disabled = true
	var msg := "Conexión cerrada con el servidor."
	if host_view.visible:
		host_status_label.text = msg
		host_status_label.set("theme_override_colors/font_color", Color(1.0, 0.55, 0.45, 1.0))
	elif join_view.visible:
		_show_join_error(msg)

func _on_left_room() -> void:
	if host_view.visible:
		show_view("mode")

func _on_network_error(code: String, message: String) -> void:
	_pending_create_room = false
	_pending_list_rooms = false
	_pending_join_code = ""
	var formatted := "Error [%s]: %s" % [code, message]
	if code == "kicked" or code == "room_closed":
		show_view("mode")
		if is_instance_valid(mode_status_label):
			mode_status_label.text = message
			mode_status_label.visible = true
		return
	if host_view.visible:
		host_status_label.set("theme_override_colors/font_color", Color(1.0, 0.45, 0.5, 1.0))
		host_status_label.text = formatted
		_refresh_host_slots_from_state()
	elif join_view.visible:
		_show_join_error(formatted)
		if code in ["connect_failed", "connect_timeout"]:
			_render_open_rooms([], message)
	elif mode_select_view.visible and is_instance_valid(mode_status_label):
		mode_status_label.text = formatted
		mode_status_label.visible = true

func _on_room_state_updated(room: Dictionary, _you: Dictionary) -> void:
	btn_connect.text = "Conectar"
	btn_connect.disabled = false
	var code: String = str(room.get("code", ""))
	room_code_display.text = code
	if str(room.get("status", "lobby")) == "lobby":
		show_view("host")
		_refresh_host_slots_from_state()
	elif join_view.visible:
		join_status_label.text = "Retomando partida en sala %s..." % code
		join_status_label.set("theme_override_colors/font_color", Color(0.48, 0.95, 0.72, 1.0))

func _on_game_state_updated(state: Dictionary, event: Dictionary) -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	var event_type: String = str(event.get("type", ""))
	var room_status: String = str(nm.current_room.get("status", "")) if nm else ""
	var phase: String = str(state.get("phase", ""))
	var should_enter_match: bool = event_type in ["started", "rejoined"] or (room_status == "playing" and phase not in ["", "lobby"])
	if should_enter_match:
		print("[MultiplayerMenu] Partida activa en el servidor. Cargando MainGame.tscn...")
		var players: Array = state.get("players", [])
		var entries: Array[Dictionary] = []
		for p in players:
			entries.append({
				"name": str(p.get("name", "Jugador")),
				"color": int(p.get("color", 0))
			})
		if entries.size() >= 2:
			MatchConfig.set_multiplayer_match(entries, MatchConfig.pending_fast_dice)
			get_tree().change_scene_to_file("res://MainGame.tscn")
