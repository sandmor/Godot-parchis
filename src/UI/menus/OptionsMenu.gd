extends Control
class_name OptionsMenu

signal back_pressed
signal quit_match_pressed
signal fast_dice_toggled(enabled: bool)

# Audio sliders and labels
@onready var master_slider: HSlider = %MasterSlider
@onready var master_label: Label = %MasterValueLabel
@onready var music_slider: HSlider = %MusicSlider
@onready var music_label: Label = %MusicValueLabel
@onready var sfx_slider: HSlider = %SFXSlider
@onready var sfx_label: Label = %SFXValueLabel

# Display and gameplay
@onready var fullscreen_check: CheckBox = %FullscreenCheck
@onready var fast_anim_check: CheckBox = %FastAnimCheck
@onready var btn_back: Button = %BtnBack
@onready var btn_quit_match: Button = %BtnQuitMatch

var is_in_game: bool = false
var _confirm_quit_dialog: ConfirmationDialog

func _ready() -> void:
	_init_audio_controls()
	_init_display_controls()
	_init_gameplay_controls()
	btn_back.pressed.connect(_on_back_pressed)
	if btn_quit_match:
		btn_quit_match.pressed.connect(_on_quit_match_pressed)
	set_in_game_mode(is_in_game)

func set_in_game_mode(in_game: bool) -> void:
	is_in_game = in_game
	if btn_quit_match:
		btn_quit_match.visible = in_game
	if btn_back:
		btn_back.text = "Continuar Partida" if in_game else "Volver al Menú Principal"

func _init_audio_controls() -> void:
	# Default mock values
	master_slider.value = 0.85
	music_slider.value = 0.70
	sfx_slider.value = 0.90
	
	_update_slider_label(master_slider.value, master_label)
	_update_slider_label(music_slider.value, music_label)
	_update_slider_label(sfx_slider.value, sfx_label)
	
	master_slider.value_changed.connect(func(val: float) -> void:
		_update_slider_label(val, master_label)
		_apply_bus_volume("Master", val)
	)
	music_slider.value_changed.connect(func(val: float) -> void:
		_update_slider_label(val, music_label)
		_apply_bus_volume("Music", val)
	)
	sfx_slider.value_changed.connect(func(val: float) -> void:
		_update_slider_label(val, sfx_label)
		_apply_bus_volume("SFX", val)
	)

func _update_slider_label(value: float, label: Label) -> void:
	if label:
		label.text = "%d%%" % int(round(value * 100.0))

func _apply_bus_volume(bus_name: String, linear_value: float) -> void:
	var bus_idx := AudioServer.get_bus_index(bus_name)
	if bus_idx >= 0:
		AudioServer.set_bus_volume_db(bus_idx, linear_to_db(linear_value))
		AudioServer.set_bus_mute(bus_idx, linear_value <= 0.01)

func _init_display_controls() -> void:
	var mode := DisplayServer.window_get_mode()
	fullscreen_check.button_pressed = (mode == DisplayServer.WINDOW_MODE_FULLSCREEN or mode == DisplayServer.WINDOW_MODE_EXCLUSIVE_FULLSCREEN)
	fullscreen_check.toggled.connect(_on_fullscreen_toggled)

func _on_fullscreen_toggled(button_pressed: bool) -> void:
	if button_pressed:
		DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_FULLSCREEN)
		print("[OptionsMenu] Modo Pantalla: Pantalla Completa activada.")
	else:
		DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_WINDOWED)
		print("[OptionsMenu] Modo Pantalla: Modo Ventana activado.")

func _init_gameplay_controls() -> void:
	var mc := get_node_or_null("/root/MatchConfig")
	fast_anim_check.button_pressed = bool(mc.pending_fast_dice) if mc else false
	fast_anim_check.toggled.connect(func(pressed: bool) -> void:
		var match_cfg := get_node_or_null("/root/MatchConfig")
		if match_cfg:
			match_cfg.pending_fast_dice = pressed
		fast_dice_toggled.emit(pressed)
		print("[OptionsMenu] Animaciones Rápidas (Fast Dice): %s" % ("Activadas" if pressed else "Desactivadas"))
	)

func _on_back_pressed() -> void:
	print("[OptionsMenu] Volviendo...")
	back_pressed.emit()

func _on_quit_match_pressed() -> void:
	if not is_instance_valid(_confirm_quit_dialog):
		_confirm_quit_dialog = ConfirmationDialog.new()
		_confirm_quit_dialog.title = "Salir de la partida"
		_confirm_quit_dialog.ok_button_text = "Salir"
		_confirm_quit_dialog.cancel_button_text = "Cancelar"
		_confirm_quit_dialog.confirmed.connect(_confirm_leave_match)
		add_child(_confirm_quit_dialog)
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if nm and nm.has_active_room():
		_confirm_quit_dialog.dialog_text = "¿Seguro que deseas abandonar la sala multijugador?\nEl servidor continuará jugando automáticamente por tu asiento."
	else:
		_confirm_quit_dialog.dialog_text = "¿Seguro que deseas terminar la partida actual y volver al menú principal?"
	_confirm_quit_dialog.popup_centered(Vector2i(440, 160))

func _confirm_leave_match() -> void:
	print("[OptionsMenu] Saliendo de la partida actual hacia el Menú Principal...")
	var nm := get_node_or_null("/root/NetworkManager") as NetworkManagerClass
	if nm and nm.has_active_room():
		nm.leave_room()
		nm.clear_local_room_state()
	quit_match_pressed.emit()
	if ResourceLoader.exists("res://src/UI/menus/MenuManager.tscn"):
		var err := get_tree().change_scene_to_file("res://src/UI/menus/MenuManager.tscn")
		if err != OK:
			printerr("[OptionsMenu] Error volviendo a MenuManager.tscn: ", err)
	else:
		printerr("[OptionsMenu] No se encontró MenuManager.tscn")
