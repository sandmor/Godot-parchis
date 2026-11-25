"""Evaluacion de jugadas: recomendador para humanos y cerebro del bot.

Para cada jugada legal se simula sobre una copia de las reglas y se puntua con
terminos explicables (capturas, meta, salir de la carcel, casillas seguras,
avance y probabilidad de que la ficha sea capturada en el siguiente turno).
Cada termino que pesa mucho se convierte en una razon legible (es/en), asi el
mismo calculo sirve para recomendar y para jugar.
"""
from __future__ import annotations

import copy
from dataclasses import dataclass, field

from .rules import CIRCUIT, FINISHED, TRACK_STEPS, ParquesRules

# ------------------------------------------------------------------ pesos
W_CAPTURE = 30.0
W_CAPTURE_PROGRESS = 0.35  # por casilla que llevaba la ficha capturada
W_GOAL = 45.0
W_RELEASE = 28.0
W_ADVANCE = 1.0  # por casilla
W_SAFE = 7.0
W_HOME_LANE = 14.0
W_PAWN_VALUE = 25.0  # coste base de perder una ficha
W_PAWN_PROGRESS = 0.55  # ... mas por cada casilla que llevaba
MIN_REASON = 3.0  # un termino menor que esto no merece explicacion

# P(que el oponente pueda avanzar exactamente d casillas) con 2d6: un dado, el otro o la suma.
_HIT = {d: sum(1 for a in range(1, 7) for b in range(1, 7) if d in (a, b, a + b)) / 36 for d in range(1, 13)}


@dataclass
class Reason:
    code: str
    value: float
    params: dict = field(default_factory=dict)


@dataclass
class Evaluation:
    pawn: int
    mask: int
    kind: str
    steps: int
    target: int
    score: float
    reasons: list[Reason]

    def key(self) -> tuple[int, int]:
        return self.pawn, self.mask


# ------------------------------------------------------------------ riesgo
def hit_risk(rules: ParquesRules, player: int, cell: int) -> float:
    """Probabilidad de que algun rival caiga en `cell` en su proximo turno (si no esta protegida)."""
    if cell < 0 or rules.is_protected(cell):
        return 0.0
    safe = 1.0
    for opponent in range(len(rules.players)):
        if opponent == player:
            continue
        for progress in rules.pawns[opponent]:
            if progress < 0 or progress > TRACK_STEPS:
                continue
            origin = rules.circuit_index(opponent, progress)
            distance = (origin - cell) % CIRCUIT
            if 1 <= distance <= 12 and progress + distance <= TRACK_STEPS:
                safe *= 1.0 - _HIT[distance]
    return 1.0 - safe


def _pawn_value(progress: int) -> float:
    return W_PAWN_VALUE + W_PAWN_PROGRESS * max(progress, 0)


# ------------------------------------------------------------------ evaluacion
def evaluate_moves(rules: ParquesRules) -> list[Evaluation]:
    """Puntua todas las jugadas legales del jugador en turno (mejor primero)."""
    player = rules.current_player
    results: list[Evaluation] = []
    for move in rules.legal_moves():
        before = rules.pawns[player][move["pawn"]]
        after_rules = copy.deepcopy(rules)
        after_rules.play(move["pawn"], move["mask"])
        target = move["target"]
        reasons: list[Reason] = []

        def add(code: str, value: float, **params) -> None:
            if abs(value) >= MIN_REASON:
                reasons.append(Reason(code, value, params))

        if move["kind"] == "release":
            add("release", W_RELEASE)
        else:
            add("advance", W_ADVANCE * move["steps"], steps=move["steps"])
        if target == FINISHED:
            add("goal", W_GOAL)
        if after_rules.captured:
            lost = sum(rules.pawns[c["player"]][c["pawn"]] for c in after_rules.captured)
            add("capture", W_CAPTURE * len(after_rules.captured) + W_CAPTURE_PROGRESS * lost,
                count=len(after_rules.captured))
        cell_after = after_rules.circuit_index(player, target) if move["kind"] != "release" else -1
        if target != FINISHED and move["kind"] != "release":
            if target > TRACK_STEPS:
                add("home_lane", W_HOME_LANE)
            elif cell_after >= 0 and rules.is_protected(cell_after):
                add("safe", W_SAFE)
        # Riesgo: lo que arriesga la ficha donde queda frente a donde estaba.
        risk_after = hit_risk(after_rules, player, cell_after) if move["kind"] != "release" else 0.0
        cell_before = rules.circuit_index(player, before) if before >= 0 else -1
        risk_before = hit_risk(rules, player, cell_before)
        if risk_after > 0.0:
            add("exposed", -risk_after * _pawn_value(target), pct=round(risk_after * 100))
        if risk_before > 0.0 and risk_after < risk_before:
            add("escape", (risk_before - risk_after) * _pawn_value(before), pct=round(risk_before * 100))
        # Las demas fichas no se tocan, pero una captura puede dejar a un rival sin amenaza:
        # el termino de riesgo ya lo recoge para la ficha movida.
        score = sum(r.value for r in reasons)
        reasons.sort(key=lambda r: abs(r.value), reverse=True)
        results.append(Evaluation(move["pawn"], move["mask"], move["kind"], move["steps"], target, score, reasons))
    results.sort(key=lambda e: (-e.score, e.pawn, e.mask))
    return results


def choose_move(rules: ParquesRules) -> Evaluation | None:
    ranked = evaluate_moves(rules)
    return ranked[0] if ranked else None


def choose_bonus_pawn(rules: ParquesRules) -> int:
    """El bonus manda una ficha a la meta: conviene la que mas camino se ahorra."""
    player = rules.current_player
    candidates = [p for p in range(4) if rules.pawns[player][p] != FINISHED]
    return min(candidates, key=lambda p: (rules.pawns[player][p], p))


# ------------------------------------------------------------------ texto
_TEXT = {
    "es": {
        "release": "saca una ficha de la cárcel",
        "advance": "avanza {steps} casillas",
        "goal": "llega a la meta",
        "capture": "captura {count} ficha(s) rival(es) y las manda a la cárcel",
        "safe": "queda en una casilla segura",
        "home_lane": "entra al pasillo de su color, donde no la pueden capturar",
        "exposed": "pero queda expuesta (~{pct}% de ser capturada)",
        "escape": "sale de una casilla donde corría ~{pct}% de riesgo",
        "bonus": "es la ficha que más camino se ahorra: la manda directo a la meta",
        "title": "Mueve la ficha {pawn} ({how})",
        "release_title": "Saca la ficha {pawn} de la cárcel",
        "bonus_title": "Manda la ficha {pawn} a la meta",
        "better": "Es mejor que «{alt}», que puntúa {delta:.0f} puntos menos.",
        "only": "Es tu única jugada posible.",
        "dice_one": "con el {a}",
        "dice_two": "con el {b}",
        "dice_both": "con {a}+{b}",
        "none": "No hay jugada que recomendar ahora.",
    },
    "en": {
        "release": "releases a pawn from jail",
        "advance": "advances {steps} spaces",
        "goal": "reaches the goal",
        "capture": "captures {count} rival pawn(s) and sends them to jail",
        "safe": "lands on a safe square",
        "home_lane": "enters its home lane, where it cannot be captured",
        "exposed": "but it ends up exposed (~{pct}% chance of being captured)",
        "escape": "leaves a square with ~{pct}% capture risk",
        "bonus": "is the pawn that saves the most distance: it goes straight to the goal",
        "title": "Move pawn {pawn} ({how})",
        "release_title": "Release pawn {pawn} from jail",
        "bonus_title": "Send pawn {pawn} to the goal",
        "better": "That beats \"{alt}\", which scores {delta:.0f} points lower.",
        "only": "It is your only legal move.",
        "dice_one": "with the {a}",
        "dice_two": "with the {b}",
        "dice_both": "with {a}+{b}",
        "none": "There is no move to recommend right now.",
    },
}


def _lang(lang: str) -> dict:
    return _TEXT.get(lang, _TEXT["es"])


def _how(ev: Evaluation, t: dict, dice: list[int]) -> str:
    a, b = (dice + [0, 0])[:2]
    return (t["dice_both"] if ev.mask == 3 else t["dice_one"] if ev.mask == 1 else t["dice_two"]).format(a=a, b=b)


def describe(ev: Evaluation, lang: str = "es", dice: list[int] | None = None) -> dict:
    t = _lang(lang)
    reasons = []
    for r in ev.reasons:
        text = t[r.code].format(**r.params)
        reasons.append({"code": r.code, "text": text, "value": round(r.value, 1), **r.params})
    title = (t["release_title"] if ev.kind == "release" else t["title"]).format(pawn=ev.pawn, how=_how(ev, t, dice or []))
    return {"pawn": ev.pawn, "mask": ev.mask, "kind": ev.kind, "steps": ev.steps, "target": ev.target,
            "score": round(ev.score, 1), "title": title, "reasons": reasons}


def _join(reasons: list[dict], t: dict) -> str:
    good = [r["text"] for r in reasons if r["code"] != "exposed" and r["value"] > 0]
    bad = [r["text"] for r in reasons if r["code"] == "exposed"]
    return ", ".join(good) + (f"; {bad[0]}" if bad else "")


def recommend(rules: ParquesRules, lang: str = "es") -> dict:
    """Mensaje `recommendation`: la mejor jugada, su justificacion y el ranking."""
    t = _lang(lang)
    if rules.phase == "bonus":
        pawn = choose_bonus_pawn(rules)
        text = f"{t['bonus_title'].format(pawn=pawn)}: {t['bonus']}."
        best = {"pawn": pawn, "mask": 0, "kind": "bonus", "steps": 0, "target": FINISHED, "score": 0.0,
                "title": t["bonus_title"].format(pawn=pawn), "reasons": [{"code": "bonus", "text": t["bonus"], "value": 0.0}]}
        return {"type": "recommendation", "phase": "bonus", "best": best, "ranking": [best], "explanation": text}
    ranked = [describe(e, lang, rules.last_roll) for e in evaluate_moves(rules)]
    if not ranked:
        return {"type": "recommendation", "phase": rules.phase, "best": None, "ranking": [],
                "explanation": t["none"]}
    best = ranked[0]
    text = f"{best['title']}: {_join(best['reasons'], t)}."
    if len(ranked) == 1:
        text += " " + t["only"]
    else:
        second = ranked[1]
        text += " " + t["better"].format(alt=second["title"], delta=best["score"] - second["score"])
    return {"type": "recommendation", "phase": rules.phase, "best": best, "ranking": ranked, "explanation": text}
