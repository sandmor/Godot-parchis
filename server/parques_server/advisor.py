"""Modulo de recomendacion tactica y servicio de IA para Bots de Parques.

Evalua todas las jugadas legales del turno actual segun el estado real del
tablero (capturas, coronacion exacta, salida de carcel, casillas de seguro,
riesgo de ser capturado por rivales cercanos y avance hacia la meta) y genera
una justificacion clara en espanol.
"""
from __future__ import annotations

import random
from typing import Any, Optional

from .rules import CIRCUIT, FINISHED, GOAL, TRACK_STEPS, ParquesRules

# Probabilidad relativa en 2d6 para distancias de 1 a 12 casillas (peso de amenaza)
TWO_DICE_WEIGHTS: dict[int, float] = {
    1: 0.35,
    2: 0.45,
    3: 0.55,
    4: 0.65,
    5: 0.80,
    6: 1.00,
    7: 1.05,
    8: 0.90,
    9: 0.75,
    10: 0.60,
    11: 0.45,
    12: 0.30,
}

BOT_PERSONAS: dict[int, dict[str, Any]] = {
    0: {
        "name": "BOT · Cmdr. Voss",
        "greetings": [
            "Comandante Voss en linea. Mantengamos una partida limpia y tactica.",
            "Vanguardia Carmesi lista en posicion. Buena suerte a todos.",
        ],
        "on_capture": [
            "Posicion asegurada: ficha rival enviada de vuelta a la carcel.",
            "Ruta despejada. Nadie queda atras en la Vanguardia.",
        ],
        "on_goal": [
            "Un tripulante mas en la meta. Seguimos avanzando.",
        ],
        "status_lead": "Llevo ventaja en el circuito, pero nada esta decidido aun.",
        "status_behind": "Sigo reorganizando mis fichas; un buen par cambia la partida.",
    },
    1: {
        "name": "BOT · Emb. Sael",
        "greetings": [
            "Saludos, navegantes. Que los dados guien el mejor camino.",
            "Acuerdo Viridio presente. Juguemos con paciencia y estrategia.",
        ],
        "on_capture": [
            "Tu viaje debe reiniciar desde la salida, colega.",
            "El sendero exigia despejar esa casilla.",
        ],
        "on_goal": [
            "Otra semilla alcanza el nucleo central.",
        ],
        "status_lead": "Mis fichas avanzan con buen refugio en los seguros.",
        "status_behind": "Con paciencia cada ficha encontrara su par para salir.",
    },
    2: {
        "name": "BOT · LYRA-7",
        "greetings": [
            "LYRA-7 conectada. Probabilidades del tablero calculadas. Exitos.",
            "Sistema tactico Continuo Azur operativo. Lista para iniciar.",
        ],
        "on_capture": [
            "Intercepcion ejecutada. Probabilidad de victoria actualizada.",
            "Captura optima confirmada en casilla expuesta.",
        ],
        "on_goal": [
            "Unidad sincronizada en la meta con tirada exacta.",
        ],
        "status_lead": "Mis metricas indican liderazgo actual hacia la meta.",
        "status_behind": "Probabilidad temporalmente baja; recalculando ruta segura.",
    },
    3: {
        "name": "BOT · Cap. Reyes",
        "greetings": [
            "Capitan Sol Reyes al mando. Veamos quien domina esos dados hoy.",
            "Corsarios Solares listos. Que empiece la carrera hacia la meta.",
        ],
        "on_capture": [
            "De regreso a la bahia, camarada. Nada personal.",
            "Casilla sin seguro es oportunidad de oro.",
        ],
        "on_goal": [
            "Uno mas en casa. La fortuna sonrie a los audaces.",
        ],
        "status_lead": "Llevo viento a favor rumbo a la meta.",
        "status_behind": "Apenas estoy calentando motores, esperen mis pares.",
    },
}


def _danger_at_cell(rules: ParquesRules, seat: int, cell: int) -> float:
    """Estima el riesgo de que algun rival alcance `cell` en su proximo turno."""
    if cell < 0 or rules.is_protected(cell):
        return 0.0
    threat = 0.0
    for opp in range(len(rules.players)):
        if opp == seat:
            continue
        for opp_prog in rules.pawns[opp]:
            if opp_prog < 0 or opp_prog > TRACK_STEPS:
                continue
            opp_cell = rules.circuit_index(opp, opp_prog)
            if opp_cell < 0:
                continue
            # Los peones avanzan restando indice en el circuito (sentido antihorario)
            dist = (opp_cell - cell) % CIRCUIT
            if 1 <= dist <= 12 and opp_prog + dist <= GOAL:
                threat += TWO_DICE_WEIGHTS.get(dist, 0.25)
    return threat


def _pressure_from_cell(rules: ParquesRules, seat: int, progress: int, cell: int) -> int:
    """Cuenta cuantos rivales desprotegidos quedan delante a rango de captura (1..12)."""
    if cell < 0:
        return 0
    targets = 0
    for opp in range(len(rules.players)):
        if opp == seat:
            continue
        for opp_prog in rules.pawns[opp]:
            opp_cell = rules.circuit_index(opp, opp_prog)
            if opp_cell < 0 or rules.is_protected(opp_cell):
                continue
            dist = (cell - opp_cell) % CIRCUIT
            if 1 <= dist <= 12 and progress + dist <= GOAL:
                targets += 1
    return targets


def _count_captures_at(rules: ParquesRules, seat: int, cell: int) -> tuple[int, int]:
    """Devuelve (cantidad_capturadas, progreso_maximo_rival) si `seat` cae en `cell`."""
    if cell < 0 or rules.is_protected(cell):
        return 0, 0
    count = 0
    max_rival_prog = 0
    for opp in range(len(rules.players)):
        if opp == seat:
            continue
        for opp_prog in rules.pawns[opp]:
            if rules.circuit_index(opp, opp_prog) == cell:
                count += 1
                if opp_prog > max_rival_prog:
                    max_rival_prog = opp_prog
    return count, max_rival_prog


def _can_spend_remaining_die(rules: ParquesRules, seat: int, moved_pawn: int, new_target: int, used_mask: int) -> bool:
    """Comprueba si al gastar un solo dado (mask 1 o 2) el otro dado aun tendra jugada legal."""
    if used_mask == 3 or len(rules.last_roll) != 2:
        return True
    other_idx = 1 if used_mask == 1 else 0
    if not rules.dice_remaining[other_idx]:
        return True
    rem_steps = rules.last_roll[other_idx]
    for p in range(4):
        prog = new_target if p == moved_pawn else rules.pawns[seat][p]
        if prog < 0 or prog == FINISHED:
            continue
        if prog + rem_steps <= GOAL:
            return True
    return False


def recommend_action(rules: ParquesRules) -> Optional[dict[str, Any]]:
    """Calcula la mejor jugada legal actual y devuelve su justificacion en espanol."""
    seat = rules.current_player
    if not (0 <= seat < len(rules.players)):
        return None

    if rules.phase == "bonus":
        best_pawn = -1
        best_prog = 999
        for p in range(4):
            prog = rules.pawns[seat][p]
            if prog == FINISHED:
                continue
            if prog < best_prog:
                best_prog = prog
                best_pawn = p
        if best_pawn < 0:
            return None
        if best_prog < 0:
            reason = (
                f"Envia la Ficha {best_pawn + 1} directo a la meta: esta en la carcel, "
                "asi ahorras necesitar pares y recorrer las 99 casillas."
            )
        else:
            left = GOAL - best_prog
            reason = (
                f"Envia la Ficha {best_pawn + 1} directo a la meta: es tu ficha mas "
                f"atrasada (le faltan {left} pasos), maximizando el premio de 3 pares."
            )
        return {
            "phase": "bonus",
            "pawn": best_pawn,
            "mask": 0,
            "steps": 0,
            "target": FINISHED,
            "kind": "bonus",
            "tag": "PREMIO 3 PARES",
            "reason": reason,
            "score": 1200.0,
        }

    if rules.phase != "move":
        return None

    moves = rules.legal_moves()
    if not moves:
        return None

    best_entry: Optional[dict[str, Any]] = None
    active_outside = sum(1 for prog in rules.pawns[seat] if 0 <= prog < FINISHED)

    for mv in moves:
        pawn = mv["pawn"]
        mask = mv["mask"]
        steps = mv["steps"]
        target = mv["target"]
        kind = mv["kind"]
        current_prog = rules.pawns[seat][pawn]

        score = 0.0
        tag = "AVANCE"
        reasons: list[str] = []

        if kind == "release":
            # Sacar ficha de carcel suele ser prioritario salvo captura o meta inmediata
            score += 340.0 + (40.0 if active_outside == 0 else 0.0)
            tag = "SALIR DE CARCEL"
            reasons.append(
                f"Libera la Ficha {pawn + 1} a tu casilla de salida protegida y conserva el turno por pares"
            )
        else:
            cur_cell = rules.circuit_index(seat, current_prog)
            dest_cell = rules.circuit_index(seat, target)
            danger_now = _danger_at_cell(rules, seat, cur_cell)
            danger_dest = _danger_at_cell(rules, seat, dest_cell)
            captures, max_rival_prog = _count_captures_at(rules, seat, dest_cell)

            # 1. Coronar meta exacta
            if target == FINISHED:
                score += 950.0
                tag = "CORONAR META"
                reasons.append(f"Corona la Ficha {pawn + 1} en la meta con tirada exacta (+{steps})")

            # 2. Capturar rivales
            if captures > 0:
                score += 460.0 * captures + max_rival_prog * 1.4
                if tag != "CORONAR META":
                    tag = "CAPTURA"
                reasons.append(
                    f"envia {captures} ficha(s) rival(es) a la carcel en la casilla {dest_cell + 1}"
                )

            # 3. Entrar al pasillo de llegada propio (100% seguro)
            if current_prog <= TRACK_STEPS and target > TRACK_STEPS and target < FINISHED:
                score += 290.0
                if tag == "AVANCE":
                    tag = "PASILLO SEGURO"
                reasons.append(f"entra al carril final de tu color donde nadie puede capturarla")

            # 4. Escapar de amenaza actual
            if danger_now >= 0.45 and danger_dest < danger_now:
                score += 175.0 * danger_now
                if tag == "AVANCE":
                    tag = "ESCAPAR RIESGO"
                reasons.append(f"retira la Ficha {pawn + 1} de una casilla amenazada por rivales cercanos")

            # 5. Caer en seguro o salida
            if dest_cell >= 0 and rules.is_protected(dest_cell):
                score += 145.0
                if tag == "AVANCE":
                    tag = "CASILLA SEGURA"
                reasons.append(f"asegura la Ficha {pawn + 1} en casilla protegida ({dest_cell + 1})")
            elif danger_dest > 0.0:
                # Penalizar quedar expuesto frente a rivales cercanos
                score -= 185.0 * danger_dest
                if captures == 0 and danger_dest >= 0.8:
                    reasons.append("evitando regalar captura si no hay mejor opcion")

            # 6. Presionar rivales delante
            pressure = _pressure_from_cell(rules, seat, target, dest_cell)
            if pressure > 0 and danger_dest < 0.4:
                score += 35.0 * pressure

            # 7. No desperdiciar el segundo dado si se puede usar en otra jugada
            if not _can_spend_remaining_die(rules, seat, pawn, target, mask):
                score -= 95.0

            # 8. Preferir avanzar fichas mas adelantadas para acercarlas a meta
            score += current_prog * 0.75 + steps * 2.2

            if not reasons:
                dest_label = (
                    f"el carril final ({target - TRACK_STEPS}/10)"
                    if target > TRACK_STEPS
                    else f"la casilla {dest_cell + 1} sin rivales inmediatos detras"
                )
                reasons.append(f"avanza la Ficha {pawn + 1} (+{steps}) hacia {dest_label}")

        text_reason = reasons[0][0].upper() + reasons[0][1:]
        if len(reasons) > 1:
            text_reason += ", ademas " + reasons[1]
        if not text_reason.endswith("."):
            text_reason += "."

        candidate = {
            "phase": "move",
            "pawn": pawn,
            "mask": mask,
            "steps": steps,
            "target": target,
            "kind": kind,
            "tag": tag,
            "reason": text_reason,
            "score": round(score, 1),
        }
        if best_entry is None or candidate["score"] > best_entry["score"]:
            best_entry = candidate

    return best_entry


def generate_bot_reply(
    bot_color: int,
    bot_seat: int,
    sender_name: str,
    user_text: str,
    rules: Optional[ParquesRules],
    rng: random.Random,
) -> str:
    """Genera una respuesta contextual breve para que los jugadores interactuen con los Bots."""
    persona = BOT_PERSONAS.get(bot_color, BOT_PERSONAS[0])
    low = user_text.lower()

    if any(w in low for w in ("hola", "buenas", "hey", "saludos", "hello")):
        return rng.choice(persona["greetings"])

    if any(w in low for w in ("suerte", "exito", "gl", "vamos", "dale")):
        return f"Gracias, {sender_name}. Que los dados decidan en la arena."

    if any(w in low for w in ("gg", "buena partida", "bien jugado", "felicidades")):
        return f"Bien jugado, {sender_name}. Lista para otra ronda cuando gusten."

    if rules is not None and rules.players:
        if any(w in low for w in ("quien va", "ganando", "como vas", "estado", "ventaja", "marcador")):
            my_fin = rules.finished_count(bot_seat) if 0 <= bot_seat < len(rules.players) else 0
            best_fin = max(rules.finished_count(i) for i in range(len(rules.players)))
            if my_fin >= best_fin and my_fin > 0:
                return f"{persona['status_lead']} ({my_fin}/4 en meta)."
            return f"{persona['status_behind']} ({my_fin}/4 en meta)."

        if any(w in low for w in ("ayuda", "consejo", "recomienda", "jugada")):
            rec = recommend_action(rules)
            if rec:
                return f"Sugerencia tactica: {rec['reason']}"
            return "Lanza los dados en tu turno y te dare lectura tactica del tablero."

    replies = [
        f"Recibido, {sender_name}. Mantengo vigilancia en los seguros.",
        f"Atento a tu jugada, {sender_name}. Cada par cuenta.",
        f"Copiado, {sender_name}. Nos vemos en el circuito exterior.",
    ]
    return rng.choice(replies)
