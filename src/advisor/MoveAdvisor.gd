extends RefCounted
class_name MoveAdvisor
## Motor táctico de recomendación de jugadas para el cliente (espejo de advisor.py).
## Evalúa capturas, coronación exacta, salida de cárcel, seguros, amenaza de rivales
## cercanos y aprovechamiento de ambos dados, devolviendo la mejor jugada y su justificación.

const Rules := preload("res://ParquesRules.gd")

const TWO_DICE_WEIGHTS := {
	1: 0.35, 2: 0.45, 3: 0.55, 4: 0.65, 5: 0.80, 6: 1.00,
	7: 1.05, 8: 0.90, 9: 0.75, 10: 0.60, 11: 0.45, 12: 0.30,
}

static func _danger_at_cell(rules: ParquesRules, seat: int, cell: int) -> float:
	if cell < 0 or rules.is_protected(cell):
		return 0.0
	var threat := 0.0
	for opp in range(rules.players.size()):
		if opp == seat:
			continue
		for opp_prog_raw in rules.pawns[opp]:
			var opp_prog := int(opp_prog_raw)
			if opp_prog < 0 or opp_prog > Rules.TRACK_STEPS:
				continue
			var opp_cell: int = rules.circuit_index(opp, opp_prog)
			if opp_cell < 0:
				continue
			var dist: int = posmod(opp_cell - cell, Rules.CIRCUIT)
			if dist >= 1 and dist <= 12 and opp_prog + dist <= Rules.GOAL:
				threat += float(TWO_DICE_WEIGHTS.get(dist, 0.25))
	return threat

static func _pressure_from_cell(rules: ParquesRules, seat: int, progress: int, cell: int) -> int:
	if cell < 0:
		return 0
	var targets := 0
	for opp in range(rules.players.size()):
		if opp == seat:
			continue
		for opp_prog_raw in rules.pawns[opp]:
			var opp_prog := int(opp_prog_raw)
			var opp_cell: int = rules.circuit_index(opp, opp_prog)
			if opp_cell < 0 or rules.is_protected(opp_cell):
				continue
			var dist: int = posmod(cell - opp_cell, Rules.CIRCUIT)
			if dist >= 1 and dist <= 12 and progress + dist <= Rules.GOAL:
				targets += 1
	return targets

static func _count_captures_at(rules: ParquesRules, seat: int, cell: int) -> Vector2i:
	if cell < 0 or rules.is_protected(cell):
		return Vector2i.ZERO
	var count := 0
	var max_rival_prog := 0
	for opp in range(rules.players.size()):
		if opp == seat:
			continue
		for opp_prog_raw in rules.pawns[opp]:
			var opp_prog := int(opp_prog_raw)
			if rules.circuit_index(opp, opp_prog) == cell:
				count += 1
				max_rival_prog = maxi(max_rival_prog, opp_prog)
	return Vector2i(count, max_rival_prog)

static func _can_spend_remaining_die(rules: ParquesRules, seat: int, moved_pawn: int, new_target: int, used_mask: int) -> bool:
	if used_mask == 3 or rules.last_roll.size() != 2:
		return true
	var other_idx := 1 if used_mask == 1 else 0
	if not rules.dice_remaining[other_idx]:
		return true
	var rem_steps := int(rules.last_roll[other_idx])
	for p in range(4):
		var prog := new_target if p == moved_pawn else int(rules.pawns[seat][p])
		if prog < 0 or prog == Rules.FINISHED:
			continue
		if prog + rem_steps <= Rules.GOAL:
			return true
	return false

static func recommend_action(rules: ParquesRules) -> Dictionary:
	var seat := rules.current_player
	if seat < 0 or seat >= rules.players.size():
		return {}

	if rules.phase == "bonus":
		var best_pawn := -1
		var best_prog := 999
		for p in range(4):
			var prog := int(rules.pawns[seat][p])
			if prog == Rules.FINISHED:
				continue
			if prog < best_prog:
				best_prog = prog
				best_pawn = p
		if best_pawn < 0:
			return {}
		var reason := ""
		if best_prog < 0:
			reason = "Envía la Ficha %d directo a la meta: está en la cárcel, así ahorras necesitar pares y recorrer las 99 casillas." % (best_pawn + 1)
		else:
			reason = "Envía la Ficha %d directo a la meta: es tu ficha más atrasada (le faltan %d pasos), maximizando el premio de 3 pares." % [best_pawn + 1, Rules.GOAL - best_prog]
		return {
			"phase": "bonus",
			"pawn": best_pawn,
			"mask": 0,
			"steps": 0,
			"target": Rules.FINISHED,
			"kind": "bonus",
			"tag": "PREMIO 3 PARES",
			"reason": reason,
			"score": 1200.0,
		}

	if rules.phase != "move":
		return {}

	var moves := rules.legal_moves()
	if moves.is_empty():
		return {}

	var best_entry: Dictionary = {}
	var active_outside := 0
	for p_raw in rules.pawns[seat]:
		var pr := int(p_raw)
		if pr >= 0 and pr < Rules.FINISHED:
			active_outside += 1

	for mv in moves:
		var pawn := int(mv.pawn)
		var mask := int(mv.mask)
		var steps := int(mv.steps)
		var target := int(mv.target)
		var kind := str(mv.kind)
		var current_prog := int(rules.pawns[seat][pawn])

		var score := 0.0
		var tag := "AVANCE"
		var reasons: Array[String] = []

		if kind == "release":
			score += 340.0 + (40.0 if active_outside == 0 else 0.0)
			tag = "SALIR DE CÁRCEL"
			reasons.append("Libera la Ficha %d a tu casilla de salida protegida y conserva el turno por pares" % (pawn + 1))
		else:
			var cur_cell := rules.circuit_index(seat, current_prog)
			var dest_cell := rules.circuit_index(seat, target)
			var danger_now := _danger_at_cell(rules, seat, cur_cell)
			var danger_dest := _danger_at_cell(rules, seat, dest_cell)
			var cap_info := _count_captures_at(rules, seat, dest_cell)
			var captures := cap_info.x
			var max_rival_prog := cap_info.y

			if target == Rules.FINISHED:
				score += 950.0
				tag = "CORONAR META"
				reasons.append("Corona la Ficha %d en la meta con tirada exacta (+%d)" % [pawn + 1, steps])

			if captures > 0:
				score += 460.0 * captures + max_rival_prog * 1.4
				if tag != "CORONAR META":
					tag = "CAPTURA"
				reasons.append("envía %d ficha(s) rival(es) a la cárcel en la casilla %d" % [captures, dest_cell + 1])

			if current_prog <= Rules.TRACK_STEPS and target > Rules.TRACK_STEPS and target < Rules.FINISHED:
				score += 290.0
				if tag == "AVANCE":
					tag = "PASILLO SEGURO"
				reasons.append("entra al carril final de tu color donde nadie puede capturarla")

			if danger_now >= 0.45 and danger_dest < danger_now:
				score += 175.0 * danger_now
				if tag == "AVANCE":
					tag = "ESCAPAR RIESGO"
				reasons.append("retira la Ficha %d de una casilla amenazada por rivales cercanos" % (pawn + 1))

			if dest_cell >= 0 and rules.is_protected(dest_cell):
				score += 145.0
				if tag == "AVANCE":
					tag = "CASILLA SEGURA"
				reasons.append("asegura la Ficha %d en casilla protegida (%d)" % [pawn + 1, dest_cell + 1])
			elif danger_dest > 0.0:
				score -= 185.0 * danger_dest
				if captures == 0 and danger_dest >= 0.8:
					reasons.append("evitando regalar captura si no hay mejor opción")

			var pressure := _pressure_from_cell(rules, seat, target, dest_cell)
			if pressure > 0 and danger_dest < 0.4:
				score += 35.0 * pressure

			if not _can_spend_remaining_die(rules, seat, pawn, target, mask):
				score -= 95.0

			score += current_prog * 0.75 + steps * 2.2

			if reasons.is_empty():
				var dest_label := "el carril final (%d/10)" % (target - Rules.TRACK_STEPS) if target > Rules.TRACK_STEPS else "la casilla %d sin rivales inmediatos detrás" % (dest_cell + 1)
				reasons.append("avanza la Ficha %d (+%d) hacia %s" % [pawn + 1, steps, dest_label])

		var first_part: String = reasons[0]
		var text_reason: String = first_part.left(1).to_upper() + first_part.substr(1)
		if reasons.size() > 1:
			text_reason += ", además " + reasons[1]
		if not text_reason.ends_with("."):
			text_reason += "."

		var candidate: Dictionary = {
			"phase": "move",
			"pawn": pawn,
			"mask": mask,
			"steps": steps,
			"target": target,
			"kind": kind,
			"tag": tag,
			"reason": text_reason,
			"score": snappedf(score, 0.1),
		}
		if best_entry.is_empty() or float(candidate.score) > float(best_entry.score):
			best_entry = candidate

	return best_entry
