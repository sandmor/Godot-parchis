class_name DicePlayback
extends RefCounted
## A throw simulated by the server (server/parques_server/dice_sim.py), decoded for replay.
## Every client plays the same poses, so the dice look identical for everyone.
## Wire format: see server/PROTOCOL.md ("Dados fisicos").

const POS_SCALE := 4096.0
const QUAT_SCALE := 32767.0 / 0.7071067811865476
const FRAME_BYTES := 13
## Local face normals by face value - 1 (ReactorCube.NORMALS).
const NORMALS := [Vector3.UP, Vector3.BACK, Vector3.RIGHT, Vector3.LEFT, Vector3.FORWARD, Vector3.DOWN]

var fps := 60
var frame_count := 0
var duration := 0.0
var positions := PackedVector3Array() # frame * 2 + die
var rotations: Array[Quaternion] = []
var impacts: Array[Dictionary] = [] # {time, die, strength}

static func from_payload(throw: Dictionary) -> DicePlayback:
	var result := DicePlayback.new()
	var blob := Marshalls.base64_to_raw(str(throw.get("data", "")))
	result.fps = int(throw.get("fps", 60))
	result.frame_count = int(throw.get("frames", 0))
	if result.frame_count < 1 or blob.size() != result.frame_count * 2 * FRAME_BYTES:
		push_warning("DicePlayback: malformed throw payload")
		return null
	result.duration = float(result.frame_count - 1) / result.fps
	for slot in range(result.frame_count * 2):
		var offset := slot * FRAME_BYTES
		result.positions.append(Vector3(
			blob.decode_s16(offset), blob.decode_s16(offset + 2), blob.decode_s16(offset + 4)) / POS_SCALE)
		var largest := blob.decode_u8(offset + 6)
		var rest := [
			blob.decode_s16(offset + 7) / QUAT_SCALE,
			blob.decode_s16(offset + 9) / QUAT_SCALE,
			blob.decode_s16(offset + 11) / QUAT_SCALE]
		var q := [0.0, 0.0, 0.0, 0.0] # w, x, y, z
		var cursor := 0
		for index in range(4):
			if index == largest:
				q[index] = sqrt(maxf(0.0, 1.0 - rest[0] * rest[0] - rest[1] * rest[1] - rest[2] * rest[2]))
			else:
				q[index] = rest[cursor]
				cursor += 1
		result.rotations.append(Quaternion(q[1], q[2], q[3], q[0]).normalized())
	for entry in throw.get("events", []):
		result.impacts.append({"time": float(entry[0]), "die": int(entry[1]), "strength": float(entry[2])})
	return result

## Interpolated pose of one die: linear position, spherical rotation.
func pose(die: int, time: float) -> Transform3D:
	var f := clampf(time, 0.0, duration) * fps
	var i := mini(int(floor(f)), frame_count - 1)
	var j := mini(i + 1, frame_count - 1)
	var alpha := f - i
	var origin := positions[i * 2 + die].lerp(positions[j * 2 + die], alpha)
	var rotation := rotations[i * 2 + die].slerp(rotations[j * 2 + die], alpha)
	return Transform3D(Basis(rotation), origin)

## The face value showing on top in the last frame.
func final_value(die: int) -> int:
	var basis := Basis(rotations[(frame_count - 1) * 2 + die])
	var best := 0
	var height := -2.0
	for index in range(6):
		var up: float = (basis * NORMALS[index]).y
		if up > height:
			height = up
			best = index
	return best + 1

func final_values() -> Array[int]:
	return [final_value(0), final_value(1)]
