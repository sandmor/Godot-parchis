"""Logica de salas y partidas, independiente del transporte.

El servidor es la unica autoridad: valida turnos, tira los dados y aplica las
reglas. Los clientes solo envian acciones y dibujan el estado recibido.
"""
from __future__ import annotations

import asyncio
import logging
import random
import re
import secrets
import time
from concurrent.futures import Executor
from dataclasses import dataclass, field
from typing import Any, Callable, Optional, Protocol

from .db import AuthError, Database
from .dice_sim import Throw, simulate_throw
from . import strategy, timesync
from .rules import FINISHED, ParquesRules

log = logging.getLogger("parques")

CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"  # sin 0/O/1/I
CODE_LENGTH = 5
MAX_NAME = 20
MAX_CHAT = 200
BOT_NAMES = ("Bot Alfa", "Bot Beta", "Bot Gamma")
BOT_LINES = {
    "start": ("¡Que gane el mejor! Buena suerte a todos.", "Listo para jugar. ¡Que ruede el dado!"),
    "captured": ("¡Ay! Eso dolió.", "Muy bien jugado... la próxima me la cobro.", "¡Me mandaste a la cárcel!"),
    "capture": ("¡A la cárcel!", "Lo siento, nada personal.", "Una menos para ti."),
    "goal": ("¡Una ficha en la meta!",),
    "win": ("¡Gané! Buena partida a todos.", "¡Meta! Gracias por jugar."),
    "lose": ("¡Bien jugado, {name}!", "Felicitaciones, {name}. Revancha cuando quieras."),
    "hello": ("¡Hola! Que sea una buena partida.", "¡Buenas! Estoy listo."),
    "luck": ("¡Igualmente, suerte!", "Gracias, la voy a necesitar."),
    "name": ("Aquí estoy. Juego en serio, aunque sea un bot.", "¿Me llamaban? Mi estrategia es secreta."),
}
HELLO_RE = re.compile(r"\b(hola|buenas|hello|hi|hey)\b", re.I)
LUCK_RE = re.compile(r"\b(suerte|gl|good luck)\b", re.I)
ROLL_RESULT_HOLD = 0.6  # pausa tras caer los dados, igual que el cliente
START_LEAD = 1.0  # segundos entre `started` y el inicio sincronizado
PLAY_LEAD = 0.3  # segundos entre `rolled` y el inicio sincronizado de la reproduccion
MAX_AUTH_FAILURES = 5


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
    user_id: Optional[int] = None  # cuenta con la que inicio sesion
    username: str = ""
    auth_failures: int = 0
    is_bot: bool = False  # asiento controlado por el servidor
    grace_handle: Optional[asyncio.TimerHandle] = None

    def send(self, message: dict) -> None:
        if self.client is not None and self.connected:
            self.client.send(message)


@dataclass(eq=False)
class SyncRound:
    """Una ronda de Berkeley en curso."""

    id: int
    sent: dict[int, float] = field(default_factory=dict)  # id(miembro) -> hora de envio
    members: dict[int, "Member"] = field(default_factory=dict)
    samples: dict[int, timesync.Sample] = field(default_factory=dict)
    handle: Optional[asyncio.TimerHandle] = None
    then: Callable[[], None] = lambda: None  # empezar la partida


@dataclass(eq=False)
class Room:
    code: str
    host_id: str
    max_players: int
    allow_guests: bool = True
    members: list[Member] = field(default_factory=list)
    status: str = "lobby"  # lobby | playing | finished
    rules: Optional[ParquesRules] = None
    seats: list[Member] = field(default_factory=list)  # asiento -> miembro
    created_at: float = field(default_factory=time.time)
    last_activity: float = field(default_factory=time.time)
    autoplay_handle: Optional[asyncio.TimerHandle] = None
    turn_handle: Optional[asyncio.TimerHandle] = None
    turn_deadline: Optional[float] = None
    clock_offset: float = 0.0  # hora de la sala = reloj del servidor + este valor (Berkeley)
    sync: Optional["SyncRound"] = None
    started_at: float = 0.0
    turns: int = 0
    recorded: bool = False
    rolling: bool = False  # hay una tirada simulandose (los dados en el aire)
    hold_until: float = 0.0  # time.monotonic() hasta el que los clientes animan la ultima tirada

    def alive_members(self) -> list[Member]:
        return [m for m in self.members if not m.abandoned and not m.is_bot]

    def touch(self) -> None:
        self.last_activity = time.time()


class RoomManager:
    def __init__(
        self,
        grace_seconds: float = 60.0,
        autoplay_delay: float = 1.2,
        turn_timeout: float = 60.0,
        rng: Optional[random.Random] = None,
        executor: Optional[Executor] = None,
        dice_roller: Callable[[random.Random], Throw] = simulate_throw,
        db: Optional[Database] = None,
        require_auth: bool = False,
        sync_timeout: float = 0.0,
        clock: Callable[[], float] = time.time,
        hold_factor: float = 1.0,
        max_rooms: int = 500,
        idle_room_seconds: float = 1800.0,
    ) -> None:
        self.grace_seconds = grace_seconds
        self.autoplay_delay = autoplay_delay
        self.turn_timeout = turn_timeout
        self.rng = rng or random.Random()
        # Con `executor` las tareas pesadas (simulacion de dados) corren en hilos
        # y no bloquean el bucle de red. Sin el, se ejecutan en linea (tests).
        self.executor = executor
        self.dice_roller = dice_roller
        self.db = db
        self.hold_factor = hold_factor  # escala la espera de la animacion de dados (0 = no esperar)
        self.sync_timeout = sync_timeout  # 0 desactiva la sincronizacion de relojes
        self.clock = clock
        self._sync_ids = 0
        self.require_auth = require_auth  # sin cuenta no se puede crear ni unirse a salas (global)
        self.max_rooms = max_rooms
        self.idle_room_seconds = idle_room_seconds
        self._tasks: set[asyncio.Future] = set()
        self.rooms: dict[str, Room] = {}
        self.sessions: dict[str, Member] = {}  # token -> miembro

    # ============================================================ sesiones
    def connect(self, client: Client) -> Member:
        member = Member(player_id=secrets.token_hex(4), token=secrets.token_urlsafe(16), client=client)
        self.sessions[member.token] = member
        member.send({"type": "welcome", "player_id": member.player_id, "token": member.token,
                     "auth_required": self.require_auth, "accounts": self.db is not None})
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
            # El parser JSON de Godot entrega todos los numeros como float: 2.0 vale como 2.
            message = {k: int(v) if isinstance(v, float) and v.is_integer() else v for k, v in message.items()}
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
        member.send({"type": "pong", "t": msg.get("t")})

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
        old.send({"type": "welcome", "player_id": old.player_id, "token": old.token, "resumed": True,
                  "auth_required": self.require_auth, "accounts": self.db is not None,
                  "user": {"user_id": old.user_id, "username": old.username} if old.user_id is not None else None})
        if old.room:
            room = old.room
            if old not in room.members:
                room.members.append(old)
            if not any(h.player_id == room.host_id for h in room.alive_members()):
                room.host_id = old.player_id
            room.touch()
            if room.status == "playing" and room.rules is not None:
                if room.turn_deadline is None or room.seats[room.rules.current_player] is old:
                    self._schedule_turn_timer(room)
            self._broadcast_room(room)
            if room.rules is not None:
                seat_idx = room.seats.index(old) if old in room.seats else -1
                self._broadcast_game(room, {"type": "rejoined", "seat": seat_idx})

    def _on_sync(self, member: Member, msg: dict) -> None:
        """Sincroniza el estado autoritativo y reactiva el asiento si estaba en modo automatico."""
        room = self._require_room(member)
        was_abandoned = member.abandoned
        member.abandoned = False
        room.touch()
        if was_abandoned:
            if not any(h.player_id == room.host_id for h in room.alive_members()):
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
        """Retoma el control del asiento actual o reingresa por codigo de sala."""
        if member.room is not None:
            self._on_sync(member, msg)
        else:
            self._on_join_room(member, msg)

    # ============================================================ recomendacion, bots y chat
    def _on_recommend(self, member: Member, msg: dict) -> None:
        """La mejor jugada ahora (con valores de dados actuales) y por que."""
        room, seat = self._require_turn(member)
        if room.rules.phase not in ("move", "bonus"):
            raise GameError("wrong_phase", "No hay jugada que recomendar ahora.")
        lang = msg.get("lang", "es")
        member.send(strategy.recommend(room.rules, lang if lang in ("es", "en") else "es"))

    def _on_add_bot(self, member: Member, msg: dict) -> None:
        room = self._require_open_lobby(member)
        if room.host_id != member.player_id:
            raise GameError("not_host", "Solo el anfitrion puede agregar bots.")
        if len(room.members) >= room.max_players:
            raise GameError("room_full", "La sala esta llena.")
        taken = {m.color for m in room.members}
        color = msg.get("color")
        color = next(c for c in range(4) if c not in taken) if color is None else self._clean_color(color)
        if color in taken:
            raise GameError("color_taken", "Ese color ya esta ocupado.")
        used = {m.name for m in room.members}
        name = next((n for n in BOT_NAMES if n not in used), f"Bot {len(room.members) + 1}")
        bot = Member(player_id=secrets.token_hex(4), token="", name=name, color=color, room=room, is_bot=True)
        room.members.append(bot)
        self._broadcast_room(room)

    def _on_remove_bot(self, member: Member, msg: dict) -> None:
        room = self._require_open_lobby(member)
        if room.host_id != member.player_id:
            raise GameError("not_host", "Solo el anfitrion puede quitar bots.")
        bot = next((m for m in room.members if m.is_bot and m.player_id == msg.get("player_id")), None)
        if bot is None:
            raise GameError("bad_request", "Ese bot no existe.")
        room.members.remove(bot)
        bot.room = None
        self._broadcast_room(room)

    def _on_chat(self, member: Member, msg: dict) -> None:
        room = self._require_room(member)
        text = " ".join(str(msg.get("text", "")).split())[:MAX_CHAT]
        if not text:
            raise GameError("bad_request", "Mensaje vacio.")
        self._say(room, member, text)
        # Los bots responden a saludos y deseos de suerte.
        for bot in [m for m in room.members if m.is_bot]:
            if HELLO_RE.search(text):
                self._bot_say(room, bot, "hello")
            elif LUCK_RE.search(text):
                self._bot_say(room, bot, "luck")
            elif bot.name.lower() in text.lower():
                self._bot_say(room, bot, "name")

    def _say(self, room: Room, sender: Member, text: str) -> None:
        message = {
            "type": "chat",
            "from": {
                "player_id": sender.player_id,
                "name": sender.name,
                "bot": sender.is_bot,
                "color": sender.color,
            },
            "text": text,
        }
        for m in room.members:
            if m.room is room:
                m.send(message)

    def _bot_say(self, room: Room, bot: Member, kind: str, **fmt: Any) -> None:
        self._say(room, bot, self.rng.choice(BOT_LINES[kind]).format(**fmt))

    def _bot_react(self, room: Room, event: dict) -> None:
        """Comentarios de los bots sobre lo que pasa en la partida."""
        bots = [m for m in room.members if m.is_bot]
        if not bots:
            return
        kind = event.get("type")
        if kind == "started":
            self._bot_say(room, bots[0], "start")
        elif kind == "moved":
            actor = room.seats[event["seat"]]
            if actor.is_bot and event["captured"]:
                self._bot_say(room, actor, "capture")
            elif actor.is_bot and event["to"] == FINISHED:
                self._bot_say(room, actor, "goal")
            for victim in event["captured"]:
                seat = room.seats[victim["player"]]
                if seat.is_bot:
                    self._bot_say(room, seat, "captured")
        if room.rules.phase == "game_over":
            winner = room.seats[room.rules.winner]
            if winner.is_bot:
                self._bot_say(room, winner, "win")
            else:
                self._bot_say(room, bots[0], "lose", name=winner.name)

    # ============================================================ cuentas y estadisticas
    def _require_db(self) -> Database:
        if self.db is None:
            raise GameError("no_database", "Este servidor no tiene base de datos de usuarios.")
        return self.db

    def _on_register(self, member: Member, msg: dict) -> None:
        self._auth(member, msg, register=True)

    def _on_login(self, member: Member, msg: dict) -> None:
        self._auth(member, msg, register=False)

    def _auth(self, member: Member, msg: dict, register: bool) -> None:
        db = self._require_db()
        if member.room is not None:
            raise GameError("already_in_room", "No puedes cambiar de cuenta dentro de una sala.")
        if member.user_id is not None:
            raise GameError("already_logged_in", "Ya iniciaste sesion.")
        if member.auth_failures >= MAX_AUTH_FAILURES:
            raise GameError("too_many_attempts", "Demasiados intentos; reconecta.")
        username, password = msg.get("username"), msg.get("password")
        if not isinstance(username, str) or not isinstance(password, str):
            raise GameError("bad_request", "username y password deben ser texto.")
        action = db.register if register else db.login

        def done(user: dict) -> None:
            if any(m.user_id == user["user_id"] and m.connected for m in self.sessions.values() if m is not member):
                member.send({"type": "error", "code": "already_logged_in", "message": "Esa cuenta ya esta en uso."})
                return
            member.user_id, member.username = user["user_id"], user["username"]
            member.auth_failures = 0
            member.send({"type": "auth_ok", "user": {"user_id": user["user_id"], "username": user["username"]},
                         "registered": register})

        def failed(exc: Exception) -> None:
            if isinstance(exc, AuthError):
                member.auth_failures += 1
                member.send({"type": "error", "code": exc.code, "message": exc.message})
                if member.auth_failures >= MAX_AUTH_FAILURES and member.client is not None:
                    member.client.close()
            else:  # p. ej. la base de datos no responde
                log.error("Error de autenticacion", exc_info=exc)
                member.send({"type": "error", "code": "server_error", "message": "Error interno."})

        self._offload(lambda: action(username, password), done, failed)

    def _query(self, member: Member, reply: str, work: Callable[[Database], Optional[dict]]) -> None:
        """Consulta en un hilo; `work` devuelve None si el usuario no existe."""
        db = self._require_db()

        def done(result: Optional[dict]) -> None:
            if result is None:
                member.send({"type": "error", "code": "unknown_user", "message": "No existe ese usuario."})
            else:
                member.send({"type": reply, **result})

        self._offload(lambda: work(db), done,
                      lambda exc: member.send({"type": "error", "code": "server_error", "message": "Error interno."}))

    def _target_user(self, member: Member, msg: dict) -> str:
        name = msg.get("username", member.username)
        if not isinstance(name, str) or not name:
            raise GameError("auth_required", "Inicia sesion o indica un usuario.")
        return name

    def _on_stats(self, member: Member, msg: dict) -> None:
        """Estadisticas y ultimas partidas de un usuario (por defecto, el propio)."""
        name = self._target_user(member, msg)
        limit = msg.get("limit", 10)
        if not isinstance(limit, int) or isinstance(limit, bool) or not 1 <= limit <= 50:
            raise GameError("bad_request", "limit debe estar entre 1 y 50.")

        def work(db: Database) -> Optional[dict]:
            stats = db.user_stats(name, limit)
            return None if stats is None else {"stats": stats}

        self._query(member, "stats", work)

    def _on_leaderboard(self, member: Member, msg: dict) -> None:
        """Los jugadores que mas partidas han ganado."""
        limit = msg.get("limit", 10)
        if not isinstance(limit, int) or isinstance(limit, bool) or not 1 <= limit <= 50:
            raise GameError("bad_request", "limit debe estar entre 1 y 50.")
        self._query(member, "leaderboard", lambda db: {"players": db.leaderboard(limit)})

    def _on_win_probability(self, member: Member, msg: dict) -> None:
        """Probabilidad estimada de que un jugador gane su proxima partida."""
        name = self._target_user(member, msg)
        opponents = msg.get("opponents")
        if opponents is not None and (not isinstance(opponents, int) or isinstance(opponents, bool) or not 1 <= opponents <= 3):
            raise GameError("bad_request", "opponents debe estar entre 1 y 3.")

        def work(db: Database) -> Optional[dict]:
            result = db.win_probability(name, opponents)
            return None if result is None else {"estimate": result}

        self._query(member, "win_probability", work)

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
                    "allow_guests": r.allow_guests,
                    "status": "lobby",
                    "reclaimable": False,
                })
            elif r.status == "playing" and r.rules is not None:
                reclaim_seats = [
                    m for m in r.seats
                    if not m.is_bot and (m.abandoned or not m.connected)
                    and (r.allow_guests or member.user_id is not None)
                ]
                if reclaim_seats:
                    rooms.append({
                        "code": r.code,
                        "host_name": host_name or reclaim_seats[0].name,
                        "players": len(r.alive_members()) + sum(1 for m in r.members if m.is_bot),
                        "max_players": r.max_players,
                        "allow_guests": r.allow_guests,
                        "status": "playing",
                        "reclaimable": True,
                        "reclaim_names": [m.name for m in reclaim_seats],
                    })
        member.send({"type": "room_list", "rooms": rooms})

    def _on_create_room(self, member: Member, msg: dict) -> None:
        self._require_no_room(member)
        if len(self.rooms) >= self.max_rooms:
            raise GameError("server_full", "El servidor alcanzo el limite de salas activas.")
        name = self._identity(member, msg)
        color = self._clean_color(msg.get("color", 0))
        max_players = msg.get("max_players", 4)
        if not isinstance(max_players, int) or isinstance(max_players, bool) or not 2 <= max_players <= 4:
            raise GameError("bad_request", "max_players debe estar entre 2 y 4.")
        # Si el anfitrion no tiene cuenta (es invitado), allow_guests queda activo automaticamente.
        if member.user_id is None:
            allow_guests = True
        else:
            raw_allow = msg.get("allow_guests", True)
            if not isinstance(raw_allow, bool):
                raise GameError("bad_request", "allow_guests debe ser booleano.")
            allow_guests = raw_allow
        room = Room(
            code=self._new_code(),
            host_id=member.player_id,
            max_players=max_players,
            allow_guests=allow_guests,
        )
        self.rooms[room.code] = room
        member.name, member.color, member.room = name, color, room
        room.members.append(member)
        log.info("Sala %s creada por %s (allow_guests=%s)", room.code, name, allow_guests)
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
        if room.status == "playing" and room.rules is not None and room.sync is None:
            if not room.allow_guests and member.user_id is None:
                raise GameError("auth_required", "El anfitrion de esta sala no permite cuentas de invitado.")
            reclaimable = [
                (idx, m)
                for idx, m in enumerate(room.seats)
                if not m.is_bot and (m.abandoned or not m.connected)
            ]
            if not reclaimable:
                raise GameError("game_in_progress", "La partida ya empezo.")
            name = self._identity(member, msg)
            chosen = None
            if member.user_id is not None:
                chosen = next(((idx, m) for idx, m in reclaimable if m.user_id == member.user_id), None)
            if chosen is None:
                chosen = next(((idx, m) for idx, m in reclaimable if m.name.lower() == name.lower()), None)
            if chosen is None:
                abandoned_only = [(idx, m) for idx, m in reclaimable if m.abandoned]
                req_color = msg.get("color")
                if isinstance(req_color, int) and not isinstance(req_color, bool):
                    chosen = next(((idx, m) for idx, m in abandoned_only if m.color == req_color), None)
                if chosen is None and abandoned_only:
                    chosen = abandoned_only[0]
            if chosen is None:
                raise GameError("game_in_progress", "La partida ya empezo.")
            self._reclaim_seat(room, chosen[0], chosen[1], member, name)
            return
        if room.status != "lobby" or room.sync is not None:
            raise GameError("game_in_progress", "La partida ya empezo.")
        if not room.allow_guests and member.user_id is None:
            raise GameError("auth_required", "El anfitrion de esta sala no permite cuentas de invitado.")
        if len(room.members) >= room.max_players:
            raise GameError("room_full", "La sala esta llena.")
        name = self._identity(member, msg)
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
            h.player_id == room.host_id for h in room.alive_members()
        ):
            room.host_id = new_member.player_id
            if new_member.user_id is None:
                room.allow_guests = True

        room.touch()
        if room.status == "playing" and room.rules is not None:
            if room.turn_deadline is None or room.rules.current_player == seat_idx:
                self._schedule_turn_timer(room)
        log.info("%s retomo el asiento %d en la sala %s", name, seat_idx, room.code)
        self._broadcast_room(room)
        if room.rules is not None:
            self._broadcast_game(room, {"type": "rejoined", "seat": seat_idx})

    def _on_set_color(self, member: Member, msg: dict) -> None:
        room = self._require_open_lobby(member)
        color = self._clean_color(msg.get("color"))
        if any(m.color == color for m in room.members if m is not member):
            raise GameError("color_taken", "Ese color ya esta ocupado.")
        member.color = color
        room.touch()
        self._broadcast_room(room)

    def _on_set_max_players(self, member: Member, msg: dict) -> None:
        room = self._require_open_lobby(member)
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

    def _on_set_allow_guests(self, member: Member, msg: dict) -> None:
        room = self._require_open_lobby(member)
        if room.host_id != member.player_id:
            raise GameError("not_host", "Solo el anfitrion puede cambiar el permiso de invitados.")
        allow = msg.get("allow_guests")
        if not isinstance(allow, bool):
            raise GameError("bad_request", "allow_guests debe ser booleano.")
        if member.user_id is None and not allow:
            raise GameError("auth_required", "Un anfitrion sin cuenta mantiene habilitados los invitados.")
        if not allow and any(not m.is_bot and m.user_id is None for m in room.members):
            raise GameError("bad_request", "Ya hay jugadores invitados en la sala.")
        room.allow_guests = allow
        room.touch()
        self._broadcast_room(room)

    def _on_kick(self, member: Member, msg: dict) -> None:
        room = self._require_open_lobby(member)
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
        if not target.is_bot:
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
        if room.sync is not None:
            raise GameError("wrong_phase", "Sincronizando relojes.")
        humans = [m for m in room.members if not m.is_bot and m.connected]
        if self.sync_timeout > 0 and humans:
            self._begin_sync(room, humans, lambda: self._start_game(room))
        else:
            self._start_game(room)

    def _start_game(self, room: Room) -> None:
        rules = ParquesRules()
        # Alguien pudo salir durante la ronda de Berkeley: se vuelve a comprobar.
        if not rules.configure([{"name": m.name, "color": m.color} for m in room.members]):
            host = self._member(room, room.host_id)
            host.send({"type": "error", "code": "not_enough_players", "message": "Hacen falta al menos 2 jugadores."})
            self._broadcast_room(room)
            return
        room.rules = rules
        room.seats = list(room.members)
        room.status = "playing"
        room.started_at, room.turns, room.recorded = time.time(), 0, False
        room.hold_until = time.monotonic() + START_LEAD * self.hold_factor
        room.touch()
        log.info("Sala %s inicia con %d jugadores", room.code, len(room.members))
        self._schedule_turn_timer(room)
        self._broadcast_room(room)
        started = {"type": "started", "start_at": round(self.room_time(room) + START_LEAD, 3)}
        self._broadcast_game(room, started)
        self._bot_react(room, started)

    # ============================================================ sincronizacion de relojes (Berkeley)
    def room_time(self, room: Room) -> float:
        """La hora de la sala: reloj del servidor ajustado por Berkeley."""
        return self.clock() + room.clock_offset

    def _begin_sync(self, room: Room, members: list[Member], then: Callable[[], None]) -> None:
        self._sync_ids += 1
        rnd = SyncRound(id=self._sync_ids, then=then)
        room.sync = rnd
        now = self.room_time(room)
        for m in members:
            rnd.sent[id(m)] = now
            rnd.members[id(m)] = m
            m.send({"type": "time_request", "round": rnd.id})
        loop = asyncio.get_running_loop()
        rnd.handle = loop.call_later(self.sync_timeout, self._finish_sync, room, rnd)

    def _on_time_response(self, member: Member, msg: dict) -> None:
        room = member.room
        rnd = room.sync if room else None
        t = msg.get("t")
        if rnd is None or msg.get("round") != rnd.id or id(member) not in rnd.members:
            return  # respuesta tardia o ajena: se ignora
        if not isinstance(t, (int, float)) or isinstance(t, bool):
            raise GameError("bad_request", "t debe ser un numero (segundos).")
        if id(member) in rnd.samples:
            return
        rnd.samples[id(member)] = timesync.Sample(rnd.sent[id(member)], self.room_time(room), float(t))
        if len(rnd.samples) == len(rnd.members):
            self._finish_sync(room, rnd)

    def _finish_sync(self, room: Room, rnd: SyncRound) -> None:
        if room.sync is not rnd:
            return
        room.sync = None
        if rnd.handle:
            rnd.handle.cancel()
        if room.code not in self.rooms or room.status != "lobby":
            return
        if rnd.samples:
            result = timesync.berkeley(rnd.samples)
            room.clock_offset += result.master_adjust
            for key, adjust in result.adjustments.items():
                rnd.members[key].send({
                    "type": "time_adjust",
                    "round": rnd.id,
                    "adjust": round(adjust, 6),
                    "rtt": round(rnd.samples[key].rtt, 6),
                    "participants": len(rnd.samples),
                    "discarded": key in result.discarded,
                })
            log.info("Sala %s: Berkeley con %d relojes, ajuste del maestro %+.4fs, descartados %d",
                     room.code, len(rnd.samples), result.master_adjust, len(result.discarded))
        rnd.then()

    def _on_roll(self, member: Member, msg: dict) -> None:
        room, seat = self._require_turn(member)
        rules = room.rules
        if rules.phase not in ("opening", "await_roll"):
            raise GameError("wrong_phase", "Ahora no se puede tirar.")
        self._start_roll(room, seat)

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

    # ============================================================ hilos
    def _offload(
        self,
        work: Callable[[], Any],
        then: Callable[[Any], None],
        fail: Optional[Callable[[Exception], None]] = None,
    ) -> None:
        """Ejecuta `work` (en un hilo si hay executor) y luego `then(resultado)` en el bucle.

        Si `work` lanza una excepcion se llama a `fail(exc)`; sin `fail` se registra.
        """
        if self.executor is None:
            try:
                result = work()
            except Exception as exc:
                self._offload_failed(exc, fail)
                return
            then(result)
            return
        future = asyncio.get_running_loop().run_in_executor(self.executor, work)

        async def finish() -> None:
            try:
                result = await future
            except Exception as exc:
                self._offload_failed(exc, fail)
                return
            then(result)

        task = asyncio.ensure_future(finish())
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)

    @staticmethod
    def _offload_failed(exc: Exception, fail: Optional[Callable[[Exception], None]]) -> None:
        if fail is not None:
            fail(exc)
        else:
            log.error("Fallo una tarea en segundo plano", exc_info=exc)

    async def settle(self) -> None:
        """Espera a que terminen las tareas en segundo plano (para tests y cierre)."""
        while self._tasks:
            await asyncio.gather(*list(self._tasks), return_exceptions=True)

    # ============================================================ acciones de juego
    def _start_roll(self, room: Room, seat: int, auto: bool = False, reason: str = "") -> None:
        """Simula la tirada fisica (el unico azar de los dados) y luego la aplica a las reglas."""
        if room.rolling:
            raise GameError("wrong_phase", "Los dados ya estan en el aire.")
        self._cancel_turn_timers(room)
        room.rolling = True
        throw_rng = random.Random(self.rng.getrandbits(64))
        self._offload(
            lambda: self.dice_roller(throw_rng),
            lambda throw: self._finish_roll(room, seat, throw, auto, reason),
        )

    def _finish_roll(self, room: Room, seat: int, throw: Throw, auto: bool, reason: str = "") -> None:
        room.rolling = False
        if room.status != "playing" or room.code not in self.rooms:
            return  # la sala se cerro mientras rodaban los dados
        a, b = throw.values
        room.rules.roll(a, b)  # `rolling` impide cualquier otra accion: la fase sigue siendo valida
        event: dict[str, Any] = {
            "type": "rolled",
            "seat": seat,
            "dice": [a, b],
            "auto": auto,
            "play_at": round(self.room_time(room) + PLAY_LEAD, 3),
            "throw": throw.to_payload(),
        }
        if reason:
            event["reason"] = reason
        hold = (throw.duration + ROLL_RESULT_HOLD) * self.hold_factor if throw.duration > 0 else 0.0
        self._after_action(room, event, hold=hold)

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

    def _after_action(self, room: Room, event: dict, hold: float = 0.0) -> None:
        room.touch()
        self._cancel_turn_timers(room)
        if event.get("auto"):
            event["bot"] = room.seats[event["seat"]].is_bot
        if event.get("type") == "rolled":
            room.turns += 1
        if hold:
            room.hold_until = time.monotonic() + hold
        if room.rules.phase == "game_over":
            room.status = "finished"
            room.turn_deadline = None
            self._record_match(room)
            self._broadcast_room(room)
        else:
            self._schedule_turn_timer(room)
        self._broadcast_game(room, event)
        self._bot_react(room, event)

    def _record_match(self, room: Room) -> None:
        if self.db is None or room.recorded:
            return
        room.recorded = True
        rules = room.rules
        players = [
            {
                "seat": seat,
                "user_id": m.user_id,
                "name": m.name,
                "color": m.color,
                "is_bot": m.is_bot,
                "finished_pawns": rules.finished_count(seat),
                "won": seat == rules.winner,
                "abandoned": m.abandoned,
            }
            for seat, m in enumerate(room.seats)
        ]
        db, code, started, turns = self.db, room.code, room.started_at, room.turns
        self._offload(
            lambda: db.record_match(code, started, players, turns),
            lambda match_id: log.info("Partida %s guardada (#%s)", code, match_id),
            lambda exc: log.error("No se pudo guardar la partida %s", code, exc_info=exc),
        )

    # ============================================================ temporizadores y autoplay
    def _cancel_turn_timers(self, room: Room) -> None:
        if room.autoplay_handle is not None:
            room.autoplay_handle.cancel()
            room.autoplay_handle = None
        if room.turn_handle is not None:
            room.turn_handle.cancel()
            room.turn_handle = None

    def _schedule_turn_timer(self, room: Room) -> None:
        """Programa jugada rapida para bots/ausentes o temporizador de 60s para humanos activos."""
        self._cancel_turn_timers(room)
        if room.status != "playing" or room.rules is None or room.rolling:
            return
        if not room.alive_members():
            room.turn_deadline = None
            return
        seat = room.rules.current_player
        wait = max(0.0, room.hold_until - time.monotonic())
        if self._server_plays(room.seats[seat]):
            delay = self.autoplay_delay + wait
            room.turn_deadline = round(self.room_time(room) + delay, 3)
            try:
                loop = asyncio.get_running_loop()
                room.autoplay_handle = loop.call_later(delay, self._autoplay_step, room)
            except RuntimeError:
                pass
        elif self.turn_timeout > 0:
            delay = self.turn_timeout + wait
            room.turn_deadline = round(self.room_time(room) + delay, 3)
            try:
                loop = asyncio.get_running_loop()
                room.turn_handle = loop.call_later(delay, self._turn_timeout_step, room)
            except RuntimeError:
                pass
        else:
            room.turn_deadline = None

    @staticmethod
    def _server_plays(member: Member) -> bool:
        return member.abandoned or member.is_bot

    def _autoplay_step(self, room: Room) -> None:
        room.autoplay_handle = None
        if room.status != "playing" or room.code not in self.rooms or room.rules is None or room.rolling:
            return
        seat = room.rules.current_player
        member = room.seats[seat]
        if not self._server_plays(member):
            return
        reason = "bot" if member.is_bot else "abandoned"
        self._execute_auto_action(room, seat, reason=reason)

    def _turn_timeout_step(self, room: Room) -> None:
        room.turn_handle = None
        if room.status != "playing" or room.code not in self.rooms or room.rules is None or room.rolling:
            return
        seat = room.rules.current_player
        log.info("Tiempo de turno agotado en sala %s para asiento %d (%s)", room.code, seat, room.seats[seat].name)
        self._execute_auto_action(room, seat, reason="timeout")

    def _execute_auto_action(self, room: Room, seat: int, reason: str = "timeout") -> None:
        rules = room.rules
        if rules is None or rules.current_player != seat or room.rolling:
            return
        if rules.phase in ("opening", "await_roll"):
            self._start_roll(room, seat, auto=True, reason=reason)
        elif rules.phase == "move":
            choice = strategy.choose_move(rules)
            if choice is not None:
                self._do_move(room, seat, choice.pawn, choice.mask, auto=True, reason=reason)
        elif rules.phase == "bonus":
            self._do_bonus(room, seat, strategy.choose_bonus_pawn(rules), auto=True, reason=reason)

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
            if room.sync is not None:  # ya no se espera su reloj
                room.sync.members.pop(id(member), None)
                room.sync.samples.pop(id(member), None)
        else:
            # En partida el asiento se conserva y el servidor juega por el (o pausa si no quedan humanos activos).
            member.abandoned = True
            if member.connected:
                member.room = None  # quien se va a proposito queda libre para reingresar
        if not room.alive_members():
            if room.status != "playing":
                self._close_room(room)
                return
            self._cancel_turn_timers(room)
            room.turn_deadline = None
            room.touch()
            self._broadcast_room(room)
            return
        if room.host_id == member.player_id:
            new_host = room.alive_members()[0]
            room.host_id = new_host.player_id
            if new_host.user_id is None:
                room.allow_guests = True
        self._broadcast_room(room)
        rnd = room.sync
        if rnd is not None and len(rnd.samples) == len(rnd.members):
            self._finish_sync(room, rnd)
        if room.status == "playing" and room.rules is not None:
            if room.seats[room.rules.current_player] is member:
                self._schedule_turn_timer(room)

    def _close_room(self, room: Room) -> None:
        if room.sync and room.sync.handle:
            room.sync.handle.cancel()
        room.sync = None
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
        # Quita a los humanos que abandonaron o siguen desconectados (conserva bots), y vuelve al lobby.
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
        host_member = next((m for m in humans if m.player_id == room.host_id), humans[0])
        if host_member.user_id is None:
            room.allow_guests = True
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
                or (r.status == "playing" and not r.alive_members())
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
                "allow_guests": room.allow_guests,
                "members": [
                    {
                        "player_id": m.player_id,
                        "name": m.name,
                        "color": m.color,
                        "connected": m.connected,
                        "abandoned": m.abandoned,
                        "bot": m.is_bot,
                        "guest": m.user_id is None and not m.is_bot,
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
        return {
            "type": "game_state",
            "t": round(self.room_time(room), 3),
            "turn_deadline": room.turn_deadline,
            "turn_timeout": self.turn_timeout,
            "state": room.rules.snapshot(),
            "event": event,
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

    def _require_open_lobby(self, member: Member) -> Room:
        """El lobby no cambia mientras se sincronizan los relojes para empezar."""
        room = self._require_room(member, "lobby")
        if room.sync is not None:
            raise GameError("wrong_phase", "La partida esta empezando.")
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

    def _identity(self, member: Member, msg: dict) -> str:
        """Nombre en la sala: el de la cuenta; solo los invitados eligen uno."""
        if member.user_id is not None:
            return member.username
        if self.require_auth:
            raise GameError("auth_required", "Inicia sesion o registrate para jugar.")
        return self._clean_name(msg.get("name"))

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
