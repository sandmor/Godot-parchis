extends VBoxContainer
class_name ChatPanel
## Room chat: shows the log and sends lines to the server. Used in the room lobby and
## beside the board. Bots talk here too.

const MAX_LINES := 60

var _log: RichTextLabel
var _input: LineEdit
var _send: Button
var _lines := 0

func _ready() -> void:
	add_theme_constant_override("separation", 6)
	_log = RichTextLabel.new()
	_log.bbcode_enabled = true
	_log.scroll_following = true
	_log.fit_content = false
	_log.custom_minimum_size = Vector2(0, 110)
	_log.size_flags_vertical = Control.SIZE_EXPAND_FILL
	add_child(_log)
	var row := HBoxContainer.new()
	add_child(row)
	_input = LineEdit.new()
	_input.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_input.max_length = 200
	_input.text_submitted.connect(func(_text: String): _submit())
	row.add_child(_input)
	_send = Button.new()
	_send.pressed.connect(_submit)
	row.add_child(_send)
	NetClient.chat_received.connect(_on_chat)
	_refresh_texts()

func _submit() -> void:
	var text := _input.text.strip_edges()
	if text.is_empty():
		return
	NetClient.send("chat", {"text": text})
	_input.clear()
	_input.grab_focus()

func _on_chat(sender: Dictionary, text: String) -> void:
	var author := str(sender.get("name", "?")).replace("[", "[lb]")
	var tint := "9ad8ff" if bool(sender.get("bot", false)) else "b9ff75"
	_log.append_text("[color=#%s]%s[/color]: %s\n" % [tint, author, text.replace("[", "[lb]")])
	_lines += 1
	if _lines > MAX_LINES:
		_log.remove_paragraph(0)
		_lines -= 1

func add_system_line(text: String) -> void:
	_log.append_text("[i][color=#8aa4b4]%s[/color][/i]\n" % text.replace("[", "[lb]"))

func clear_log() -> void:
	_log.clear()
	_lines = 0

func _refresh_texts() -> void:
	_input.placeholder_text = tr("CHAT_PLACEHOLDER")
	_send.text = tr("CHAT_SEND")

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_refresh_texts()
