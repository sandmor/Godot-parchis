import asyncio
import random

import pytest

from parques_server.rooms import RoomManager
from parques_server.timesync import Sample, berkeley
from tests.conftest import new_player, quick_throw
from tests.test_rooms import send


def test_offset_compensates_half_the_round_trip():
    s = Sample(sent=100.0, received=100.2, client=105.1)
    assert s.rtt == pytest.approx(0.2)
    assert s.offset == pytest.approx(5.0)  # el cliente iba 5 s adelantado


def test_berkeley_average_includes_master_and_aligns_every_clock():
    a = Sample(100.0, 100.2, 105.1)  # +5.0
    b = Sample(100.0, 100.2, 99.9)  # -0.2
    result = berkeley({"a": a, "b": b})
    assert result.master_adjust == pytest.approx((5.0 - 0.2) / 3)
    # En el instante de la recepcion, los tres relojes ajustados marcan lo mismo.
    master = 100.2 + result.master_adjust
    client_a = (105.1 + 0.1) + result.adjustments["a"]
    client_b = (99.9 + 0.1) + result.adjustments["b"]
    assert client_a == pytest.approx(master) and client_b == pytest.approx(master)
    assert result.discarded == ()


def test_faulty_clock_is_corrected_but_not_averaged():
    good = Sample(10.0, 10.1, 10.05)
    broken = Sample(10.0, 10.1, 10.0 + 3600)  # una hora adelantado
    result = berkeley({"good": good, "broken": broken})
    assert result.discarded == ("broken",)
    assert abs(result.master_adjust) < 0.1  # no lo arrastra la hora absurda
    assert (10.0 + 3600 + 0.05) + result.adjustments["broken"] == pytest.approx(10.1 + result.master_adjust, abs=1e-6)


def test_no_clients_means_no_adjustment():
    result = berkeley({})
    assert result.master_adjust == 0.0 and result.adjustments == {}


class Clock:
    def __init__(self, t=1000.0):
        self.t = t

    def __call__(self):
        return self.t


def make(sync_timeout=0.2):
    clock = Clock()
    mgr = RoomManager(autoplay_delay=0.0, rng=random.Random(1), dice_roller=quick_throw,
                      sync_timeout=sync_timeout, clock=clock)
    hc, host = new_player(mgr)
    jc, joiner = new_player(mgr)
    send(mgr, host, type="create_room", name="A", color=0)
    code = hc.last("room_state")["room"]["code"]
    send(mgr, joiner, type="join_room", code=code, name="B", color=1)
    return mgr, clock, code, (hc, host), (jc, joiner)


async def test_game_starts_only_after_all_clients_answer():
    mgr, clock, code, (hc, host), (jc, joiner) = make(sync_timeout=5)
    send(mgr, host, type="start_game")
    room = mgr.rooms[code]
    rid = hc.last("time_request")["round"]
    assert jc.last("time_request")["round"] == rid and room.status == "lobby"
    send(mgr, host, type="start_game")
    assert hc.last("error")["code"] == "wrong_phase"  # ya sincronizando
    clock.t += 0.1  # tarda 100 ms en llegar la primera respuesta (RTT = 0.1)
    send(mgr, host, type="time_response", round=rid, t=1000.1 + 2.0)  # adelantado ~2 s
    assert room.status == "lobby"  # falta el otro
    clock.t += 0.1
    send(mgr, joiner, type="time_response", round=rid, t=1000.2 - 1.0)  # atrasado ~1 s
    assert room.status == "playing"
    adj_a, adj_b = hc.last("time_adjust")["adjust"], jc.last("time_adjust")["adjust"]
    assert adj_a < 0 < adj_b  # el adelantado retrocede, el atrasado avanza
    # Desfases estimados: A = 1002.1 + 0.05 - 1000.1 = 2.05; B = 999.2 + 0.1 - 1000.2 = -0.9.
    # Cada reloj ajustado queda en la hora de la sala: desfase + ajuste = ajuste del maestro.
    assert 2.05 + adj_a == pytest.approx(room.clock_offset, abs=1e-6)
    assert -0.9 + adj_b == pytest.approx(room.clock_offset, abs=1e-6)
    assert room.clock_offset == pytest.approx((2.05 - 0.9) / 3)
    started = hc.last("game_state")
    assert started["event"]["type"] == "started"
    assert started["event"]["start_at"] == pytest.approx(started["t"] + 1.0, abs=1e-3)


async def test_timeout_starts_game_with_the_clocks_that_answered():
    mgr, clock, code, (hc, host), (jc, joiner) = make(sync_timeout=0.05)
    send(mgr, host, type="start_game")
    rid = hc.last("time_request")["round"]
    send(mgr, host, type="time_response", round=rid, t=1000.0)  # el otro no contesta
    await asyncio.sleep(0.1)
    assert mgr.rooms[code].status == "playing"
    assert hc.last("time_adjust") and jc.last("time_adjust") is None


async def test_late_foreign_and_invalid_responses_are_ignored():
    mgr, clock, code, (hc, host), (jc, joiner) = make(sync_timeout=0.05)
    send(mgr, host, type="start_game")
    rid = hc.last("time_request")["round"]
    send(mgr, host, type="time_response", round=rid + 99, t=1.0)  # ronda equivocada
    send(mgr, host, type="time_response", round=rid, t="ayer")
    assert hc.last("error")["code"] == "bad_request"
    await asyncio.sleep(0.1)
    assert mgr.rooms[code].status == "playing"
    send(mgr, host, type="time_response", round=rid, t=1.0)  # tardia: sin efecto ni error nuevo
    assert hc.last("time_adjust") is None


def test_sync_disabled_starts_immediately_and_rolls_carry_play_at():
    mgr, clock, code, (hc, host), (jc, joiner) = make(sync_timeout=0)
    send(mgr, host, type="start_game")
    room = mgr.rooms[code]
    assert room.status == "playing" and hc.last("time_request") is None
    actor = room.seats[room.rules.current_player]
    send(mgr, actor, type="roll")
    event = hc.last("game_state")["event"]
    assert event["play_at"] == pytest.approx(clock.t + 0.3)


async def test_rooms_have_independent_timelines():
    mgr, clock, code, (hc, host), (jc, joiner) = make(sync_timeout=5)
    send(mgr, host, type="start_game")
    rid = hc.last("time_request")["round"]
    send(mgr, host, type="time_response", round=rid, t=1000.0 + 10)
    send(mgr, joiner, type="time_response", round=rid, t=1000.0 + 10)
    room = mgr.rooms[code]
    assert room.clock_offset == pytest.approx(10 * 2 / 3)
    c3, m3 = new_player(mgr)
    send(mgr, m3, type="create_room", name="C", color=2)
    other_room = mgr.rooms[c3.last("room_state")["room"]["code"]]
    assert other_room.clock_offset == 0.0


async def test_lobby_is_locked_while_clocks_sync_and_a_leaver_cancels_the_start():
    mgr, clock, code, (hc, host), (jc, joiner) = make(sync_timeout=5)
    send(mgr, host, type="start_game")
    rid = hc.last("time_request")["round"]
    late_c, late = new_player(mgr)
    send(mgr, late, type="join_room", code=code, name="Tarde", color=3)
    assert late_c.last("error")["code"] == "game_in_progress"
    for kind in ("add_bot", "set_color"):
        send(mgr, host, type=kind, color=3)
        assert hc.last("error")["code"] == "wrong_phase"
    send(mgr, joiner, type="leave_room")  # se va antes de contestar
    send(mgr, host, type="time_response", round=rid, t=clock.t)
    room = mgr.rooms[code]
    assert room.status == "lobby" and room.rules is None
    assert hc.last("error")["code"] == "not_enough_players"
