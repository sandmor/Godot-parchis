"""Persistencia SQLite: cuentas, partidas y estadisticas.

`sqlite3` es bloqueante, asi que `RoomManager` llama a estas funciones desde un
hilo del pool (`_offload`). Una sola conexion protegida por un candado.
"""
from __future__ import annotations

import hashlib
import hmac
import re
import secrets
import sqlite3
import threading
import time
from typing import Optional

USERNAME_RE = re.compile(r"^[A-Za-z0-9_\-]{3,20}$")
MIN_PASSWORD = 6
MAX_PASSWORD = 128
# scrypt: coste suficiente para un servidor de clase sin hacer lento el registro.
_SCRYPT = dict(n=2**14, r=8, p=1, dklen=32)

SCHEMA = """
CREATE TABLE IF NOT EXISTS users (
    id INTEGER PRIMARY KEY,
    username TEXT NOT NULL UNIQUE COLLATE NOCASE,
    salt BLOB NOT NULL,
    hash BLOB NOT NULL,
    created_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS matches (
    id INTEGER PRIMARY KEY,
    room TEXT NOT NULL,
    started_at REAL NOT NULL,
    finished_at REAL NOT NULL,
    players INTEGER NOT NULL,
    turns INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS match_players (
    match_id INTEGER NOT NULL REFERENCES matches(id),
    seat INTEGER NOT NULL,
    user_id INTEGER REFERENCES users(id),   -- NULL: invitado o bot
    name TEXT NOT NULL,
    color INTEGER NOT NULL,
    is_bot INTEGER NOT NULL DEFAULT 0,
    finished_pawns INTEGER NOT NULL,
    won INTEGER NOT NULL,
    abandoned INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (match_id, seat)
);
CREATE INDEX IF NOT EXISTS idx_mp_user ON match_players(user_id);
"""


class AuthError(Exception):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def _hash(password: str, salt: bytes) -> bytes:
    return hashlib.scrypt(password.encode("utf-8"), salt=salt, **_SCRYPT)


class Database:
    def __init__(self, path: str = ":memory:") -> None:
        self._lock = threading.Lock()
        self._conn = sqlite3.connect(path, check_same_thread=False)
        self._conn.row_factory = sqlite3.Row
        self._conn.execute("PRAGMA foreign_keys = ON")
        with self._lock:
            self._conn.executescript(SCHEMA)

    def close(self) -> None:
        with self._lock:
            self._conn.close()

    # ------------------------------------------------------------ cuentas
    def register(self, username: str, password: str) -> dict:
        username = (username or "").strip()
        if not USERNAME_RE.match(username):
            raise AuthError("bad_username", "Usuario de 3 a 20 caracteres: letras, numeros, _ o -.")
        if not isinstance(password, str) or not MIN_PASSWORD <= len(password) <= MAX_PASSWORD:
            raise AuthError("bad_password", f"La contrasena debe tener al menos {MIN_PASSWORD} caracteres.")
        salt = secrets.token_bytes(16)
        digest = _hash(password, salt)  # fuera del candado: es la parte lenta
        with self._lock:
            try:
                cur = self._conn.execute(
                    "INSERT INTO users (username, salt, hash, created_at) VALUES (?,?,?,?)",
                    (username, salt, digest, time.time()),
                )
                self._conn.commit()
            except sqlite3.IntegrityError:
                raise AuthError("username_taken", "Ese usuario ya existe.") from None
        return {"user_id": cur.lastrowid, "username": username}

    def login(self, username: str, password: str) -> dict:
        with self._lock:
            row = self._conn.execute(
                "SELECT id, username, salt, hash FROM users WHERE username = ?", ((username or "").strip(),)
            ).fetchone()
        if row is None:
            _hash(password if isinstance(password, str) else "", b"\0" * 16)  # tiempo constante aprox.
            raise AuthError("bad_credentials", "Usuario o contrasena incorrectos.")
        if not isinstance(password, str) or not hmac.compare_digest(_hash(password, row["salt"]), row["hash"]):
            raise AuthError("bad_credentials", "Usuario o contrasena incorrectos.")
        return {"user_id": row["id"], "username": row["username"]}

    # ------------------------------------------------------------ partidas
    def record_match(
        self, room: str, started_at: float, players: list[dict], turns: int = 0, finished_at: Optional[float] = None
    ) -> int:
        """`players`: seat, user_id|None, name, color, is_bot, finished_pawns, won, abandoned."""
        with self._lock:
            cur = self._conn.execute(
                "INSERT INTO matches (room, started_at, finished_at, players, turns) VALUES (?,?,?,?,?)",
                (room, started_at, finished_at or time.time(), len(players), turns),
            )
            match_id = cur.lastrowid
            self._conn.executemany(
                "INSERT INTO match_players (match_id, seat, user_id, name, color, is_bot, finished_pawns, won, abandoned)"
                " VALUES (?,?,?,?,?,?,?,?,?)",
                [
                    (
                        match_id,
                        p["seat"],
                        p.get("user_id"),
                        p["name"],
                        p["color"],
                        int(p.get("is_bot", False)),
                        p["finished_pawns"],
                        int(p["won"]),
                        int(p.get("abandoned", False)),
                    )
                    for p in players
                ],
            )
            self._conn.commit()
        return match_id

    # ------------------------------------------------------------ estadisticas
    def user_stats(self, username: str, limit: int = 10) -> Optional[dict]:
        with self._lock:
            user = self._conn.execute("SELECT id, username FROM users WHERE username = ?", (username,)).fetchone()
            if user is None:
                return None
            totals = self._conn.execute(
                "SELECT COUNT(*) AS games, COALESCE(SUM(won),0) AS wins FROM match_players WHERE user_id = ?",
                (user["id"],),
            ).fetchone()
            recent = self._conn.execute(
                "SELECT m.finished_at, m.players, mp.color, mp.finished_pawns, mp.won, mp.abandoned,"
                " (SELECT name FROM match_players w WHERE w.match_id = m.id AND w.won = 1) AS winner"
                " FROM match_players mp JOIN matches m ON m.id = mp.match_id"
                " WHERE mp.user_id = ? ORDER BY m.finished_at DESC, m.id DESC LIMIT ?",
                (user["id"], limit),
            ).fetchall()
        games, wins = totals["games"], totals["wins"]
        return {
            "username": user["username"],
            "games": games,
            "wins": wins,
            "win_rate": round(wins / games, 4) if games else 0.0,
            "recent": [
                {
                    "finished_at": r["finished_at"],
                    "players": r["players"],
                    "color": r["color"],
                    "finished_pawns": r["finished_pawns"],
                    "won": bool(r["won"]),
                    "abandoned": bool(r["abandoned"]),
                    "winner": r["winner"],
                }
                for r in recent
            ],
        }

    def leaderboard(self, limit: int = 10) -> list[dict]:
        with self._lock:
            rows = self._conn.execute(
                "SELECT u.username, COUNT(*) AS games, SUM(mp.won) AS wins FROM match_players mp"
                " JOIN users u ON u.id = mp.user_id GROUP BY u.id"
                " ORDER BY wins DESC, games ASC, u.username ASC LIMIT ?",
                (limit,),
            ).fetchall()
        return [
            {"rank": i, "username": r["username"], "games": r["games"], "wins": r["wins"],
             "win_rate": round(r["wins"] / r["games"], 4)}
            for i, r in enumerate(rows, start=1)
        ]

    def win_probability(self, username: str, opponents: Optional[int] = None) -> Optional[dict]:
        """Probabilidad estimada de que `username` gane su proxima partida.

        Estimador bayesiano (Beta): se parte de la probabilidad de azar de una
        mesa de N jugadores, 1/N, con el peso de `PRIOR` partidas, y se actualiza
        con el historial real del jugador (partidas terminadas, sin abandonos):

            p = (victorias + PRIOR / N) / (partidas + PRIOR)

        `N` es `opponents + 1` si se indica, o el tamano medio de mesa del jugador.
        Asi un jugador nuevo vale 1/N y converge a su tasa real con los datos.
        """
        PRIOR = 4.0
        with self._lock:
            user = self._conn.execute("SELECT id, username FROM users WHERE username = ?", (username,)).fetchone()
            if user is None:
                return None
            row = self._conn.execute(
                "SELECT COUNT(*) AS games, COALESCE(SUM(mp.won),0) AS wins, AVG(m.players) AS avg_players"
                " FROM match_players mp JOIN matches m ON m.id = mp.match_id"
                " WHERE mp.user_id = ? AND mp.abandoned = 0",
                (user["id"],),
            ).fetchone()
        games, wins = row["games"], row["wins"]
        table = (opponents + 1) if opponents else (round(row["avg_players"]) if row["avg_players"] else 4)
        table = max(2, min(4, int(table)))
        p = (wins + PRIOR / table) / (games + PRIOR)
        return {
            "username": user["username"],
            "games": games,
            "wins": wins,
            "table_size": table,
            "chance_baseline": round(1 / table, 4),
            "probability": round(p, 4),
        }
