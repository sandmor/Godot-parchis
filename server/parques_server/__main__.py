import argparse
import asyncio
import logging
from concurrent.futures import ThreadPoolExecutor

from .db import Database
from .rooms import RoomManager
from .server import run


def main() -> None:
    parser = argparse.ArgumentParser(description="Servidor de partidas de Parques")
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--grace", type=float, default=60.0,
                        help="segundos para reconectarse antes de abandonar la partida")
    parser.add_argument("--autoplay-delay", type=float, default=1.2,
                        help="segundos entre jugadas automaticas de jugadores ausentes")
    parser.add_argument("--db", default="parques.sqlite3",
                        help="archivo SQLite de cuentas y estadisticas")
    parser.add_argument("--allow-guests", action="store_true",
                        help="permite jugar sin registrarse (por defecto hace falta cuenta)")
    parser.add_argument("--sync-timeout", type=float, default=2.0,
                        help="segundos maximos de la ronda de Berkeley al iniciar (0 = sin sincronizar)")
    parser.add_argument("--hold-factor", type=float, default=1.0,
                        help="escala la espera de bots/ausentes tras cada tirada (0 = sin esperar; para pruebas)")
    parser.add_argument("--workers", type=int, default=4,
                        help="hilos para tareas pesadas (simulacion de dados)")
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()
    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
    )
    with ThreadPoolExecutor(max_workers=args.workers, thread_name_prefix="parques") as pool:
        manager = RoomManager(
            grace_seconds=args.grace,
            autoplay_delay=args.autoplay_delay,
            executor=pool,
            sync_timeout=args.sync_timeout,
            hold_factor=args.hold_factor,
            db=Database(args.db),
            require_auth=not args.allow_guests,
        )
        try:
            asyncio.run(run(args.host, args.port, manager))
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
