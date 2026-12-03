# Servidor de partidas — Parques

Servidor en Python (`asyncio` + `websockets`) que es la unica autoridad del juego:
cuentas, salas, reglas, dados (simulacion fisica), turnos, bots, estadisticas y
sincronizacion de relojes. Los clientes de Godot solo envian acciones y dibujan lo
que reciben. Los sockets los atiende el bucle de red; lo pesado (simular los dados,
hashear contrasenas, SQLite) corre en un pool de hilos (`--workers`).

```sh
pip install -r requirements.txt
python3 -m parques_server --port 8765        # ws://localhost:8765
python3 -m parques_server --help

pip install -r requirements-dev.txt
python3 -m pytest                            # la prueba de sesgo de los dados tarda ~20 s
```

| Opcion | Para que |
|---|---|
| `--db parques.sqlite3` | archivo de cuentas y partidas (se crea solo) |
| `--require-auth` | exige cuenta globalmente en todo el servidor (por defecto cada anfitrion decide en su sala si permite invitados) |
| `--turn-timeout 60` | segundos de inactividad en un turno humano antes de jugar automaticamente |
| `--workers 4` | hilos para dados, contrasenas y base de datos |
| `--sync-timeout 2` | segundos maximos de la ronda de Berkeley al iniciar (0 = sin sincronizar) |
| `--grace 60` | segundos para reconectarse antes de que el servidor juegue por ti |
| `--autoplay-delay 1.2` | pausa entre jugadas de bots y ausentes |
| `--hold-factor 1` | escala la espera de bots tras una tirada (0 = no esperar; para pruebas) |

- Protocolo: [PROTOCOL.md](PROTOCOL.md). Diagramas y mapa de requisitos: [../docs/ARCHITECTURE.md](../docs/ARCHITECTURE.md).
- `parques_server/rules.py`: puerto de `ParquesRules.gd` (mismas reglas y tests).
  Si cambian las reglas en GDScript, hay que reflejarlo aqui.
- `parques_server/dice_sim.py`: dados fisicos + reproduccion compacta para los clientes.
- `parques_server/db.py`: cuentas (scrypt), partidas y estadisticas en SQLite.
- `parques_server/strategy.py`: evaluador de jugadas (recomendacion con justificacion y bots).
- `parques_server/timesync.py`: algoritmo de Berkeley.
- `parques_server/rooms.py`: salas, turnos, reconexion, bots, chat (sin red).
- `parques_server/server.py`: transporte WebSocket.

## Desplegar en la nube

El juego web exige `wss://` si se sirve por HTTPS: pon un proxy inverso con TLS delante
del puerto 8765 (el servidor responde `GET /health` para comprobarlo).

```sh
docker build -t parques-server .
docker run -d -p 8765:8765 -v parques-data:/data parques-server
```

Ejemplo con Caddy (certificado automatico), en el mismo dominio que el juego web:

```
parques.example.com {
    reverse_proxy 127.0.0.1:8765
}
```

El cliente web toma la direccion del servidor del parametro `?server=wss://parques.example.com`
(o, sin parametro, del mismo origen que la pagina). La base de datos vive en `/data`:
montala como volumen para conservar cuentas y estadisticas.
