extends "res://tests/support/test_case.gd"
## Real clients against the real Python server (account, room, Berkeley sync, physical dice,
## replay decode, recommendation). Needs Python with the server's requirements:
##   PARQUES_SERVER_PYTHON=/path/to/python python3 tools/run_tests.py integration
## Without it the suite reports a skip.

const Client := preload("res://src/network/NetworkClient.gd")
const PORT := 18765

var server_pid := -1

func _run() -> void:
	var python := OS.get_environment("PARQUES_SERVER_PYTHON")
	if python.is_empty():
		finish("SKIPPED: set PARQUES_SERVER_PYTHON to run against the Python server.")
		return
	var database := ProjectSettings.globalize_path("user://online_test.sqlite3")
	DirAccess.remove_absolute(database)
	OS.set_environment("PYTHONPATH", ProjectSettings.globalize_path("res://server"))
	server_pid = OS.create_process(python, ["-m", "parques_server", "--port", str(PORT), "--db", database,
		"--sync-timeout", "3", "--autoplay-delay", "0.05", "--grace", "5"])
	check(server_pid > 0, "Server process started")
	# Whatever happens (including a failed check), the server must not outlive the test.
	root.tree_exiting.connect(func(): OS.kill(server_pid))

	var a := _client()
	var b := _client()
	# The server needs a moment to boot: keep trying until both clients are in.
	for _attempt in range(30):
		for c in [a, b]:
			if not c.is_connected_to_server:
				c.connect_to_server("ws://127.0.0.1:%d" % PORT)
		if await _until(func(): return a.is_connected_to_server and b.is_connected_to_server, 1.0):
			break
	check(a.is_connected_to_server and b.is_connected_to_server, "Both clients connected")
	check(a.auth_required, "The server requires an account")

	# Accounts: the room needs a login, names come from the account.
	var errors: Array[String] = []
	a.server_error.connect(func(code: String, _m: String): errors.append(code))
	a.send("create_room", {"color": 0})
	check(await _until(func(): return "auth_required" in errors), "Rooms need an account")
	a.send("register", {"username": "Ana", "password": "secret1"})
	b.send("register", {"username": "Beto", "password": "secret1"})
	check(await _until(func(): return a.is_logged_in() and b.is_logged_in()), "Both registered")
	b.send("login", {"username": "Ana", "password": "x"})  # already logged in on this connection
	a.send("create_room", {"color": 0, "max_players": 2})
	check(await _until(func(): return not a.room.is_empty()), "Room created")
	check(a.is_host() and a.members()[0].name == "Ana", "Host name comes from the account")
	b.send("join_room", {"code": a.room.code, "color": 2})
	check(await _until(func(): return b.members().size() == 2 and a.members().size() == 2), "Beto joined")

	# Start: the Berkeley round runs first.
	var started := [false]
	a.game_message.connect(func(m: Dictionary):
		if m.event != null and m.event.type == "started": started[0] = true)
	var synced := [0]
	a.clock_synced.connect(func(_adjust: float, _rtt: float): synced[0] += 1)
	b.clock_synced.connect(func(_adjust: float, _rtt: float): synced[0] += 1)
	a.send("start_game")
	check(await _until(func(): return started[0], 10.0), "Game started")
	check(synced[0] == 2, "Both clients were synchronized (Berkeley)")
	check(absf(a.clock_offset) < .5 and absf(b.clock_offset) < .5, "Same-machine clocks stay within 0.5 s")
	check(a.last_rtt >= 0.0 and a.last_rtt < 1.0, "Round trip time measured")
	check(a.my_seat >= 0 and b.my_seat >= 0 and a.my_seat != b.my_seat, "Seats assigned")

	# Play until a move decision, checking every throw the server sends.
	var throws := 0
	var recommended := false
	for _step in range(400):
		var state: Dictionary = a.last_game_state.state
		if state.phase == "game_over":
			break
		var actor: Node = a if a.my_seat == int(state.current_player) else b
		if state.phase in ["opening", "await_roll"]:
			var before: Dictionary = a.last_game_state
			actor.send("roll")
			check(await _until(func(): return a.last_game_state != before, 10.0), "Roll answered")
			var event: Dictionary = a.last_game_state.event
			check(event.type == "rolled", "Server rolled the dice")
			var playback := DicePlayback.from_payload(event.throw)
			check(playback != null, "Throw payload decodes")
			var faces := playback.final_values()
			check(faces[0] == int(event.dice[0]) and faces[1] == int(event.dice[1]),
				"Replay faces equal the rolled dice %s" % [event.dice])
			check(float(event.play_at) > a.now() - 1.0, "Playback start is on the synchronized clock")
			throws += 1
		elif state.phase == "move":
			if not recommended:
				var seen: Array[Dictionary] = []
				actor.recommendation_received.connect(func(r: Dictionary): seen.append(r), CONNECT_ONE_SHOT)
				actor.send("recommend", {"lang": "en"})
				check(await _until(func(): return not seen.is_empty()), "Recommendation received")
				var best: Dictionary = seen[0].best
				var legal := false
				for move in state.legal_moves:
					legal = legal or (move.pawn == best.pawn and move.mask == best.mask)
				check(legal and not str(seen[0].explanation).is_empty(), "Recommended move is legal and explained")
				recommended = true
			var before_move: Dictionary = a.last_game_state
			var choice: Dictionary = state.legal_moves[0]
			actor.send("move", {"pawn": choice.pawn, "mask": choice.mask})
			check(await _until(func(): return a.last_game_state != before_move, 5.0), "Move answered")
		else:
			var before_bonus: Dictionary = a.last_game_state
			for pawn in range(4):
				if int(state.pawns[int(state.current_player)][pawn]) != 99:
					actor.send("bonus", {"pawn": pawn})
					break
			await _until(func(): return a.last_game_state != before_bonus, 5.0)
		if throws >= 12 and recommended:
			break
	check(throws >= 3, "Several throws were replayed from the server")
	check(recommended, "A recommendation was requested in a move phase")

	# Stats are empty before any finished match; the leaderboard answers.
	var boards: Array = []
	a.leaderboard_received.connect(func(p: Array): boards.append(p))
	a.send("leaderboard")
	check(await _until(func(): return not boards.is_empty()), "Leaderboard answered")
	var stats: Array[Dictionary] = []
	a.stats_received.connect(func(s: Dictionary): stats.append(s))
	a.send("stats")
	check(await _until(func(): return not stats.is_empty()), "Stats answered")
	check(int(stats[0].games) == 0 and stats[0].username == "Ana", "Stats for the logged-in user")

	a.send("chat", {"text": "hola"})
	var chats: Array[String] = []
	b.chat_received.connect(func(_s: Dictionary, text: String): chats.append(text))
	a.send("chat", {"text": "gl"})
	check(await _until(func(): return "gl" in chats), "Chat reaches the other player")

	OS.kill(server_pid)
	for c in [a, b]:
		c.disconnect_from_server()
	finish("Online flow verified against the Python server: %d replayed throws." % throws)

func _client() -> Node:
	var client: Node = Client.new()
	root.add_child(client)
	return client

func _until(condition: Callable, timeout: float = 5.0) -> bool:
	var deadline := Time.get_ticks_msec() + int(timeout * 1000)
	while Time.get_ticks_msec() < deadline:
		if condition.call():
			return true
		await process_frame
	return condition.call()
