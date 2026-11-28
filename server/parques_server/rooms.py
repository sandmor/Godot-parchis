"""Logica de salas y partidas, independiente del transporte.

El servidor es la unica autoridad: valida turnos, tira los dados y aplica las
reglas. Los clientes solo envian acciones y dibujan el estado recibido.
"""
from __future__ import annotations

import asyncio
import logging
import random
import secrets
import time
from dataclasses import dataclass, field
from typing import Any, Optional, Protocol

from .advisor import BOT_PERSONAS, generate_bot_reply, recommend_action
from .rules import FINISHED, ParquesRules

log = logging.getLogger("parques")

CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"  # sin 0/O/1/I
CODE_LENGTH = 5
MAX_NAME = 20
MAX_CHAT = 140


class Client(Protocol):
    """Lo unico que el manager necesita del transporte."""

    def send(self, message: dict) -> None: ...
    def close(self) -> None: ...


class GameError(Exception):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


@dataclass(eq=False)
class Member:
    player_id: str
    token: str
    client: Optional[Client] = None
    name: str = ""
    color: int = -1
    room: Optional["Room"] = None
    connected: bool = True
    abandoned: bool = False  # abandono la partida: el servidor juega por el
    is_bot: bool = False
    grace_handle: Optional[asyncio.TimerHandle] = None
    client_clock_delta: Optional[float] = None  # client_time - server_time (Berkeley)

    def send(self, message: dict) -> None:
        if not self.is_bot and self.client is not None and self.connected:
            self.client.send(message)


@dataclass(eq=False)
class Room:
    code: str
    host_id: str
    max_players: int
    members: list[Member] = field(default_factory=list)
    status: str = "lobby"  # lobby | playing | finished
    rules: Optional[ParquesRules] = None
    seats: list[Member] = field(default_factory=list)  # asiento -> miembro
    created_at: float = field(default_factory=time.time)
    last_activity: float = field(default_factory=time.time)
    autoplay_handle: Optional[asyncio.TimerHandle] = None
    turn_handle: Optional[asyncio.TimerHandle] = None
    turn_deadline: Optional[float] = None
    clock_offset: float = 0.0  # ajuste promedio del algoritmo de Berkeley para la sala

    def alive_members(self) -> list[Member]:
        return [m for m in self.members if not m.abandoned]

    def alive_humans(self) -> list[Member]:
        return [m for m in self.members if not m.is_bot and not m.abandoned]

    def touch(self) -> None:
        self.last_activity = time.time()

    def sync_now(self) -> float:
        return time.time() + self.clock_offset


class RoomManager:
    def __init__(
        self,
        grace_seconds: float = 60.0,
        autoplay_delay: float = 1.2,
        turn_timeout: float = 60.0,
        rng: Optional[random.Random] = None,
        max_rooms: int = 500,
        idle_room_seconds: float = 1800.0,
    ) -> None:
        self.grace_seconds = grace_seconds
        self.autoplay_delay = autoplay_delay
        self.turn_timeout = turn_timeout
        self.rng = rng or random.Random()
        self.max_rooms = max_rooms
        self.idle_room_seconds = idle_room_seconds
        self.rooms: dict[str, Room] = {}
        self.sessions: dict[str, Member] = {}  # token -> miembro

    # ============================================================ sesiones
    def connect(self, client: Client) -> Member:
        member = Member(player_id=secrets.token_hex(4), token=secrets.token_urlsafe(16), client=client)
        self.sessions[member.token] = member
        member.send({
            "type": "welcome",
            "player_id": member.player_id,
            "token": member.token,
            "server_time": time.time(),
        })
        return member

    def disconnect(self, member: Member, client: Client) -> None:
        # Si ya se reanudo con otra conexion, la vieja no cuenta.
        if member.client is not client:
            return
        member.connected = False
        member.client = None
        if member.room is None:
            self.sessions.pop(member.token, None)
            return
        log.info("%s se desconecto de %s (gracia %.0fs)", member.name, member.room.code, self.grace_seconds)
        self._broadcast_room(member.room)
        try:
            loop = asyncio.get_running_loop()
            member.grace_handle = loop.call_later(self.grace_seconds, self._grace_expired, member)
        except RuntimeError:
            pass

    def _grace_expired(self, member: Member) -> None:
        member.grace_handle = None
        if member.connected:
            return
        log.info("%s no volvio: se retira", member.name)
        self._remove_member(member)

    def handle(self, member: Member, message: Any) -> None:
        """Punto de entrada: cualquier error de reglas se devuelve como `error`."""
        try:
            if not isinstance(message, dict) or not isinstance(message.get("type"), str):
                raise GameError("bad_request", "Mensaje invalido.")
            handler = getattr(self, f"_on_{message['type']}", None)
            if handler is None:
                raise GameError("bad_request", f"Tipo desconocido: {message['type']}")
            handler(member, message)
        except GameError as err:
            member.send({"type": "error", "code": err.code, "message": err.message})
            if (
                err.code in ("wrong_phase", "not_your_turn", "illegal_move")
                and member.room is not None
                and member.room.rules is not None
            ):
                member.send(self._room_message(member.room, member))
                member.send(self._game_message(member.room, None))

    # ============================================================ mensajes
    def _on_ping(self, member: Member, msg: dict) -> None:
        now = time.time()
        t = msg.get("t")
        if isinstance(t, (int, float)) and not isinstance(t, bool):
            member.client_clock_delta = float(t) - now
        sync_time = member.room.sync_now() if member.room else now
        member.send({"type": "pong", "t": t, "server_time": now, "sync_time": sync_time})

    def _on_clock_report(self, member: Member, msg: dict) -> None:
        """Reporte de reloj del cliente para sincronizacion estilo Berkeley."""
        now = time.time()
        ct = msg.get("client_time")
        if not isinstance(ct, (int, float)) or isinstance(ct, bool):
            raise GameError("bad_request", "client_time debe ser numerico.")
        member.client_clock_delta = float(ct) - now
        if member.room and member.room.status == "playing":
            sync_now = member.room.sync_now()
            adj = member.room.clock_offset - member.client_clock_delta
        else:
            sync_now = now
            adj = -member.client_clock_delta
        member.send({
            "type": "clock_sync",
            "algorithm": "berkeley",
            "server_time": now,
            "sync_time": sync_now,
            "adjustment": adj,
        })

    def _on_resume(self, member: Member, msg: dict) -> None:
        """Reanuda una sesion previa con su token (tras perder la conexion)."""
        old = self.sessions.get(str(msg.get("token", "")))
        if old is None or old is member:
            raise GameError("bad_token", "Sesion no encontrada o expirada.")
        if old.client is not None and old.client is not member.client:
            old.client.close()
        client = member.client
        self.sessions.pop(member.token, None)  # la sesion temporal ya no sirve
        old.client = client
        old.connected = True
        old.abandoned = False
        if member.client_clock_delta is not None:
            old.client_clock_delta = member.client_clock_delta
        if old.grace_handle:
            old.grace_handle.cancel()
            old.grace_handle = None
        if old.room is None:
            for r in self.rooms.values():
                if old in r.seats:
                    old.room = r
                    break
        # El cliente queda ligado a la sesion antigua: el manager lo conoce por `old`.
        if hasattr(client, "member"):
            client.member = old
        now = time.time()
        old.send({
            "type": "welcome",
            "player_id": old.player_id,
            "token": old.token,
            "resumed": True,
            "server_time": now,
        })
        if old.room:
            room = old.room
            if old not in room.members:
                room.members.append(old)
            if not any(h.player_id == room.host_id for h in room.alive_humans()):
                room.host_id = old.player_id
            room.touch()
            if room.status == "playing" and room.rules is not None:
                if room.turn_deadline is None or room.seats[room.rules.current_player] is old:
                    self._schedule_turn_timer(room)
            self._broadcast_room(room)
            if room.rules is not None:
                if old.client_clock_delta is not None:
                    old.send({
                        "type": "clock_sync",
                        "algorithm": "berkeley",
                        "server_time": now,
                        "sync_time": room.sync_now(),
                        "adjustment": room.clock_offset - old.client_clock_delta,
                    })
                seat_idx = room.seats.index(old) if old in room.seats else -1
                self._broadcast_game(room, {"type": "rejoined", "seat": seat_idx})

    def _on_sync(self, member: Member, msg: dict) -> None:
        """Sincroniza el estado autoritativo y reactiva el asiento si estaba en modo automatico."""
        room = self._require_room(member)
        was_abandoned = member.abandoned
        member.abandoned = False
        room.touch()
        if was_abandoned:
            if not any(h.player_id == room.host_id for h in room.alive_humans()):
                room.host_id = member.player_id
            if room.status == "playing" and room.rules is not None:
                if room.turn_deadline is None or room.seats[room.rules.current_player] is member:
                    self._schedule_turn_timer(room)
            self._broadcast_room(room)
            if room.rules is not None:
                seat_idx = room.seats.index(member) if member in room.seats else -1
                self._broadcast_game(room, {"type": "rejoined", "seat": seat_idx})
            return
        member.send(self._room_message(room, member))
        if room.rules is not None:
            member.send(self._game_message(room, None))

    def _on_reclaim(self, member: Member, msg: dict) -> None:
        """Permite retomar el control del asiento actual o reingresar por codigo de sala."""
        if member.room is not None:
            self._on_sync(member, msg)
        else:
            self._on_join_room(member, msg)

    def _on_list_rooms(self, member: Member, msg: dict) -> None:
        rooms: list[dict[str, Any]] = []
        for r in self.rooms.values():
            host_name = next((m.name for m in r.members if m.player_id == r.host_id), "")
            if r.status == "lobby" and len(r.members) < r.max_players:
                rooms.append({
                    "code": r.code,
                    "host_name": host_name,
                    "players": len(r.members),
                    "max_players": r.max_players,
                    "status": "lobby",
                    "reclaimable": False,
                })
            elif r.status == "playing" and r.rules is not None:
                reclaim_seats = [m for m in r.seats if not m.is_bot and (m.abandoned or not m.connected)]
                if reclaim_seats:
                    rooms.append({
                        "code": r.code,
                        "host_name": host_name or reclaim_seats[0].name,
                        "players": len(r.alive_members()),
                        "max_players": r.max_players,
                        "status": "playing",
                        "reclaimable": True,
                        "reclaim_names": [m.name for m in reclaim_seats],
                    })
        member.send({"type": "room_list", "rooms": rooms})

    def _on_create_room(self, member: Member, msg: dict) -> None:
        self._require_no_room(member)
        if len(self.rooms) >= self.max_rooms:
            raise GameError("server_full", "El servidor alcanzo el limite de salas activas.")
        name = self._clean_name(msg.get("name"))
        color = self._clean_color(msg.get("color", 0))
        max_players = msg.get("max_players", 4)
        if not isinstance(max_players, int) or isinstance(max_players, bool) or not 2 <= max_players <= 4:
            raise GameError("bad_request", "max_players debe estar entre 2 y 4.")
        room = Room(code=self._new_code(), host_id=member.player_id, max_players=max_players)
        self.rooms[room.code] = room
        member.name, member.color, member.room = name, color, room
        room.members.append(member)
        log.info("Sala %s creada por %s", room.code, name)
        self._broadcast_room(room)

    def _on_join_room(self, member: Member, msg: dict) -> None:
        req_code = str(msg.get("code", "")).strip().upper()
        if member.room is not None:
            if member.room.code == req_code:
                self._on_sync(member, msg)
                return
            self._require_no_room(member)
        room = self.rooms.get(req_code)
        if room is None:
            raise GameError("room_not_found", "No existe una sala con ese codigo.")
        if room.status == "playing" and room.rules is not None:
            reclaimable = [
                (idx, m)
                for idx, m in enumerate(room.seats)
                if not m.is_bot and (m.abandoned or not m.connected)
            ]
            if not reclaimable:
                raise GameError("game_in_progress", "La partida ya empezo.")
            name = self._clean_name(msg.get("name"))
            chosen = next(
                ((idx, m) for idx, m in reclaimable if m.name.lower() == name.lower()),
                None,
            )
            if chosen is None:
                abandoned_only = [(idx, m) for idx, m in reclaimable if m.abandoned]
                req_color = msg.get("color")
                if isinstance(req_color, int) and not isinstance(req_color, bool):
                    chosen = next(
                        ((idx, m) for idx, m in abandoned_only if m.color == req_color),
                        None,
                    )
                if chosen is None and abandoned_only:
                    chosen = abandoned_only[0]
            if chosen is None:
                raise GameError("game_in_progress", "La partida ya empezo.")
            self._reclaim_seat(room, chosen[0], chosen[1], member, name)
            return
        if room.status != "lobby":
            raise GameError("game_in_progress", "La partida ya empezo.")
        if len(room.members) >= room.max_players:
            raise GameError("room_full", "La sala esta llena.")
        name = self._clean_name(msg.get("name"))
        taken = {m.color for m in room.members}
        color = msg.get("color")
        if color is None:
            color = next(c for c in range(4) if c not in taken)
        color = self._clean_color(color)
        if color in taken:
            raise GameError("color_taken", "Ese color ya esta ocupado.")
        member.name, member.color, member.room = name, color, room
        room.members.append(member)
        room.touch()
        self._broadcast_room(room)

    def _reclaim_seat(
        self, room: Room, seat_idx: int, old_member: Member, new_member: Member, name: str
    ) -> None:
        if old_member.grace_handle:
            old_member.grace_handle.cancel()
            old_member.grace_handle = None
        if old_member.client is not None and old_member.client is not new_member.client:
            old_member.client.close()
            old_member.client = None
        self.sessions.pop(old_member.token, None)
        old_member.connected = False
        old_member.room = None

        new_member.name = name
        new_member.color = old_member.color
        new_member.room = room
        new_member.connected = True
        new_member.abandoned = False

        room.seats[seat_idx] = new_member
        if old_member in room.members:
            pos = room.members.index(old_member)
            room.members[pos] = new_member
        elif new_member not in room.members:
            room.members.append(new_member)

        if room.rules is not None and 0 <= seat_idx < len(room.rules.players):
            room.rules.players[seat_idx]["name"] = name

        if room.host_id == old_member.player_id or not any(
            h.player_id == room.host_id for h in room.alive_humans()
        ):
            room.host_id = new_member.player_id

        room.touch()
        if room.status == "playing" and room.rules is not None:
            if room.turn_deadline is None or room.rules.current_player == seat_idx:
                self._schedule_turn_timer(room)
        log.info("%s retomo el asiento %d en la sala %s", name, seat_idx, room.code)
        self._broadcast_room(room)
        if room.rules is not None:
            self._broadcast_game(room, {"type": "rejoined", "seat": seat_idx})

    def _on_set_color(self, member: Member, msg: dict) -> None:
        room = self._require_room(member, "lobby")
        color = self._clean_color(msg.get("color"))
        if any(m.color == color for m in room.members if m is not member):
            raise GameError("color_taken", "Ese color ya esta ocupado.")
        member.color = color
        room.touch()
        self._broadcast_room(room)

    def _on_set_name(self, member: Member, msg: dict) -> None:
        room = self._require_room(member, "lobby")
        name = self._clean_name(msg.get("name"))
        member.name = name
        room.touch()
        self._broadcast_room(room)

    def _on_set_max_players(self, member: Member, msg: dict) -> None:
        room = self._require_room(member, "lobby")
        if room.host_id != member.player_id:
            raise GameError("not_host", "Solo el anfitrion puede cambiar la capacidad.")
        max_players = msg.get("max_players")
        if not isinstance(max_players, int) or isinstance(max_players, bool) or not 2 <= max_players <= 4:
            raise GameError("bad_request", "max_players debe estar entre 2 y 4.")
        if max_players < len(room.members):
            raise GameError("bad_request", "La capacidad no puede ser menor que los jugadores conectados.")
        room.max_players = max_players
        room.touch()
        self._broadcast_room(room)

    def _on_add_bot(self, member: Member, msg: dict) -> None:
        """Agrega un Bot inteligente como un asiento mas de la sala (solo anfitrion en lobby)."""
        room = self._require_room(member, "lobby")
        if room.host_id != member.player_id:
            raise GameError("not_host", "Solo el anfitrion puede agregar bots.")
        if len(room.members) >= room.max_players:
            raise GameError("room_full", "La sala esta llena.")
        taken = {m.color for m in room.members}
        req_color = msg.get("color")
        if req_color is None:
            color = next(c for c in range(4) if c not in taken)
        else:
            color = self._clean_color(req_color)
            if color in taken:
                raise GameError("color_taken", "Ese color ya esta ocupado.")
        persona = BOT_PERSONAS.get(color, BOT_PERSONAS[0])
        base_name = str(persona["name"])[:MAX_NAME]
        existing_names = {m.name for m in room.members}
        bot_name = base_name
        suffix = 2
        while bot_name in existing_names:
            bot_name = f"{base_name[:MAX_NAME - 2]} {suffix}"
            suffix += 1
        bot = Member(
            player_id=f"bot_{secrets.token_hex(3)}",
            token="",
            client=None,
            name=bot_name,
            color=color,
            room=room,
            connected=True,
            abandoned=False,
            is_bot=True,
        )
        room.members.append(bot)
        room.touch()
        self._broadcast_room(room)
        greeting = self.rng.choice(persona["greetings"])
        self._broadcast_chat(room, bot, greeting)

    def _on_chat(self, member: Member, msg: dict) -> None:
        """Canal de comunicacion en sala/partida entre jugadores y Bots."""
        room = self._require_room(member)
        text = " ".join(str(msg.get("text") or "").split())
        if not text:
            return
        if len(text) > MAX_CHAT:
            text = text[:MAX_CHAT]
        room.touch()
        self._broadcast_chat(room, member, text)
        # Si hay bots en la sala, uno responde contextualmente para permitir interaccion
        bots = [m for m in room.members if m.is_bot]
        if bots and not member.is_bot:
            chosen_bot = self.rng.choice(bots)
            bot_seat = room.seats.index(chosen_bot) if (room.rules and chosen_bot in room.seats) else -1
            reply = generate_bot_reply(chosen_bot.color, bot_seat, member.name, text, room.rules, self.rng)
            try:
                loop = asyncio.get_running_loop()
                loop.call_later(0.65, self._broadcast_chat, room, chosen_bot, reply)
            except RuntimeError:
                self._broadcast_chat(room, chosen_bot, reply)

    def _broadcast_chat(self, room: Room, sender: Member, text: str) -> None:
        if room.code not in self.rooms:
            return
        payload = {
            "type": "chat",
            "sender_id": sender.player_id,
            "sender_name": sender.name,
            "color": sender.color,
            "is_bot": sender.is_bot,
            "text": text,
            "ts": time.time(),
        }
        for m in room.members:
            if m.room is room:
                m.send(payload)

    def _on_kick(self, member: Member, msg: dict) -> None:
        room = self._require_room(member, "lobby")
        if room.host_id != member.player_id:
            raise GameError("not_host", "Solo el anfitrion puede expulsar jugadores.")
        target_id = str(msg.get("player_id", "")).strip()
        if not target_id or target_id == member.player_id:
            raise GameError("bad_request", "Jugador objetivo invalido.")
        target = next((m for m in room.members if m.player_id == target_id), None)
        if target is None:
            raise GameError("player_not_found", "Ese jugador no esta en la sala.")
        if target.grace_handle:
            target.grace_handle.cancel()
            target.grace_handle = None
        room.members.remove(target)
        target.room = None
        target.name, target.color = "", -1
        if target.connected:
            target.send({"type": "error", "code": "kicked", "message": "El anfitrion te retiro de la sala."})
            target.send({"type": "left_room"})
        else:
            self.sessions.pop(target.token, None)
        room.touch()
        self._broadcast_room(room)

    def _on_leave_room(self, member: Member, msg: dict) -> None:
        self._require_room(member)
        self._remove_member(member)
        member.send({"type": "left_room"})

    def _on_start_game(self, member: Member, msg: dict) -> None:
        room = self._require_room(member, "lobby")
        if room.host_id != member.player_id:
            raise GameError("not_host", "Solo el anfitrion puede iniciar.")
        if len(room.members) < 2:
            raise GameError("not_enough_players", "Hacen falta al menos 2 jugadores.")
        rules = ParquesRules()
        entries = [{"name": m.name, "color": m.color} for m in room.members]
        if not rules.configure(entries):
            raise GameError("bad_setup", "Configuracion invalida (nombres o colores).")
        room.rules = rules
        room.seats = list(room.members)
        room.status = "playing"
        log.info("Sala %s inicia con %d jugadores", room.code, len(room.members))
        self._synchronize_room_clocks(room)
        self._schedule_turn_timer(room)
        self._broadcast_room(room)
        self._broadcast_game(room, {"type": "started"})

    def _on_roll(self, member: Member, msg: dict) -> None:
        room, seat = self._require_turn(member)
        rules = room.rules
        if rules.phase not in ("opening", "await_roll"):
            raise GameError("wrong_phase", "Ahora no se puede tirar.")
        a, b = self.rng.randint(1, 6), self.rng.randint(1, 6)
        self._do_roll(room, seat, a, b)

    def _on_move(self, member: Member, msg: dict) -> None:
        room, seat = self._require_turn(member)
        pawn, mask = msg.get("pawn"), msg.get("mask")
        if not all(isinstance(v, int) and not isinstance(v, bool) for v in (pawn, mask)):
            raise GameError("bad_request", "pawn y mask deben ser enteros.")
        self._do_move(room, seat, pawn, mask)

    def _on_bonus(self, member: Member, msg: dict) -> None:
        room, seat = self._require_turn(member)
        pawn = msg.get("pawn")
        if not isinstance(pawn, int) or isinstance(pawn, bool):
            raise GameError("bad_request", "pawn debe ser entero.")
        self._do_bonus(room, seat, pawn)

    def _on_back_to_lobby(self, member: Member, msg: dict) -> None:
        room = self._require_room(member)
        if room.host_id != member.player_id:
            raise GameError("not_host", "Solo el anfitrion puede reiniciar la sala.")
        if room.status == "lobby":
            return
        if room.rules is None or room.rules.phase != "game_over":
            raise GameError("wrong_phase", "La partida no ha terminado.")
        self._reset_to_lobby(room)

    # ============================================================ acciones de juego
    def _do_roll(self, room: Room, seat: int, a: int, b: int, auto: bool = False, reason: str = "") -> None:
        if not room.rules.roll(a, b):
            raise GameError("wrong_phase", "Tirada rechazada.")
        ev: dict[str, Any] = {"type": "rolled", "seat": seat, "dice": [a, b], "auto": auto}
        if reason:
            ev["reason"] = reason
        self._after_action(room, ev)

    def _do_move(self, room: Room, seat: int, pawn: int, mask: int, auto: bool = False, reason: str = "") -> None:
        rules = room.rules
        if rules.phase != "move":
            raise GameError("wrong_phase", "Ahora no se puede mover.")
        before = rules.pawns[seat][pawn] if 0 <= pawn < 4 else None
        if not rules.play(pawn, mask):
            raise GameError("illegal_move", "Movimiento ilegal.")
        ev: dict[str, Any] = {
            "type": "moved",
            "seat": seat,
            "pawn": pawn,
            "mask": mask,
            "from": before,
            "to": rules.pawns[seat][pawn],
            "captured": [dict(c) for c in rules.captured],
            "auto": auto,
        }
        if reason:
            ev["reason"] = reason
        self._after_action(room, ev)

    def _do_bonus(self, room: Room, seat: int, pawn: int, auto: bool = False, reason: str = "") -> None:
        if room.rules.phase != "bonus":
            raise GameError("wrong_phase", "No hay bonus disponible.")
        if not room.rules.claim_bonus(pawn):
            raise GameError("illegal_move", "Ficha invalida para el bonus.")
        ev: dict[str, Any] = {"type": "bonus", "seat": seat, "pawn": pawn, "auto": auto}
        if reason:
            ev["reason"] = reason
        self._after_action(room, ev)

    def _after_action(self, room: Room, event: dict) -> None:
        room.touch()
        self._cancel_turn_timers(room)
        if room.rules.phase == "game_over":
            room.status = "finished"
            room.turn_deadline = None
            self._broadcast_room(room)
        else:
            self._schedule_turn_timer(room)
        self._broadcast_game(room, event)

    # ============================================================ sincronizacion de relojes (Berkeley) y temporizadores
    def _synchronize_room_clocks(self, room: Room) -> None:
        """Algoritmo de Berkeley: promedia el reloj del servidor maestro (0.0) con las
        diferencias reportadas por los clientes conectados (descartando valores extremos > 300s)
        y envia a cada participante su ajuste de reloj."""
        now = time.time()
        valid_deltas = [
            m.client_clock_delta
            for m in room.members
            if m.connected and m.client_clock_delta is not None and abs(m.client_clock_delta) <= 300.0
        ]
        samples = [0.0] + valid_deltas
        room.clock_offset = sum(samples) / len(samples)
        sync_now = now + room.clock_offset
        for m in room.members:
            if not m.connected:
                continue
            delta = m.client_clock_delta if (m.client_clock_delta is not None and abs(m.client_clock_delta) <= 300.0) else 0.0
            m.send({
                "type": "clock_sync",
                "algorithm": "berkeley",
                "server_time": now,
                "sync_time": sync_now,
                "adjustment": room.clock_offset - delta,
                "participants": len(samples),
            })

    def _cancel_turn_timers(self, room: Room) -> None:
        if room.autoplay_handle is not None:
            room.autoplay_handle.cancel()
            room.autoplay_handle = None
        if room.turn_handle is not None:
            room.turn_handle.cancel()
            room.turn_handle = None

    def _schedule_turn_timer(self, room: Room) -> None:
        """Programa jugada rapida si el asiento es Bot o jugador que abandono, o temporizador
        de inactividad (turn_timeout, por defecto 60s) para jugadores humanos activos."""
        self._cancel_turn_timers(room)
        if room.status != "playing" or room.rules is None:
            room.turn_deadline = None
            return
        seat = room.rules.current_player
        current_member = room.seats[seat]
        if current_member.is_bot or current_member.abandoned:
            delay = self.autoplay_delay
            room.turn_deadline = room.sync_now() + delay
            try:
                loop = asyncio.get_running_loop()
                room.autoplay_handle = loop.call_later(delay, self._autoplay_step, room)
            except RuntimeError:
                pass
        elif self.turn_timeout > 0:
            room.turn_deadline = room.sync_now() + self.turn_timeout
            try:
                loop = asyncio.get_running_loop()
                room.turn_handle = loop.call_later(self.turn_timeout, self._turn_timeout_step, room)
            except RuntimeError:
                pass
        else:
            room.turn_deadline = None

    def _autoplay_step(self, room: Room) -> None:
        room.autoplay_handle = None
        if room.status != "playing" or room.code not in self.rooms or room.rules is None:
            return
        seat = room.rules.current_player
        member = room.seats[seat]
        if not (member.is_bot or member.abandoned):
            return
        reason = "bot" if member.is_bot else "abandoned"
        self._execute_auto_action(room, seat, reason=reason)

    def _turn_timeout_step(self, room: Room) -> None:
        room.turn_handle = None
        if room.status != "playing" or room.code not in self.rooms or room.rules is None:
            return
        seat = room.rules.current_player
        log.info("Tiempo de turno agotado en sala %s para asiento %d (%s)", room.code, seat, room.seats[seat].name)
        self._execute_auto_action(room, seat, reason="timeout")

    def _execute_auto_action(self, room: Room, seat: int, reason: str = "timeout") -> None:
        rules = room.rules
        if rules is None or rules.current_player != seat:
            return
        member = room.seats[seat]
        try:
            if rules.phase in ("opening", "await_roll"):
                self._do_roll(room, seat, self.rng.randint(1, 6), self.rng.randint(1, 6), auto=True, reason=reason)
            elif rules.phase == "move":
                rec = recommend_action(rules)
                if rec is not None:
                    self._do_move(room, seat, int(rec["pawn"]), int(rec["mask"]), auto=True, reason=reason)
                    if member.is_bot and room.rules is not None:
                        persona = BOT_PERSONAS.get(member.color, BOT_PERSONAS[0])
                        if room.rules.captured:
                            self._broadcast_chat(room, member, self.rng.choice(persona["on_capture"]))
                        elif int(rec["target"]) == FINISHED:
                            self._broadcast_chat(room, member, self.rng.choice(persona["on_goal"]))
                else:
                    moves = rules.legal_moves()
                    choice = self.rng.choice(moves)
                    self._do_move(room, seat, choice["pawn"], choice["mask"], auto=True, reason=reason)
            elif rules.phase == "bonus":
                rec = recommend_action(rules)
                pawn = int(rec["pawn"]) if rec is not None else next(p for p in range(4) if rules.pawns[seat][p] != FINISHED)
                self._do_bonus(room, seat, pawn, auto=True, reason=reason)
        except GameError:  # pragma: no cover - defensivo
            log.exception("Fallo la accion automatica (%s) en %s", reason, room.code)

    # ============================================================ salida de miembros
    def _remove_member(self, member: Member) -> None:
        """Salida voluntaria o gracia vencida."""
        room = member.room
        if member.grace_handle:
            member.grace_handle.cancel()
            member.grace_handle = None
        if room is None:
            return
        if room.status == "lobby":
            if not member.connected:
                self.sessions.pop(member.token, None)
            room.members.remove(member)
            member.room = None
            member.name, member.color = "", -1
        else:
            # En partida el asiento se conserva y el servidor juega por el (o pausa si no quedan humanos activos).
            member.abandoned = True
            if member.connected:
                member.room = None  # quien se va a proposito queda libre para reingresar cuando quiera
        if not room.alive_humans():
            if room.status != "playing":
                self._close_room(room)
                return
            # Pausar temporizadores conservando el turno exacto para que el jugador pueda volver y retomar
            self._cancel_turn_timers(room)
            room.turn_deadline = None
            room.touch()
            self._broadcast_room(room)
            return
        if room.host_id == member.player_id:
            room.host_id = room.alive_humans()[0].player_id
        self._broadcast_room(room)
        if room.status == "playing" and room.rules is not None:
            seat = room.rules.current_player
            if room.seats[seat] is member:
                self._schedule_turn_timer(room)

    def _close_room(self, room: Room) -> None:
        self._cancel_turn_timers(room)
        room.turn_deadline = None
        for m in room.members:
            if m.grace_handle:
                m.grace_handle.cancel()
            if m.room is room:
                m.room = None
            if not m.connected:
                self.sessions.pop(m.token, None)
        self.rooms.pop(room.code, None)
        log.info("Sala %s cerrada", room.code)

    def _reset_to_lobby(self, room: Room) -> None:
        self._cancel_turn_timers(room)
        room.turn_deadline = None
        # Quita a los humanos que abandonaron o siguen desconectados (conserva bots de la sala), y vuelve al lobby.
        for m in list(room.members):
            if not m.is_bot and (m.abandoned or not m.connected):
                room.members.remove(m)
                if m.room is room:
                    m.room = None
                if not m.connected:
                    self.sessions.pop(m.token, None)
        room.rules, room.seats, room.status = None, [], "lobby"
        humans = [m for m in room.members if not m.is_bot]
        if not humans:
            self._close_room(room)
            return
        if room.host_id not in {m.player_id for m in humans}:
            room.host_id = humans[0].player_id
        room.touch()
        self._broadcast_room(room)

    def cleanup_idle_rooms(self, now: Optional[float] = None) -> int:
        """Cierra salas inactivas en lobby, finalizadas o en pausa sin humanos activos."""
        if self.idle_room_seconds <= 0:
            return 0
        current = time.time() if now is None else now
        expired = [
            r for r in self.rooms.values()
            if (
                r.status in ("lobby", "finished")
                or (r.status == "playing" and not r.alive_humans())
            )
            and (current - r.last_activity) >= self.idle_room_seconds
        ]
        for room in expired:
            for m in list(room.members):
                if m.connected and m.room is room:
                    m.send({"type": "error", "code": "room_closed", "message": "Sala cerrada por inactividad."})
                    m.send({"type": "left_room"})
            self._close_room(room)
        return len(expired)

    # ============================================================ difusion
    def _room_message(self, room: Room, member: Member) -> dict:
        seat_of = {id(m): i for i, m in enumerate(room.seats)} if room.rules else {}
        return {
            "type": "room_state",
            "room": {
                "code": room.code,
                "status": room.status,
                "host_id": room.host_id,
                "max_players": room.max_players,
                "members": [
                    {
                        "player_id": m.player_id,
                        "name": m.name,
                        "color": m.color,
                        "connected": m.connected,
                        "abandoned": m.abandoned,
                        "is_bot": m.is_bot,
                        "seat": seat_of.get(id(m)),
                    }
                    for m in room.members
                ],
            },
            "you": {"player_id": member.player_id, "seat": seat_of.get(id(member))},
        }

    def _broadcast_room(self, room: Room) -> None:
        for m in room.members:
            if m.room is room:
                m.send(self._room_message(room, m))

    def _game_message(self, room: Room, event: Optional[dict]) -> dict:
        snap = room.rules.snapshot()
        snap["turn_deadline"] = room.turn_deadline
        snap["turn_timeout"] = self.turn_timeout
        snap["recommendation"] = recommend_action(room.rules)
        return {
            "type": "game_state",
            "state": snap,
            "event": event,
            "server_time": time.time(),
            "sync_time": room.sync_now(),
        }

    def _broadcast_game(self, room: Room, event: Optional[dict]) -> None:
        message = self._game_message(room, event)
        for m in room.members:
            if m.room is room:
                m.send(message)

    # ============================================================ utilidades
    def _require_no_room(self, member: Member) -> None:
        if member.room is not None:
            raise GameError("already_in_room", "Ya estas en una sala.")

    def _require_room(self, member: Member, status: Optional[str] = None) -> Room:
        room = member.room
        if room is None:
            raise GameError("not_in_room", "No estas en una sala.")
        if status and room.status != status:
            raise GameError("wrong_phase", "Accion no valida en este estado de la sala.")
        return room

    def _require_turn(self, member: Member) -> tuple[Room, int]:
        room = self._require_room(member)
        if room.status != "playing":
            raise GameError("wrong_phase", "No hay partida en curso.")
        seat = room.seats.index(member)
        if room.rules.current_player != seat:
            raise GameError("not_your_turn", "No es tu turno.")
        if member.abandoned:
            member.abandoned = False
            self._broadcast_room(room)
        return room, seat

    @staticmethod
    def _member(room: Room, player_id: str) -> Member:
        return next(m for m in room.members if m.player_id == player_id)

    @staticmethod
    def _clean_name(raw: Any) -> str:
        name = " ".join(str(raw or "").split())
        if not name or len(name) > MAX_NAME:
            raise GameError("bad_name", f"El nombre debe tener entre 1 y {MAX_NAME} caracteres.")
        return name

    @staticmethod
    def _clean_color(raw: Any) -> int:
        if not isinstance(raw, int) or isinstance(raw, bool) or not 0 <= raw <= 3:
            raise GameError("bad_color", "El color debe ser un entero de 0 a 3.")
        return raw

    def _new_code(self) -> str:
        while True:
            code = "".join(secrets.choice(CODE_ALPHABET) for _ in range(CODE_LENGTH))
            if code not in self.rooms:
                return code
