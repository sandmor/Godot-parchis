extends Node

## Transfers match setup from LocalSetup / MultiplayerMenu
## to the 3D game scene (MainGame.tscn / GameController.gd).
## Registered as the MatchConfig autoload in project.godot.

var pending_players: Array[Dictionary] = []
var pending_fast_dice: bool = false
## Online matches take their players, seat and rules from the server (see NetClient).
var pending_online: bool = false
## After an online match, the menu reopens on the room lobby for a rematch.
var return_to_room: bool = false

## Registers player configuration for a local match:
## players must contain dictionaries with 'name' and 'faction_id' or 'color'.
func set_local_match(players: Array[Dictionary], fast_dice: bool = false) -> void:
	pending_players.clear()
	for p in players:
		var color_val: int = int(p.get("faction_id", p.get("color", 0)))
		var name_val: String = str(p.get("name", tr("SLOT_DEFAULT_NAME") % (pending_players.size() + 1))).strip_edges()
		pending_players.append({
			"name": name_val,
			"color": color_val
		})
	pending_fast_dice = fast_dice
	print("[MatchConfig] Match configuration stored for %d players: %s" % [pending_players.size(), str(pending_players)])

func set_online_match() -> void:
	pending_online = true
	pending_players.clear()

func has_pending_match() -> bool:
	return pending_players.size() >= 2

func consume_match_players() -> Array[Dictionary]:
	var result := pending_players.duplicate(true)
	pending_players.clear()
	return result

func clear() -> void:
	pending_online = false
	return_to_room = false
	pending_players.clear()
	pending_fast_dice = false
