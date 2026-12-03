import asyncio
import random

import pytest

from parques_server import strategy
from parques_server.rooms import RoomManager
from parques_server.rules import FINISHED, ParquesRules
from tests.conftest import new_player, quick_throw
from tests.test_rooms import send


def two_player_rules(mine, rival, dice):
    """Jugador 0 (color 0) con `mine`, jugador 1 (color 1) con `rival`; turno del 0 con `dice` ya tirados."""
    r = ParquesRules()
    assert r.configure([{"name": "Yo", "color": 0}, {"name": "Rival", "color": 1}])
    r._begin_turn(0)
    r.pawns = [list(mine), list(rival)]
    assert r.roll(*dice)
    assert r.phase == "move"
    return r


def test_prefers_capture_and_explains_it():
    # Con el 6 la ficha 0 pasa de 10 a 16 y cae sobre la ficha rival (casilla 83, sin seguro).
    r = two_player_rules([10, 20, -1, -1], [40, -1, -1, -1], (6, 1))
    rec = strategy.recommend(r)
    assert (rec["best"]["pawn"], rec["best"]["mask"]) == (0, 1)
    assert rec["best"]["reasons"][0]["code"] == "capture"
    assert "captura" in rec["explanation"]
    assert "capture" in strategy.recommend(r, "en")["explanation"]
    assert rec["ranking"][0]["score"] > rec["ranking"][1]["score"]


def test_prefers_goal_and_release():
    r = two_player_rules([95, 20, -1, -1], [-1, -1, -1, -1], (4, 1))  # 95 + 4 = 99 = meta
    best = strategy.choose_move(r)
    assert best.pawn == 0 and best.target == FINISHED and best.reasons[0].code == "goal"
    r = two_player_rules([-1, 30, -1, -1], [-1, -1, -1, -1], (3, 3))  # pares: sacar ficha
    assert strategy.choose_move(r).kind == "release"


def test_exposure_risk_model():
    r = two_player_rules([20, -1, -1, -1], [40, -1, -1, -1], (1, 2))  # rival en la casilla 83
    assert strategy.hit_risk(r, 0, 83 - 13) == 0.0  # fuera de alcance de 2 dados
    assert strategy.hit_risk(r, 0, 81) == pytest.approx(12 / 36)  # a 2 casillas: sale con un 2 en algun dado
    assert strategy.hit_risk(r, 0, 80) == 0.0  # casilla 80 es seguro (80 % 24 == 8)
    assert strategy.hit_risk(r, 0, -1) == 0.0


def test_avoids_stopping_in_front_of_a_rival():
    # El rival esta en la casilla 83. Con el 5, la ficha 0 (13 -> 18) caeria en la 81, a 2 casillas
    # delante de el: 33% de captura. La ficha 1 (50 -> 55) queda lejos del alcance.
    r = two_player_rules([13, 50, -1, -1], [40, -1, -1, -1], (5, 2))
    ranked = {e.key(): e for e in strategy.evaluate_moves(r)}
    risky = ranked[(0, 1)]
    exposed = next(rs for rs in risky.reasons if rs.code == "exposed")
    assert exposed.params["pct"] == 33 and exposed.value < 0
    best = strategy.choose_move(r)
    assert best.key() != (0, 1)
    assert not any(rs.code == "exposed" for rs in best.reasons)


def test_bonus_picks_pawn_that_saves_most_distance():
    r = two_player_rules([-1, 30, 60, 99], [-1, -1, -1, -1], (2, 3))
    r.phase = "bonus"
    assert strategy.choose_bonus_pawn(r) == 0
    rec = strategy.recommend(r)
    assert rec["phase"] == "bonus" and rec["best"]["pawn"] == 0


def test_no_moves_gives_empty_recommendation():
    r = ParquesRules()
    r.configure([{"name": "A", "color": 0}, {"name": "B", "color": 1}])
    rec = strategy.recommend(r)
    assert rec["best"] is None and rec["ranking"] == []


@pytest.mark.parametrize("seed", range(6))
def test_strategy_plays_complete_legal_games(seed):
    rng = random.Random(seed)
    r = ParquesRules()
    r.configure([{"name": f"P{i}", "color": c} for i, c in enumerate([0, 1, 2, 3])])
    for _ in range(20000):
        if r.phase == "game_over":
            break
        if r.phase in ("opening", "await_roll"):
            assert r.roll(rng.randint(1, 6), rng.randint(1, 6))
        elif r.phase == "move":
            legal = {(m["pawn"], m["mask"]) for m in r.legal_moves()}
            best = strategy.choose_move(r)
            assert (best.pawn, best.mask) in legal
            assert r.play(best.pawn, best.mask)
        else:
            assert r.claim_bonus(strategy.choose_bonus_pawn(r))
    assert r.phase == "game_over" and r.winner in range(4)


def test_strategy_beats_random_play():
    """El evaluador debe ganar claramente a un jugador aleatorio (si no, no recomienda nada util)."""
    wins = 0
    games = 40
    for seed in range(games):
        rng = random.Random(seed)
        r = ParquesRules()
        r.configure([{"name": "bot", "color": 0}, {"name": "azar", "color": 2}])
        for _ in range(20000):
            if r.phase == "game_over":
                break
            if r.phase in ("opening", "await_roll"):
                r.roll(rng.randint(1, 6), rng.randint(1, 6))
            elif r.phase == "move":
                if r.current_player == 0:
                    best = strategy.choose_move(r)
                    r.play(best.pawn, best.mask)
                else:
                    m = rng.choice(r.legal_moves())
                    r.play(m["pawn"], m["mask"])
            else:
                r.claim_bonus(strategy.choose_bonus_pawn(r) if r.current_player == 0 else next(
                    p for p in range(4) if r.pawns[r.current_player][p] != FINISHED))
        wins += r.winner == 0
    assert wins >= 0.7 * games, f"solo gano {wins}/{games}"


# ------------------------------------------------------------------ salas: recomendacion, bots y chat
def test_recommend_message_only_on_your_turn_and_phase(manager):
    hc, host = new_player(manager)
    jc, joiner = new_player(manager)
    send(manager, host, type="create_room", name="A", color=0)
    code = hc.last("room_state")["room"]["code"]
    send(manager, joiner, type="join_room", code=code, name="B", color=1)
    send(manager, host, type="start_game")
    room = manager.rooms[code]
    actor, actor_c = (host, hc) if room.seats[room.rules.current_player] is host else (joiner, jc)
    other_c = jc if actor_c is hc else hc
    send(manager, actor, type="recommend")
    assert actor_c.last("error")["code"] == "wrong_phase"  # fase opening: nada que recomendar
    other = joiner if actor is host else host
    send(manager, other, type="recommend")
    assert other_c.last("error")["code"] == "not_your_turn"
    for _ in range(200):  # juega hasta tener una decision
        if room.rules.phase == "move":
            break
        send(manager, room.seats[room.rules.current_player], type="roll")
    member = room.seats[room.rules.current_player]
    client = hc if member is host else jc
    send(manager, member, type="recommend", lang="en")
    rec = client.last("recommendation")
    legal = {(m["pawn"], m["mask"]) for m in room.rules.legal_moves()}
    assert (rec["best"]["pawn"], rec["best"]["mask"]) in legal and rec["explanation"]


def test_bot_management_and_permissions(manager):
    hc, host = new_player(manager)
    jc, joiner = new_player(manager)
    send(manager, host, type="create_room", name="A", color=0, max_players=3)
    code = hc.last("room_state")["room"]["code"]
    send(manager, joiner, type="join_room", code=code, name="B", color=1)
    send(manager, joiner, type="add_bot")
    assert jc.last("error")["code"] == "not_host"
    send(manager, host, type="add_bot")
    members = hc.last("room_state")["room"]["members"]
    bot = members[-1]
    assert bot["bot"] and bot["name"] == "Bot Alfa" and bot["color"] not in (0, 1)
    send(manager, host, type="add_bot")
    assert hc.last("error")["code"] == "room_full"
    send(manager, host, type="remove_bot", player_id=bot["player_id"])
    assert len(hc.last("room_state")["room"]["members"]) == 2


async def test_bot_plays_a_whole_game_and_talks():
    mgr = RoomManager(autoplay_delay=0.0, rng=random.Random(4), dice_roller=quick_throw, hold_factor=0)
    hc, host = new_player(mgr)
    send(mgr, host, type="create_room", name="Ana", color=0)
    code = hc.last("room_state")["room"]["code"]
    send(mgr, host, type="add_bot")
    send(mgr, host, type="chat", text="hola a todos")
    assert any(m["from"]["bot"] for m in hc.inbox if m["type"] == "chat")  # el bot saluda
    send(mgr, host, type="start_game")
    room = mgr.rooms[code]
    for _ in range(40000):
        if room.rules.phase == "game_over":
            break
        seat = room.rules.current_player
        if room.seats[seat] is host:
            ph = room.rules.phase
            if ph in ("opening", "await_roll"):
                send(mgr, host, type="roll")
            elif ph == "move":
                best = strategy.choose_move(room.rules)
                send(mgr, host, type="move", pawn=best.pawn, mask=best.mask)
            elif ph == "bonus":
                send(mgr, host, type="bonus", pawn=strategy.choose_bonus_pawn(room.rules))
        await asyncio.sleep(0)
    assert room.rules.phase == "game_over"
    bot_events = [m["event"] for m in hc.inbox if m["type"] == "game_state" and m["event"] and m["event"].get("bot")]
    assert bot_events and all(e["auto"] for e in bot_events)
    assert sum(1 for m in hc.inbox if m["type"] == "chat" and m["from"]["bot"]) >= 2


def test_chat_validation_and_broadcast(manager):
    hc, host = new_player(manager)
    jc, joiner = new_player(manager)
    send(manager, host, type="create_room", name="A", color=0)
    code = hc.last("room_state")["room"]["code"]
    send(manager, joiner, type="join_room", code=code, name="B", color=1)
    send(manager, host, type="chat", text="  hola   mundo  ")
    assert jc.last("chat")["text"] == "hola mundo" and jc.last("chat")["from"]["name"] == "A"
    send(manager, host, type="chat", text="x" * 500)
    assert len(jc.last("chat")["text"]) == 200
    send(manager, host, type="chat", text="   ")
    assert hc.last("error")["code"] == "bad_request"
    out_c, out = new_player(manager)
    send(manager, out, type="chat", text="hola")
    assert out_c.last("error")["code"] == "not_in_room"


def test_room_with_bot_closes_when_last_human_leaves(manager):
    hc, host = new_player(manager)
    send(manager, host, type="create_room", name="A", color=0)
    code = hc.last("room_state")["room"]["code"]
    send(manager, host, type="add_bot")
    send(manager, host, type="leave_room")
    assert code not in manager.rooms
