extends "res://tests/support/test_case.gd"
## The multiplayer screens driven like a player would, against the real Python server:
## connect -> register -> hub -> create room -> add bot -> statistics. Needs
## PARQUES_SERVER_PYTHON (see test_online_server.gd); otherwise it reports a skip.

const PORT := 18767
var server_pid := -1

func _run() -> void:
	var python := OS.get_environment("PARQUES_SERVER_PYTHON")
	if python.is_empty():
		finish("SKIPPED: set PARQUES_SERVER_PYTHON to run against the Python server.")
		return
	var database := ProjectSettings.globalize_path("user://online_menu_test.sqlite3")
	DirAccess.remove_absolute(database)
	OS.set_environment("PYTHONPATH", ProjectSettings.globalize_path("res://server"))
	server_pid = OS.create_process(python, ["-m", "parques_server", "--port", str(PORT), "--db", database,
		"--sync-timeout", "1", "--autoplay-delay", "0.05", "--hold-factor", "0"])
	root.tree_exiting.connect(func(): OS.kill(server_pid))
	var net: Node = root.get_node("NetClient")
	net.server_url = "ws://127.0.0.1:%d" % PORT

	var managers: Control = load("res://src/UI/menus/MenuManager.tscn").instantiate()
	root.add_child(managers)
	await process_frame
	var menu = managers.multiplayer_menu
	managers.main_menu.btn_multiplayer.pressed.emit()
	await process_frame
	check(menu.visible and menu._view == "connect", "Multiplayer opens on the connection screen")
	check(menu._url_input.text == net.server_url, "The saved server address is prefilled")

	# Connect (the server needs a moment to boot).
	for _attempt in range(30):
		menu._connect_pressed()
		if await _until(func(): return menu._view == "account", 1.0):
			break
	check(menu._view == "account", "Connecting leads to the account screen")
	check(menu._guest_box.visible, "Guests are available so hosts can play with or without an account")

	# Guest host automatically enables and locks allow_guests.
	menu._guest_input.text = "InvitadoHost"
	menu._guest_pressed()
	check(menu._view == "hub", "Guest enters the hub")
	check(menu._allow_guests_check.button_pressed and menu._allow_guests_check.disabled, "Guest host has allow_guests auto-selected and locked")
	menu._disconnect_pressed()
	for _attempt in range(30):
		menu._connect_pressed()
		if await _until(func(): return menu._view == "account", 1.0):
			break

	menu._auth_pressed("login")
	check(not menu._status.text.is_empty(), "Empty credentials are refused with a message")
	menu._user_input.text = "Ana"
	menu._pass_input.text = "bad"
	menu._auth_pressed("register")
	check(await _until(func(): return menu._status.text.contains("6")), "A short password explains the rule: %s" % menu._status.text)
	menu._pass_input.text = "secret1"
	menu._auth_pressed("login")
	check(await _until(func(): return not menu._status.text.is_empty() and menu._view == "account"), "Logging into a missing account fails")
	check(menu._status.text == tr("NET_ERR_BAD_CREDENTIALS"), "Errors are shown translated: %s" % menu._status.text)
	menu._auth_pressed("register")
	check(await _until(func(): return menu._view == "hub", 5.0), "Registering signs in and opens the hub")
	check(menu._hello_label.text.contains("Ana"), "The hub greets the account")
	check(not menu._allow_guests_check.disabled, "Logged-in host decides whether guests are allowed")

	# Rooms.
	menu._join_pressed("ZZZZZ")
	check(await _until(func(): return menu._status.text == tr("NET_ERR_ROOM_NOT_FOUND")), "Joining a missing room explains why")
	menu._size_option.select(1)
	menu._create_pressed()
	check(await _until(func(): return menu._view == "room"), "Creating a room opens the lobby")
	check(menu._room_code.text.length() == 5, "The room code is shown")
	check(menu._start_button.visible and menu._start_button.disabled, "The host cannot start alone")
	check(menu._bot_button.visible, "The host can add bots")
	menu._bot_button.pressed.emit()
	check(await _until(func(): return net.members().size() == 2), "A bot takes the second seat")
	check(not menu._start_button.disabled, "Two players enable Start")
	menu._bot_button.pressed.emit()
	check(await _until(func(): return net.members().size() == 3), "A second bot fills the 3-player room")
	check(menu._bot_button.disabled, "A full room cannot take more bots")
	var rows: int = menu._members_box.get_child_count()
	check(rows == 3, "Every member is listed (%d rows)" % rows)
	menu._color_option.select(menu._color_option.get_item_index(3))
	menu._color_option.item_selected.emit(menu._color_option.get_item_index(3))
	check(await _until(func(): return int(net.members()[0].color) == 3), "Changing my color reaches the server")

	# Chat.
	var chat_lines: Array[String] = []
	net.chat_received.connect(func(sender: Dictionary, text: String): chat_lines.append(str(sender.name)))
	menu._chat._input.text = "hola"
	menu._chat._submit()
	check(await _until(func(): return chat_lines.size() >= 2), "Chat works and a bot answers: %s" % [chat_lines])

	# Leaving returns to the hub; statistics show the (empty) history.
	menu._leave_button.pressed.emit()
	check(await _until(func(): return menu._view == "hub"), "Leaving the room returns to the hub")
	menu._stats_button.pressed.emit()
	check(menu._view == "stats", "Statistics screen opens")
	check(await _until(func(): return not menu._my_stats.text.is_empty()), "Own statistics are shown")
	check(menu._my_stats.text.contains("0"), "A new account has no games: %s" % menu._my_stats.text)
	check(await _until(func(): return menu._board_box.get_child_count() > 0), "The leaderboard answers")
	menu._prob_input.text = "Ana"
	menu._probability_pressed()
	check(await _until(func(): return menu._prob_label.text.contains("25")), "A new player's chance equals pure luck: %s" % menu._prob_label.text)
	menu._stats_back.pressed.emit()
	check(menu._view == "hub", "Back from statistics")
	menu._disconnect_pressed()
	check(menu._view == "connect" and not net.is_connected_to_server, "Disconnect returns to the connection screen")
	OS.kill(server_pid)
	finish("Multiplayer screens verified against the Python server.")

func _until(condition: Callable, timeout: float = 5.0) -> bool:
	var deadline := Time.get_ticks_msec() + int(timeout * 1000)
	while Time.get_ticks_msec() < deadline:
		if condition.call():
			return true
		await process_frame
	return condition.call()
