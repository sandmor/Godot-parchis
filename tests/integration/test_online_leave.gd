extends "res://tests/support/test_case.gd"
## Leaving an online match while the dice are still replaying must return to the menus and keep
## running. It used to freeze the web client: the dice loops kept "waiting" for frames through a
## scene that had left the tree, and late updates pulled the menus back into the match.
## Needs PARQUES_SERVER_PYTHON (see test_online_server.gd); otherwise it reports a skip.

const PORT := 18768
var server_pid := -1

func _run() -> void:
	var python := OS.get_environment("PARQUES_SERVER_PYTHON")
	if python.is_empty():
		finish("SKIPPED: set PARQUES_SERVER_PYTHON to run against the Python server.")
		return
	var database := ProjectSettings.globalize_path("user://online_leave_test.sqlite3")
	DirAccess.remove_absolute(database)
	OS.set_environment("PYTHONPATH", ProjectSettings.globalize_path("res://server"))
	server_pid = OS.create_process(python, ["-m", "parques_server", "--port", str(PORT), "--db", database,
		"--autoplay-delay", "0.2", "--hold-factor", "0"])
	root.tree_exiting.connect(func(): OS.kill(server_pid))
	var net: Node = root.get_node("NetClient")
	for _attempt in range(30):
		if not net.is_connected_to_server:
			net.connect_to_server("ws://127.0.0.1:%d" % PORT)
		if await _until(func(): return net.is_connected_to_server, 1.0):
			break
	net.send("create_room", {"name": "Host", "color": 0, "max_players": 2})
	check(await _until(func(): return not net.room.is_empty()), "Room created")
	net.send("add_bot")
	check(await _until(func(): return net.members().size() == 2), "Bot seated")
	net.send("start_game")
	check(await _until(func(): return not net.last_game_state.is_empty(), 10.0), "Match started")

	root.get_node("MatchConfig").set_online_match()
	var scene := load_game()
	current_scene = scene # change_scene_to_file replaces it, as in the real game
	check(await _until(_can_roll.bind(scene, net), 20.0), "My turn to roll")
	scene._roll_clicked()
	check(await _until(func(): return scene.dice_stage.playing, 10.0), "The server's throw is replaying")

	var frames := Engine.get_process_frames()
	scene._lobby_pressed()
	check(net.room.is_empty() and not net.in_online_match, "Leaving forgets the room at once")
	check(await _until(_in_menus, 3.0), "Back in the menus")
	await create_timer(1.5).timeout
	check(Engine.get_process_frames() - frames > 20, "The game keeps running (no frozen loop)")
	check(current_scene.name == "MenuManager" and net.room.is_empty(), "Late updates do not pull the menus back into the match")
	net.disconnect_from_server()
	OS.kill(server_pid)
	finish("Leaving an online match mid-roll returns to the menus without freezing.")

func _can_roll(scene: Node3D, net: Node) -> bool:
	return scene.game.current_player == net.my_seat and not scene._busy and not scene._net_draining

func _in_menus() -> bool:
	return current_scene != null and current_scene.name == "MenuManager"

func _until(condition: Callable, timeout: float = 5.0) -> bool:
	var deadline := Time.get_ticks_msec() + int(timeout * 1000)
	while Time.get_ticks_msec() < deadline:
		if condition.call():
			return true
		await process_frame
	return condition.call()
