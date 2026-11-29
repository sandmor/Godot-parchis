# Registro Unificado de Funcionalidades — Parqués: Orbital Exodus (`merge/unified-main`)

Este documento resume todas las capacidades integradas en la rama unificada `merge/unified-main`, combinando la arquitectura modular de `br/main` con las mejoras de experiencia de usuario, temporización y resiliencia de red de `network`.

## 1. Servidor Autoritativo en Python (`server/parques_server/`)
- **Reglas completas de Parqués (`rules.py`):** Tablero de 96 casillas, 12 seguros y 4 salidas protegidas, tirada inicial de desempate (`opening`), 3 intentos para salir de la cárcel con pares, movimientos con cada dado por separado o sumados, capturas, repetición por pares, premio de 3 pares consecutivos (`bonus`) y coronación exacta en `GOAL = 99`.
- **Hilos y Sockets (`server.py`, `rooms.py`, `__main__.py`):** Transporte WebSocket asíncrono con límite de tasa (`40 msg/s`), `GET /health`, limpieza periódica de salas inactivas, soporte de variable `PORT` para despliegue en nube (`Dockerfile`) y `ThreadPoolExecutor` (`--workers`) para ejecutar tareas intensivas sin bloquear la red.
- **Simulación física de dados en servidor (`dice_sim.py`):** Dos dados 3D biselados integrados a 120 Hz con impulsos y fricción de Coulomb; empaqueta poses a 60 FPS en binario Base64 e impactos de sonido para que todos los clientes reproduzcan exactamente la misma tirada física.
- **Cuentas, Historial SQLite y Estadísticas Bayesianas (`db.py`):** Registro e inicio de sesión con `scrypt` + sal, registro automático de partidas finalizadas, tabla de líderes (`leaderboard`) y cálculo de probabilidad de victoria (`win_probability`) mediante estimador Bayesiano Beta.
- **Política de Invitados controlada por el Anfitrión (`allow_guests`):**
  - Si el anfitrión **tiene cuenta registrada**, decide al crear la sala o dentro del lobby (`set_allow_guests`) si permite o bloquea cuentas de invitado.
  - Si el anfitrión **no tiene cuenta** (entra como invitado), el permiso de invitados queda **seleccionado y activo automáticamente**.
- **Sincronización de Relojes con Algoritmo de Berkeley (`timesync.py`):** Ronda activa maestro-esclavo (`time_request` → `time_response` → `time_adjust`) compensando `RTT/2` y descartando relojes desviados (`> 30 s`), coordinando el inicio de partida (`start_at`), la reproducción de dados (`play_at`) y el límite de tiempo por turno (`turn_deadline`).
- **Temporizador de Inactividad de 60s (`--turn-timeout 60`):** Si un jugador humano tarda más de 60 segundos en actuar en su turno, el servidor ejecuta automáticamente su jugada con `strategy.py` (`reason="timeout"`) sin expulsarlo ni marcarlo en abandono.
- **Reconexión, Pausa Inteligente y Recuperación de Asiento (`reclaim` / `sync` / `join_room` / `resume`):**
  - Limpia `abandoned = False` al reconectar o reclamar asiento y devuelve de inmediato el control humano en el mismo turno (`event.type = "rejoined"`).
  - Si el único humano en una partida contra Bots sale temporalmente, la sala se pausa conservando el turno y fase exactos para que pueda regresar.
  - Autocuración autoritativa ante errores `wrong_phase`, `not_your_turn` o `illegal_move` enviando `room_state` + `game_state` de respaldo.
- **Recomendador Táctico Bilingüe y Bots Interactivos (`strategy.py` + `rooms.py`):** Evaluación con simulación de jugadas y riesgo exacto en 2d6, explicaciones en español/inglés, gestión de bots (`add_bot` / `remove_bot`), `kick` de jugadores, capacidad dinámica (`set_max_players`) y chat en vivo con reacciones de los bots.

## 2. Cliente 3D en Godot 4.7 (`src/`, `GameController.gd`, `DiceThrow.gd`)
- **Cliente de Red y Reproducción Física (`NetworkClient.gd`, `DicePlayback.gd`):** Autoload `NetClient` con soporte nativo para escritorio, Android y Web (`?server=` y mismo origen `wss://`), aislamiento de sesión entre múltiples instancias en una misma PC y persistencia de último código de sala / nombre de invitado.
- **Tarjetas Visuales en Menú Multijugador (`MultiplayerMenu.gd`, `ChatPanel.gd`):**
  - Flujo completo **Conexión (con presets LAN / Nube) → Cuenta o Invitado → Hub de Salas → Sala con Tarjetas Visuales de Facción y Chat → Estadísticas y Probabilidad de Ganar**.
  - Selector de permiso de invitados (habilitado para anfitriones con cuenta, autoseleccionado para anfitriones invitados), capacidad dinámica en sala, expulsión (`kick`) y listado de partidas en curso retomables (`[Retomar]`).
- **Experiencia de Juego Limpia y Asistida (`GameController.gd`, `Piece.gd`, `MoveAdvisor.gd`):**
  - Bloqueo estricto fuera de turno mientras se encuadran con cámara y reproducen en 3D todos los dados y movimientos de los demás clientes.
  - Barra de cuenta regresiva de 60s (`turn_deadline`), distintivo `(TÚ)` / `BOT` / `AUTO` / `SIN CONEXIÓN` y botón **`Retomar control / Sincronizar`**.
  - Autoselección de ficha al sacar pares en la cárcel, despliegue automático de botones de fichas/jugadas en el turno online, ejecución directa al volver a pulsar una ficha con jugada única, raycast 3D independiente del zoom sobre casillas de destino, recomendación táctica online/local y botón de **1 clic (`Aplicar jugada recomendada`)**.
  - Envío inmediato con vaciado instantáneo del socket (`WebSocketPeer.poll()`) y reintento/resincronización automática (`_check_pending_net_action`) para que ninguna jugada online espere al temporizador de turno, además de protección de corrutinas en `Piece.kill_movement()` y `ParquesRules.matches_snapshot()`.
  - Chat online coloreado con el color exacto de la facción de cada jugador o bot (`#ff536c`, `#48e7a0`, `#5c9dff`, `#ffcf58`) y botón **`Salir de la partida` (`Leave match`)** anclado al pie inferior del panel lateral para evitar clics accidentales junto a **`Lanzar dados`**.
- **Localización Completa ES / EN (`Localization.gd`, `translations.csv`):** Carga reactiva en inglés y español en todos los menús, mensajes de red, asesor táctico y HUD.
