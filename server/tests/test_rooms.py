import asyncio

from parques_server.rooms import RoomManager
from parques_server.rules import FINISHED
from tests.conftest import new_player


def send(manager, member, **msg):
    manager.handle(member, msg)


def setup_room(manager, n=2):
    players = [new_player(manager) for _ in range(n)]
    host_c, host = players[0]
    send(manager, host, type="create_room", name="Host", color=0, max_players=4)
    code = host_c.last("room_state")["room"]["code"]
    for i, (_, m) in enumerate(players[1:], start=1):
        send(manager, m, type="join_room", code=code, name=f"P{i}", color=[0, 2, 1, 3][i])
    return code, players


def test_create_join_and_list(manager):
    code, players = setup_room(manager, 2)
    (hc, _), (jc, _) = players
    assert len(hc.last("room_state")["room"]["members"]) == 2
    assert jc.last("room_state")["room"]["code"] == code
    viewer, v = new_player(manager)
    send(manager, v, type="list_rooms")
    assert viewer.last("room_list")["rooms"][0]["code"] == code


def test_errors(manager):
    c, m = new_player(manager)
    send(manager, m, type="join_room", code="ZZZZZ", name="x")
    assert c.last("error")["code"] == "room_not_found"
    send(manager, m, type="roll")
    assert c.last("error")["code"] == "not_in_room"
    send(manager, m, type="create_room", name="  ", color=0)
    assert c.last("error")["code"] == "bad_name"
    send(manager, m, type="create_room", name="A", color=9)
    assert c.last("error")["code"] == "bad_color"
    send(manager, m, type="nope")
    assert c.last("error")["code"] == "bad_request"
    manager.handle(m, "no es dict")
    assert c.last("error")["code"] == "bad_request"


def test_color_taken_and_room_full(manager):
    code, players = setup_room(manager, 2)
    c, m = new_player(manager)
    send(manager, m, type="join_room", code=code, name="X", color=0)
    assert c.last("error")["code"] == "color_taken"
    send(manager, m, type="join_room", code=code, name="X")  # color automatico
    assert c.last("room_state")["room"]["members"][-1]["color"] in (1, 3)
    full = RoomManager()
    cc, mm = new_player(full)
    send(full, mm, type="create_room", name="A", color=0, max_players=2)
    code2 = cc.last("room_state")["room"]["code"]
    for i in (1, 2):
        c2, m2 = new_player(full)
        send(full, m2, type="join_room", code=code2, name=f"B{i}", color=i)
    assert c2.last("error")["code"] == "room_full"


def test_only_host_starts_and_needs_two(manager):
    c, host = new_player(manager)
    send(manager, host, type="create_room", name="H", color=0)
    send(manager, host, type="start_game")
    assert c.last("error")["code"] == "not_enough_players"
    code = c.last("room_state")["room"]["code"]
    jc, joiner = new_player(manager)
    send(manager, joiner, type="join_room", code=code, name="J", color=2)
    send(manager, joiner, type="start_game")
    assert jc.last("error")["code"] == "not_host"
    send(manager, host, type="start_game")
    assert c.last("game_state")["event"]["type"] == "started"
    assert c.last("room_state")["room"]["status"] == "playing"
    # ya no aparece en la lista ni se puede entrar
    xc, x = new_player(manager)
    send(manager, x, type="join_room", code=code, name="X")
    assert xc.last("error")["code"] == "game_in_progress"


def test_turn_enforcement_and_server_rolls(manager):
    code, players = setup_room(manager, 2)
    (hc, host), (jc, joiner) = players
    send(manager, host, type="start_game")
    state = hc.last("game_state")["state"]
    first = state["current_player"]
    seat_member = {0: host, 1: joiner}
    other = seat_member[1 - first]
    other_c = hc if other is host else jc
    send(manager, other, type="roll")
    assert other_c.last("error")["code"] == "not_your_turn"
    send(manager, seat_member[first], type="roll")
    ev = hc.last("game_state")["event"]
    assert ev["type"] == "rolled" and all(1 <= d <= 6 for d in ev["dice"])
    # ambos reciben el mismo estado (ignorando marca temporal exacta si difiere)
    assert hc.last("game_state")["state"] == jc.last("game_state")["state"]
    assert hc.last("game_state")["event"] == jc.last("game_state")["event"]


def play_to_end(manager, members_by_seat, room):
    steps = 0
    while room.rules.phase != "game_over" and steps < 40000:
        steps += 1
        seat = room.rules.current_player
        m = members_by_seat[seat]
        ph = room.rules.phase
        if ph in ("opening", "await_roll"):
            send(manager, m, type="roll")
        elif ph == "move":
            mv = manager.rng.choice(room.rules.legal_moves())
            send(manager, m, type="move", pawn=mv["pawn"], mask=mv["mask"])
        elif ph == "bonus":
            pawn = next(p for p in range(4) if room.rules.pawns[seat][p] != FINISHED)
            send(manager, m, type="bonus", pawn=pawn)
    return steps


def test_full_game_through_manager(manager):
    code, players = setup_room(manager, 3)
    members = [m for _, m in players]
    send(manager, members[0], type="start_game")
    room = manager.rooms[code]
    play_to_end(manager, room.seats, room)
    assert room.rules.phase == "game_over" and room.status == "finished"
    # Volver al lobby
    send(manager, members[1], type="back_to_lobby")
    assert players[1][0].last("error")["code"] == "not_host"
    send(manager, members[0], type="back_to_lobby")
    assert room.status == "lobby" and room.rules is None


async def test_disconnect_resume_within_grace():
    mgr = RoomManager(grace_seconds=5, autoplay_delay=0)
    code, players = setup_room(mgr, 2)
    (hc, host), (jc, joiner) = players
    send(mgr, host, type="start_game")
    mgr.disconnect(joiner, jc)
    assert hc.last("room_state")["room"]["members"][1]["connected"] is False
    nc, temp = new_player(mgr)
    nc.member = temp
    mgr.handle(temp, {"type": "resume", "token": joiner.token})
    assert nc.member is joiner
    assert nc.last("welcome")["resumed"] is True
    assert nc.last("game_state") is not None  # recibe el estado actual
    assert hc.last("room_state")["room"]["members"][1]["connected"] is True


async def test_grace_expiry_triggers_autoplay_and_finishes_game():
    mgr = RoomManager(grace_seconds=0.01, autoplay_delay=0.0)
    code, players = setup_room(mgr, 2)
    (hc, host), (jc, joiner) = players
    send(mgr, host, type="start_game")
    room = mgr.rooms[code]
    # El anfitrion sigue jugando; el otro se va y el servidor juega por el.
    mgr.disconnect(joiner, jc)
    await asyncio.sleep(0.05)
    assert joiner.abandoned
    for _ in range(30000):
        await asyncio.sleep(0)
        if room.rules.phase == "game_over":
            break
        seat = room.rules.current_player
        if room.seats[seat] is host:
            ph = room.rules.phase
            if ph in ("opening", "await_roll"):
                send(mgr, host, type="roll")
            elif ph == "move":
                mv = mgr.rng.choice(room.rules.legal_moves())
                send(mgr, host, type="move", pawn=mv["pawn"], mask=mv["mask"])
            elif ph == "bonus":
                pawn = next(p for p in range(4) if room.rules.pawns[seat][p] != FINISHED)
                send(mgr, host, type="bonus", pawn=pawn)
    assert room.rules.phase == "game_over"


def test_lobby_leave_transfers_host_and_closes_empty(manager):
    code, players = setup_room(manager, 2)
    (hc, host), (jc, joiner) = players
    send(manager, host, type="leave_room")
    assert hc.last("left_room")
    assert jc.last("room_state")["room"]["host_id"] == joiner.player_id
    send(manager, joiner, type="leave_room")
    assert code not in manager.rooms


def test_set_name_and_set_max_players(manager):
    code, players = setup_room(manager, 2)
    (hc, host), (jc, joiner) = players
    send(manager, joiner, type="set_name", name="Carlos")
    assert hc.last("room_state")["room"]["members"][1]["name"] == "Carlos"
    # Solo el anfitrion puede cambiar la capacidad
    send(manager, joiner, type="set_max_players", max_players=3)
    assert jc.last("error")["code"] == "not_host"
    send(manager, host, type="set_max_players", max_players=3)
    assert hc.last("room_state")["room"]["max_players"] == 3
    # No se puede bajar por debajo de los jugadores actuales
    c3, m3 = new_player(manager)
    send(manager, m3, type="join_room", code=code, name="P3", color=1)
    send(manager, host, type="set_max_players", max_players=2)
    assert hc.last("error")["code"] == "bad_request"


def test_max_rooms_and_idle_cleanup():
    mgr = RoomManager(max_rooms=1, idle_room_seconds=10.0)
    c1, m1 = new_player(mgr)
    send(mgr, m1, type="create_room", name="A", color=0)
    code = c1.last("room_state")["room"]["code"]
    c2, m2 = new_player(mgr)
    send(mgr, m2, type="create_room", name="B", color=1)
    assert c2.last("error")["code"] == "server_full"
    # Limpieza por inactividad cierra la sala y notifica al miembro conectado
    room = mgr.rooms[code]
    assert mgr.cleanup_idle_rooms(now=room.last_activity + 5.0) == 0
    assert mgr.cleanup_idle_rooms(now=room.last_activity + 15.0) == 1
    assert code not in mgr.rooms
    assert c1.last("error")["code"] == "room_closed"
    assert c1.last("left_room") is not None


def test_turn_timeout_berkeley_sync_and_kick():
    import random
    mgr = RoomManager(turn_timeout=60.0, rng=random.Random(11))
    hc, host = new_player(mgr)
    jc, joiner = new_player(mgr)
    kc, kicked = new_player(mgr)
    # Reportes de reloj (cliente 1 adelantado +2s, cliente 2 atrasado -2s -> promedio Berkeley = 0.0)
    send(mgr, host, type="clock_report", client_time=1002.0)
    assert hc.last("clock_sync")["algorithm"] == "berkeley"
    send(mgr, host, type="create_room", name="Host", color=0, max_players=4)
    code = hc.last("room_state")["room"]["code"]
    send(mgr, joiner, type="join_room", code=code, name="P1", color=2)
    send(mgr, kicked, type="join_room", code=code, name="AFK", color=1)
    # Kick en lobby
    send(mgr, joiner, type="kick", player_id=kicked.player_id)
    assert jc.last("error")["code"] == "not_host"
    send(mgr, host, type="kick", player_id=kicked.player_id)
    assert kc.last("error")["code"] == "kicked"
    assert kc.last("left_room") is not None
    assert len(hc.last("room_state")["room"]["members"]) == 2
    # Iniciar partida sincroniza relojes con algoritmo de Berkeley y fija turn_deadline a 60s
    send(mgr, host, type="start_game")
    assert hc.last("clock_sync")["algorithm"] == "berkeley"
    gs = hc.last("game_state")
    assert gs["state"]["turn_timeout"] == 60.0
    assert gs["state"]["turn_deadline"] is not None
    # Simular vencimiento de los 60s de inactividad: el servidor ejecuta la jugada sin marcar abandono
    room = mgr.rooms[code]
    seat = room.rules.current_player
    mgr._turn_timeout_step(room)
    ev = hc.last("game_state")["event"]
    assert ev["auto"] is True and ev["reason"] == "timeout" and ev["seat"] == seat
    assert room.seats[seat].abandoned is False


def test_advisor_recommendation_and_bot_service():
    import random
    from parques_server.advisor import recommend_action
    mgr = RoomManager(autoplay_delay=0.0, rng=random.Random(21))
    hc, host = new_player(mgr)
    send(mgr, host, type="create_room", name="Ana", color=0, max_players=4)
    code = hc.last("room_state")["room"]["code"]
    # Agregar dos bots a la sala
    send(mgr, host, type="add_bot")
    send(mgr, host, type="add_bot")
    rs = hc.last("room_state")["room"]
    assert len(rs["members"]) == 3
    assert sum(1 for m in rs["members"] if m["is_bot"]) == 2
    # Interactuar con los bots por chat
    send(mgr, host, type="chat", text="Hola bots, buena suerte!")
    last_chat = hc.last("chat")
    assert last_chat is not None and last_chat["is_bot"] is True and len(last_chat["text"]) > 0
    # Iniciar partida con 1 humano + 2 bots y comprobar recomendador tactico
    send(mgr, host, type="start_game")
    room = mgr.rooms[code]
    # Forzar una situacion de movimiento con captura disponible para verificar recomendador
    room.rules.phase = "move"
    room.rules.current_player = 0
    room.rules.last_roll = [4, 3]
    room.rules.dice_remaining = [True, True]
    room.rules.pawns[0] = [0, -1, -1, -1]
    # Colocar ficha rival en la casilla donde cae +4 desde salida de color 0 (cell = (3 - 4) % 96 = 95, no protegida)
    # Para color 1 (salida 27), cell 95 equivale a progress = (27 - 95) % 96 = 28
    room.rules.pawns[1] = [28, -1, -1, -1]
    rec = recommend_action(room.rules)
    assert rec is not None
    assert rec["tag"] == "CAPTURA" and rec["pawn"] == 0 and rec["mask"] == 1
    assert "carcel" in rec["reason"].lower()
    # Si el humano sale de la sala donde solo quedan bots, la partida se pausa conservando el turno
    # para permitir que el jugador vuelva y retome su asiento, y se limpia tras idle_room_seconds
    saved_turn = room.rules.current_player
    saved_phase = room.rules.phase
    send(mgr, host, type="leave_room")
    assert code in mgr.rooms
    assert room.turn_deadline is None
    assert room.rules.current_player == saved_turn and room.rules.phase == saved_phase
    assert mgr.cleanup_idle_rooms(now=room.last_activity + mgr.idle_room_seconds + 1.0) == 1
    assert code not in mgr.rooms


def test_doubles_jail_release_and_wrong_phase_self_heal():
    import random
    mgr = RoomManager(turn_timeout=60.0, rng=random.Random(7))
    hc, host = new_player(mgr)
    send(mgr, host, type="create_room", name="Felipe", color=0, max_players=4)
    code = hc.last("room_state")["room"]["code"]
    send(mgr, host, type="add_bot")
    send(mgr, host, type="start_game")
    room = mgr.rooms[code]

    # Pasar a turno del humano en carcel (await_roll)
    room.rules.phase = "await_roll"
    room.rules.current_player = 0
    room.rules.pawns[0] = [-1, -1, -1, -1]

    # El servidor saca pares [4, 4] para el humano
    mgr._do_roll(room, 0, 4, 4)
    gs = hc.last("game_state")["state"]
    assert gs["phase"] == "move"
    assert gs["current_player"] == 0
    assert any(m["kind"] == "release" and m["mask"] == 3 for m in gs["legal_moves"])

    # El humano libera su ficha 0 con mask=3 y conserva el turno para volver a lanzar
    send(mgr, host, type="move", pawn=0, mask=3)
    ev = hc.last("game_state")["event"]
    st = hc.last("game_state")["state"]
    assert ev["type"] == "moved" and ev["from"] == -1 and ev["to"] == 0
    assert st["pawns"][0][0] == 0
    assert st["phase"] == "await_roll" and st["current_player"] == 0

    # Si un cliente desincronizado envia move en await_roll, recibe error + game_state de autocuracion
    hc.inbox.clear()
    send(mgr, host, type="move", pawn=0, mask=3)
    assert hc.last("error")["code"] == "wrong_phase"
    healed = hc.last("game_state")
    assert healed is not None and healed["state"]["phase"] == "await_roll" and healed["event"] is None


def test_leave_and_rejoin_unlocks_same_turn():
    import random
    mgr = RoomManager(turn_timeout=60.0, rng=random.Random(19))
    hc, host = new_player(mgr)
    send(mgr, host, type="create_room", name="Felipe", color=0, max_players=4)
    code = hc.last("room_state")["room"]["code"]
    send(mgr, host, type="add_bot")
    send(mgr, host, type="start_game")
    room = mgr.rooms[code]

    # Asegurar que es el turno del humano (asiento 0) en await_roll
    room.rules.phase = "await_roll"
    room.rules.current_player = 0
    mgr._schedule_turn_timer(room)

    # Caso 1: El jugador sale de la partida (leave_room) y vuelve con una nueva conexion (join_room)
    send(mgr, host, type="leave_room")
    assert host.abandoned is True

    rc, returning = new_player(mgr)
    send(mgr, returning, type="list_rooms")
    listed = rc.last("room_list")["rooms"]
    assert any(r["code"] == code and r.get("reclaimable") is True for r in listed)

    send(mgr, returning, type="join_room", code=code, name="Felipe")
    assert rc.last("room_state")["you"]["seat"] == 0
    assert room.seats[0] is returning
    assert returning.abandoned is False and returning.connected is True
    assert rc.last("game_state")["event"]["type"] == "rejoined"

    # El jugador puede lanzar y mover inmediatamente en ese mismo turno desbloqueado
    mgr._do_roll(room, 0, 5, 5)
    send(mgr, returning, type="move", pawn=1, mask=3)
    assert room.rules.pawns[0][1] == 0
    assert room.rules.current_player == 0 and room.rules.phase == "await_roll"

    # Caso 2: El jugador pierde conexion, vence la gracia (abandoned=True) y reconecta con token (resume)
    mgr.disconnect(returning, rc)
    mgr._grace_expired(returning)
    assert returning.abandoned is True
    nc, temp = new_player(mgr)
    nc.member = temp
    send(mgr, temp, type="resume", token=returning.token)
    assert returning.abandoned is False and returning.connected is True
    assert nc.last("game_state")["event"]["type"] == "rejoined"
    send(mgr, returning, type="roll")
    assert nc.last("game_state")["event"]["type"] == "rolled"
