extends "res://tests/support/test_case.gd"
## NetworkClient turns server messages into session state and signals (no socket needed).

const Client := preload("res://src/network/NetworkClient.gd")

func _run() -> void:
	var client: Node = Client.new()
	root.add_child(client)
	var events: Array[String] = []
	client.connection_changed.connect(func(up: bool): events.append("conn:%s" % up))
	client.auth_changed.connect(func(): events.append("auth"))
	client.room_changed.connect(func(): events.append("room"))
	client.server_error.connect(func(code: String, _m: String): events.append("err:%s" % code))
	client.clock_synced.connect(func(adjust: float, _rtt: float): events.append("clock:%.3f" % adjust))

	client.handle_text('{"type":"welcome","player_id":"ab12","token":"tok","auth_required":true,"accounts":true}')
	check(client.is_connected_to_server and client.player_id == "ab12", "Welcome stores the session")
	check(client.auth_required, "Server requirements are recorded")
	client.handle_text('{"type":"auth_ok","user":{"user_id":3,"username":"Ana"},"registered":false}')
	check(client.is_logged_in() and client.user.username == "Ana", "Login is stored")

	client.handle_message({"type": "room_state", "room": {"code": "ABCDE", "host_id": "ab12", "members": [
		{"player_id": "ab12", "name": "Ana", "color": 0, "seat": 1}]}, "you": {"player_id": "ab12", "seat": 1}})
	check(client.room.code == "ABCDE" and client.my_seat == 1 and client.is_host(), "Room state sets seat and host")
	client.handle_message({"type": "room_state", "room": {"code": "ABCDE", "host_id": "zz", "members": []},
		"you": {"player_id": "ab12", "seat": null}})
	check(client.my_seat == -1 and not client.is_host(), "A lobby member has no seat; another host")

	# Berkeley: the answer carries the raw clock, and the adjustment accumulates into the offset.
	client.clock_offset = 5.0
	client.handle_message({"type": "time_request", "round": 4})
	check(client.clock_offset == 0.0, "A new round restarts from the raw local clock")
	client.handle_message({"type": "time_adjust", "round": 4, "adjust": -0.25, "rtt": 0.04, "participants": 2})
	check(absf(client.clock_offset + 0.25) < 1e-9 and absf(client.last_rtt - 0.04) < 1e-9, "Adjustment is applied")
	check(absf(client.now() - (Time.get_unix_time_from_system() - 0.25)) < .05, "now() is the synchronized room time")

	var seen: Array[Dictionary] = []
	client.game_message.connect(func(m: Dictionary): seen.append(m))
	client.handle_text('{"type":"game_state","t":1.0,"state":{"phase":"opening"},"event":null}')
	check(seen.size() == 1 and client.last_game_state.state.phase == "opening", "Game state is kept for late-loading scenes")
	client.handle_message({"type": "error", "code": "not_your_turn", "message": "No es tu turno."})
	client.handle_text("not json")
	client.handle_text('{"no_type":1}')
	client.handle_message({"type": "left_room"})
	check(client.room.is_empty() and client.last_game_state.is_empty(), "Leaving clears the room")
	check(events == ["conn:true", "auth", "room", "room", "clock:-0.250", "err:not_your_turn"],
		"Signals fire for each message type: %s" % [events])
	check(client.error_text("room_full", "La sala esta llena.") == "The room is full.", "Known error codes are translated")
	check(client.error_text("brand_new", "Texto del servidor") == "Texto del servidor", "Unknown codes keep the server's text")

	# A resume after the grace period fails: the old room and login are gone.
	client.handle_message({"type": "auth_ok", "user": {"user_id": 3, "username": "Ana"}})
	client.handle_message({"type": "room_state", "room": {"code": "ABCDE", "host_id": "ab12", "members": []},
		"you": {"player_id": "ab12", "seat": 0}})
	var left := [false]
	client.room_left.connect(func(): left[0] = true)
	client.handle_message({"type": "error", "code": "bad_token", "message": "Sesion no encontrada o expirada."})
	check(left[0] and client.room.is_empty() and not client.is_logged_in() and client.my_seat == -1, "An expired session is dropped")

	# The rules mirror follows a server snapshot exactly.
	var rules := ParquesRules.new()
	rules.load_snapshot({
		"players": [{"name": "Ana", "color": 0}, {"name": "Beto", "color": 2}],
		"pawns": [[-1.0, 5.0, 99.0, 0.0], [10.0, -1.0, -1.0, -1.0]],
		"current_player": 1.0, "phase": "move", "winner": -1.0, "last_roll": [3.0, 5.0],
		"dice_remaining": [true, false], "consecutive_doubles": 1.0, "jail_attempts": 3.0,
		"captured": [{"player": 0.0, "pawn": 1.0}], "legal_moves": []})
	check(rules.players[1].name == "Beto" and rules.players[1].color == 2, "Players restored")
	check(rules.pawns[0][2] == ParquesRules.FINISHED and typeof(rules.pawns[0][1]) == TYPE_INT, "Progress values are ints")
	check(rules.current_player == 1 and rules.phase == "move", "Turn state restored")
	check(rules.last_roll[0] == 3 and rules.last_roll[1] == 5, "Last roll restored")
	check(rules.dice_remaining == [true, false] and rules.captured[0].pawn == 1, "Dice and captures restored")
	check(not rules.legal_moves().is_empty(), "Restored state yields legal moves")
	var own := {"players": rules.players, "pawns": rules.pawns, "phase": "move", "current_player": 1,
		"winner": -1, "jail_attempts": 3, "consecutive_doubles": 1, "dice_remaining": [true, false], "last_roll": [3, 5]}
	check(rules.matches_snapshot(own), "Mirror matches its own snapshot")
	var other_turn := own.duplicate()
	other_turn.current_player = 0
	check(not rules.matches_snapshot(other_turn), "A different turn is detected")
	var other_dice := own.duplicate()
	other_dice.dice_remaining = [false, false]
	check(not rules.matches_snapshot(other_dice), "Different remaining dice are detected")
	finish("NetworkClient message handling and rules snapshot verified.")
