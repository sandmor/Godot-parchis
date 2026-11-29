import random

import pytest

from parques_server.db import Database
from parques_server.rooms import RoomManager
from parques_server.rules import FINISHED
from tests.conftest import new_player, quick_throw
from tests.test_rooms import send


@pytest.fixture
def db():
    d = Database(":memory:")
    yield d
    d.close()


@pytest.fixture
def mgr(db):
    return RoomManager(grace_seconds=0.05, autoplay_delay=0.0, rng=random.Random(2),
                       dice_roller=quick_throw, db=db, require_auth=True)


def login_as(mgr, name, password="secret1"):
    client, member = new_player(mgr)
    send(mgr, member, type="register", username=name, password=password)
    assert client.last("auth_ok"), client.inbox
    return client, member


def test_register_login_and_errors(mgr):
    c, m = new_player(mgr)
    assert c.inbox[0]["auth_required"] is True
    send(mgr, m, type="register", username="ab", password="secret1")
    assert c.last("error")["code"] == "bad_username"
    send(mgr, m, type="register", username="Ana", password="123")
    assert c.last("error")["code"] == "bad_password"
    send(mgr, m, type="register", username="Ana", password="secret1")
    assert c.last("auth_ok")["user"]["username"] == "Ana"
    c2, m2 = new_player(mgr)
    send(mgr, m2, type="register", username="ana", password="otra123")  # mayusculas no cuentan
    assert c2.last("error")["code"] == "username_taken"
    send(mgr, m2, type="login", username="Ana", password="wrong!!")
    assert c2.last("error")["code"] == "bad_credentials"
    send(mgr, m2, type="login", username="nadie", password="secret1")
    assert c2.last("error")["code"] == "bad_credentials"  # no revela si existe
    send(mgr, m2, type="login", username="Ana", password="secret1")
    assert c2.last("error")["code"] == "already_logged_in"  # la cuenta esta en uso


def test_password_is_not_stored_in_clear(db):
    db.register("Beto", "supersecret")
    row = db._conn.execute("SELECT salt, hash FROM users").fetchone()
    assert b"supersecret" not in row["hash"] and len(row["salt"]) == 16
    assert db.login("Beto", "supersecret")["username"] == "Beto"


def test_too_many_failures_closes_connection(mgr):
    login_as(mgr, "Cami")
    c, m = new_player(mgr)
    for _ in range(5):
        send(mgr, m, type="login", username="Cami", password="mala-clave")
    assert c.closed
    send(mgr, m, type="login", username="Cami", password="secret1")
    assert c.last("error")["code"] == "too_many_attempts"


def test_rooms_require_an_account_and_use_its_username(mgr):
    c, m = new_player(mgr)
    send(mgr, m, type="create_room", name="Invitado", color=0)
    assert c.last("error")["code"] == "auth_required"
    hc, host = login_as(mgr, "Host")
    send(mgr, host, type="create_room", name="Otro nombre", color=0)
    members = hc.last("room_state")["room"]["members"]
    assert members[0]["name"] == "Host"  # el nombre sale de la cuenta


def test_guests_allowed_when_not_required(db):
    mgr = RoomManager(db=db, dice_roller=quick_throw)
    c, m = new_player(mgr)
    send(mgr, m, type="create_room", name="Invitado", color=0)
    assert c.last("room_state")["room"]["members"][0]["name"] == "Invitado"


def test_host_decides_whether_guests_are_allowed(db):
    mgr = RoomManager(db=db, dice_roller=quick_throw, require_auth=False)
    # 1) Si el anfitrion NO tiene cuenta (invitado), allow_guests se activa automaticamente y no puede desactivarse
    gc, guest_host = new_player(mgr)
    send(mgr, guest_host, type="create_room", name="HostInvitado", color=0, allow_guests=False)
    room_info = gc.last("room_state")["room"]
    assert room_info["allow_guests"] is True
    send(mgr, guest_host, type="set_allow_guests", allow_guests=False)
    assert gc.last("error")["code"] == "auth_required"
    assert mgr.rooms[room_info["code"]].allow_guests is True

    # 2) Si el anfitrion SI tiene cuenta, puede bloquear invitados o permitirlos
    hc, reg_host = login_as(mgr, "Capitan")
    send(mgr, reg_host, type="create_room", color=0, allow_guests=False)
    code = hc.last("room_state")["room"]["code"]
    assert hc.last("room_state")["room"]["allow_guests"] is False

    g2c, guest_joiner = new_player(mgr)
    send(mgr, guest_joiner, type="join_room", code=code, name="Visitante")
    assert g2c.last("error")["code"] == "auth_required"

    # Otro jugador con cuenta si puede entrar
    r2c, reg_joiner = login_as(mgr, "Piloto")
    send(mgr, reg_joiner, type="join_room", code=code)
    assert len(hc.last("room_state")["room"]["members"]) == 2

    # Si el anfitrion con cuenta habilita invitados, el invitado ya puede entrar
    send(mgr, reg_host, type="set_allow_guests", allow_guests=True)
    assert hc.last("room_state")["room"]["allow_guests"] is True
    send(mgr, guest_joiner, type="join_room", code=code, name="Visitante")
    assert len(hc.last("room_state")["room"]["members"]) == 3


def play_to_the_end(mgr, code, players):
    room = mgr.rooms[code]
    for _ in range(20000):
        if room.rules.phase == "game_over":
            return
        member = room.seats[room.rules.current_player]
        ph = room.rules.phase
        if ph in ("opening", "await_roll"):
            send(mgr, member, type="roll")
        elif ph == "move":
            mv = mgr.rng.choice(room.rules.legal_moves())
            send(mgr, member, type="move", pawn=mv["pawn"], mask=mv["mask"])
        elif ph == "bonus":
            seat = room.rules.current_player
            pawn = next(p for p in range(4) if room.rules.pawns[seat][p] != FINISHED)
            send(mgr, member, type="bonus", pawn=pawn)
    raise AssertionError("la partida no termino")


def make_match(mgr, names):
    players = [login_as(mgr, n) for n in names]
    (hc, host) = players[0]
    send(mgr, host, type="create_room", color=0, max_players=4)
    code = hc.last("room_state")["room"]["code"]
    for i, (_, m) in enumerate(players[1:], start=1):
        send(mgr, m, type="join_room", code=code, color=[0, 2, 1, 3][i])
    send(mgr, host, type="start_game")
    play_to_the_end(mgr, code, players)
    return code, players


def test_finished_match_is_recorded_and_queried(mgr, db):
    code, players = make_match(mgr, ["Ana", "Beto"])
    winner_seat = mgr.rooms[code].rules.winner
    winner = mgr.rooms[code].seats[winner_seat].username
    loser = "Beto" if winner == "Ana" else "Ana"
    (ac, am), (bc, bm) = players

    send(mgr, am, type="stats")
    stats = ac.last("stats")["stats"]
    assert stats["username"] == "Ana" and stats["games"] == 1
    assert stats["wins"] == (1 if winner == "Ana" else 0)
    assert stats["recent"][0]["winner"] == winner and stats["recent"][0]["players"] == 2

    send(mgr, bm, type="leaderboard")
    board = bc.last("leaderboard")["players"]
    assert board[0]["username"] == winner and board[0]["wins"] == 1
    assert {p["username"] for p in board} == {"Ana", "Beto"}

    send(mgr, bm, type="stats", username=loser)
    assert bc.last("stats")["stats"]["wins"] == 0
    send(mgr, bm, type="stats", username="fantasma")
    assert bc.last("error")["code"] == "unknown_user"


def test_match_is_recorded_once_even_if_room_resets(mgr, db):
    code, players = make_match(mgr, ["Ana", "Beto"])
    assert db._conn.execute("SELECT COUNT(*) FROM matches").fetchone()[0] == 1
    send(mgr, players[0][1], type="back_to_lobby")
    assert db._conn.execute("SELECT COUNT(*) FROM matches").fetchone()[0] == 1


def test_win_probability_estimator(db):
    a = db.register("Ana", "secret1")["user_id"]
    b = db.register("Beto", "secret1")["user_id"]

    def match(winner):
        db.record_match("X", 0, [
            {"seat": 0, "user_id": a, "name": "Ana", "color": 0, "finished_pawns": 4 if winner == a else 1, "won": winner == a},
            {"seat": 1, "user_id": b, "name": "Beto", "color": 1, "finished_pawns": 4 if winner == b else 1, "won": winner == b},
        ])

    fresh = db.win_probability("Ana")
    assert fresh["games"] == 0 and fresh["probability"] == 0.25  # sin datos: 1/4 (mesa por defecto)
    for _ in range(8):
        match(a)
    two = db.win_probability("Ana")
    assert two["table_size"] == 2 and two["probability"] == round((8 + 2) / (8 + 4), 4)
    assert db.win_probability("Beto")["probability"] < 0.25
    assert db.win_probability("Ana", opponents=3)["chance_baseline"] == 0.25
    assert db.win_probability("nadie") is None


def test_queries_without_database():
    mgr = RoomManager(dice_roller=quick_throw)
    c, m = new_player(mgr)
    send(mgr, m, type="leaderboard")
    assert c.last("error")["code"] == "no_database"


async def test_accounts_work_through_the_thread_pool(db):
    from concurrent.futures import ThreadPoolExecutor

    with ThreadPoolExecutor(max_workers=2) as pool:
        mgr = RoomManager(db=db, executor=pool, dice_roller=quick_throw, require_auth=True)
        c, m = new_player(mgr)
        send(mgr, m, type="register", username="Hilo", password="secret1")
        assert c.last("auth_ok") is None  # aun se esta calculando el hash en otro hilo
        await mgr.settle()
        assert c.last("auth_ok")["user"]["username"] == "Hilo"


def test_abandoning_counts_as_a_loss_for_the_estimate(db):
    a = db.register("Ana", "secret1")["user_id"]
    db.record_match("X", 0, [
        {"seat": 0, "user_id": a, "name": "Ana", "color": 0, "finished_pawns": 0, "won": False, "abandoned": True},
        {"seat": 1, "user_id": None, "name": "Bot", "color": 1, "is_bot": True, "finished_pawns": 4, "won": True},
    ])
    estimate = db.win_probability("Ana")
    assert estimate["games"] == 1 and estimate["probability"] < 0.5  # no se protege la tasa abandonando
