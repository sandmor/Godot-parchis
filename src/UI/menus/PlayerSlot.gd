extends HBoxContainer
class_name PlayerSlot

signal data_changed
signal name_submitted(new_name: String)
signal faction_selected(new_faction: int)
signal kick_requested(target_player_id: String)

@onready var number_label: Label = $NumberLabel
@onready var name_input: LineEdit = $NameInput
@onready var faction_option: OptionButton = $FactionOption
@onready var role_badge: Label = $RoleBadge
@onready var kick_button: Button = get_node_or_null("KickButton")

var slot_index: int = 0
var is_waiting_connection: bool = false
var bound_player_id: String = ""
var _base_faction_titles: Array[String] = []

const FACTION_NAMES: Array[String] = [
	"Crimson Vanguard (Rojo)",
	"Viridian Accord (Verde)",
	"Azure Continuum (Azul)",
	"Solar Corsairs (Amarillo)"
]

const DEFAULT_COLORS: Array[int] = [0, 2, 1, 3]

func _ready() -> void:
	_populate_factions()
	name_input.text_changed.connect(func(_new_text: String) -> void: data_changed.emit())
	name_input.text_submitted.connect(func(new_text: String) -> void: name_submitted.emit(new_text.strip_edges()))
	name_input.focus_exited.connect(func() -> void: name_submitted.emit(name_input.text.strip_edges()))
	faction_option.item_selected.connect(func(idx: int) -> void:
		data_changed.emit()
		faction_selected.emit(faction_option.get_item_id(idx))
	)
	if kick_button:
		kick_button.pressed.connect(func() -> void:
			if not bound_player_id.is_empty():
				kick_requested.emit(bound_player_id)
		)

func _populate_factions() -> void:
	if faction_option.item_count > 0:
		return
	_base_faction_titles.clear()
	# Try to fetch from project Lore / FactionManager if present
	var lore_script := load("res://Factions.gd")
	for i in range(4):
		var faction_title := FACTION_NAMES[i]
		if lore_script and lore_script.has_method("profile"):
			var prof: Dictionary = lore_script.profile(i)
			if prof.has("name"):
				faction_title = "%s (%s)" % [prof.name, ["Rojo", "Verde", "Azul", "Amarillo"][i]]
		_base_faction_titles.append(faction_title)
		faction_option.add_item(faction_title, i)

func configure(index: int, default_name: String = "", default_faction: int = -1) -> void:
	slot_index = index
	is_waiting_connection = false
	_populate_factions()
	
	if number_label:
		number_label.text = "%02d" % (index + 1)
	
	if name_input:
		name_input.editable = true
		if default_name.is_empty():
			name_input.text = "Jugador %d" % (index + 1)
		else:
			name_input.text = default_name
		name_input.placeholder_text = "Nombre Jugador %d" % (index + 1)
	
	if faction_option:
		faction_option.disabled = false
		var chosen_color := default_faction if default_faction >= 0 else DEFAULT_COLORS[index % DEFAULT_COLORS.size()]
		faction_option.select(chosen_color)

func set_waiting_state(index: int = -1) -> void:
	if index >= 0:
		slot_index = index
	bound_player_id = ""
	is_waiting_connection = true
	_populate_factions()
	if number_label:
		number_label.text = "%02d" % (slot_index + 1)
	if name_input:
		name_input.text = ""
		name_input.placeholder_text = "Esperando jugador..."
		name_input.editable = false
	if faction_option:
		for i in range(_base_faction_titles.size()):
			faction_option.set_item_text(i, _base_faction_titles[i])
			faction_option.set_item_disabled(i, false)
		faction_option.disabled = true
	if kick_button:
		kick_button.visible = false
	set_role_tag("LIBRE", false)

func update_network_member(
	index: int,
	m_id: String,
	m_name: String,
	m_color: int,
	is_me: bool,
	is_host_member: bool,
	is_connected_member: bool,
	taken_colors: Array[int],
	can_kick: bool,
	is_bot_member: bool = false
) -> void:
	slot_index = index
	bound_player_id = m_id
	is_waiting_connection = false
	_populate_factions()
	if number_label:
		number_label.text = "%02d" % (index + 1)
	if name_input:
		name_input.editable = is_me
		name_input.placeholder_text = "Tu nombre" if is_me else "Jugador %d" % (index + 1)
		# No interrumpir si el usuario local está editando su propio nombre en este instante
		if not (is_me and name_input.has_focus()):
			name_input.text = m_name
	if faction_option:
		for i in range(_base_faction_titles.size()):
			var occupied_by_other: bool = (i != m_color) and (i in taken_colors)
			faction_option.set_item_text(i, _base_faction_titles[i] + (" [En uso]" if occupied_by_other else ""))
			faction_option.set_item_disabled(i, occupied_by_other)
		if m_color >= 0 and m_color < faction_option.item_count:
			faction_option.select(m_color)
		faction_option.disabled = not is_me
	if kick_button:
		kick_button.visible = can_kick
	if is_bot_member:
		set_role_tag("BOT · IA", true)
	elif is_host_member and is_me:
		set_role_tag("HOST · TÚ", true)
	elif is_me:
		set_role_tag("TÚ", true)
	elif is_host_member:
		set_role_tag("HOST", true)
	elif not is_connected_member:
		set_role_tag("OFFLINE", false)
	else:
		set_role_tag("LISTO", true)

func receive_remote_player(player_name: String, faction_id: int = -1) -> void:
	is_waiting_connection = false
	_populate_factions()
	if name_input:
		name_input.text = player_name
		name_input.editable = false # Host cannot rename remote players!
	if faction_option:
		if faction_id >= 0:
			faction_option.select(faction_id)
		faction_option.disabled = true # Remote player decides their faction
	set_role_tag("CONECTADO", true)
	data_changed.emit()

func set_role_tag(tag_text: String, is_accent: bool = false) -> void:
	if not role_badge:
		return
	if tag_text.is_empty():
		role_badge.visible = false
	else:
		role_badge.visible = true
		role_badge.text = tag_text
		if is_accent:
			role_badge.modulate = Color(0.41, 0.89, 0.92, 1.0)
		else:
			role_badge.modulate = Color(0.65, 0.65, 0.7, 0.8)

func get_player_data() -> Dictionary:
	return {
		"seat": slot_index,
		"name": name_input.text.strip_edges() if name_input else "Jugador %d" % (slot_index + 1),
		"faction_id": faction_option.get_selected_id() if faction_option else slot_index,
		"is_connected": not is_waiting_connection
	}

func set_editable(enabled: bool) -> void:
	name_input.editable = enabled
	faction_option.disabled = not enabled
