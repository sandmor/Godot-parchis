extends Node3D
## Local 2–4 player game. Rules have no dependency on the presentation.
const Lore := preload("res://Factions.gd")
const Briefing := preload("res://src/UI/overlays/FactionBriefing.gd")
const Overlay := preload("res://src/UI/components/MoveOverlay.gd")
const Advisor := preload("res://src/advisor/MoveAdvisor.gd")
const SIDEBAR_WIDTH := 288.0
const Rules := preload("res://ParquesRules.gd")
const DiceScene := preload("res://DiceThrow.tscn")
const ExtractionProgressScene := preload("res://src/UI/components/ExtractionProgress.tscn")
const SidebarHUDScene := preload("res://src/UI/hud/SidebarHUD.tscn")
const LobbyOverlayScene := preload("res://src/UI/overlays/LobbyOverlay.tscn")
const DiceOverlayScene := preload("res://src/UI/overlays/DiceOverlay.tscn")
const SoundSettingsOverlayScene := preload("res://src/UI/overlays/SoundSettingsOverlay.tscn")
const VictoryOverlayScene := preload("res://src/UI/overlays/VictoryOverlay.tscn")
const OptionsMenuScene := preload("res://src/UI/menus/OptionsMenu.tscn")
const CyberTheme := preload("res://src/UI/theme/cyber_theme.tres")
const DEFAULT_COLORS := [0, 2, 1, 3]
var game := Rules.new()
const Guide := preload("res://FieldGuide.gd")
var guide := Guide.new()
@export var remember_guidance := true
var effects: Node3D
var audio: Node
var guide_dismiss: Button
var _guide_event := ""
var _guide_event_until := 0.0
var _details_open := false
var settings: MenuButton
var guide_beacon: Control
var command_dock: PanelContainer
var comms_reveal: Node
var _comms_id := ""
var _reaction_text := ""
var _reaction_until := 0.0
var _reaction_team := 0
var sound_overlay: Control
var options_overlay: Control
@export var remember_audio_settings := true
var board: Node3D
var camera: Camera3D
var ui: Control
var setup_overlay: Control
var dice_overlay: Control
var victory_overlay: Control
var dice_stage: Node3D
var dice_viewport: SubViewport
var dice_caption: Label
var dice_result: Label
var roster: VBoxContainer
var turn_title: Label
var status: Label
var dice_labels: Array[Label] = []
var actions: HBoxContainer
var choices: VBoxContainer
var pawn_buttons: GridContainer
var move_overlay: Control
var cell_info: Label
var phase_badge: Label
var focus_button: Button
var _view_player := -1
var _glow_material: StandardMaterial3D
var _selected_glow: StandardMaterial3D
var roll_button: Button
var lobby_button: Button
var setup_error: Label
var player_count: OptionButton
var fast_dice: CheckBox
var name_inputs: Array[LineEdit] = []
var color_inputs: Array[OptionButton] = []
var player_rows: Array[HBoxContainer] = []
var highlights: Node3D
var _selected := -1
var _busy := false
var _clock := 0.0
var _rng := RandomNumberGenerator.new()
var _pawn_tweens: Array[Tween] = []
var _log: Array[String] = []
var history_label: Label
var _victory_shown := false
var faction_briefing: Control
var faction_card: PanelContainer
var faction_portrait: Control
var faction_heading: Label
var faction_speaker: Label
var faction_message: Label
var lobby_portrait: Control
var lobby_faction_name: Label
var lobby_character: Label
var lobby_description: Label
var _host_faction := -1
var _host_player_name := ""
var _opening_player_name := ""
var _host_opens_match := true
var _last_game_phase := "lobby"
## Future clients can set this to their local player's faction (color ID).
## -1 uses the opening winner as the shared screen's narrator.
@export_range(-1, 3) var local_faction_id: int = -1
var is_multiplayer_mode := false
var _network_event_queue: Array[Dictionary] = []
var _processing_network_queue := false
var _animating_pawn_action := false
var _has_sync_error := false
var _network_status_notice := ""
var _network_members_by_seat: Dictionary = {}
var _network_opening_scores: Dictionary = {}
var mp_info_panel: PanelContainer
var mp_room_label: Label
var mp_timer_label: Label
var mp_timer_bar: ProgressBar
var mp_unlock_btn: Button
var advisor_panel: PanelContainer
var advisor_tag_label: Label
var advisor_reason_label: Label
var advisor_apply_btn: Button
var _advisor_enabled := true
var _current_recommendation: Dictionary = {}
var _server_recommendation: Dictionary = {}
var mp_chat_panel: PanelContainer
var mp_chat_log: RichTextLabel
var mp_chat_input: LineEdit

func _ready() -> void:
	Lore.Manager._ensure_translations()
	board = get_node("Board")
	camera = get_node("Camera3D")
	_rng.randomize()
	highlights = Node3D.new()
	highlights.name = "MoveHighlights"
	board.add_child(highlights)
	guide.remember = remember_guidance
	guide.restore()
	effects = preload("res://ArenaEffects.gd").new()
	board.add_child(effects)
	audio = preload("res://ArenaAudio.gd").new()
	audio.remember_preferences = remember_audio_settings
	add_child(audio)
	comms_reveal = preload("res://src/UI/components/DialogueReveal.gd").new()
	add_child(comms_reveal)
	comms_reveal.tick.connect(func(): audio.play("text", maxi(0, _host_faction)))
	_build_backdrop()
	_build_ui()
	game.changed.connect(_on_game_changed)
	
	var match_config: Node = get_node_or_null("/root/MatchConfig")
	if match_config and match_config.has_pending_match():
		is_multiplayer_mode = match_config.is_multiplayer
		var entries: Array[Dictionary] = match_config.consume_match_players()
		if is_instance_valid(fast_dice) and match_config.pending_fast_dice:
			fast_dice.button_pressed = true
		start_match_with_entries(entries)
		if is_multiplayer_mode:
			_setup_multiplayer_connections()
	else:
		show_lobby()

func _process(delta: float) -> void:
	_clock += delta
	if is_instance_valid(command_dock) and is_instance_valid(setup_overlay) and is_instance_valid(dice_overlay):
		command_dock.visible = not setup_overlay.visible and not dice_overlay.visible and not _briefing_open() and not _options_menu_open() and game.phase != "game_over"
	if is_multiplayer_mode:
		_update_multiplayer_hud_timer()
	if is_instance_valid(faction_card):
		_refresh_guidance()
		faction_portrait.speaking = faction_card.is_visible_in_tree() and comms_reveal.revealing
	for portrait in get_tree().get_nodes_in_group("AnimatedPortraits"):
		portrait.motion_enabled = audio.portrait_motion
	if is_instance_valid(roll_button) and not roll_button.disabled and guide.active in ["opening", "jail", "roll"]:
		roll_button.modulate = Color.WHITE.lerp(Color("8ce5eb"), .25 + sin(_clock * 3) * .2)
	elif is_instance_valid(roll_button):
		roll_button.modulate = Color.WHITE
	if is_instance_valid(move_overlay):
		move_overlay.bounds = get_play_rect()
		_update_cell_info()
	if _glow_material:
		_glow_material.emission_energy_multiplier = 0.8 + sin(_clock * 4.5) * 0.25
	for child in highlights.get_children():
		if child is MeshInstance3D:
			var pulse := 1.0 + sin(_clock * 4.5) * 0.07
			child.scale = Vector3(pulse, 1, pulse)

func get_play_rect() -> Rect2:
	var viewport_size := get_viewport().get_visible_rect().size
	return Rect2(18, 18, maxf(100, viewport_size.x - SIDEBAR_WIDTH - 52), maxf(100, viewport_size.y - 62))

func _build_ui() -> void:
	var layer := CanvasLayer.new()
	layer.name = "GameUI"
	add_child(layer)
	ui = Control.new()
	ui.name = "Interface"
	layer.add_child(ui)
	ui.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	ui.mouse_filter = Control.MOUSE_FILTER_IGNORE
	ui.theme = CyberTheme
	move_overlay = Overlay.new()
	move_overlay.name = "BoardTargets"
	ui.add_child(move_overlay)
	move_overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	move_overlay.camera = camera
	move_overlay.bounds = get_play_rect()
	move_overlay.picked.connect(_pin_picked)

	var side := SidebarHUDScene.instantiate() as PanelContainer
	command_dock = side
	side.name = "Sidebar"
	side.add_theme_stylebox_override("panel", _style(Color(.018, .035, .05, .9), Color(.16, .29, .34, .5)))
	ui.add_child(side)

	faction_card = side.find_child("FactionContact", true, false) as PanelContainer
	_build_multiplayer_hud_banner(side)
	faction_portrait = side.find_child("FactionPortrait", true, false) as Control
	faction_heading = side.find_child("FactionHeading", true, false) as Label
	faction_speaker = side.find_child("FactionSpeaker", true, false) as Label
	faction_message = side.find_child("FactionMessage", true, false) as Label
	faction_message.gui_input.connect(func(event: InputEvent):
		if event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
			comms_reveal.complete()
	)
	guide_dismiss = side.find_child("GuideDismiss", true, false) as Button
	guide_dismiss.pressed.connect(_dismiss_guidance)
	faction_card.hide()

	roster = side.find_child("Roster", true, false) as VBoxContainer
	turn_title = side.find_child("TurnTitle", true, false) as Label
	phase_badge = side.find_child("PhaseBadge", true, false) as Label

	dice_labels.clear()
	dice_labels.append(side.find_child("Die0", true, false) as Label)
	dice_labels.append(side.find_child("Die1", true, false) as Label)

	status = side.find_child("Status", true, false) as Label
	actions = side.find_child("Actions", true, false) as HBoxContainer
	roll_button = side.find_child("RollDice", true, false) as Button
	roll_button.pressed.connect(_roll_clicked)
	lobby_button = side.find_child("LobbyButton", true, false) as Button
	lobby_button.pressed.connect(_on_lobby_button_pressed)
	_build_advisor_card(side)

	pawn_buttons = side.find_child("PawnButtons", true, false) as GridContainer
	choices = side.find_child("Choices", true, false) as VBoxContainer

	var overview_btn := side.find_child("OverviewButton", true, false) as Button
	overview_btn.pressed.connect(func(): camera.overview())
	focus_button = side.find_child("FocusButton", true, false) as Button
	focus_button.pressed.connect(_focus_selected)
	var view_toggle_btn := side.find_child("ViewToggleButton", true, false) as Button
	view_toggle_btn.pressed.connect(func(): camera.toggle_angle())

	settings = side.find_child("Settings", true, false) as MenuButton
	var menu := settings.get_popup()
	menu.add_item(tr("MENU_PROLOGUE"), 0)
	menu.add_item(tr("MENU_RESTART_GUIDANCE"), 1)
	menu.add_check_item(tr("MENU_MOVE_LIST"), 2)
	menu.add_check_item(tr("MENU_COORDINATES"), 3)
	menu.add_item(tr("MENU_CAMERA_CONTROLS"), 4)
	menu.add_check_item(tr("MENU_MUTE_SOUND"), 5)
	menu.add_item(tr("MENU_AUDIO_SETTINGS"), 6)
	menu.add_item("Opciones Generales", 7)
	menu.add_check_item("Asesor táctico (IA)", 8)
	menu.set_item_checked(menu.get_item_index(5), not audio.enabled)
	menu.set_item_checked(menu.get_item_index(8), _advisor_enabled)
	menu.id_pressed.connect(_menu_action)

	var history_panel := side.find_child("HistoryPanel", true, false) as PanelContainer
	history_label = side.find_child("HistoryLabel", true, false) as Label
	history_panel.hide()
	_build_multiplayer_chat_panel(side)

	cell_info = _label(ui, "", 14, Color("e0f5fc"))
	cell_info.anchor_top = 1
	cell_info.anchor_bottom = 1
	cell_info.offset_left = 22
	cell_info.offset_top = -32
	cell_info.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_glow_material = _pawn_glow(Color("79ffff"))
	_selected_glow = _pawn_glow(Color("fff3a6"))
	guide_beacon = preload("res://src/UI/components/GuideBeacon.gd").new()
	ui.add_child(guide_beacon)
	_build_setup()
	_build_dice_overlay()
	faction_briefing = Briefing.new()
	faction_briefing.name = "FactionBriefing"
	ui.add_child(faction_briefing)
	faction_briefing.audio = audio
	faction_briefing.closed.connect(_on_briefing_closed)
	_build_sound_settings()
	_build_options_menu()

func _style(background: Color, border: Color) -> StyleBoxFlat:
	var style := StyleBoxFlat.new()
	style.bg_color = background
	style.border_color = border
	style.set_border_width_all(1)
	style.set_corner_radius_all(6)
	style.content_margin_left = 14
	style.content_margin_right = 14
	style.content_margin_top = 9
	style.content_margin_bottom = 9
	return style

func _vbox(parent: Node) -> VBoxContainer:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 9)
	parent.add_child(box)
	return box

func _label(parent: Node, text: String, size: int = 16, color: Color = Color("e4f2fa")) -> Label:
	var label := Label.new()
	label.text = text
	label.add_theme_font_size_override("font_size", size)
	label.add_theme_color_override("font_color", color)
	parent.add_child(label)
	return label

func _extraction_progress(parent: Node, finished: int, color: Color) -> void:
	var progress := ExtractionProgressScene.instantiate()
	parent.add_child(progress)
	progress.set_progress(finished, color)

func _button(parent: Node, text: String, callback: Callable) -> Button:
	var button := Button.new()
	button.text = text
	button.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	parent.add_child(button)
	button.pressed.connect(callback)
	return button

func _build_setup() -> void:
	setup_overlay = LobbyOverlayScene.instantiate()
	ui.add_child(setup_overlay)
	player_count = setup_overlay.find_child("PlayerCount", true, false) as OptionButton
	for count in [2, 3, 4]:
		player_count.add_item(tr("LOBBY_PLAYERS_COUNT").replace("{count}", str(count)), count)
	player_count.item_selected.connect(_update_setup.unbind(1))

	name_inputs.clear()
	color_inputs.clear()
	player_rows.clear()
	for index in range(4):
		var row := setup_overlay.find_child("PlayerRow%d" % index, true, false) as HBoxContainer
		player_rows.append(row)
		var name_field := row.find_child("NameInput", true, false) as LineEdit
		name_field.placeholder_text = tr("LOBBY_PLAYER_NAME_PLACEHOLDER")
		name_field.text = tr("LOBBY_PLAYER_DEFAULT").replace("{n}", str(index + 1))
		name_inputs.append(name_field)
		var color_field := row.find_child("ColorInput", true, false) as OptionButton
		for team in range(4):
			color_field.add_item(Lore.profile(team).name, team)
		color_field.select(DEFAULT_COLORS[index])
		color_field.item_selected.connect(_preview_lobby_faction.bind(index).unbind(1))
		color_inputs.append(color_field)

	lobby_portrait = setup_overlay.find_child("LobbyPortrait", true, false) as Control
	lobby_faction_name = setup_overlay.find_child("FactionName", true, false) as Label
	lobby_character = setup_overlay.find_child("CharacterName", true, false) as Label
	lobby_description = setup_overlay.find_child("FactionDescription", true, false) as Label
	_preview_lobby_faction(0)

	fast_dice = setup_overlay.find_child("FastDice", true, false) as CheckBox
	setup_error = setup_overlay.find_child("SetupError", true, false) as Label
	var start_btn := setup_overlay.find_child("StartMatchButton", true, false) as Button
	start_btn.pressed.connect(_start_match)
	_update_setup()

func _update_setup() -> void:
	var count := player_count.get_selected_id()
	for index in range(4):
		player_rows[index].visible = index < count
	setup_error.text = ""

func show_lobby() -> void:
	if _busy:
		return
	_kill_pawn_tweens()
	game.phase = "lobby"
	_last_game_phase = "lobby"
	_host_faction = -1
	_host_player_name = ""
	_opening_player_name = ""
	_host_opens_match = true
	if is_instance_valid(faction_briefing):
		faction_briefing.hide()
	faction_card.hide()
	_selected = -1
	_view_player = -1
	camera.overview(false)
	_victory_shown = false
	_log.clear()
	_guide_event = ""
	_comms_id = ""
	_reaction_text = ""
	_reaction_until = 0
	comms_reveal.stop()
	sound_overlay.hide()
	history_label.text = ""
	setup_error.text = ""
	setup_overlay.show()
	dice_overlay.hide()
	if is_instance_valid(victory_overlay):
		victory_overlay.queue_free()
		victory_overlay = null
	_clear_highlights()
	for team in range(4):
		for pawn in range(4):
			var node: Node3D = board.pawn_nodes[team][pawn]
			node.show()
			node.scale = Vector3.ONE * float(board.tile_spacing)
			node.position = board.jail_positions[team][pawn]
	for die_label in dice_labels:
		die_label.display(0, false, Color.WHITE)
	history_label.get_parent().hide()
	_clear_children(choices)
	turn_title.text = "Awaiting crew"
	turn_title.add_theme_color_override("font_color", Color("e4f2fa"))
	status.text = "Choose players and colors to start."
	phase_badge.text = "CREW SETUP"
	_clear_children(pawn_buttons)
	roll_button.disabled = true
	_clear_children(roster)
	_label(roster, "LOCAL MATCH", 16, Color("6bdde5"))

func _start_match() -> void:
	var entries: Array[Dictionary] = []
	for index in range(player_count.get_selected_id()):
		entries.append({"name": name_inputs[index].text.strip_edges(), "color": color_inputs[index].get_selected_id()})
	if not game.configure(entries):
		setup_error.text = "Enter every player's name and choose a different color for each."
		return
	setup_overlay.hide()
	_selected = -1
	_refresh()

func start_match_with_entries(entries: Array[Dictionary]) -> bool:
	if entries.size() >= 2 and entries.size() <= 4:
		for idx in range(entries.size()):
			if idx < name_inputs.size():
				name_inputs[idx].text = entries[idx].name
			if idx < color_inputs.size():
				color_inputs[idx].select(entries[idx].color)
		if is_instance_valid(player_count):
			for idx in range(player_count.item_count):
				if player_count.get_item_id(idx) == entries.size():
					player_count.select(idx)
					break
		_update_setup()
	
	if not game.configure(entries):
		printerr("[GameController] Error configurando partida con entries: ", entries)
		return false
	if is_instance_valid(setup_overlay):
		setup_overlay.hide()
	_selected = -1
	_refresh()
	print("[GameController] 🎲 Partida iniciada con éxito desde el Menú Principal con %d jugadores:" % entries.size())
	for e in entries:
		print("   -> Jugador: '%s' | Color/Facción: %d" % [e.name, e.color])
	return true

func _build_dice_overlay() -> void:
	dice_overlay = DiceOverlayScene.instantiate()
	ui.add_child(dice_overlay)
	dice_caption = dice_overlay.find_child("DiceCaption", true, false) as Label
	dice_viewport = dice_overlay.find_child("DiceViewport", true, false) as SubViewport
	dice_stage = DiceScene.instantiate()
	dice_viewport.add_child(dice_stage)
	dice_stage.sound_cue.connect(func(key: String):
		if key != "dice_impact": audio.play(key, int(game.players[game.current_player].color) if not game.players.is_empty() else -1))
	dice_stage.collision_cue.connect(func(strength: float): audio.play("dice_impact", int(game.players[game.current_player].color) if not game.players.is_empty() else -1, strength))
	dice_result = dice_overlay.find_child("DiceResult", true, false) as Label
	dice_stage.result_ready.connect(_dice_settled)
	dice_stage.animation_skipped.connect(_dice_animation_skipped)
	var skip_button := dice_overlay.find_child("SkipDiceAnimation", true, false) as Button
	skip_button.pressed.connect(func(): dice_stage.skip())
	dice_overlay.hide()

func _dice_animation_skipped() -> void:
	dice_overlay.hide()

func _dice_settled(values: Array[int]) -> void:
	var a := values[0]
	var b := values[1]
	dice_result.text = "%d  +  %d  =  %d%s" % [a,b,a+b,"  /  DOUBLES" if a == b else ""]
	if a == b: audio.play("doubles")

func _roll_clicked() -> void:
	if _busy or _briefing_open() or _sound_settings_open() or game.phase not in ["opening", "await_roll"]:
		return
	if is_multiplayer_mode:
		if not _is_my_turn():
			return
		_busy = true
		_clear_highlights()
		_refresh()
		var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm:
			nm.roll_dice()
		return
	guide.complete("opening" if game.phase == "opening" else "jail" if _all_jailed() else "roll")
	_busy = true
	_clear_highlights()
	_refresh()
	var player: Dictionary = game.players[game.current_player]
	dice_caption.text = "%s / %s" % [player.name, "STARTING ORDER" if game.phase == "opening" else "DICE REACTOR"]
	dice_result.text = tr("UI_ROLLING")
	dice_overlay.show()
	# Numeric result appears when the cubes have settled, not before the throw.
	var values: Array[int] = await dice_stage.play(board.player_colors[int(player.color)], fast_dice.button_pressed, _rng.randi())
	var a := values[0]
	var b := values[1]
	dice_overlay.hide()
	var previous_name := str(player.name)
	var was_opening := game.phase == "opening"
	game.roll(a, b)
	_add_log("%s rolled %d + %d%s" % [previous_name, a, b, " (opening)" if was_opening else ""])
	_busy = false
	_refresh()
	if _selected >= 0:
		_focus_selected()

func _on_game_changed() -> void:
	var opening_finished := _last_game_phase == "opening" and game.phase == "await_roll"
	_last_game_phase = game.phase
	if _view_player != game.current_player:
		_selected = -1
		_view_player = game.current_player
		camera.overview()
		if game.phase != "opening": audio.play("turn")
	if _selected >= 0 and game.pawns[game.current_player][_selected] == Rules.FINISHED:
		_selected = -1
	# Autoseleccionar cuando solo una ficha tiene jugadas legales o cuando todas son salida de cárcel con pares
	if game.phase == "move" and _selected < 0 and (not is_multiplayer_mode or _is_my_turn()):
		var movable_now := _movable_pawns()
		if movable_now.size() == 1:
			_selected = movable_now[0]
		elif not movable_now.is_empty():
			var all_release: bool = true
			for mv in game.legal_moves():
				if str(mv.get("kind", "")) != "release":
					all_release = false
					break
			if all_release:
				_selected = movable_now[0]
	_refresh()
	if game.phase == "bonus": _react("bonus", int(game.players[game.current_player].color))
	if opening_finished and _host_faction < 0:
		var first: Dictionary = game.players[game.current_player]
		_host_faction = local_faction_id if local_faction_id >= 0 else int(first.color)
		_host_player_name = str(first.name)
		_opening_player_name = str(first.name)
		_host_opens_match = _host_faction == int(first.color)
		for player in game.players:
			if local_faction_id >= 0 and int(player.color) == local_faction_id:
				_host_player_name = str(player.name)
		_show_faction_contact()
		if not is_multiplayer_mode:
			faction_briefing.present(_host_faction, _host_player_name, _opening_player_name, _host_opens_match)
		_refresh()

func _refresh() -> void:
	if game.phase == "lobby":
		return
	if is_instance_valid(mp_info_panel):
		mp_info_panel.visible = is_multiplayer_mode
	if is_instance_valid(mp_chat_panel):
		mp_chat_panel.visible = is_multiplayer_mode
	if is_instance_valid(lobby_button):
		lobby_button.visible = not is_multiplayer_mode
	if is_multiplayer_mode and is_instance_valid(history_label):
		history_label.get_parent().visible = not _log.is_empty() or _details_open
	var player: Dictionary = game.players[game.current_player]
	var color: Color = board.player_colors[int(player.color)]
	var my_seat: int = -1
	if is_multiplayer_mode:
		var nm_ref := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm_ref:
			my_seat = nm_ref.get_my_seat()
	var turn_suffix: String = " (TÚ)" if (is_multiplayer_mode and game.current_player == my_seat) else ""
	turn_title.text = "%s%s%s" % [player.name, turn_suffix, " · orden inicial" if game.phase == "opening" else ""]
	turn_title.add_theme_color_override("font_color", color)
	_update_instruction()
	var can_roll := not _busy and not _briefing_open() and game.phase in ["opening", "await_roll"]
	if is_multiplayer_mode and not _is_my_turn():
		can_roll = false
	roll_button.disabled = not can_roll
	if is_multiplayer_mode and not _is_my_turn():
		var active_name: String = str(player.name)
		roll_button.text = "TURNO DE %s" % active_name.to_upper()
	else:
		roll_button.text = tr("UI_ROLL_FIRST") if game.phase == "opening" else (tr("UI_ROLL_DOUBLES") if _all_jailed() else tr("UI_ROLL_DICE"))
	lobby_button.disabled = _busy or _briefing_open()
	for index in range(2):
		dice_labels[index].display(int(game.last_roll[index]) if game.last_roll.size() == 2 else 0, game.dice_remaining[index] or game.phase == "opening", color)
		dice_labels[index].add_theme_color_override("font_color", color if game.dice_remaining[index] or game.phase == "opening" else Color("657f91"))
	_clear_children(roster)
	for index in range(game.players.size()):
		var entry: Dictionary = game.players[index]
		var profile := Lore.profile(int(entry.color))
		var is_local_row: bool = is_multiplayer_mode and (index == my_seat)
		var row_holder: Control
		var row := HBoxContainer.new()
		row.add_theme_constant_override("separation", 10)
		if is_local_row:
			var highlight_box := PanelContainer.new()
			highlight_box.add_theme_stylebox_override("panel", _style(Color(0.06, 0.14, 0.2, 0.72), Color(profile.color, 0.55)))
			highlight_box.add_child(row)
			row_holder = highlight_box
		else:
			row_holder = row
		roster.add_child(row_holder)
		var turn_marker := ColorRect.new()
		turn_marker.custom_minimum_size = Vector2(4, 38)
		turn_marker.color = profile.color if index == game.current_player else Color.TRANSPARENT
		turn_marker.mouse_filter = Control.MOUSE_FILTER_IGNORE
		row.add_child(turn_marker)
		var portrait := preload("res://src/UI/components/AnimatedPortrait.gd").new()
		portrait.set_character(int(entry.color))
		portrait.custom_minimum_size = Vector2(38, 38)
		row.add_child(portrait)
		var emblem := TextureRect.new()
		emblem.texture = load(str(profile.emblem))
		emblem.custom_minimum_size = Vector2(22, 22)
		emblem.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		emblem.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
		emblem.tooltip_text = str(profile.name)
		row.add_child(emblem)
		var details := _vbox(row)
		details.add_theme_constant_override("separation", 0)
		var display_name := str(entry.name)
		if is_local_row:
			display_name += " (TÚ)"
		if is_multiplayer_mode and _network_members_by_seat.has(index):
			var member_info: Dictionary = _network_members_by_seat[index]
			if bool(member_info.get("is_bot", false)) and not display_name.begins_with("BOT"):
				display_name += " · BOT"
			elif bool(member_info.get("abandoned", false)):
				display_name += " · AUTO"
			elif not bool(member_info.get("connected", true)):
				display_name += " · OFFLINE"
		if game.phase == "opening":
			var op_score := _get_opening_score_for_seat(index)
			if op_score > 0:
				display_name += " [%d]" % op_score
		var name_label := _label(details, display_name, 15, profile.color)
		name_label.clip_text = true
		name_label.custom_minimum_size.x = 160
		name_label.tooltip_text = display_name
		_extraction_progress(details, game.finished_count(index), profile.color)
	_update_faction_message()
	_refresh_mp_unlock_button()
	_refresh_advisor()
	if not _animating_pawn_action:
		_sync_pawns()
	_rebuild_choices()
	_rebuild_highlights()
	if game.phase == "game_over" and not _victory_shown:
		_show_victory()

func _kill_pawn_tweens() -> void:
	for tween in _pawn_tweens:
		if tween.is_valid():
			tween.kill()
	_pawn_tweens.clear()
	for team in range(4):
		for pawn in range(4):
			if is_instance_valid(board) and board.pawn_nodes.size() > team and board.pawn_nodes[team].size() > pawn:
				var node = board.pawn_nodes[team][pawn]
				if node and node.has_method("kill_movement"):
					node.kill_movement()

func _sync_pawns() -> void:
	_kill_pawn_tweens()
	for team in range(4):
		var owner_index := -1
		for player in range(game.players.size()):
			if game.players[player].color == team:
				owner_index = player
		for pawn in range(4):
			var node: Node3D = board.pawn_nodes[team][pawn]
			if owner_index < 0 or game.pawns[owner_index][pawn] == Rules.FINISHED:
				node.hide()
				continue
			node.show()
			var target := _pawn_position(owner_index, pawn)
			node.scale = Vector3.ONE * float(board.tile_spacing) * (1.0 if game.pawns[owner_index][pawn] == -1 else 0.73)
			if node.position.distance_to(target) > 0.01:
				if node.has_method("move_smooth_to"):
					node.move_smooth_to(target, 0.3)
				else:
					var tween := create_tween()
					tween.tween_property(node, "position", target, 0.3).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT)
					_pawn_tweens.append(tween)

func _position_for_progress(player: int, pawn: int, progress: int) -> Vector3:
	var team := int(game.players[player].color)
	if progress < 0:
		return board.jail_positions[team][pawn]
	if progress == Rules.FINISHED:
		return Vector3(0, 0.6, 0)
	if progress > Rules.TRACK_STEPS:
		return board.home_path_positions[team][progress - Rules.TRACK_STEPS - 1] + Vector3(0, 0.14, 0)
	return board.main_path_positions[game.circuit_index(player, progress)] + Vector3(0, 0.14, 0)

func _pawn_position(player: int, pawn: int) -> Vector3:
	var progress := int(game.pawns[player][pawn])
	var pos := _position_for_progress(player, pawn, progress)
	if progress < 0 or progress == Rules.FINISHED:
		return pos
	var occupants: Array[Vector2i] = []
	var target_cell := game.circuit_index(player, progress)
	for other in range(game.players.size()):
		for piece in range(4):
			var other_progress := int(game.pawns[other][piece])
			if (target_cell >= 0 and game.circuit_index(other, other_progress) == target_cell) or (target_cell < 0 and other == player and other_progress == progress):
				occupants.append(Vector2i(other, piece))
	if occupants.size() > 1:
		var slot := occupants.find(Vector2i(player, pawn))
		var angle := TAU * float(slot) / occupants.size()
		pos += Vector3(cos(angle), 0.04 * slot, sin(angle)) * 0.24 * float(board.tile_spacing)
	return pos

func _unhandled_input(event: InputEvent) -> void:
	if is_board_input_locked() or game.phase not in ["await_roll", "move", "bonus"]:
		return
	if event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
		var mouse := event.position as Vector2
		if _selected >= 0 and game.phase == "move":
			var closest_move: Dictionary = {}
			var distance := 24.0
			for move in game.legal_moves():
				if move.pawn != _selected:
					continue
				var destination := board.to_global(_position_for_progress(game.current_player, _selected, move.target))
				var screen := camera.unproject_position(destination)
				if screen.distance_to(mouse) < distance:
					distance = screen.distance_to(mouse)
					closest_move = move
			if not closest_move.is_empty():
				_execute_move(closest_move)
				return
		var selected := -1
		var nearest := 28.0
		var team := int(game.players[game.current_player].color)
		for pawn in range(4):
			if game.pawns[game.current_player][pawn] == Rules.FINISHED:
				continue
			var node: Node3D = board.pawn_nodes[team][pawn]
			var screen := camera.unproject_position(node.global_position + Vector3(0, 0.4, 0))
			if screen.distance_to(mouse) < nearest:
				nearest = screen.distance_to(mouse)
				selected = pawn
		if selected >= 0:
			_select_pawn(selected)

func _movable_pawns() -> Array[int]:
	var result: Array[int] = []
	if game.phase == "bonus":
		for pawn in range(4):
			if game.pawns[game.current_player][pawn] != Rules.FINISHED:
				result.append(pawn)
	elif game.phase == "move":
		for move in game.legal_moves():
			if move.pawn not in result:
				result.append(move.pawn)
	return result

func _all_jailed() -> bool:
	if game.players.is_empty():
		return true
	for progress in game.pawns[game.current_player]:
		if progress >= 0 and progress != Rules.FINISHED:
			return false
	return true

func _update_instruction() -> void:
	phase_badge.text = {
		"opening": "TIRADA INICIAL",
		"await_roll": "LANZAR DADOS",
		"move": "ELEGIR DESTINO" if _selected >= 0 else "ELEGIR FICHA",
		"bonus": "PREMIO · 3 PARES",
		"game_over": "PARTIDA FINALIZADA"
	}.get(game.phase, "")
	status.text = ""
	if not _network_status_notice.is_empty():
		status.text = _network_status_notice
	elif _busy:
		phase_badge.text = "LANZANDO DADOS" if dice_stage.playing else "EN MOVIMIENTO"
		if is_multiplayer_mode and game.players.size() > game.current_player:
			status.text = "Jugada en curso de %s..." % str(game.players[game.current_player].name)
	elif is_multiplayer_mode and not _is_my_turn():
		var active_name: String = str(game.players[game.current_player].name) if game.players.size() > game.current_player else "OTRO"
		phase_badge.text = "OBSERVANDO TURNO"
		var action_desc := "lanzando por el primer turno" if game.phase == "opening" else ("eligiendo ficha para meta" if game.phase == "bonus" else ("eligiendo movimiento" if game.phase == "move" else "por lanzar los dados"))
		status.text = "Turno de %s (%s). Tus controles están bloqueados hasta tu turno." % [active_name, action_desc]
	elif game.phase == "opening":
		status.text = "Tu turno: lanza los dados (o pulsa Espacio) para definir quién inicia."
	elif game.phase == "await_roll" and _all_jailed():
		status.text = "Saca pares para salir de la cárcel · Intentos restantes: %d" % game.jail_attempts
	elif game.phase == "await_roll":
		status.text = "Tu turno: lanza los dados (o pulsa Espacio)."
	elif game.phase == "bonus":
		status.text = "¡Tres pares seguidos! Selecciona cualquier ficha pendiente para enviarla a la meta."
	elif game.phase == "move" and _selected >= 0:
		if _selected not in _movable_pawns():
			status.text = "Se requieren pares para salir" if game.pawns[game.current_player][_selected] < 0 else "Se requiere tirada exacta para coronar"
		else:
			status.text = "Ficha %d seleccionada · Elige una casilla verde de destino." % (_selected + 1)
	elif game.phase == "move":
		status.text = "Selecciona una ficha iluminada para ver sus destinos."
	status.visible = not status.text.is_empty()

func _rebuild_choices() -> void:
	_clear_children(choices)
	_clear_children(pawn_buttons)
	var my_active_turn: bool = not _busy and not _briefing_open() and (not is_multiplayer_mode or _is_my_turn())
	var show_action_controls: bool = my_active_turn and game.phase in ["move", "bonus"]
	pawn_buttons.visible = show_action_controls or _details_open
	choices.visible = show_action_controls or _details_open
	focus_button.disabled = _selected < 0 or not my_active_turn
	if not my_active_turn:
		return
	var movable := _movable_pawns()
	for pawn in range(4):
		var progress := int(game.pawns[game.current_player][pawn])
		var state := "META" if progress == Rules.FINISHED else ("CÁRCEL" if progress < 0 else "LISTA" if pawn in movable else "TABLERO")
		var button := _button(pawn_buttons, "Ficha %d · %s" % [pawn + 1, state], _select_pawn.bind(pawn))
		button.tooltip_text = str(board.pawn_nodes[int(game.players[game.current_player].color)][pawn].get_meta("callsign"))
		button.name = "Pawn%d" % (pawn + 1)
		button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		button.disabled = progress == Rules.FINISHED or game.phase == "game_over"
		if pawn == _selected:
			button.add_theme_stylebox_override("normal", _style(Color("35402b"), Color("fff3a6")))
		elif pawn in movable:
			button.add_theme_stylebox_override("normal", _style(Color("16433c"), Color("9effb1")))
	if game.phase == "bonus":
		for pawn in movable:
			var b_btn := _button(choices, "Coronar Ficha %d en Meta" % (pawn + 1), _execute_bonus.bind(pawn))
			b_btn.add_theme_color_override("font_color", Color("ffe875"))
			b_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		return
	if _selected < 0:
		return
	for move in game.legal_moves():
		if int(move.pawn) != _selected:
			continue
		var destination := _destination_name(int(move.target))
		var text: String = ""
		if str(move.kind) == "release":
			text = "Liberar Ficha %d a %s" % [_selected + 1, destination]
		else:
			var die_label: String = "Ambos dados" if int(move.mask) == 3 else ("Dado %d" % (1 if int(move.mask) == 1 else 2))
			text = "%s (+%d) hacia %s" % [die_label, int(move.steps), destination]
		var button := _button(choices, text, _execute_move.bind(move))
		button.add_theme_color_override("font_color", Color("b9ff75"))
		button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		button.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART

func _destination_name(progress: int) -> String:
	if progress == Rules.GOAL:
		return "META"
	if progress == 0:
		return "Salida (%d)" % (game.circuit_index(game.current_player, 0) + 1)
	if progress > Rules.TRACK_STEPS:
		return "Llegada %d" % (progress - Rules.TRACK_STEPS)
	return "Casilla %d" % (game.circuit_index(game.current_player, progress) + 1)

func _select_pawn(pawn: int) -> void:
	if _busy or _briefing_open() or _sound_settings_open() or (is_multiplayer_mode and not _is_my_turn()) or pawn < 0 or pawn > 3 or game.phase not in ["await_roll", "move", "bonus", "opening"]:
		return
	if game.pawns[game.current_player][pawn] == Rules.FINISHED:
		return
	if game.phase == "bonus":
		_execute_bonus(pawn)
		return
	# Si el jugador hace clic sobre una ficha en cárcel ya seleccionada con jugada única de salida, liberarla directo
	if game.phase == "move" and _selected == pawn:
		var pawn_moves: Array[Dictionary] = []
		for mv in game.legal_moves():
			if int(mv.pawn) == pawn:
				pawn_moves.append(mv)
		if pawn_moves.size() == 1 and str(pawn_moves[0].get("kind", "")) == "release":
			_execute_move(pawn_moves[0])
			return
	audio.play("select")
	board.pawn_nodes[int(game.players[game.current_player].color)][pawn].acknowledge()
	_selected = pawn
	if pawn in _movable_pawns():
		guide.complete("select")
	_update_instruction()
	_rebuild_choices()
	_rebuild_highlights()
	_focus_selected()

func _focus_selected() -> void:
	if _selected < 0 or game.phase in ["lobby", "game_over"]:
		return
	var points: Array[Vector3] = [board.to_global(_pawn_position(game.current_player, _selected))]
	for move in game.legal_moves():
		if move.pawn == _selected:
			points.append(board.to_global(_position_for_progress(game.current_player, _selected, move.target)))
	camera.focus_points(points)

func _pawn_glow(color: Color) -> StandardMaterial3D:
	var material := StandardMaterial3D.new()
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_color = Color(color, 0.3)
	material.emission_enabled = true
	material.emission = color
	material.emission_energy_multiplier = 0.8
	return material

func _clear_highlights() -> void:
	_clear_children(highlights)
	if is_instance_valid(move_overlay):
		move_overlay.set_pins([])
		move_overlay.route.clear()
	for team in range(4):
		for pawn in range(4):
			for child in board.pawn_nodes[team][pawn].find_children("*", "MeshInstance3D", true, false):
				if child is MeshInstance3D:
					child.material_overlay = null

func _clear_children(parent: Node) -> void:
	for child in parent.get_children():
		parent.remove_child(child)
		child.queue_free()

func _rebuild_highlights() -> void:
	_clear_highlights()
	if _busy or _briefing_open() or game.phase in ["lobby", "game_over"]:
		return
	var team := int(game.players[game.current_player].color)
	var movable := _movable_pawns()
	# En multijugador, fuera de tu turno no se muestran botones interactivos sobre fichas ajenas
	if is_multiplayer_mode and not _is_my_turn():
		for pawn in movable:
			var pos := _pawn_position(game.current_player, pawn)
			_marker(pos, board.player_colors[team], 0.44)
		return
	var pins: Array[Dictionary] = []
	for pawn in range(4):
		if game.pawns[game.current_player][pawn] == Rules.FINISHED:
			continue
		var can_move := pawn in movable
		var selected := pawn == _selected
		var color := Color("fff3a6") if selected else Color("79ffff") if can_move else Color("7a93ab")
		var pos := _pawn_position(game.current_player, pawn)
		pins.append({"id": "pawn_%d" % pawn, "kind": "pawn", "text": str(pawn + 1), "color": color, "world": board.to_global(pos + Vector3(0, 0.65, 0)), "tooltip": "%s · Ficha %d · %s" % [board.pawn_nodes[team][pawn].get_meta("callsign"), pawn + 1, "lista para mover" if can_move else "inspeccionar"]})
		if can_move or selected:
			_marker(pos, color, 0.46)
			for child in board.pawn_nodes[team][pawn].find_children("*", "MeshInstance3D", true, false):
				if child is MeshInstance3D:
					child.material_overlay = _selected_glow if selected else _glow_material
	var max_steps := 0
	if _selected >= 0 and game.phase == "move":
		var moves := game.legal_moves()
		for index in range(moves.size()):
			var move: Dictionary = moves[index]
			if move.pawn != _selected:
				continue
			var pos := _position_for_progress(game.current_player, _selected, move.target)
			var is_rec: bool = _advisor_enabled and not _current_recommendation.is_empty() and int(_current_recommendation.get("pawn", -1)) == int(move.pawn) and int(_current_recommendation.get("mask", -1)) == int(move.mask)
			var pin_col: Color = Color("ffe875") if is_rec else Color("b9ff75")
			_marker(pos, pin_col, 0.50 if is_rec else 0.47)
			var base_txt: String = tr("UI_EXIT_PAWN") if move.kind == "release" else "+%d" % int(move.steps)
			var tip_txt: String = _destination_name(int(move.target)) + (" · Jugada recomendada" if is_rec else "")
			pins.append({"id": "move_%d" % index, "kind": "move", "text": base_txt, "color": pin_col, "world": board.to_global(pos), "tooltip": tip_txt})
			max_steps = maxi(max_steps, move.steps)
		if max_steps > 0:
			var start := int(game.pawns[game.current_player][_selected])
			for progress in range(start, start + max_steps + 1):
				move_overlay.route.append(board.to_global(_position_for_progress(game.current_player, _selected, progress)))
	move_overlay.set_pins(pins)

func _marker(pos: Vector3, color: Color, radius: float) -> void:
	var ring := TorusMesh.new()
	ring.inner_radius = (radius - 0.055) * float(board.tile_spacing)
	ring.outer_radius = (radius + 0.055) * float(board.tile_spacing)
	var mesh := MeshInstance3D.new()
	mesh.mesh = ring
	mesh.position = pos + Vector3(0, 0.08, 0)
	var material := StandardMaterial3D.new()
	material.albedo_color = color
	material.emission_enabled = true
	material.emission = color
	material.emission_energy_multiplier = 1.25
	mesh.material_override = material
	highlights.add_child(mesh)

func _pin_picked(id: String) -> void:
	if _busy or _briefing_open() or _sound_settings_open():
		return
	if id.begins_with("pawn_"):
		_select_pawn(int(id.trim_prefix("pawn_")))
	elif id.begins_with("move_"):
		var index := int(id.trim_prefix("move_"))
		var moves := game.legal_moves()
		if index >= 0 and index < moves.size() and moves[index].pawn == _selected:
			_execute_move(moves[index])

func _update_cell_info() -> void:
	if not is_instance_valid(cell_info) or setup_overlay.visible or dice_overlay.visible:
		return
	var mouse := get_viewport().get_mouse_position()
	if not get_play_rect().has_point(mouse):
		return
	var point: Variant = camera.ground_at(mouse)
	if point is not Vector3:
		return
	var local: Vector3 = board.to_local(point)
	for index in range(board.main_path_positions.size()):
		if Vector2(local.x, local.z).distance_to(Vector2(board.main_path_positions[index].x, board.main_path_positions[index].z)) < float(board.tile_spacing) * 0.48:
			cell_info.text = "CELL %d%s" % [index + 1, " · SALIDA / PROTECTED" if index in board.launch_indices else " · SEGURO / PROTECTED" if index in board.safe_indices else " · CAPTURES ALLOWED"]
			return
	cell_info.text = ""

func _execute_move(move: Dictionary) -> void:
	if _busy or _briefing_open() or _sound_settings_open() or game.phase != "move":
		return
	var valid := false
	for legal in game.legal_moves():
		if legal == move:
			valid = true
	if not valid:
		return
	if is_multiplayer_mode:
		if not _is_my_turn():
			return
		_busy = true
		_clear_highlights()
		_refresh()
		var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm:
			nm.move_pawn(int(move.pawn), int(move.mask))
		return
	_busy = true
	_clear_highlights()
	_refresh()
	_kill_pawn_tweens()
	var player := game.current_player
	var team := int(game.players[player].color)
	var node: Node3D = board.pawn_nodes[team][int(move.pawn)]
	var color: Color = board.player_colors[team]
	audio.play("launch" if move.kind == "release" else "travel", team)
	effects.follow(node, color)
	effects.burst(node.position, color)
	_animating_pawn_action = true
	if node.has_method("move_release_to"):
		if move.kind == "release":
			var destination := _position_for_progress(player, move.pawn, 0)
			await node.move_release_to(destination)
		else:
			var start := int(game.pawns[player][int(move.pawn)])
			var waypoints: Array[Vector3] = []
			for progress in range(start + 1, int(move.target) + 1):
				waypoints.append(_position_for_progress(player, move.pawn, progress))
			var destination := _position_for_progress(player, move.pawn, move.target)
			await node.move_steps_to(waypoints, destination)
	else:
		node.moving = true
		if move.kind == "release": node.play_launch()
		var tween := create_tween()
		if move.kind == "release":
			var destination := _position_for_progress(player, move.pawn, 0)
			node.face_destination(destination)
			tween.tween_property(node, "position", (node.position + destination) * 0.5 + Vector3(0, 2.5, 0), 0.22).set_trans(Tween.TRANS_SINE)
			tween.tween_property(node, "position", destination, 0.22).set_trans(Tween.TRANS_SINE)
		else:
			var start := int(game.pawns[player][int(move.pawn)])
			for progress in range(start + 1, int(move.target) + 1):
				var destination := _position_for_progress(player, move.pawn, progress)
				tween.tween_callback(node.face_destination.bind(destination))
				tween.tween_property(node, "position", destination, node.step_duration())
			tween.tween_property(node, "position", _position_for_progress(player, move.pawn, move.target), .12).set_trans(Tween.TRANS_SINE)
		await tween.finished
		node.moving = false
		node.play_arrival()
	_animating_pawn_action = false
	audio.play("finish" if int(move.target) == Rules.FINISHED else "land")
	effects.stop(node)
	effects.burst(node.position, color)
	guide.complete("release" if move.kind == "release" else "move")
	if move.kind == "release": _react("launch", team)
	var name_tag := str(game.players[player].name)
	# Snapshot the destination before the rules recall captured rivals.
	var impact := node.position
	game.play(move.pawn, move.mask)
	if int(move.target) == Rules.FINISHED:
		_guide_notice("finish")
		_react("finish", team)
	elif int(move.target) > Rules.TRACK_STEPS:
		_guide_notice("home")
	elif move.kind != "release" and board.is_protected_cell(game.circuit_index(player, int(move.target))):
		audio.play("shield")
		_guide_notice("safe")
		_react("shield", team)
	_add_log("%s · pawn %d %s" % [name_tag, int(move.pawn) + 1, "released" if move.kind == "release" else "+%d" % move.steps])
	if not game.captured.is_empty():
		_add_log("Captured %d rival pawn(s)" % game.captured.size())
		audio.play("capture")
		_guide_notice("capture")
		_react("capture", team)
		effects.burst(impact + Vector3(0, .4, 0), Color("ffb4a8"))
	_busy = false
	_refresh()

func _execute_bonus(pawn: int) -> void:
	if _busy or _briefing_open() or _sound_settings_open() or game.phase != "bonus":
		return
	if is_multiplayer_mode:
		if not _is_my_turn():
			return
		_busy = true
		_refresh()
		var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm:
			nm.claim_bonus(pawn)
		return
	_busy = true
	_refresh()
	_kill_pawn_tweens()
	var team := int(game.players[game.current_player].color)
	var node: Node3D = board.pawn_nodes[team][pawn]
	audio.play("launch", team)
	_animating_pawn_action = true
	if node.has_method("move_bonus_to"):
		await node.move_bonus_to(Vector3(0, 0.6, 0))
	else:
		node.play_launch()
		var tween := create_tween()
		tween.tween_property(node, "position", Vector3(0, 3, 0), 0.6).set_trans(Tween.TRANS_SINE)
		tween.tween_property(node, "position", Vector3(0, 0.6, 0), 0.3)
		await tween.finished
	_animating_pawn_action = false
	effects.burst(Vector3(0, .5, 0), board.player_colors[team])
	audio.play("finish")
	guide.complete("bonus")
	_react("finish", team)
	game.claim_bonus(pawn)
	_add_log("Three doubles · pawn %d promoted to goal" % (pawn + 1))
	_busy = false
	_refresh()

# ==============================================================================
# INTEGRACIÓN MULTIJUGADOR (NetworkManager)
# ==============================================================================

func _exit_tree() -> void:
	_disconnect_multiplayer_connections()

func _build_advisor_card(side: PanelContainer) -> void:
	var content := side.find_child("Content", true, false) as VBoxContainer
	if not content:
		return
	advisor_panel = PanelContainer.new()
	advisor_panel.name = "TacticalAdvisor"
	advisor_panel.add_theme_stylebox_override("panel", _style(Color(0.04, 0.11, 0.14, 0.94), Color(0.45, 0.95, 0.68, 0.72)))
	advisor_panel.visible = false
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 6)
	advisor_panel.add_child(box)
	advisor_tag_label = _label(box, "ASESOR TÁCTICO · RECOMENDACIÓN", 12, Color("9effb1"))
	advisor_reason_label = _label(box, "", 13, Color("e4f4fa"))
	advisor_reason_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	advisor_apply_btn = _button(box, "Aplicar jugada recomendada", _apply_recommended_action)
	advisor_apply_btn.add_theme_font_size_override("font_size", 13)
	advisor_apply_btn.custom_minimum_size = Vector2(0, 32)
	content.add_child(advisor_panel)
	var actions_idx := actions.get_index() if is_instance_valid(actions) else content.get_child_count() - 1
	content.move_child(advisor_panel, actions_idx + 1)

func _refresh_advisor() -> void:
	_current_recommendation.clear()
	if not is_instance_valid(advisor_panel):
		return
	var can_advise: bool = _advisor_enabled and not _busy and not _briefing_open() and game.phase in ["move", "bonus"] and (not is_multiplayer_mode or _is_my_turn())
	if not can_advise:
		advisor_panel.visible = false
		return
	if is_multiplayer_mode and not _server_recommendation.is_empty() and str(_server_recommendation.get("phase", "")) == game.phase:
		_current_recommendation = _server_recommendation.duplicate(true)
	else:
		_current_recommendation = Advisor.recommend_action(game)
	if _current_recommendation.is_empty():
		advisor_panel.visible = false
		return
	var tag := str(_current_recommendation.get("tag", "JUGADA"))
	var reason := str(_current_recommendation.get("reason", ""))
	var pawn_num := int(_current_recommendation.get("pawn", 0)) + 1
	var steps := int(_current_recommendation.get("steps", 0))
	advisor_tag_label.text = "ASESOR TÁCTICO · %s" % tag
	advisor_reason_label.text = reason
	if game.phase == "bonus":
		advisor_apply_btn.text = "Coronar Ficha %d (Recomendado)" % pawn_num
	elif str(_current_recommendation.get("kind", "")) == "release":
		advisor_apply_btn.text = "Liberar Ficha %d (Recomendado)" % pawn_num
	else:
		advisor_apply_btn.text = "Mover Ficha %d (+%d pasos)" % [pawn_num, steps]
	advisor_panel.visible = true

func _apply_recommended_action() -> void:
	if _current_recommendation.is_empty() or _busy:
		return
	var rec_pawn := int(_current_recommendation.get("pawn", -1))
	if game.phase == "bonus" and rec_pawn >= 0:
		_execute_bonus(rec_pawn)
		return
	if game.phase == "move":
		var rec_mask := int(_current_recommendation.get("mask", -1))
		for mv in game.legal_moves():
			if int(mv.pawn) == rec_pawn and int(mv.mask) == rec_mask:
				_selected = rec_pawn
				_execute_move(mv)
				return

func _build_multiplayer_chat_panel(side: PanelContainer) -> void:
	var content := side.find_child("Content", true, false) as VBoxContainer
	if not content:
		return
	mp_chat_panel = PanelContainer.new()
	mp_chat_panel.name = "MatchCommsPanel"
	mp_chat_panel.add_theme_stylebox_override("panel", _style(Color(0.025, 0.055, 0.085, 0.9), Color(0.2, 0.4, 0.5, 0.6)))
	mp_chat_panel.visible = false
	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 5)
	mp_chat_panel.add_child(vbox)
	_label(vbox, "COMUNICACIÓN · SALA Y BOTS", 11, Color("7ee8f2"))
	mp_chat_log = RichTextLabel.new()
	mp_chat_log.bbcode_enabled = true
	mp_chat_log.scroll_following = true
	mp_chat_log.custom_minimum_size = Vector2(0, 74)
	mp_chat_log.add_theme_font_size_override("normal_font_size", 12)
	mp_chat_log.text = "[color=#789bb0]Canal abierto con jugadores y Bots.[/color]"
	vbox.add_child(mp_chat_log)
	var quick_row := HBoxContainer.new()
	quick_row.add_theme_constant_override("separation", 4)
	vbox.add_child(quick_row)
	for preset in ["¡Hola!", "¡Buena!", "¿Cómo vas?"]:
		var qb := _button(quick_row, preset, func(): _send_match_chat_text(preset))
		qb.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		qb.add_theme_font_size_override("font_size", 11)
		qb.custom_minimum_size = Vector2(0, 26)
	var input_row := HBoxContainer.new()
	input_row.add_theme_constant_override("separation", 5)
	vbox.add_child(input_row)
	mp_chat_input = LineEdit.new()
	mp_chat_input.placeholder_text = "Escribe a la sala..."
	mp_chat_input.max_length = 140
	mp_chat_input.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	mp_chat_input.custom_minimum_size = Vector2(0, 30)
	mp_chat_input.add_theme_font_size_override("font_size", 12)
	mp_chat_input.text_submitted.connect(func(_t: String): _send_match_chat_from_input())
	input_row.add_child(mp_chat_input)
	var send_btn := _button(input_row, "Enviar", _send_match_chat_from_input)
	send_btn.add_theme_font_size_override("font_size", 12)
	send_btn.custom_minimum_size = Vector2(58, 30)
	content.add_child(mp_chat_panel)

func _send_match_chat_from_input() -> void:
	if not is_instance_valid(mp_chat_input):
		return
	var txt := mp_chat_input.text.strip_edges()
	if txt.is_empty():
		return
	mp_chat_input.text = ""
	mp_chat_input.release_focus()
	_send_match_chat_text(txt)

func _send_match_chat_text(txt: String) -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if nm and nm.has_active_room():
		nm.send_chat(txt)

func _on_network_chat_received(entry: Dictionary) -> void:
	if not is_instance_valid(mp_chat_log):
		return
	var hex_colors := ["#ff6378", "#57eba8", "#6aa8ff", "#ffd466"]
	var c_idx := clampi(int(entry.get("color", 0)), 0, 3)
	var sender := str(entry.get("sender_name", "Jugador")).replace("[", "(").replace("]", ")")
	var body := str(entry.get("text", "")).replace("[", "(").replace("]", ")")
	if mp_chat_log.get_parsed_text().begins_with("Canal abierto"):
		mp_chat_log.clear()
	mp_chat_log.append_text("[color=%s][b]%s:[/b][/color] %s\n" % [hex_colors[c_idx], sender, body])

func _build_multiplayer_hud_banner(side: PanelContainer) -> void:
	var content := side.find_child("Content", true, false) as VBoxContainer
	if not content:
		return
	mp_info_panel = PanelContainer.new()
	mp_info_panel.name = "MultiplayerInfo"
	mp_info_panel.add_theme_stylebox_override("panel", _style(Color(0.03, 0.075, 0.11, 0.92), Color(0.24, 0.55, 0.65, 0.7)))
	mp_info_panel.visible = false
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 5)
	mp_info_panel.add_child(box)
	mp_room_label = _label(box, "SALA -----  ·  ONLINE", 12, Color("7ee8f2"))
	mp_timer_label = _label(box, "Tiempo de turno: 60s", 13, Color("dcebf4"))
	mp_timer_bar = ProgressBar.new()
	mp_timer_bar.show_percentage = false
	mp_timer_bar.custom_minimum_size = Vector2(0, 6)
	mp_timer_bar.min_value = 0.0
	mp_timer_bar.max_value = 60.0
	mp_timer_bar.value = 60.0
	var bg_bar := StyleBoxFlat.new()
	bg_bar.bg_color = Color(0.08, 0.15, 0.22, 0.9)
	bg_bar.set_corner_radius_all(3)
	var fill_bar := StyleBoxFlat.new()
	fill_bar.bg_color = Color(0.32, 0.88, 0.92, 1.0)
	fill_bar.set_corner_radius_all(3)
	mp_timer_bar.add_theme_stylebox_override("background", bg_bar)
	mp_timer_bar.add_theme_stylebox_override("fill", fill_bar)
	box.add_child(mp_timer_bar)
	mp_unlock_btn = _button(box, "Retomar control / Sincronizar", _on_mp_unlock_pressed)
	mp_unlock_btn.add_theme_font_size_override("font_size", 12)
	mp_unlock_btn.add_theme_color_override("font_color", Color("b9ffcf"))
	mp_unlock_btn.custom_minimum_size = Vector2(0, 28)
	mp_unlock_btn.visible = false
	content.add_child(mp_info_panel)
	content.move_child(mp_info_panel, 2)

func _refresh_mp_unlock_button() -> void:
	if not is_instance_valid(mp_unlock_btn):
		return
	if not is_multiplayer_mode or game.phase in ["lobby", "game_over"]:
		mp_unlock_btn.visible = false
		return
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm:
		mp_unlock_btn.visible = false
		return
	var my_seat: int = nm.get_my_seat()
	var seat_abandoned: bool = false
	if my_seat >= 0 and _network_members_by_seat.has(my_seat):
		var m_info: Dictionary = _network_members_by_seat[my_seat]
		seat_abandoned = bool(m_info.get("abandoned", false)) or not bool(m_info.get("connected", true))
	var need_unlock: bool = not nm.is_connected or not nm.has_active_room() or my_seat < 0 or seat_abandoned or _has_sync_error
	mp_unlock_btn.visible = need_unlock
	if need_unlock:
		if not nm.is_connected:
			mp_unlock_btn.text = "Reconectar ahora"
		elif not nm.has_active_room() or my_seat < 0 or seat_abandoned:
			mp_unlock_btn.text = "Retomar control de mi turno"
		else:
			mp_unlock_btn.text = "Sincronizar tablero"

func _on_mp_unlock_pressed() -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm:
		return
	_has_sync_error = false
	if not _processing_network_queue:
		_busy = false
	_network_status_notice = "Sincronizando estado de la partida..."
	if not nm.is_connected:
		var target_url: String = nm.saved_server_url if not nm.saved_server_url.is_empty() else nm.DEFAULT_SERVER_URL
		nm.connect_to_server(target_url)
	elif nm.has_active_room() and nm.get_my_seat() >= 0:
		nm.request_sync()
	else:
		var code: String = nm.get_room_code() if not nm.get_room_code().is_empty() else nm.get_saved_last_room_code()
		var p_name: String = nm.get_saved_player_name() if not nm.get_saved_player_name().is_empty() else "Jugador 1"
		if not code.is_empty():
			nm.reclaim_seat(code, p_name)
	_refresh()

func _update_multiplayer_hud_timer() -> void:
	if not is_instance_valid(mp_info_panel) or not mp_info_panel.visible:
		return
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm:
		return
	var code: String = nm.get_room_code()
	var net_state: String = "ONLINE"
	if not nm.is_connected:
		net_state = "RECONECTANDO..."
	elif nm.latency_ms >= 0:
		net_state = "ONLINE · %d ms" % nm.latency_ms
	mp_room_label.text = "SALA %s  ·  %s" % [code if not code.is_empty() else "-----", net_state]
	var rem: float = nm.get_turn_remaining_seconds()
	var total: float = float(nm.game_state.get("turn_timeout", 60.0)) if not nm.game_state.is_empty() else 60.0
	if rem < 0.0 or game.phase in ["lobby", "game_over"]:
		mp_timer_label.text = "Partida finalizada" if game.phase == "game_over" else "Sincronizando turno..."
		mp_timer_bar.visible = false
		return
	mp_timer_bar.visible = true
	mp_timer_bar.max_value = maxf(1.0, total)
	mp_timer_bar.value = clampf(rem, 0.0, mp_timer_bar.max_value)
	var secs_int: int = int(ceil(rem))
	var urgent: bool = secs_int <= 10
	var warn: bool = secs_int <= 20
	var bar_col: Color = Color("ff5c6a") if urgent else (Color("ffcc52") if warn else Color("52e0eb"))
	var fill_style := mp_timer_bar.get_theme_stylebox("fill") as StyleBoxFlat
	if fill_style:
		fill_style.bg_color = bar_col
	mp_timer_label.add_theme_color_override("font_color", bar_col if warn else Color("dcebf4"))
	mp_timer_label.text = "%s: %ds" % ["Tu tiempo restante" if _is_my_turn() else "Tiempo del turno", secs_int]

func _get_opening_score_for_seat(seat: int) -> int:
	if is_multiplayer_mode and _network_opening_scores.has(str(seat)):
		return int(_network_opening_scores[str(seat)])
	if game._opening_scores.has(seat):
		return int(game._opening_scores[seat])
	return 0

func _setup_multiplayer_connections() -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm:
		return
	if not nm.game_state_updated.is_connected(_on_network_game_state_updated):
		nm.game_state_updated.connect(_on_network_game_state_updated)
	if not nm.room_state_updated.is_connected(_on_network_room_state_updated):
		nm.room_state_updated.connect(_on_network_room_state_updated)
	if not nm.error_received.is_connected(_on_network_error_received):
		nm.error_received.connect(_on_network_error_received)
	if not nm.disconnected_from_server.is_connected(_on_network_disconnected):
		nm.disconnected_from_server.connect(_on_network_disconnected)
	if not nm.reconnecting.is_connected(_on_network_reconnecting):
		nm.reconnecting.connect(_on_network_reconnecting)
	if not nm.connected_to_server.is_connected(_on_network_reconnected):
		nm.connected_to_server.connect(_on_network_reconnected)
	if not nm.left_room.is_connected(_on_network_left_room):
		nm.left_room.connect(_on_network_left_room)
	if not nm.chat_received.is_connected(_on_network_chat_received):
		nm.chat_received.connect(_on_network_chat_received)
	if is_instance_valid(mp_chat_log) and not nm.chat_history.is_empty():
		mp_chat_log.clear()
		for entry in nm.chat_history:
			_on_network_chat_received(entry)
	_cache_room_members(nm.current_room)
	var seat: int = nm.get_my_seat()
	if seat >= 0 and seat < game.players.size():
		local_faction_id = int(game.players[seat].color)
	if not nm.game_state.is_empty():
		_sync_state_from_server(nm.game_state)
	_refresh()

func _disconnect_multiplayer_connections() -> void:
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm:
		return
	if nm.game_state_updated.is_connected(_on_network_game_state_updated):
		nm.game_state_updated.disconnect(_on_network_game_state_updated)
	if nm.room_state_updated.is_connected(_on_network_room_state_updated):
		nm.room_state_updated.disconnect(_on_network_room_state_updated)
	if nm.error_received.is_connected(_on_network_error_received):
		nm.error_received.disconnect(_on_network_error_received)
	if nm.disconnected_from_server.is_connected(_on_network_disconnected):
		nm.disconnected_from_server.disconnect(_on_network_disconnected)
	if nm.reconnecting.is_connected(_on_network_reconnecting):
		nm.reconnecting.disconnect(_on_network_reconnecting)
	if nm.connected_to_server.is_connected(_on_network_reconnected):
		nm.connected_to_server.disconnect(_on_network_reconnected)
	if nm.left_room.is_connected(_on_network_left_room):
		nm.left_room.disconnect(_on_network_left_room)
	if nm.chat_received.is_connected(_on_network_chat_received):
		nm.chat_received.disconnect(_on_network_chat_received)

func _cache_room_members(room: Dictionary) -> void:
	_network_members_by_seat.clear()
	if room.is_empty():
		return
	for m in room.get("members", []):
		if m is Dictionary and m.get("seat", null) != null:
			_network_members_by_seat[int(m["seat"])] = m

func _on_lobby_button_pressed() -> void:
	if is_multiplayer_mode:
		var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		_disconnect_multiplayer_connections()
		if nm and nm.has_active_room():
			nm.leave_room()
			nm.clear_local_room_state()
		get_tree().change_scene_to_file("res://src/UI/menus/MenuManager.tscn")
		return
	show_lobby()

func _is_my_turn() -> bool:
	if not is_multiplayer_mode:
		return true
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if not nm or not nm.is_connected:
		return false
	var my_seat: int = nm.get_my_seat()
	if my_seat < 0:
		return false
	if _network_members_by_seat.has(my_seat):
		var m_info: Dictionary = _network_members_by_seat[my_seat]
		if bool(m_info.get("abandoned", false)):
			return false
	return game.current_player == my_seat

func _on_network_room_state_updated(room: Dictionary, _you: Dictionary) -> void:
	_cache_room_members(room)
	if str(room.get("status", "")) == "lobby":
		_disconnect_multiplayer_connections()
		get_tree().change_scene_to_file("res://src/UI/menus/MenuManager.tscn")
		return
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if nm:
		var seat: int = nm.get_my_seat()
		if seat >= 0 and seat < game.players.size():
			local_faction_id = int(game.players[seat].color)
			if _network_members_by_seat.has(seat):
				var m_info: Dictionary = _network_members_by_seat[seat]
				if not bool(m_info.get("abandoned", false)) and bool(m_info.get("connected", true)):
					if _network_status_notice.begins_with("Sincronizando") or _network_status_notice.begins_with("Conexión"):
						_network_status_notice = ""
	if not _processing_network_queue:
		_busy = false
	_refresh()

func _on_network_left_room() -> void:
	_disconnect_multiplayer_connections()
	get_tree().change_scene_to_file("res://src/UI/menus/MenuManager.tscn")

func _on_network_error_received(code: String, message: String) -> void:
	_network_status_notice = "Error [%s]: %s" % [code, message]
	if code in ["wrong_phase", "not_your_turn", "illegal_move", "not_in_room"]:
		_has_sync_error = true
	if not _processing_network_queue:
		_busy = false
	_refresh()

func _on_network_disconnected() -> void:
	_network_status_notice = "Conexión perdida. Reconectando automáticamente..."
	if not _processing_network_queue:
		_busy = false
	_refresh()

func _on_network_reconnecting(attempt: int, max_attempts: int) -> void:
	_network_status_notice = "Reconectando con el servidor (%d/%d)..." % [attempt, max_attempts]
	_refresh()

func _on_network_reconnected() -> void:
	_network_status_notice = ""
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if nm and not nm.is_resuming():
		if nm.has_active_room():
			nm.request_sync()
		elif not nm.get_saved_last_room_code().is_empty():
			var p_name: String = nm.get_saved_player_name() if not nm.get_saved_player_name().is_empty() else "Jugador 1"
			nm.reclaim_seat(nm.get_saved_last_room_code(), p_name)
	_refresh()

func _on_network_game_state_updated(state: Dictionary, event: Dictionary) -> void:
	_has_sync_error = false
	var ev_type: String = str(event.get("type", ""))
	if not ev_type.is_empty() or _network_status_notice.begins_with("Sincronizando") or _network_status_notice.begins_with("Error [wrong_phase]"):
		_network_status_notice = ""
	_network_event_queue.append({
		"state": state.duplicate(true),
		"event": event.duplicate(true)
	})
	if not _processing_network_queue:
		_drain_network_queue()

func _drain_network_queue() -> void:
	if _processing_network_queue:
		return
	_processing_network_queue = true
	while not _network_event_queue.is_empty():
		var item: Dictionary = _network_event_queue.pop_front()
		var state: Dictionary = item.get("state", {})
		var event: Dictionary = item.get("event", {})
		var event_type: String = str(event.get("type", ""))
		match event_type:
			"rolled":
				await _handle_network_rolled(event, state)
			"moved":
				await _handle_network_moved(event, state)
			"bonus":
				await _handle_network_bonus(event, state)
			_:
				_sync_state_from_server(state)
				_refresh()
	_processing_network_queue = false
	_busy = false
	_refresh()

func _handle_network_rolled(event: Dictionary, state: Dictionary) -> void:
	_busy = true
	_clear_highlights()
	_refresh()
	var seat: int = int(event.get("seat", 0))
	var dice: Array = event.get("dice", [1, 1])
	var a: int = int(dice[0]) if dice.size() >= 1 else 1
	var b: int = int(dice[1]) if dice.size() >= 2 else 1
	var is_auto: bool = bool(event.get("auto", false))
	var reason: String = str(event.get("reason", ""))
	var player: Dictionary = game.players[seat] if seat >= 0 and seat < game.players.size() else {}
	var team: int = int(player.get("color", 0))
	var color: Color = board.player_colors[team]
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	var is_remote_roll: bool = nm != null and seat != nm.get_my_seat()
	
	var auto_tag: String = " [AUTO 60s]" if (is_auto and reason == "timeout") else (" [BOT]" if is_auto else "")
	dice_caption.text = "%s%s / %s" % [player.get("name", "Jugador"), auto_tag, "TIRADA INICIAL" if game.phase == "opening" else "DADOS"]
	dice_result.text = tr("UI_ROLLING")
	dice_overlay.show()
	
	var use_fast: bool = fast_dice.button_pressed or is_auto or is_remote_roll
	var _values: Array[int] = await dice_stage.play(color, use_fast, -1, [a, b])
	dice_overlay.hide()
	
	var previous_name: String = str(player.get("name", "Jugador"))
	var was_opening: bool = game.phase == "opening"
	_add_log("%s%s sacó %d + %d%s" % [previous_name, auto_tag, a, b, " (inicio)" if was_opening else ""])
	_sync_state_from_server(state)

func _handle_network_moved(event: Dictionary, state: Dictionary) -> void:
	_busy = true
	_clear_highlights()
	_refresh()
	_kill_pawn_tweens()
	
	var seat: int = int(event.get("seat", game.current_player))
	var pawn_idx: int = int(event.get("pawn", 0))
	var from_progress: int = int(event.get("from", -1))
	var to_progress: int = int(event.get("to", 0))
	var is_auto: bool = bool(event.get("auto", false))
	var reason: String = str(event.get("reason", ""))
	var kind: String = "release" if from_progress == -1 and to_progress == 0 else "move"
	
	if seat < 0 or seat >= game.players.size() or pawn_idx < 0 or pawn_idx >= 4:
		_sync_state_from_server(state)
		return
	var team: int = int(game.players[seat].color)
	var node: Node3D = board.pawn_nodes[team][pawn_idx]
	var color: Color = board.player_colors[team]
	
	# Encuadrar suavemente el movimiento de cualquier cliente para que todos lo visualicen con claridad
	var start_world := board.to_global(_position_for_progress(seat, pawn_idx, from_progress))
	var end_world := board.to_global(_position_for_progress(seat, pawn_idx, to_progress))
	camera.focus_points([start_world, end_world])
	
	audio.play("launch" if kind == "release" else "travel", team)
	effects.follow(node, color)
	effects.burst(node.position, color)
	
	_animating_pawn_action = true
	if node.has_method("move_release_to"):
		if kind == "release":
			var destination := _position_for_progress(seat, pawn_idx, 0)
			await node.move_release_to(destination)
		else:
			var start := from_progress
			var waypoints: Array[Vector3] = []
			for progress in range(start + 1, to_progress + 1):
				waypoints.append(_position_for_progress(seat, pawn_idx, progress))
			var destination := _position_for_progress(seat, pawn_idx, to_progress)
			await node.move_steps_to(waypoints, destination)
	else:
		node.moving = true
		if kind == "release": node.play_launch()
		var tween := create_tween()
		if kind == "release":
			var destination := _position_for_progress(seat, pawn_idx, 0)
			node.face_destination(destination)
			tween.tween_property(node, "position", (node.position + destination) * 0.5 + Vector3(0, 2.5, 0), 0.22).set_trans(Tween.TRANS_SINE)
			tween.tween_property(node, "position", destination, 0.22).set_trans(Tween.TRANS_SINE)
		else:
			var start := from_progress
			for progress in range(start + 1, to_progress + 1):
				var destination := _position_for_progress(seat, pawn_idx, progress)
				tween.tween_callback(node.face_destination.bind(destination))
				tween.tween_property(node, "position", destination, node.step_duration())
			tween.tween_property(node, "position", _position_for_progress(seat, pawn_idx, to_progress), .12).set_trans(Tween.TRANS_SINE)
		await tween.finished
		node.moving = false
		node.play_arrival()
	_animating_pawn_action = false
		
	audio.play("finish" if to_progress == Rules.FINISHED else "land")
	effects.stop(node)
	effects.burst(node.position, color)
	guide.complete("release" if kind == "release" else "move")
	if kind == "release":
		_react("launch", team)
		
	var name_tag := str(game.players[seat].name)
	var auto_tag := " [AUTO 60s]" if (is_auto and reason == "timeout") else (" [BOT]" if is_auto else "")
	var impact := node.position
	
	if to_progress == Rules.FINISHED:
		_guide_notice("finish")
		_react("finish", team)
	elif to_progress > Rules.TRACK_STEPS:
		_guide_notice("home")
	elif kind != "release" and board.is_protected_cell(game.circuit_index(seat, to_progress)):
		audio.play("shield")
		_guide_notice("safe")
		_react("shield", team)
		
	var steps: int = to_progress - from_progress
	_add_log("%s%s · ficha %d %s" % [name_tag, auto_tag, pawn_idx + 1, "salió de cárcel" if kind == "release" else ("coronó meta" if to_progress == Rules.FINISHED else "+%d casillas" % steps)])
	
	var captured_list: Array = event.get("captured", [])
	if not captured_list.is_empty():
		_add_log("¡%s capturó %d ficha(s) rival(es)!" % [name_tag, captured_list.size()])
		audio.play("capture")
		_guide_notice("capture")
		_react("capture", team)
		effects.burst(impact + Vector3(0, .4, 0), Color("ffb4a8"))
		
	_sync_state_from_server(state)

func _handle_network_bonus(event: Dictionary, state: Dictionary) -> void:
	_busy = true
	_refresh()
	_kill_pawn_tweens()
	var seat: int = int(event.get("seat", game.current_player))
	var pawn_idx: int = int(event.get("pawn", 0))
	if seat < 0 or seat >= game.players.size() or pawn_idx < 0 or pawn_idx >= 4:
		_sync_state_from_server(state)
		return
	var team: int = int(game.players[seat].color)
	var node: Node3D = board.pawn_nodes[team][pawn_idx]
	camera.focus_points([node.global_position, board.to_global(Vector3(0, 0.6, 0))])
	audio.play("launch", team)
	_animating_pawn_action = true
	if node.has_method("move_bonus_to"):
		await node.move_bonus_to(Vector3(0, 0.6, 0))
	else:
		node.play_launch()
		var tween := create_tween()
		tween.tween_property(node, "position", Vector3(0, 3, 0), 0.6).set_trans(Tween.TRANS_SINE)
		tween.tween_property(node, "position", Vector3(0, 0.6, 0), 0.3)
		await tween.finished
	_animating_pawn_action = false
	effects.burst(Vector3(0, .5, 0), board.player_colors[team])
	audio.play("finish")
	guide.complete("bonus")
	_react("finish", team)
	_add_log("¡Tres pares! %s coronó la ficha %d" % [str(game.players[seat].name), pawn_idx + 1])
	_sync_state_from_server(state)

func _sync_state_from_server(state: Dictionary) -> void:
	if state.is_empty():
		return
	var s_pawns: Array = state.get("pawns", [])
	if s_pawns.size() == game.pawns.size():
		for p_idx in range(s_pawns.size()):
			for pawn_idx in range(4):
				game.pawns[p_idx][pawn_idx] = int(s_pawns[p_idx][pawn_idx])
	if state.has("phase"):
		game.phase = str(state.phase)
	if state.has("current_player"):
		game.current_player = int(state.current_player)
	if state.has("winner"):
		game.winner = int(state.winner)
	if state.has("jail_attempts"):
		game.jail_attempts = int(state.jail_attempts)
	if state.has("last_roll"):
		var lr: Array = state.last_roll
		if lr.size() == 2:
			game.last_roll.assign([int(lr[0]), int(lr[1])])
		elif lr.is_empty():
			game.last_roll.clear()
	if state.has("consecutive_doubles"):
		game.consecutive_doubles = int(state.consecutive_doubles)
	if state.has("dice_remaining"):
		var dr: Array = state.dice_remaining
		if dr.size() == 2:
			game.dice_remaining.assign([bool(dr[0]), bool(dr[1])])
	if state.has("notice"):
		game.notice = str(state.notice)
	if state.has("opening_scores") and state.opening_scores is Dictionary:
		_network_opening_scores = state.opening_scores.duplicate()
	if state.has("recommendation") and state.recommendation is Dictionary:
		_server_recommendation = state.recommendation.duplicate(true)
	else:
		_server_recommendation.clear()
	if state.has("captured"):
		game.captured.clear()
		for c in state.captured:
			if c is Dictionary:
				game.captured.append(c)
	_on_game_changed()

func _add_log(text: String) -> void:
	history_label.get_parent().visible = is_multiplayer_mode or _details_open
	_log.append(text)
	while _log.size() > 3:
		_log.pop_front()
	history_label.text = "\n".join(_log)

func _show_victory() -> void:
	_victory_shown = true
	audio.play("victory")
	victory_overlay = VictoryOverlayScene.instantiate()
	ui.add_child(victory_overlay)
	var team := int(game.players[game.winner].color)
	var portrait := victory_overlay.find_child("VictoryPortrait", true, false) as Control
	portrait.set_character(team, "celebrate")
	effects.burst(Vector3(0, .6, 0), board.player_colors[team])
	var title_lbl := victory_overlay.find_child("TitleLabel", true, false) as Label
	title_lbl.text = "PARTIDA FINALIZADA"
	title_lbl.add_theme_color_override("font_color", board.player_colors[team])
	var winner_lbl := victory_overlay.find_child("WinnerLabel", true, false) as Label
	winner_lbl.text = "¡%s gana la partida!" % game.players[game.winner].name
	var subtitle_lbl := victory_overlay.find_child("SubtitleLabel", true, false) as Label
	var standings: Array[Dictionary] = []
	for idx in range(game.players.size()):
		standings.append({
			"name": str(game.players[idx].name),
			"finished": game.finished_count(idx)
		})
	standings.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return int(a.finished) > int(b.finished))
	var summary_lines: Array[String] = []
	for rank in range(standings.size()):
		summary_lines.append("%dº  %s  —  %d/4 fichas en meta" % [rank + 1, standings[rank].name, int(standings[rank].finished)])
	if subtitle_lbl:
		subtitle_lbl.text = "\n".join(summary_lines)
	var rematch_btn := victory_overlay.find_child("RematchButton", true, false) as Button
	var content_box := rematch_btn.get_parent() as VBoxContainer
	if is_multiplayer_mode:
		var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
		if nm and nm.is_host():
			rematch_btn.text = "Nueva Ronda en esta Sala"
			rematch_btn.pressed.connect(func():
				rematch_btn.disabled = true
				rematch_btn.text = "Regresando a la sala..."
				nm.back_to_lobby()
			)
			if content_box:
				_button(content_box, "Salir al Menú Principal", _on_lobby_button_pressed)
		else:
			rematch_btn.disabled = true
			rematch_btn.text = "Esperando al anfitrión para nueva ronda..."
			if content_box:
				_button(content_box, "Salir al Menú Principal", _on_lobby_button_pressed)
	else:
		rematch_btn.text = "Jugar de nuevo"
		rematch_btn.pressed.connect(show_lobby)
		if content_box:
			_button(content_box, "Menú Principal", func():
				get_tree().change_scene_to_file("res://src/UI/menus/MenuManager.tscn")
			)

func _briefing_open() -> bool:
	return is_instance_valid(faction_briefing) and faction_briefing.visible

func is_board_input_locked() -> bool:
	return _busy or _briefing_open() or _options_menu_open() or (is_instance_valid(sound_overlay) and sound_overlay.visible) or (is_instance_valid(setup_overlay) and setup_overlay.visible) or (is_instance_valid(dice_overlay) and dice_overlay.visible) or (is_multiplayer_mode and not _is_my_turn())

func _preview_lobby_faction(seat: int) -> void:
	if not is_instance_valid(lobby_portrait):
		return
	var faction := Lore.profile(color_inputs[seat].get_selected_id())
	lobby_portrait.set_character(int(faction.id), "calm")
	lobby_faction_name.text = faction.name
	lobby_faction_name.add_theme_color_override("font_color", faction.color)
	lobby_character.text = "%s %s" % [str(faction.title).capitalize(), faction.character]
	lobby_description.text = faction.description

func _show_faction_contact() -> void:
	var faction := Lore.profile(_host_faction)
	faction_portrait.set_character(_host_faction, "calm")
	faction_heading.text = str(faction.name).to_upper()
	faction_heading.add_theme_color_override("font_color", faction.color)
	faction_speaker.text = "%s %s" % [str(faction.title).capitalize(), faction.character]
	faction_card.show()

func replay_briefing() -> void:
	if _busy or _host_faction < 0 or game.phase in ["lobby", "opening", "game_over"] or _briefing_open():
		return
	faction_briefing.present(_host_faction, _host_player_name, _opening_player_name, _host_opens_match)
	_refresh()

func _on_briefing_closed() -> void:
	_refresh()
	if _selected >= 0:
		_focus_selected()

func _update_faction_message() -> void:
	_refresh_guidance()

func _build_backdrop() -> void:
	var layer := CanvasLayer.new()
	layer.layer = -10
	layer.name = "OrbitalPainting"
	add_child(layer)
	var art := TextureRect.new()
	art.texture = preload("res://assets/loom-background.png")
	art.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	art.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	art.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layer.add_child(art)
	art.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var environment: Environment = get_node("WorldEnvironment").environment
	environment.background_mode = Environment.BG_CANVAS
	environment.background_canvas_max_layer = -1

func _refresh_guidance() -> void:
	if is_instance_valid(guide_beacon):
		guide_beacon.target = null
	if is_board_input_locked() or game.phase == "game_over" or game.players.is_empty():
		faction_card.hide()
		return
	var key := ""
	if not _guide_event.is_empty() and _clock < _guide_event_until and not guide.seen.has(_guide_event):
		key = _guide_event
	elif game.phase == "opening":
		key = "opening"
	elif game.phase == "await_roll":
		key = "jail" if _all_jailed() else "roll"
	elif game.phase == "bonus":
		key = "bonus"
	elif game.phase == "move":
		var has_release := false
		for move in game.legal_moves():
			has_release = has_release or move.kind == "release"
		key = "release" if has_release else "select" if _selected < 0 else "move"
	var text := guide.cue(key)
	if text.is_empty() and _clock < _reaction_until and not _reaction_text.is_empty():
		key = "reaction"
		text = _reaction_text
	faction_card.visible = not text.is_empty()
	if text.is_empty():
		return
	var team := _reaction_team if key == "reaction" else (_host_faction if _host_faction >= 0 else int(game.players[game.current_player].color))
	var faction := Lore.profile(team)
	faction_portrait.set_character(team, "resolve" if key in ["release", "bonus", "capture", "finish", "home", "reaction"] else "calm")
	faction_heading.text = "FIELD COMMS"
	faction_heading.add_theme_color_override("font_color", faction.color)
	faction_speaker.text = faction.character
	faction_speaker.add_theme_font_size_override("font_size", 15)
	var message_id := "%d:%s:%s" % [team, key, text]
	if _comms_id != message_id:
		_comms_id = message_id
		comms_reveal.begin(faction_message, text)
		audio.play("comms", team)
	if key in ["opening", "jail", "roll"]:
		guide_beacon.target = roll_button
	elif key in ["select", "move", "release", "bonus"]:
		var destination: Control
		var crew: Control
		for pin in move_overlay.pins:
			var control := move_overlay.get_node_or_null(str(pin.id)) as Control
			if pin.kind == "move" and not is_instance_valid(destination):
				destination = control
			if pin.kind == "pawn" and int(str(pin.id).trim_prefix("pawn_")) in _movable_pawns() and not is_instance_valid(crew):
				crew = control
		guide_beacon.target = destination if is_instance_valid(destination) else crew
	guide_dismiss.text = "Close comms" if key == "reaction" else "Understood" if key in ["safe", "capture", "home", "finish", "camera"] else "Hide guidance"

func _guide_notice(key: String) -> void:
	if not guide.seen.has(key):
		_guide_event = key
		_guide_event_until = _clock + 18

func _dismiss_guidance() -> void:
	if guide.active.is_empty():
		_reaction_until = 0
		_reaction_text = ""
	elif guide.active in ["safe", "capture", "home", "finish", "camera"]:
		guide.complete(guide.active)
	else:
		guide.enabled = false
		guide.save()
	_refresh_guidance()

func _menu_action(id: int) -> void:
	match id:
		0: replay_briefing()
		1:
			guide.reset()
			_refresh_guidance()
		2:
			_details_open = not _details_open
			settings.get_popup().set_item_checked(settings.get_popup().get_item_index(id), _details_open)
			pawn_buttons.visible = _details_open
			choices.visible = _details_open
			history_label.get_parent().visible = _details_open
		3:
			board.set_coordinates_visible(not board.coordinates_visible)
			settings.get_popup().set_item_checked(settings.get_popup().get_item_index(id), board.coordinates_visible)
		4:
			guide.enabled = true
			guide.seen.erase("camera")
			_guide_notice("camera")
		5:
			audio.set_muted(audio.enabled)
			settings.get_popup().set_item_checked(settings.get_popup().get_item_index(id), not audio.enabled)
		6:
			_open_sound_settings()
		7:
			_open_options_menu()
		8:
			_advisor_enabled = not _advisor_enabled
			settings.get_popup().set_item_checked(settings.get_popup().get_item_index(8), _advisor_enabled)
			_refresh()

func _build_sound_settings() -> void:
	sound_overlay = SoundSettingsOverlayScene.instantiate()
	ui.add_child(sound_overlay)
	var effects_slider := sound_overlay.find_child("EffectsVolume", true, false) as HSlider
	effects_slider.value = audio.effects_volume
	effects_slider.value_changed.connect(func(val: float): audio.set_volume("effects", val))
	var dialogue_slider := sound_overlay.find_child("DialogueVolume", true, false) as HSlider
	dialogue_slider.value = audio.dialogue_volume
	dialogue_slider.value_changed.connect(func(val: float): audio.set_volume("dialogue", val))

	var mute := sound_overlay.find_child("MuteAudio", true, false) as CheckBox
	mute.button_pressed = not audio.enabled
	mute.toggled.connect(func(value: bool):
		audio.set_muted(value)
		settings.get_popup().set_item_checked(settings.get_popup().get_item_index(5), value)
	)

	var motion := sound_overlay.find_child("PortraitMotion", true, false) as CheckBox
	motion.button_pressed = audio.portrait_motion
	motion.toggled.connect(func(value: bool):
		audio.portrait_motion = value
		audio.save_preferences()
	)

	var preview_btn := sound_overlay.find_child("PreviewButton", true, false) as Button
	preview_btn.pressed.connect(func(): audio.play("shield"))
	var done_btn := sound_overlay.find_child("DoneButton", true, false) as Button
	done_btn.pressed.connect(func(): sound_overlay.hide())
	sound_overlay.hide()

func _open_sound_settings() -> void:
	if _busy or _briefing_open() or setup_overlay.visible:
		return
	var mute := sound_overlay.find_child("MuteAudio", true, false) as CheckBox
	mute.set_pressed_no_signal(not audio.enabled)
	sound_overlay.show()
	sound_overlay.find_child("EffectsVolume", true, false).grab_focus()

func _sound_settings_open() -> bool:
	return is_instance_valid(sound_overlay) and sound_overlay.visible

func _build_options_menu() -> void:
	options_overlay = OptionsMenuScene.instantiate()
	ui.add_child(options_overlay)
	if options_overlay.has_method("set_in_game_mode"):
		options_overlay.set_in_game_mode(true)
	if options_overlay.has_signal("fast_dice_toggled"):
		options_overlay.fast_dice_toggled.connect(func(enabled: bool):
			if is_instance_valid(fast_dice):
				fast_dice.button_pressed = enabled
		)
	options_overlay.back_pressed.connect(_close_options_menu)
	options_overlay.hide()

func _open_options_menu() -> void:
	if _busy or _briefing_open() or (is_instance_valid(setup_overlay) and setup_overlay.visible):
		return
	if is_instance_valid(options_overlay):
		options_overlay.show()
		print("[GameController] Menú de opciones abierto (overlay en partida activa).")

func _close_options_menu() -> void:
	if is_instance_valid(options_overlay):
		options_overlay.hide()
		print("[GameController] Menú de opciones cerrado. Partida reanudada.")

func _options_menu_open() -> bool:
	return is_instance_valid(options_overlay) and options_overlay.visible

func _unhandled_key_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == KEY_ESCAPE:
			if _options_menu_open():
				_close_options_menu()
				get_viewport().set_input_as_handled()
			elif _sound_settings_open():
				sound_overlay.hide()
				get_viewport().set_input_as_handled()
			elif not setup_overlay.visible and game.phase != "lobby" and not _busy and not _briefing_open():
				_open_options_menu()
				get_viewport().set_input_as_handled()
		elif event.keycode == KEY_SPACE:
			var focused := get_viewport().gui_get_focus_owner()
			if not (focused is LineEdit) and is_instance_valid(roll_button) and not roll_button.disabled and not _options_menu_open() and not _sound_settings_open() and not _briefing_open() and not setup_overlay.visible:
				_roll_clicked()
				get_viewport().set_input_as_handled()

func _react(event: String, team: int) -> void:
	_comms_id = ""
	_reaction_text = Lore.reaction(team, event)
	_reaction_until = _clock + 5
	_reaction_team = team
