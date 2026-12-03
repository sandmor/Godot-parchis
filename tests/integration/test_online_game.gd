extends "res://tests/support/test_case.gd"
## The real 3D match scene as an online client of the real Python server, against a bot:
## replays the server's physical throws, gates input to the player's own turn, keeps the local
## rules identical to the server's, and shows the move recommendation. Needs
## PARQUES_SERVER_PYTHON (see test_online_server.gd); otherwise it reports a skip.

const PORT := 18766
var server_pid := -1
var scene: Node3D
var seen_replay := false
var gated := false
var recommended := false

func _run() -> void:
	var python := OS.get_environment("PARQUES_SERVER_PYTHON")
	if python.is_empty():
		finish("SKIPPED: set PARQUES_SERVER_PYTHON to run against the Python server.")
		return
	var database := ProjectSettings.globalize_path("user://online_game_test.sqlite3")
	DirAccess.remove_absolute(database)
	OS.set_environment("PYTHONPATH", ProjectSettings.globalize_path("res://server"))
	server_pid = OS.create_process(python, ["-m", "parques_server", "--port", str(PORT), "--db", database,
		"--sync-timeout", "3", "--autoplay-delay", "0.05", "--hold-factor", "0"])
	root.tree_exiting.connect(func(): OS.kill(server_pid))

	var net: Node = root.get_node("NetClient")
	for _attempt in range(30):
		if not net.is_connected_to_server:
			net.connect_to_server("ws://127.0.0.1:%d" % PORT)
		if await _until(func(): return net.is_connected_to_server, 1.0):
			break
	check(net.is_connected_to_server, "Connected to the server")
	net.send("register", {"username": "Ana", "password": "secret1"})
	check(await _until(func(): return net.is_logged_in()), "Registered")
	net.send("create_room", {"color": 0, "max_players": 2})
	check(await _until(func(): return not net.room.is_empty()), "Room created")
	net.send("add_bot")
	check(await _until(func(): return net.members().size() == 2), "Bot seated")
	check(bool(net.members()[1].bot), "The second seat is a bot")
	net.send("start_game")
	check(await _until(_match_started, 10.0), "Match started after the Berkeley round")

	# The 3D scene takes over, exactly as MenuManager does.
	root.get_node("MatchConfig").set_online_match()
	scene = load_game()
	await process_frame
	check(scene.online and net.in_online_match, "Scene is in online mode")
	check(not scene.setup_overlay.visible and scene.game.players.size() == 2, "Players come from the server, no local setup")
	check(scene.game.players[net.my_seat].name == "Ana", "My seat is mine")
	check(scene.lobby_button.text == scene.tr("NET_LEAVE_MATCH"), "The setup button became Leave match")
	check(scene.find_child("OnlinePanel", true, false) != null, "Online panel (recommend, chat, clock) exists")
	check(scene.local_faction_id == int(scene.game.players[net.my_seat].color), "The narrator is my faction")

	var turns_played := 0
	var deadline := Time.get_ticks_msec() + 120000
	while Time.get_ticks_msec() < deadline and scene.game.phase != "game_over" and (turns_played < 3 or not recommended or not gated):
		await _settle()
		var snapshot: Dictionary = net.last_game_state.state
		check(scene.game.matches_snapshot(snapshot), "Local rules mirror the server (%s, seat %d)" % [snapshot.phase, int(snapshot.current_player)])
		if scene.game.current_player != net.my_seat:
			await process_frame
			continue
		match scene.game.phase:
			"opening", "await_roll":
				check(not scene.roll_button.disabled, "Roll is enabled on my turn")
				scene._roll_clicked()
			"move":
				if not recommended:
					scene._recommend_pressed()
					check(await _until(func(): return not scene._recommend_label.text.is_empty(), 5.0), "The server explained its recommendation")
					check(scene._selected >= 0, "The recommended pawn is selected")
					recommended = true
				scene._execute_move(scene.game.legal_moves()[0])
				turns_played += 1
			"bonus":
				for pawn in range(4):
					if scene.game.pawns[scene.game.current_player][pawn] != ParquesRules.FINISHED:
						scene._execute_bonus(pawn)
						break
	await _settle()
	check(seen_replay, "At least one throw was replayed in full")
	check(gated, "Input gating was verified during an opponent's turn")
	check(recommended, "A recommendation was shown during a move phase")
	check(scene.game.matches_snapshot(net.last_game_state.state), "Mirror equals the server at the end")

	# Chat reaches the bot and the bot answers in the panel.
	var lines: Array[String] = []
	net.chat_received.connect(func(sender: Dictionary, text: String): lines.append("%s: %s" % [sender.name, text]))
	net.send("chat", {"text": "hola bot"})
	check(await _until(func(): return lines.size() >= 2, 5.0), "The bot greets back: %s" % [lines])

	net.send("leave_room")
	net.disconnect_from_server()
	OS.kill(server_pid)
	finish("Online match scene verified against the Python server (%d moves, recommendation, gating, replay)." % turns_played)

## Waits until this client is idle, helping it along like a player would: the first replay
## plays out in full (and is inspected), later ones are skipped, the briefing is dismissed.
func _settle(timeout: float = 40.0) -> void:
	var net: Node = root.get_node("NetClient")
	var deadline := Time.get_ticks_msec() + int(timeout * 1000)
	while Time.get_ticks_msec() < deadline:
		_check_gating(net)
		var dice: Node3D = scene.dice_stage
		if dice.playing and dice._replaying and not seen_replay:
			seen_replay = true
			var start: Vector3 = dice.dice[0].position
			var moved := await _until(func(): return dice.dice[0].position.distance_to(start) > .5 or not dice.playing, 3.0)
			check(moved, "Dice move under the recording")
			await _until(func(): return not dice.playing, 10.0)
			check(not dice.collision_log.is_empty(), "Recorded impacts fired the sound/pulse cues")
		elif dice.playing:
			dice.skip()
		if scene.faction_briefing.visible:
			check(scene.roll_button.disabled, "Briefing blocks the online board too")
			await click(scene.faction_briefing.find_child("SkipBriefing", true, false))
		var idle: bool = not (scene._busy or scene._net_draining or not scene._net_queue.is_empty() or dice.playing or scene.faction_briefing.visible)
		if idle:
			return
		await process_frame

func _check_gating(net: Node) -> void:
	if gated or scene.game.phase not in ["await_roll", "move"] or scene.game.current_player == net.my_seat:
		return
	gated = true # The opponent's turn, whatever is animating: this client must not be able to act.
	check(scene.roll_button.disabled, "Roll is disabled on the bot's turn")
	check(scene._movable_pawns().is_empty(), "No pawn is movable on the bot's turn")
	var legal: Array[Dictionary] = scene.game.legal_moves()
	scene._select_pawn(0)
	check(scene._selected == -1, "Selecting a pawn is ignored on the bot's turn")
	if not legal.is_empty():
		var before: Array = scene.game.pawns.duplicate(true)
		scene._execute_move(legal[0])
		check(scene.game.pawns == before, "Moving for the bot is ignored")

func _match_started() -> bool:
	var state: Dictionary = root.get_node("NetClient").last_game_state
	return not state.is_empty() and state.event != null and state.event.type == "started"

func _until(condition: Callable, timeout: float = 5.0) -> bool:
	var deadline := Time.get_ticks_msec() + int(timeout * 1000)
	while Time.get_ticks_msec() < deadline:
		if condition.call():
			return true
		await process_frame
	return condition.call()
