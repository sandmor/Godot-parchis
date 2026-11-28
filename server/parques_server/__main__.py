import argparse
import asyncio
import logging
import os

from .rooms import RoomManager
from .server import run


def main() -> None:
    default_port = int(os.environ.get("PORT", "8765"))
    parser = argparse.ArgumentParser(description="Servidor de partidas de Parques")
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=default_port)
    parser.add_argument("--grace", type=float, default=60.0,
                        help="segundos para reconectarse antes de abandonar la partida")
    parser.add_argument("--autoplay-delay", type=float, default=1.2,
                        help="segundos entre jugadas automaticas de jugadores ausentes")
    parser.add_argument("--turn-timeout", type=float, default=60.0,
                        help="segundos de inactividad en un turno antes de jugar automaticamente")
    parser.add_argument("--max-rooms", type=int, default=500,
                        help="numero maximo de salas simultaneas")
    parser.add_argument("--idle-timeout", type=float, default=1800.0,
                        help="segundos de inactividad para cerrar salas en lobby o finalizadas")
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()
    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
    )
    manager = RoomManager(
        grace_seconds=args.grace,
        autoplay_delay=args.autoplay_delay,
        turn_timeout=args.turn_timeout,
        max_rooms=args.max_rooms,
        idle_room_seconds=args.idle_timeout,
    )
    try:
        asyncio.run(run(args.host, args.port, manager))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
