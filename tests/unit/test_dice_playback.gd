extends "res://tests/support/test_case.gd"
## The Python server simulates the dice; DicePlayback must decode its exact wire format.
## Fixtures were produced by server/parques_server/dice_sim.py (seeds 1-8).

func _run() -> void:
	var text := FileAccess.get_file_as_string("res://tests/fixtures/server_throws.json")
	var fixtures: Array = JSON.parse_string(text)
	check(fixtures.size() == 8, "Loaded eight server throws")
	for fixture in fixtures:
		var throw: Dictionary = fixture.throw
		var playback := DicePlayback.from_payload(throw)
		check(playback != null, "Seed %d decodes" % fixture.seed)
		check(playback.frame_count == int(throw.frames), "Seed %d frame count" % fixture.seed)
		check(absf(playback.duration - float(throw.duration)) < .02, "Seed %d duration" % fixture.seed)
		# Handedness, axes and the face table all have to agree with the server's physics.
		var values := playback.final_values()
		check(values[0] == int(fixture.values[0]) and values[1] == int(fixture.values[1]),
			"Seed %d: faces seen by Godot %s equal the server's %s" % [fixture.seed, values, fixture.values])
		for index in range(playback.rotations.size()):
			check(absf(playback.rotations[index].length() - 1.0) < .001, "Decoded rotations are unit quaternions")
		for die in range(2):
			var rest := playback.pose(die, playback.duration)
			check(absf(rest.origin.y - .67) < .02, "Seed %d die %d rests on the floor" % [fixture.seed, die])
			var start := playback.pose(die, 0.0)
			check(start.origin.y > 2.0, "Seed %d die %d starts in the air" % [fixture.seed, die])
		# Interpolation stays on the path between neighbouring frames.
		var mid := playback.pose(0, 1.0 / playback.fps * 3.5)
		var a := playback.positions[3 * 2]
		var b := playback.positions[4 * 2]
		check(mid.origin.distance_to((a + b) * .5) < .001, "Midpoint interpolation")
		check(playback.impacts.size() == throw.events.size(), "Impacts decoded")
	var bad := DicePlayback.from_payload({"fps": 60, "frames": 3, "data": "AAAA"})
	check(bad == null, "Truncated payloads are rejected")
	finish("Server dice playback decodes: %d throws, all faces match." % fixtures.size())
