extends RefCounted
class_name MoveAdvisor
## Local tactical move recommender mirroring server/parques_server/strategy.py.
## Produces the exact same dictionary contract (`best`, `explanation`) for local matches.

const Rules := preload("res://ParquesRules.gd")

static func _hit_prob(dist: int) -> float:
	var hits := 0
	for a in range(1, 7):
		for b in range(1, 7):
			if dist == a or dist == b or dist == a + b:
				hits += 1
	return float(hits) / 36.0

static func _hit_risk(rules: ParquesRules, player: int, cell: int) -> float:
	if cell < 0 or rules.is_protected(cell):
		return 0.0
	var safe := 1.0
	for opp in range(rules.players.size()):
		if opp == player:
			continue
		for raw_prog in rules.pawns[opp]:
			var prog: int = int(raw_prog)
			if prog < 0 or prog > Rules.TRACK_STEPS:
				continue
			var origin: int = rules.circuit_index(opp, prog)
			var distance: int = posmod(origin - cell, Rules.CIRCUIT)
			if distance >= 1 and distance <= 12 and prog + distance <= Rules.TRACK_STEPS:
				safe *= 1.0 - _hit_prob(distance)
	return 1.0 - safe

static func recommend(rules: ParquesRules, lang: String = "es") -> Dictionary:
	var is_es: bool = lang.begins_with("es")
	var player: int = rules.current_player
	if player < 0 or player >= rules.players.size():
		return {"phase": rules.phase, "best": null, "explanation": ""}
	if rules.phase == "bonus":
		var best_pawn := -1
		var best_prog := 999
		for p in range(4):
			var prog: int = int(rules.pawns[player][p])
			if prog == Rules.FINISHED:
				continue
			if prog < best_prog:
				best_prog = prog
				best_pawn = p
		if best_pawn < 0:
			return {"phase": "bonus", "best": null, "explanation": ""}
		var bonus_best: Dictionary = {
			"pawn": best_pawn,
			"mask": 0,
			"kind": "bonus",
			"steps": 0,
			"target": Rules.FINISHED,
		}
		var bonus_text: String = (
			"Manda la ficha %d a la meta: es la ficha que más camino se ahorra." % (best_pawn + 1)
			if is_es else
			"Send pawn %d to the goal: it saves the most distance." % (best_pawn + 1)
		)
		return {"phase": "bonus", "best": bonus_best, "explanation": bonus_text}

	if rules.phase != "move":
		return {"phase": rules.phase, "best": null, "explanation": ""}

	var moves: Array[Dictionary] = rules.legal_moves()
	if moves.is_empty():
		return {"phase": "move", "best": null, "explanation": ""}

	var best_entry: Dictionary = {}
	var best_score := -99999.0
	var best_reason := ""

	for mv in moves:
		var pawn: int = int(mv.pawn)
		var mask: int = int(mv.mask)
		var steps: int = int(mv.steps)
		var target: int = int(mv.target)
		var kind: String = str(mv.kind)
		var before: int = int(rules.pawns[player][pawn])
		var score := 0.0
		var parts: Array[String] = []

		if kind == "release":
			score += 28.0
			parts.append("saca la ficha %d de la cárcel" % (pawn + 1) if is_es else "releases pawn %d from jail" % (pawn + 1))
		else:
			score += float(steps)
			var dest_cell: int = rules.circuit_index(player, target)
			var cur_cell: int = rules.circuit_index(player, before) if before >= 0 else -1
			if target == Rules.FINISHED:
				score += 45.0
				parts.append("llega a la meta" if is_es else "reaches the goal")
			var cap_count := 0
			var cap_prog := 0
			if dest_cell >= 0 and not rules.is_protected(dest_cell):
				for opp in range(rules.players.size()):
					if opp == player:
						continue
					for rp in rules.pawns[opp]:
						var rprog: int = int(rp)
						if rules.circuit_index(opp, rprog) == dest_cell:
							cap_count += 1
							cap_prog += maxi(0, rprog)
			if cap_count > 0:
				score += 30.0 * float(cap_count) + 0.35 * float(cap_prog)
				parts.append("captura %d ficha(s) rival(es)" % cap_count if is_es else "captures %d rival pawn(s)" % cap_count)
			if target > Rules.TRACK_STEPS and target < Rules.FINISHED:
				score += 14.0
				parts.append("entra al pasillo seguro" if is_es else "enters its safe home lane")
			elif dest_cell >= 0 and rules.is_protected(dest_cell):
				score += 7.0
				parts.append("queda en casilla segura" if is_es else "lands on a safe square")
			var risk_after: float = _hit_risk(rules, player, dest_cell)
			var risk_before: float = _hit_risk(rules, player, cur_cell)
			var val_after: float = 25.0 + 0.55 * float(maxi(target, 0))
			var val_before: float = 25.0 + 0.55 * float(maxi(before, 0))
			if risk_after > 0.0:
				score -= risk_after * val_after
			if risk_before > 0.0 and risk_after < risk_before:
				score += (risk_before - risk_after) * val_before
				parts.append("escapa de riesgo de captura" if is_es else "escapes capture risk")
			if parts.is_empty():
				parts.append("avanza %d casillas" % steps if is_es else "advances %d spaces" % steps)

		if best_entry.is_empty() or score > best_score:
			best_score = score
			best_entry = {
				"pawn": pawn,
				"mask": mask,
				"kind": kind,
				"steps": steps,
				"target": target,
				"score": snappedf(score, 0.1),
			}
			var prefix: String = (
				("Ficha %d: " % (pawn + 1)) if is_es else ("Pawn %d: " % (pawn + 1))
			)
			best_reason = prefix + ", ".join(parts) + "."

	return {"phase": "move", "best": best_entry, "explanation": best_reason}
