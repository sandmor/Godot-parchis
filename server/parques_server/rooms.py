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
    then: Callable[[], None] = lambda: None  # que hacer al terminar (empezar la partida)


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
    autoplay_handle: Optional[asyncio.TimerHandle] = None
    clock_offset: float = 0.0  # hora de la sala = reloj del servidor + este valor (Berkeley)
    sync: Optional["SyncRound"] = None
    started_at: float = 0.0
    turns: int = 0
    recorded: bool = False
    rolling: bool = False  # hay una tirada simulandose (los dados en el aire)
    hold_until: float = 0.0  # time.monotonic() hasta el que los clientes animan la ultima tirada

    def alive_members(self) -> list[Member]:
        return [m for m in self.members if not m.abandoned and not m.is_bot]


class RoomManager:
    def __init__(
        self,
        grace_seconds: float = 60.0,
        autoplay_delay: float = 1.2,
        rng: Optional[random.Random] = None,
        executor: Optional[Executor] = None,
        dice_roller: Callable[[random.Random], Throw] = simulate_throw,
        db: Optional[Database] = None,
        require_auth: bool = False,
        sync_timeout: float = 0.0,
        clock: Callable[[], float] = time.time,
        hold_factor: float = 1.0,
    ) -> None:
        self.grace_seconds = grace_seconds
        self.autoplay_delay = autoplay_delay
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
        self.require_auth = require_auth  # sin cuenta no se puede crear ni unirse a salas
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
        loop = asyncio.get_running_loop()
        member.grace_handle = loop.call_later(self.grace_seconds, self._grace_expired, member)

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
            # Godot's JSON parser yields floats for every number: accept 2.0 as 2.
            message = {k: int(v) if isinstance(v, float) and v.is_integer() else v for k, v in message.items()}
            handler = getattr(self, f"_on_{message['type']}", None)
            if handler is None:
                raise GameError("bad_request", f"Tipo desconocido: {message['type']}")
            handler(member, message)
        except GameError as err:
            member.send({"type": "error", "code": err.code, "message": err.message})

    # ============================================================ mensajes
    def _on_ping(self, member: Member, msg: dict) -> None:
        member.send({"type": "pong", "t": msg.get("t")})

    def _on_resume(self, member: Member, msg: dict) -> None:
        """Reanuda una sesion previa con su token (tras perder la conexion)."""
        old = self.sessions.get(str(msg.get("token", "")))
        if old is None or old is member:
            raise GameError("bad_token", "Sesion no encontrada o expirada.")
        if old.client is not None:
            old.client.close()
        client = member.client
        self.sessions.pop(member.token, None)  # la sesion temporal ya no sirve
        old.client = client
        old.connected = True
        if old.grace_handle:
            old.grace_handle.cancel()
            old.grace_handle = None
        # El cliente queda ligado a la sesion antigua: el manager lo conoce por `old`.
        if hasattr(client, "member"):
            client.member = old
        old.send({"type": "welcome", "player_id": old.player_id, "token": old.token, "resumed": True,
                  "auth_required": self.require_auth, "accounts": self.db is not None,
                  "user": {"user_id": old.user_id, "username": old.username} if old.user_id is not None else None})
        if old.room:
            self._broadcast_room(old.room)
            if old.room.rules is not None:
                old.send(self._game_message(old.room, None))

    # ============================================================ recomendacion, bots y chat
    def _on_recommend(self, member: Member, msg: dict) -> None:
        """La mejor jugada ahora (con valores de dados actuales) y por que."""
        room, seat = self._require_turn(member)
        if room.rules.phase not in ("move", "bonus"):
            raise GameError("wrong_phase", "No hay jugada que recomendar ahora.")
        lang = msg.get("lang", "es")
        member.send(strategy.recommend(room.rules, lang if lang in ("es", "en") else "es"))

    def _on_add_bot(self, member: Member, msg: dict) -> None:
        room = self._require_room(member, "lobby")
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
        room = self._require_room(member, "lobby")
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
        message = {"type": "chat", "from": {"player_id": sender.player_id, "name": sender.name, "bot": sender.is_bot},
                   "text": text}
        for m in room.members:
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
            for bot in bots:
                if bot is winner:
                    self._bot_say(room, bot, "win")
                else:
                    self._bot_say(room, bot, "lose", name=winner.name)
                break  # un solo comentario de cierre

    # ============================================================ cuentas y estadisticas
    MAX_AUTH_FAILURES = 5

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
        if member.auth_failures >= self.MAX_AUTH_FAILURES:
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
                if member.auth_failures >= self.MAX_AUTH_FAILURES and member.client is not None:
                    member.client.close()
            else:  # pragma: no cover - defensivo
                log.error("Error de autenticacion", exc_info=exc)
                member.send({"type": "error", "code": "server_error", "message": "Error interno."})

        self._offload(lambda: action(username, password), done, failed)

    def _query(self, member: Member, reply: str, work: Callable[[Database], Any]) -> None:
        db = self._require_db()
        self._offload(
            lambda: work(db),
            lambda result: member.send({"type": reply, **result}),
            lambda exc: member.send({"type": "error", "code": "server_error", "message": "Error interno."}),
        )

    def _target_user(self, member: Member, msg: dict) -> str:
        name = msg.get("username", member.username)
        if not isinstance(name, str) or not name:
            raise GameError("not_logged_in", "Inicia sesion o indica un usuario.")
        return name

    def _on_stats(self, member: Member, msg: dict) -> None:
        """Estadisticas y ultimas partidas de un usuario (por defecto, el propio)."""
        name = self._target_user(member, msg)
        limit = msg.get("limit", 10)
        if not isinstance(limit, int) or isinstance(limit, bool) or not 1 <= limit <= 50:
            raise GameError("bad_request", "limit debe estar entre 1 y 50.")

        def work(db: Database) -> dict:
            stats = db.user_stats(name, limit)
            if stats is None:
                return {"error": "unknown_user"}
            return {"stats": stats}

        self._query_or_error(member, "stats", work)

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

        def work(db: Database) -> dict:
            result = db.win_probability(name, opponents)
            return {"error": "unknown_user"} if result is None else {"estimate": result}

        self._query_or_error(member, "win_probability", work)

    def _query_or_error(self, member: Member, reply: str, work: Callable[[Database], dict]) -> None:
        db = self._require_db()

        def done(result: dict) -> None:
            if result.get("error") == "unknown_user":
                member.send({"type": "error", "code": "unknown_user", "message": "No existe ese usuario."})
            else:
                member.send({"type": reply, **result})

        self._offload(lambda: work(db), done,
                      lambda exc: member.send({"type": "error", "code": "server_error", "message": "Error interno."}))

    def _on_list_rooms(self, member: Member, msg: dict) -> None:
        rooms = [
            {
                "code": r.code,
                "host_name": self._member(r, r.host_id).name,
                "players": len(r.members),
                "max_players": r.max_players,
            }
            for r in self.rooms.values()
            if r.status == "lobby" and len(r.members) < r.max_players
        ]
        member.send({"type": "room_list", "rooms": rooms})

    def _on_create_room(self, member: Member, msg: dict) -> None:
        self._require_no_room(member)
        name = self._identity(member, msg)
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
        self._require_no_room(member)
        room = self.rooms.get(str(msg.get("code", "")).strip().upper())
        if room is None:
            raise GameError("room_not_found", "No existe una sala con ese codigo.")
        if room.status != "lobby":
            raise GameError("game_in_progress", "La partida ya empezo.")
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
        self._broadcast_room(room)

    def _on_set_color(self, member: Member, msg: dict) -> None:
        room = self._require_room(member, "lobby")
        color = self._clean_color(msg.get("color"))
        if any(m.color == color for m in room.members if m is not member):
            raise GameError("color_taken", "Ese color ya esta ocupado.")
        member.color = color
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
        rules = ParquesRules()
        if not rules.configure([{"name": m.name, "color": m.color} for m in room.members]):
            raise GameError("bad_setup", "Configuracion invalida (nombres o colores).")
        humans = [m for m in room.members if not m.is_bot and m.connected]
        if self.sync_timeout > 0 and humans:
            self._begin_sync(room, humans, lambda: self._start_game(room))
        else:
            self._start_game(room)

    def _start_game(self, room: Room) -> None:
        rules = ParquesRules()
        rules.configure([{"name": m.name, "color": m.color} for m in room.members])
        room.rules = rules
        room.seats = list(room.members)
        room.status = "playing"
        room.started_at, room.turns, room.recorded = time.time(), 0, False
        log.info("Sala %s inicia con %d jugadores", room.code, len(room.members))
        self._broadcast_room(room)
        started = {"type": "started", "start_at": round(self.room_time(room) + START_LEAD, 3)}
        self._broadcast_game(room, started)
        self._bot_react(room, started)
        self._schedule_autoplay(room)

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
        rnd.handle = loop.call_later(self.sync_timeout, self._finish_sync, room, rnd, then)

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
            self._finish_sync(room, rnd, rnd.then)

    def _finish_sync(self, room: Room, rnd: SyncRound, then: Callable[[], None]) -> None:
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
        then()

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
    def _start_roll(self, room: Room, seat: int, auto: bool = False) -> None:
        """Simula la tirada fisica (el unico azar de los dados) y luego la aplica a las reglas."""
        if room.rolling:
            raise GameError("wrong_phase", "Los dados ya estan en el aire.")
        room.rolling = True
        throw_rng = random.Random(self.rng.getrandbits(64))
        self._offload(
            lambda: self.dice_roller(throw_rng),
            lambda throw: self._finish_roll(room, seat, throw, auto),
        )

    def _finish_roll(self, room: Room, seat: int, throw: Throw, auto: bool) -> None:
        room.rolling = False
        if room.status != "playing" or room.code not in self.rooms:
            return
        try:
            self._do_roll(room, seat, throw.values[0], throw.values[1], auto=auto, throw=throw)
        except GameError:  # pragma: no cover - defensivo
            log.exception("Tirada descartada en %s", room.code)
            self._schedule_autoplay(room)

    def _do_roll(
        self, room: Room, seat: int, a: int, b: int, auto: bool = False, throw: Optional[Throw] = None
    ) -> None:
        if not room.rules.roll(a, b):
            raise GameError("wrong_phase", "Tirada rechazada.")
        event: dict[str, Any] = {"type": "rolled", "seat": seat, "dice": [a, b], "auto": auto,
                                 "play_at": round(self.room_time(room) + PLAY_LEAD, 3)}
        hold = 0.0
        if throw is not None:
            event["throw"] = throw.to_payload()
            if throw.duration > 0:  # sin reproduccion no hay que esperar a nadie
                hold = (throw.duration + ROLL_RESULT_HOLD) * self.hold_factor
        self._after_action(room, event, hold=hold)

    def _do_move(self, room: Room, seat: int, pawn: int, mask: int, auto: bool = False) -> None:
        rules = room.rules
        if rules.phase != "move":
            raise GameError("wrong_phase", "Ahora no se puede mover.")
        before = rules.pawns[seat][pawn] if 0 <= pawn < 4 else None
        if not rules.play(pawn, mask):
            raise GameError("illegal_move", "Movimiento ilegal.")
        self._after_action(
            room,
            {
                "type": "moved",
                "seat": seat,
                "pawn": pawn,
                "mask": mask,
                "from": before,
                "to": rules.pawns[seat][pawn],
                "captured": [dict(c) for c in rules.captured],
                "auto": auto,
            },
        )

    def _do_bonus(self, room: Room, seat: int, pawn: int, auto: bool = False) -> None:
        if room.rules.phase != "bonus":
            raise GameError("wrong_phase", "No hay bonus disponible.")
        if not room.rules.claim_bonus(pawn):
            raise GameError("illegal_move", "Ficha invalida para el bonus.")
        self._after_action(room, {"type": "bonus", "seat": seat, "pawn": pawn, "auto": auto})

    def _after_action(self, room: Room, event: dict, hold: float = 0.0) -> None:
        if event.get("auto"):
            event["bot"] = room.seats[event["seat"]].is_bot
        if event.get("type") == "rolled":
            room.turns += 1
        if hold:
            room.hold_until = time.monotonic() + hold
        if room.rules.phase == "game_over":
            room.status = "finished"
            self._record_match(room)
            self._broadcast_room(room)
        self._broadcast_game(room, event)
        self._bot_react(room, event)
        self._schedule_autoplay(room)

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
                "is_bot": getattr(m, "is_bot", False),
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

    # ============================================================ autoplay
    def _schedule_autoplay(self, room: Room) -> None:
        """Si le toca a un bot o a alguien que abandono, el servidor juega por el."""
        if room.autoplay_handle is not None or room.status != "playing" or room.rolling:
            return
        seat = room.rules.current_player
        if not self._server_plays(room.seats[seat]):
            return
        loop = asyncio.get_running_loop()
        # Espera a que los clientes terminen de animar la tirada anterior.
        wait = max(0.0, room.hold_until - time.monotonic())
        room.autoplay_handle = loop.call_later(self.autoplay_delay + wait, self._autoplay_step, room)

    @staticmethod
    def _server_plays(member: Member) -> bool:
        return member.abandoned or member.is_bot

    def _autoplay_step(self, room: Room) -> None:
        room.autoplay_handle = None
        if room.status != "playing" or room.code not in self.rooms:
            return
        rules = room.rules
        seat = rules.current_player
        if not self._server_plays(room.seats[seat]):
            return
        try:
            if rules.phase in ("opening", "await_roll"):
                self._start_roll(room, seat, auto=True)
            elif rules.phase == "move":
                choice = strategy.choose_move(rules)
                self._do_move(room, seat, choice.pawn, choice.mask, auto=True)
            elif rules.phase == "bonus":
                self._do_bonus(room, seat, strategy.choose_bonus_pawn(rules), auto=True)
        except GameError:  # pragma: no cover - defensivo
            log.exception("Fallo el autoplay en %s", room.code)

    # ============================================================ salida de miembros
    def _remove_member(self, member: Member) -> None:
        """Salida voluntaria o gracia vencida."""
        room = member.room
        if member.grace_handle:
            member.grace_handle.cancel()
            member.grace_handle = None
        if room is None:
            return
        if not member.connected:
            self.sessions.pop(member.token, None)
        if room.status == "lobby":
            room.members.remove(member)
            member.room = None
            member.name, member.color = "", -1
        else:
            # En partida el asiento se conserva y el servidor juega por el.
            member.abandoned = True
            if member.connected:
                member.room = None  # quien se va a proposito queda libre
        if not room.alive_members():
            self._close_room(room)
            return
        if room.host_id == member.player_id:
            room.host_id = room.alive_members()[0].player_id
        self._broadcast_room(room)
        self._schedule_autoplay(room)

    def _close_room(self, room: Room) -> None:
        if room.sync and room.sync.handle:
            room.sync.handle.cancel()
        room.sync = None
        if room.autoplay_handle:
            room.autoplay_handle.cancel()
            room.autoplay_handle = None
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
        # Quita a los que abandonaron o siguen desconectados, y vuelve al lobby.
        for m in list(room.members):
            if m.abandoned or not m.connected:
                room.members.remove(m)
                if m.room is room:
                    m.room = None
                if not m.connected:
                    self.sessions.pop(m.token, None)
        room.rules, room.seats, room.status = None, [], "lobby"
        if not room.members:
            self._close_room(room)
            return
        if room.host_id not in {m.player_id for m in room.members}:
            room.host_id = room.members[0].player_id
        self._broadcast_room(room)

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
                        "bot": m.is_bot,
                        "seat": seat_of.get(id(m)),
                    }
                    for m in room.members
                ],
            },
            "you": {"player_id": member.player_id, "seat": seat_of.get(id(member))},
        }

    def _broadcast_room(self, room: Room) -> None:
        for m in room.members:
            m.send(self._room_message(room, m))

    def _game_message(self, room: Room, event: Optional[dict]) -> dict:
        return {"type": "game_state", "t": round(self.room_time(room), 3), "state": room.rules.snapshot(), "event": event}

    def _broadcast_game(self, room: Room, event: Optional[dict]) -> None:
        message = self._game_message(room, event)
        for m in room.members:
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
