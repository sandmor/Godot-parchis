# Protocolo cliente <-> servidor

Transporte: **WebSocket**, un mensaje de texto = un objeto JSON con campo `type`.
En Godot se usa `WebSocketPeer` (funciona igual en escritorio y en la exportacion web).
Limite por mensaje: 4 KB. `GET /health` responde `ok` (para comprobar el despliegue).

El servidor es la unica autoridad: tira los dados, valida turnos y aplica las
reglas (`rules.py` es un puerto de `ParquesRules.gd`). El cliente solo envia
acciones y dibuja lo que recibe.

## Sesion

Al conectar llega `welcome` con un `token`. Guardalo: si se corta la conexion
(el servidor espera 60 s por defecto) se reanuda la sesion y el asiento.

| Cliente -> servidor | Notas |
|---|---|
| `{"type":"resume","token":"..."}` | Tras reconectar. Responde `welcome` con `"resumed":true`, `room_state` y `game_state`. Error `bad_token` si expiro. |
| `{"type":"ping","t":123}` | Responde `{"type":"pong","t":123}`. |

## Salas (lobby)

| Cliente -> servidor | Respuesta |
|---|---|
| `{"type":"list_rooms"}` | `room_list` con salas abiertas (`code`, `host_name`, `players`, `max_players`) |
| `{"type":"create_room","name":"Ana","color":0,"max_players":4}` | `room_state` |
| `{"type":"join_room","code":"MEX2K","name":"Beto","color":2}` | `room_state` a todos. `color` es opcional (se asigna uno libre). |
| `{"type":"set_color","color":1}` | `room_state` a todos |
| `{"type":"start_game"}` | Solo anfitrion, minimo 2 jugadores. `room_state` + `game_state` (`event.type="started"`) |
| `{"type":"leave_room"}` | `left_room` |
| `{"type":"back_to_lobby"}` | Solo anfitrion, con la partida terminada |

Colores = ids de faccion del juego: 0 rojo, 1 verde, 2 azul, 3 amarillo.

### `room_state`
```json
{"type":"room_state",
 "room":{"code":"MEX2K","status":"lobby|playing|finished","host_id":"a1b2c3d4","max_players":4,
         "members":[{"player_id":"a1b2c3d4","name":"Ana","color":0,"connected":true,
                     "abandoned":false,"seat":null}]},
 "you":{"player_id":"a1b2c3d4","seat":null}}
```
`seat` es el indice del jugador dentro de `game_state.state.players` (solo en partida).

## Partida

Solo acepta acciones el jugador al que le toca (`state.current_player == you.seat`);
si no, `error` con `not_your_turn`.

| Cliente -> servidor | Cuando |
|---|---|
| `{"type":"roll"}` | fase `opening` o `await_roll`. **El servidor tira los dados** (ver "Dados fisicos"). |
| `{"type":"move","pawn":0,"mask":1}` | fase `move`; `pawn`/`mask` deben salir de `legal_moves`. `mask`: 1 = dado 1, 2 = dado 2, 3 = ambos (o liberar ficha con pares) |
| `{"type":"bonus","pawn":2}` | fase `bonus` (tercer par seguido) |

### `game_state` (se envia a todos tras cada accion)
```json
{"type":"game_state",
 "state":{"players":[{"name":"Ana","color":0}],"pawns":[[-1,-1,0,5]],
          "current_player":0,"phase":"move","winner":-1,"last_roll":[3,5],
          "dice_remaining":[true,true],"consecutive_doubles":0,"jail_attempts":3,
          "notice":"...","captured":[{"player":1,"pawn":2}],
          "legal_moves":[{"pawn":2,"mask":3,"steps":8,"target":13,"kind":"move"}]},
 "event":{"type":"rolled|moved|bonus|started","seat":0,"auto":false, "...":"..."}}
```
- `pawns[seat][i]`: -1 carcel, 0 salida, 89 (`GOAL`) llegada. Mismos valores que `ParquesRules.gd`.
- `event` sirve para animar: `rolled{dice,throw}` (reproduccion fisica, ver "Dados fisicos"), `moved{pawn,mask,from,to,captured}`, `bonus{pawn}`.
  `auto:true` = jugada hecha por el servidor por un jugador ausente.
- Fin: `state.phase == "game_over"` y `state.winner`.

## Dados fisicos

El servidor **simula la tirada fisica** (`dice_sim.py`, en un hilo del pool) con
parametros de lanzamiento aleatorios: el valor de cada dado es la cara que queda
arriba, no se elige. El evento `rolled` trae la reproduccion para que todos los
clientes vean exactamente la misma tirada:

```json
"event":{"type":"rolled","seat":0,"dice":[3,5],"auto":false,
 "throw":{"fps":60,"frames":214,"duration":3.55,
          "data":"<base64>","events":[[0.42,0,3.1],[0.9,1,1.7]]}}
```
- `data`: `frames` cuadros; cada cuadro = dado 0 y dado 1; cada dado 13 bytes, little-endian:
  `int16 x,y,z` (÷4096 = unidades del mundo, mismo origen que `DiceThrow.tscn`: suelo en y=0),
  `uint8 i` (indice del componente mayor del cuaternion `w,x,y,z`) y 3 `int16`
  (÷`32767/sqrt(.5)`) con los otros tres componentes en orden. El cuarto se
  reconstruye por norma 1 (positivo). Interpolar posicion lineal y rotacion con slerp.
- `events`: `[t, dado, fuerza]` en cada impacto fuerte (t en segundos), para sonido y destellos.
- El ultimo cuadro es la pose final; la cara superior coincide con `dice`.
- `game_state` ya contiene el resultado: el cliente debe **retener el estado
  visible hasta terminar la reproduccion** (`duration` s). Mientras vuelan los
  dados, otro `roll` devuelve `wrong_phase`.

## Errores
`{"type":"error","code":"...","message":"..."}`. Codigos: `bad_request`, `bad_token`,
`bad_name`, `bad_color`, `color_taken`, `room_not_found`, `room_full`,
`game_in_progress`, `already_in_room`, `not_in_room`, `not_host`,
`not_enough_players`, `not_your_turn`, `wrong_phase`, `illegal_move`.

## Desconexiones
- Desconexion: el miembro queda `connected:false` y tiene 60 s (`--grace`) para `resume`.
- Pasado ese tiempo, o si sale con `leave_room` en plena partida, queda
  `abandoned:true` y **el servidor juega por el** (tira y mueve al azar) para no
  bloquear a los demas. Si todos abandonan, la sala se cierra.
- En el lobby, quien se va sale de la sala; si era el anfitrion, pasa al siguiente.
