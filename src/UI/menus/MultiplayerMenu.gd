extends Control
class_name MultiplayerMenu
## Online play: server connection, account, room lobby (with bots and chat) and statistics.
## All state lives in the NetClient autoload; this screen only reflects it and sends requests.

signal back_to_main_requested
signal online_match_started

const ACCENT := Color(0.41, 0.89, 0.92)
const GOOD := Color(0.4, 0.95, 0.55)
const BAD := Color(1.0, 0.4, 0.45)

var _views: Dictionary = {}
var _status: Label
var _title: Label
var _subtitle: Label

# connect view
var _url_input: LineEdit
var _connect_button: Button
# account view
var _server_label: Label
var _user_input: LineEdit
var _pass_input: LineEdit
var _login_button: Button
var _register_button: Button
var _guest_input: LineEdit
var _guest_button: Button
var _guest_box: VBoxContainer
# hub view
var _hello_label: Label
var _size_option: OptionButton
var _allow_guests_check: CheckBox
var _create_button: Button
var _code_input: LineEdit
var _join_button: Button
var _rooms_box: VBoxContainer
var _refresh_button: Button
var _stats_button: Button
var _logout_button: Button
# room view
var _room_code: LineEdit
var _copy_button: Button
var _room_size_option: OptionButton
var _room_guests_check: CheckBox
var _members_box: VBoxContainer
var _color_option: OptionButton
var _color_label: Label
var _bot_button: Button
var _start_button: Button
var _leave_button: Button
var _chat: ChatPanel
# stats view
var _my_stats: Label
var _recent_box: VBoxContainer
var _board_box: VBoxContainer
var _prob_input: LineEdit
var _prob_label: Label
var _stats_back: Button
var _view := ""
var _starting := false
var _guest_name := ""

func _ready() -> void:
	_build()
	NetClient.connection_changed.connect(_on_connection_changed)
	NetClient.connect_failed.connect(_on_connect_failed)
	NetClient.server_error.connect(_on_server_error)
	NetClient.auth_changed.connect(_on_auth_changed)
	NetClient.room_changed.connect(_on_room_changed)
	NetClient.room_left.connect(_on_room_left)
	NetClient.game_message.connect(_on_game_message)
	NetClient.room_list_received.connect(_on_room_list)
	NetClient.stats_received.connect(_on_stats)
	NetClient.leaderboard_received.connect(_on_leaderboard)
	NetClient.win_probability_received.connect(_on_win_probability)
	_refresh_texts()
	open()

## Shows the right screen for the current session (called whenever the menu opens).
func open() -> void:
	_starting = false
	if not NetClient.is_connected_to_server:
		show_view("connect")
	elif not NetClient.room.is_empty():
		show_view("room")
		_refresh_room()
	elif NetClient.is_logged_in() or not _guest_name.is_empty():
		show_view("hub")
		_refresh_hub()
	else:
		show_view("account")
		_refresh_account()
	_set_status("")

func show_view(view_name: String) -> void:
	_view = view_name
	for key in _views:
		_views[key].visible = key == view_name

# ------------------------------------------------------------------ building
func _build() -> void:
	set_anchors_preset(Control.PRESET_FULL_RECT)
	var dim := ColorRect.new()
	dim.color = Color(0.012, 0.02, 0.035, 0.88)
	dim.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(dim)
	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(center)
	var card := PanelContainer.new()
	card.custom_minimum_size = Vector2(760, 0)
	center.add_child(card)
	var margin := MarginContainer.new()
	for side in ["left", "right"]:
		margin.add_theme_constant_override("margin_" + side, 32)
	for side in ["top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 26)
	card.add_child(margin)
	var content := VBoxContainer.new()
	content.add_theme_constant_override("separation", 14)
	margin.add_child(content)
	_title = _label(content, "", 24, ACCENT)
	_subtitle = _label(content, "", 13, Color(0.384, 0.749, 0.788))
	_status = _label(content, "", 14, BAD)
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_build_connect(content)
	_build_account(content)
	_build_hub(content)
	_build_room(content)
	_build_stats(content)

func _label(parent: Node, text: String, size: int = 14, color: Color = Color(0.89, 0.95, 0.98)) -> Label:
	var label := Label.new()
	label.text = text
	label.add_theme_font_size_override("font_size", size)
	label.add_theme_color_override("font_color", color)
	parent.add_child(label)
	return label

func _button(parent: Node, callback: Callable) -> Button:
	var button := Button.new()
	button.pressed.connect(callback)
	parent.add_child(button)
	return button

func _view_box(parent: Node, view_name: String) -> VBoxContainer:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 10)
	box.visible = false
	parent.add_child(box)
	_views[view_name] = box
	return box

func _line_edit(parent: Node, secret: bool = false) -> LineEdit:
	var edit := LineEdit.new()
	edit.secret = secret
	edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	parent.add_child(edit)
	return edit

func _build_connect(parent: Node) -> void:
	var box := _view_box(parent, "connect")
	_label(box, "", 14).set_meta("key", "NET_SERVER_ADDRESS")
	_url_input = _line_edit(box)
	_url_input.text = NetClient.server_url
	_url_input.text_submitted.connect(func(_t: String): _connect_pressed())
	var presets := HBoxContainer.new()
	presets.add_theme_constant_override("separation", 8)
	box.add_child(presets)
	var lan_btn := _button(presets, func(): _url_input.text = "ws://127.0.0.1:8765")
	lan_btn.set_meta("key", "NET_PRESET_LAN")
	var cloud_btn := _button(presets, func(): _url_input.text = "wss://parques-backend.onrender.com")
	cloud_btn.set_meta("key", "NET_PRESET_CLOUD")
	var row := HBoxContainer.new()
	box.add_child(row)
	_connect_button = _button(row, _connect_pressed)
	_connect_button.set_meta("key", "NET_CONNECT")
	var back := _button(row, func(): back_to_main_requested.emit())
	back.set_meta("key", "UI_BACK")

func _build_account(parent: Node) -> void:
	var box := _view_box(parent, "account")
	_server_label = _label(box, "", 13, Color(0.6, 0.75, 0.8))
	_label(box, "", 14).set_meta("key", "NET_USERNAME")
	_user_input = _line_edit(box)
	_label(box, "", 14).set_meta("key", "NET_PASSWORD")
	_pass_input = _line_edit(box, true)
	_pass_input.text_submitted.connect(func(_t: String): _auth_pressed("login"))
	var row := HBoxContainer.new()
	box.add_child(row)
	_login_button = _button(row, func(): _auth_pressed("login"))
	_login_button.set_meta("key", "NET_LOGIN")
	_register_button = _button(row, func(): _auth_pressed("register"))
	_register_button.set_meta("key", "NET_REGISTER")
	_guest_box = VBoxContainer.new()
	box.add_child(_guest_box)
	_label(_guest_box, "", 14).set_meta("key", "NET_GUEST_NAME")
	_guest_input = _line_edit(_guest_box)
	_guest_input.text = NetClient.last_guest_name
	_guest_input.text_submitted.connect(func(_t: String): _guest_pressed())
	_guest_button = _button(_guest_box, _guest_pressed)
	_guest_button.set_meta("key", "NET_PLAY_GUEST")
	var leave := _button(box, _disconnect_pressed)
	leave.set_meta("key", "NET_DISCONNECT")

func _build_hub(parent: Node) -> void:
	var box := _view_box(parent, "hub")
	_hello_label = _label(box, "", 16, ACCENT)
	var create := HBoxContainer.new()
	create.add_theme_constant_override("separation", 10)
	box.add_child(create)
	_label(create, "", 14).set_meta("key", "MULTI_CAPACITY")
	_size_option = OptionButton.new()
	create.add_child(_size_option)
	_allow_guests_check = CheckBox.new()
	_allow_guests_check.button_pressed = true
	_allow_guests_check.set_meta("key", "NET_ALLOW_GUESTS")
	create.add_child(_allow_guests_check)
	_create_button = _button(create, _create_pressed)
	_create_button.set_meta("key", "MULTI_CREATE")
	var join := HBoxContainer.new()
	box.add_child(join)
	_label(join, "", 14).set_meta("key", "MULTI_ROOM_CODE")
	_code_input = _line_edit(join)
	_code_input.max_length = 8
	_code_input.text = NetClient.last_room_code
	_code_input.text_submitted.connect(func(_t: String): _join_pressed(_code_input.text))
	_join_button = _button(join, func(): _join_pressed(_code_input.text))
	_join_button.set_meta("key", "MULTI_JOIN")
	var head := HBoxContainer.new()
	box.add_child(head)
	_label(head, "", 14).set_meta("key", "NET_OPEN_ROOMS")
	_refresh_button = _button(head, func(): NetClient.send("list_rooms"))
	_refresh_button.set_meta("key", "NET_REFRESH")
	_rooms_box = VBoxContainer.new()
	box.add_child(_rooms_box)
	var row := HBoxContainer.new()
	box.add_child(row)
	_stats_button = _button(row, _open_stats)
	_stats_button.set_meta("key", "NET_STATS")
	_logout_button = _button(row, _disconnect_pressed)
	_logout_button.set_meta("key", "NET_DISCONNECT")

func _build_room(parent: Node) -> void:
	var box := _view_box(parent, "room")
	var head := HBoxContainer.new()
	head.add_theme_constant_override("separation", 10)
	box.add_child(head)
	_label(head, "", 14).set_meta("key", "MULTI_ROOM_CODE")
	_room_code = LineEdit.new()
	_room_code.editable = false
	head.add_child(_room_code)
	_copy_button = _button(head, func():
		DisplayServer.clipboard_set(_room_code.text)
		_set_status(tr("MULTI_COPIED"), GOOD))
	_copy_button.set_meta("key", "MULTI_COPY")
	_room_size_option = OptionButton.new()
	_room_size_option.item_selected.connect(func(idx: int):
		var desired: int = _room_size_option.get_item_id(idx)
		if NetClient.is_host() and desired != int(NetClient.room.get("max_players", 4)):
			NetClient.send("set_max_players", {"max_players": desired}))
	head.add_child(_room_size_option)
	_room_guests_check = CheckBox.new()
	_room_guests_check.button_pressed = true
	_room_guests_check.set_meta("key", "NET_ALLOW_GUESTS")
	_room_guests_check.toggled.connect(func(pressed: bool):
		if NetClient.is_host() and NetClient.is_logged_in() and pressed != bool(NetClient.room.get("allow_guests", true)):
			NetClient.send("set_allow_guests", {"allow_guests": pressed}))
	head.add_child(_room_guests_check)
	_members_box = VBoxContainer.new()
	_members_box.add_theme_constant_override("separation", 6)
	box.add_child(_members_box)
	var mine := HBoxContainer.new()
	box.add_child(mine)
	_color_label = _label(mine, "", 14)
	_color_label.set_meta("key", "MULTI_FACTION")
	_color_option = OptionButton.new()
	for index in range(4):
		_color_option.add_item(PlayerSlot.faction_label(index), index)
	_color_option.item_selected.connect(func(index: int): NetClient.send("set_color", {"color": _color_option.get_item_id(index)}))
	mine.add_child(_color_option)
	_chat = ChatPanel.new()
	_chat.custom_minimum_size = Vector2(0, 170)
	box.add_child(_chat)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 10)
	box.add_child(row)
	_bot_button = _button(row, func(): NetClient.send("add_bot"))
	_bot_button.set_meta("key", "NET_ADD_BOT")
	_start_button = _button(row, _start_pressed)
	_start_button.set_meta("key", "MULTI_START")
	var leave_spacer := Control.new()
	leave_spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(leave_spacer)
	_leave_button = _button(row, func(): NetClient.send("leave_room"))
	_leave_button.set_meta("key", "NET_LEAVE_ROOM")

func _build_stats(parent: Node) -> void:
	var box := _view_box(parent, "stats")
	_label(box, "", 16, ACCENT).set_meta("key", "NET_MY_STATS")
	_my_stats = _label(box, "", 14)
	_recent_box = VBoxContainer.new()
	box.add_child(_recent_box)
	_label(box, "", 16, ACCENT).set_meta("key", "NET_LEADERBOARD")
	_board_box = VBoxContainer.new()
	box.add_child(_board_box)
	_label(box, "", 16, ACCENT).set_meta("key", "NET_WIN_CHANCE")
	var row := HBoxContainer.new()
	box.add_child(row)
	_prob_input = _line_edit(row)
	_prob_input.text_submitted.connect(func(_t: String): _probability_pressed())
	var ask := _button(row, _probability_pressed)
	ask.set_meta("key", "NET_ASK")
	_prob_label = _label(box, "", 14)
	_stats_back = _button(box, _close_stats)
	_stats_back.set_meta("key", "UI_BACK")

# ------------------------------------------------------------------ actions
func _connect_pressed() -> void:
	var url := _url_input.text.strip_edges()
	if url.is_empty():
		return
	NetClient.save_server_url(url)
	_connect_button.disabled = true
	_set_status(tr("NET_CONNECTING"), ACCENT)
	NetClient.connect_to_server(url)

func _auth_pressed(kind: String) -> void:
	var account := _user_input.text.strip_edges()
	if account.is_empty() or _pass_input.text.is_empty():
		_set_status(tr("NET_CREDENTIALS_REQUIRED"))
		return
	_set_status("")
	NetClient.send(kind, {"username": account, "password": _pass_input.text})

func _guest_pressed() -> void:
	var nickname := _guest_input.text.strip_edges()
	if nickname.is_empty():
		_set_status(tr("MULTI_NAME_REQUIRED"))
		return
	_guest_name = nickname
	NetClient.save_guest_name(nickname)
	show_view("hub")
	_refresh_hub()

func _display_name() -> String:
	return str(NetClient.user.get("username", _guest_name))

func _disconnect_pressed() -> void:
	NetClient.disconnect_from_server()
	_guest_name = "" # Back to the account screen; the name stays prefilled.
	show_view("connect")
	_connect_button.disabled = false
	_set_status("")

func _create_pressed() -> void:
	var allow_guests: bool = true if not NetClient.is_logged_in() else _allow_guests_check.button_pressed
	NetClient.send("create_room", {
		"name": _display_name(),
		"color": 0,
		"max_players": _size_option.get_selected_id(),
		"allow_guests": allow_guests
	})

func _join_pressed(code: String) -> void:
	code = code.strip_edges().to_upper()
	if code.is_empty():
		_set_status(tr("MULTI_CODE_REQUIRED"))
		return
	NetClient.send("join_room", {"name": _display_name(), "code": code})

func _start_pressed() -> void:
	NetClient.send("start_game")
	_start_button.disabled = true

func _open_stats() -> void:
	show_view("stats")
	_my_stats.text = ""
	_prob_input.text = str(NetClient.user.get("username", ""))
	for box in [_recent_box, _board_box]:
		_clear(box)
	NetClient.send("stats", {"limit": 8})
	NetClient.send("leaderboard", {"limit": 8})

func _close_stats() -> void:
	show_view("hub")

func _probability_pressed() -> void:
	var target := _prob_input.text.strip_edges()
	if not target.is_empty():
		NetClient.send("win_probability", {"username": target})

# ------------------------------------------------------------------ server events
func _on_connection_changed(connected: bool) -> void:
	if connected:
		_set_status("")
		open()
	elif not NetClient.room.is_empty():
		_set_status(tr("NET_RECONNECTING"), ACCENT)
	elif _view != "connect":
		show_view("connect")
		_connect_button.disabled = false
		_set_status(tr("NET_LOST"))

func _on_connect_failed(url: String) -> void:
	_connect_button.disabled = false
	show_view("connect")
	_set_status(tr("NET_CONNECT_FAILED") % url)

func _on_server_error(code: String, message: String) -> void:
	_set_status(NetClient.error_text(code, message))
	if _view == "room":
		_start_button.disabled = false

func _on_auth_changed() -> void:
	if _view == "account":
		show_view("hub")
		_refresh_hub()

func _on_room_changed() -> void:
	if _starting:
		return
	if str(NetClient.room.get("status", "lobby")) == "playing":
		return
	if _view != "room":
		_chat.clear_log()
	show_view("room")
	_refresh_room()
	_set_status("")

func _on_room_left() -> void:
	if _view == "room" or not NetClient.is_connected_to_server:
		_connect_button.disabled = false
		open()

func _on_game_message(message: Dictionary) -> void:
	var event: Variant = message.get("event")
	var status: String = str(NetClient.room.get("status", ""))
	var is_entry_event: bool = event is Dictionary and str(event.get("type")) in ["started", "rejoined"]
	if (is_entry_event or status == "playing") and not _starting:
		_starting = true
		online_match_started.emit()

func _on_room_list(rooms: Array) -> void:
	_clear(_rooms_box)
	if rooms.is_empty():
		_label(_rooms_box, tr("NET_NO_ROOMS"), 13, Color(0.6, 0.7, 0.75))
		return
	for room in rooms:
		var code := str(room.code)
		var is_reclaim: bool = bool(room.get("reclaimable", false)) or str(room.get("status", "lobby")) == "playing"
		var allow_g: bool = bool(room.get("allow_guests", true))
		var button := _button(_rooms_box, func(): _join_pressed(code))
		if is_reclaim:
			var r_names: Array = room.get("reclaim_names", []) if room.get("reclaim_names", []) is Array else []
			var seat_hint: String = str(r_names[0]) if not r_names.is_empty() else str(room.host_name)
			button.text = tr("NET_ROOM_RECLAIM") % [code, seat_hint]
			button.add_theme_color_override("font_color", GOOD)
		elif not allow_g:
			button.text = tr("NET_ROOM_ENTRY_AUTH") % [code, str(room.host_name), int(room.players), int(room.max_players)]
		else:
			button.text = tr("NET_ROOM_ENTRY") % [code, str(room.host_name), int(room.players), int(room.max_players)]
		button.alignment = HORIZONTAL_ALIGNMENT_LEFT

func _on_stats(stats: Dictionary) -> void:
	_my_stats.text = tr("NET_STATS_LINE") % [int(stats.games), int(stats.wins), float(stats.win_rate) * 100.0]
	_clear(_recent_box)
	if stats.recent.is_empty():
		_label(_recent_box, tr("NET_NO_MATCHES"), 13, Color(0.6, 0.7, 0.75))
	for match_row in stats.recent:
		var result := tr("NET_WON") if match_row.won else (tr("NET_ABANDONED") if match_row.abandoned else tr("NET_LOST_MATCH"))
		var when := Time.get_datetime_string_from_unix_time(int(match_row.finished_at), true)
		var winner := "-" if match_row.winner == null else str(match_row.winner)
		_label(_recent_box, tr("NET_MATCH_ROW") % [when, int(match_row.players), result, int(match_row.finished_pawns), winner], 13)

func _on_leaderboard(players: Array) -> void:
	_clear(_board_box)
	if players.is_empty():
		_label(_board_box, tr("NET_NO_MATCHES"), 13, Color(0.6, 0.7, 0.75))
	for row in players:
		_label(_board_box, tr("NET_BOARD_ROW") % [int(row.rank), str(row.username), int(row.wins), int(row.games), float(row.win_rate) * 100.0], 13)

func _on_win_probability(estimate: Dictionary) -> void:
	_prob_label.text = tr("NET_WIN_CHANCE_LINE") % [str(estimate.username), float(estimate.probability) * 100.0,
		int(estimate.table_size), float(estimate.chance_baseline) * 100.0, int(estimate.games)]

# ------------------------------------------------------------------ refreshing
func _refresh_account() -> void:
	_server_label.text = tr("NET_CONNECTED_TO") % NetClient.server_url
	_guest_box.visible = not NetClient.auth_required
	_login_button.disabled = not NetClient.accounts_enabled
	_register_button.disabled = not NetClient.accounts_enabled

func _refresh_hub() -> void:
	_hello_label.text = tr("NET_SIGNED_IN") % _display_name()
	_stats_button.disabled = not NetClient.is_logged_in()
	# Si el anfitrión no tiene cuenta (es invitado), permitir invitados queda seleccionado automáticamente
	if not NetClient.is_logged_in():
		_allow_guests_check.set_pressed_no_signal(true)
		_allow_guests_check.disabled = true
	else:
		_allow_guests_check.disabled = false
	if _code_input.text.strip_edges().is_empty() and not NetClient.last_room_code.is_empty():
		_code_input.text = NetClient.last_room_code
	NetClient.send("list_rooms")

func _card_style(bg: Color, border: Color, left_width: int = 3) -> StyleBoxFlat:
	var style := StyleBoxFlat.new()
	style.bg_color = bg
	style.border_color = border
	style.set_border_width_all(1)
	style.border_width_left = left_width
	style.set_corner_radius_all(5)
	style.content_margin_left = 12
	style.content_margin_right = 12
	style.content_margin_top = 8
	style.content_margin_bottom = 8
	return style

func _refresh_room() -> void:
	var room := NetClient.room
	_room_code.text = str(room.get("code", ""))
	_clear(_members_box)
	var members: Array = NetClient.members()
	var capacity := int(room.get("max_players", 4))
	var allow_guests := bool(room.get("allow_guests", true))
	var taken: Array[int] = []
	var mine: Dictionary = {}
	for member in members:
		taken.append(int(member.color))
		if str(member.player_id) == NetClient.player_id:
			mine = member
		_add_member_row(member)
	for _empty in range(capacity - members.size()):
		var wait_card := PanelContainer.new()
		wait_card.add_theme_stylebox_override("panel", _card_style(Color(0.025, 0.045, 0.07, 0.55), Color(0.22, 0.34, 0.42, 0.45), 2))
		_members_box.add_child(wait_card)
		_label(wait_card, tr("SLOT_WAIT_PLACEHOLDER"), 13, Color(0.55, 0.62, 0.68))
	# Only the player's own colour is editable, and only free colours can be taken.
	if not mine.is_empty():
		_color_option.select(_color_option.get_item_index(int(mine.color)))
		for index in range(_color_option.item_count):
			var color_id := _color_option.get_item_id(index)
			_color_option.set_item_disabled(index, color_id in taken and color_id != int(mine.color))
	var host := NetClient.is_host()
	var size_idx := _room_size_option.get_item_index(capacity)
	if size_idx >= 0:
		_room_size_option.select(size_idx)
	_room_size_option.disabled = not host
	_room_guests_check.set_pressed_no_signal(true if (host and not NetClient.is_logged_in()) else allow_guests)
	_room_guests_check.disabled = not (host and NetClient.is_logged_in())
	_bot_button.visible = host
	_bot_button.disabled = members.size() >= capacity
	_start_button.visible = host
	_start_button.disabled = members.size() < 2
	_color_option.disabled = false

func _add_member_row(member: Dictionary) -> void:
	var faction_colors: Array[Color] = [Color("ff536c"), Color("48e7a0"), Color("5c9dff"), Color("ffcf58")]
	var c_id: int = clampi(int(member.color), 0, 3)
	var f_col: Color = faction_colors[c_id]
	var is_me: bool = str(member.player_id) == NetClient.player_id
	var card := PanelContainer.new()
	card.add_theme_stylebox_override("panel", _card_style(
		Color(0.055, 0.12, 0.17, 0.85) if is_me else Color(0.03, 0.06, 0.095, 0.78),
		f_col if is_me else Color(f_col, 0.65),
		4
	))
	_members_box.add_child(card)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 10)
	card.add_child(row)
	var swatch := ColorRect.new()
	swatch.custom_minimum_size = Vector2(10, 24)
	swatch.color = f_col
	row.add_child(swatch)
	var title := _label(row, str(member.name), 15)
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_label(row, PlayerSlot.faction_label(c_id), 13, Color(0.75, 0.88, 0.94))
	var tags: Array[String] = []
	if str(member.player_id) == str(NetClient.room.get("host_id", "")):
		tags.append(tr("SLOT_HOST"))
	if bool(member.get("bot", false)):
		tags.append(tr("NET_BOT"))
	elif bool(member.get("guest", false)):
		tags.append(tr("NET_GUEST_TAG"))
	if not bool(member.get("connected", true)):
		tags.append(tr("NET_OFFLINE"))
	if is_me:
		tags.append(tr("NET_YOU"))
	_label(row, " · ".join(tags), 12, ACCENT)
	if NetClient.is_host() and not is_me:
		if bool(member.get("bot", false)):
			var remove := _button(row, func(): NetClient.send("remove_bot", {"player_id": str(member.player_id)}))
			remove.text = tr("NET_REMOVE")
		else:
			var kick := _button(row, func(): NetClient.send("kick", {"player_id": str(member.player_id)}))
			kick.text = tr("NET_KICK")

func _clear(box: Node) -> void:
	for child in box.get_children():
		box.remove_child(child)
		child.queue_free()

func _set_status(text: String, color: Color = BAD) -> void:
	_status.text = text
	_status.add_theme_color_override("font_color", color)

# ------------------------------------------------------------------ translations
func _refresh_texts() -> void:
	_title.text = tr("MULTI_TITLE")
	_subtitle.text = tr("NET_SUBTITLE")
	_size_option.clear()
	_room_size_option.clear()
	for count in [2, 3, 4]:
		var cap_txt: String = tr("LOBBY_PLAYERS_COUNT").format({"count": count})
		_size_option.add_item(cap_txt, count)
		_room_size_option.add_item(cap_txt, count)
	_size_option.select(2)
	_room_size_option.select(2)
	_code_input.placeholder_text = tr("MULTI_CODE_PLACEHOLDER")
	_user_input.placeholder_text = tr("NET_USERNAME")
	_pass_input.placeholder_text = tr("NET_PASSWORD")
	_prob_input.placeholder_text = tr("NET_USERNAME")
	_guest_input.placeholder_text = tr("MULTI_NICKNAME")
	for node in find_children("*", "Control", true, false):
		if node.has_meta("key"):
			var text := tr(str(node.get_meta("key")))
			if node is Label or node is Button:
				node.text = text
	for index in range(_color_option.item_count):
		_color_option.set_item_text(index, PlayerSlot.faction_label(_color_option.get_item_id(index)))

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_refresh_texts()
		if _view == "room":
			_refresh_room()
		elif _view == "hub":
			_refresh_hub()
