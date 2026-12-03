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

## Cuentas

Por defecto hace falta cuenta para crear o unirse a una sala (`--allow-guests`
lo desactiva). `welcome` incluye `auth_required` y `accounts`. El nombre que ven
los demas jugadores es el de la cuenta (`name` se ignora si hay sesion).

| Cliente -> servidor | Respuesta |
|---|---|
| `{"type":"register","username":"Ana","password":"..."}` | `auth_ok` (queda con sesion iniciada) |
| `{"type":"login","username":"Ana","password":"..."}` | `auth_ok` |

`auth_ok`: `{"type":"auth_ok","user":{"user_id":1,"username":"Ana"},"registered":true}`.
Usuario: 3-20 caracteres `[A-Za-z0-9_-]`, sin distinguir mayusculas. Contrasena: 6-128.
Las contrasenas se guardan con scrypt + sal. 5 intentos fallidos cierran la conexion.
Errores: `bad_username`, `bad_password`, `username_taken`, `bad_credentials`,
`already_logged_in`, `too_many_attempts`, `auth_required`, `no_database`.

## Estadisticas

| Cliente -> servidor | Respuesta |
|---|---|
| `{"type":"stats","username":"Ana","limit":10}` (`username` opcional: el propio) | `stats` |
| `{"type":"leaderboard","limit":10}` | `leaderboard`: jugadores con mas victorias |
| `{"type":"win_probability","username":"Ana","opponents":3}` | `win_probability` |

```json
{"type":"stats","stats":{"username":"Ana","games":12,"wins":5,"win_rate":0.4167,
  "recent":[{"finished_at":1767000000.0,"players":4,"color":0,"finished_pawns":2,
             "won":false,"abandoned":false,"winner":"Beto"}]}}
{"type":"leaderboard","players":[{"rank":1,"username":"Beto","games":9,"wins":6,"win_rate":0.6667}]}
{"type":"win_probability","estimate":{"username":"Ana","games":12,"wins":5,"table_size":4,
  "chance_baseline":0.25,"probability":0.3636}}
```
`probability = (victorias + 4/N) / (partidas + 4)`, con `N = opponents + 1` (o la mesa
media del jugador): un estimador bayesiano que parte del azar puro (1/N) y converge a
la tasa real. Un abandono cuenta como derrota. Las partidas se guardan al
terminar (SQLite, `--db`); los invitados y bots no entran en las estadisticas.

## Salas (lobby)

| Cliente -> servidor | Respuesta |
|---|---|
| `{"type":"list_rooms"}` | `room_list` con salas abiertas (`allow_guests`) y partidas en curso con asientos recuperables (`reclaimable:true`, `reclaim_names`) |
| `{"type":"create_room","name":"Ana","color":0,"max_players":4,"allow_guests":true}` | `room_state`. Si el anfitrion no tiene cuenta (es invitado), `allow_guests` queda `true` automaticamente. |
| `{"type":"join_room","code":"MEX2K","name":"Beto","color":2}` | `room_state` a todos (`color` opcional). Si `allow_guests:false`, rechaza invitados con `auth_required`. Si la partida esta en curso y hay un asiento desconectado/abandonado, lo retoma (`event.type="rejoined"`). |
| `{"type":"set_allow_guests","allow_guests":false}` | Solo anfitrion con cuenta registrada en el lobby (si no hay invitados ya dentro). `room_state` a todos. |
| `{"type":"set_max_players","max_players":3}` | Solo anfitrion en el lobby (`2..4`, `>=` miembros actuales). `room_state` a todos. |
| `{"type":"kick","player_id":"..."}` | Solo anfitrion en el lobby. Retira al jugador o bot (`kicked` + `left_room`). |
| `{"type":"sync"}` / `{"type":"reclaim"}` | Sincroniza `room_state` + `game_state` y reactiva el control humano (`abandoned:false`). |
| `{"type":"set_color","color":1}` | `room_state` a todos |
| `{"type":"start_game"}` | Solo anfitrion, minimo 2 jugadores. `room_state` + `game_state` (`event.type="started"`) |
| `{"type":"add_bot"}` / `{"type":"remove_bot","player_id":"..."}` | Solo anfitrion, en el lobby. `room_state` (los bots llevan `"bot":true`) |
| `{"type":"chat","text":"hola"}` | `chat` a toda la sala (max. 200 caracteres) |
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

## Sincronizacion de relojes (Berkeley)

Al pulsar `start_game` el servidor (maestro) hace una ronda de Berkeley antes de
empezar (hasta `--sync-timeout` s; 0 la desactiva):

1. `{"type":"time_request","round":3}` a cada cliente humano.
2. El cliente responde **de inmediato** `{"type":"time_response","round":3,"t":<segundos de su reloj>}`
   (`Time.get_unix_time_from_system()` en Godot).
3. El servidor estima el desfase de cada reloj con RTT/2, promedia (el servidor cuenta
   como 0; relojes a mas de 30 s del maestro no entran en el promedio) y responde
   `{"type":"time_adjust","round":3,"adjust":-0.0132,"rtt":0.041,"participants":2,"discarded":false}`.
4. El cliente guarda `offset += adjust`; su hora de sala es `reloj_local + offset`.

Hora de sala: `game_state.t` (hora al enviar), `started.start_at` (momento de empezar,
1 s despues) y `rolled.play_at` (momento de iniciar la reproduccion, 0.3 s despues).
Asi todos los clientes arrancan las animaciones de dados a la vez. Cada sala tiene
su propia linea de tiempo. Las respuestas tardias o de otra ronda se ignoran.
Durante la ronda el lobby queda cerrado (no se puede unir nadie ni cambiar colores o bots);
si alguien sale y quedan menos de 2 jugadores, el anfitrion recibe `not_enough_players`.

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
- `pawns[seat][i]`: -1 carcel, 0 salida, 99 (`GOAL`) llegada. Mismos valores que `ParquesRules.gd`.
- `turn_deadline` y `turn_timeout` (60 s por defecto) indican el limite de tiempo sincronizado del turno humano actual.
- `event` sirve para animar: `rolled{dice,throw}` (reproduccion fisica, ver "Dados fisicos"), `moved{pawn,mask,from,to,captured}`, `bonus{pawn}`.
  `auto:true` = jugada hecha por el servidor por un jugador ausente.
- Fin: `state.phase == "game_over"` y `state.winner`.

### Bots y chat
Un bot es un asiento controlado por el servidor: juega con el mismo evaluador que
el recomendador (`strategy.py`), con el retardo `--autoplay-delay`, y sus jugadas llegan
con `auto:true` y `bot:true`. Los bots hablan en el chat (saludan, comentan capturas y
el final) y responden a saludos. Los jugadores que abandonan tambien los juega el servidor.
`chat`: `{"type":"chat","from":{"player_id","name","bot","color"},"text":"..."}`.

## Recomendacion de jugada

`{"type":"recommend","lang":"es|en"}` (solo en tu turno, fase `move` o `bonus`) responde:

```json
{"type":"recommendation","phase":"move",
 "best":{"pawn":0,"mask":1,"kind":"move","steps":6,"target":16,"score":58.2,
         "title":"Mueve la ficha 0 (con el 6)",
         "reasons":[{"code":"capture","text":"captura 1 ficha(s) rival(es)...","value":44.0,"count":1},
                    {"code":"advance","text":"avanza 6 casillas","value":6.0,"steps":6}]},
 "ranking":[{"...":"todas las jugadas legales, mejor primero"}],
 "explanation":"Mueve la ficha 0 (con el 6): captura 1 ficha(s)..., avanza 6 casillas. Es mejor que «...», que puntua 31 puntos menos."}
```
Cada jugada legal se simula sobre una copia de las reglas y se puntua con terminos
explicables: captura (+ lo que llevaba la ficha rival), meta, sacar de la carcel,
casilla segura / pasillo de color, avance, y riesgo de ser capturada en el siguiente
turno (probabilidad exacta con 2d6 sobre las fichas rivales a 1-12 casillas detras).
`reasons[].code` permite al cliente traducir el texto; `text` ya viene en `lang`.
En fase `bonus` recomienda la ficha que mas camino se ahorra (`mask:0`).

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
`not_enough_players`, `not_your_turn`, `unknown_user`, `wrong_phase`, `illegal_move`.

## Desconexiones
- Desconexion: el miembro queda `connected:false` y tiene 60 s (`--grace`) para `resume`.
- Pasado ese tiempo, o si sale con `leave_room` en plena partida, queda
  `abandoned:true` y **el servidor juega por el** (tira y mueve al azar) para no
  bloquear a los demas. Si todos abandonan, la sala se cierra.
- En el lobby, quien se va sale de la sala; si era el anfitrion, pasa al siguiente.
