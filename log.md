# Registro Funcional del Proyecto — Parqués Distribuido (*The Loom*)

Documento maestro con todas las funcionalidades implementadas actualmente en el sistema (Servidor autoritativo en Python + Cliente gráfico 3D en Godot 4.7, escritorio y Web).

---

## 1. Arquitectura Distribuida (Cliente ↔ Servidor)

- **Modelo Servidor Autoritativo (`server/parques_server/`):**
  - El servidor en **Python (`asyncio` + `websockets`)** mantiene la única fuente de verdad del tablero, lanza los dados, valida cada movimiento, controla bloqueos de turnos (exclusión mutua por turno activo) y transmite instantáneamente el estado a los clientes conectados.
  - El cliente en **Godot 4 (`WebSocketPeer`)** renderiza el tablero 3D procedural, captura la intención del jugador cuando es su turno y anima las jugadas de todos los clientes en orden estricto.
- **Transporte compatible con Escritorio y Web (`ws://` y `wss://`):**
  - Mensajes JSON ligeros (máx. 4 KB), endpoint `GET /health` para verificación de despliegue, límite de tasa por conexión (`40 msg/s`), `Dockerfile` incluido y lectura automática de variable `PORT` para despliegue en la nube (Render, Railway, Fly.io).
- **Sincronización de Relojes (Algoritmo de Berkeley):**
  - Los clientes reportan marcas de tiempo (`clock_report` y `ping`/`pong`).
  - Al iniciar una partida (`start_game`), el servidor ejecuta la promediación tolerante a fallos estilo **algoritmo de Berkeley** (`_synchronize_room_clocks` en `rooms.py`) y envía a cada cliente su ajuste de reloj (`clock_sync` con `adjustment` y `sync_time`).
  - Todos los clientes comparten la misma referencia temporal para el límite de tiempo de cada jugada.

---

## 2. Reglas del Juego Implementadas (`ParquesRules.gd` y `rules.py`)

Implementación idéntica y determinista tanto en el servidor (`server/parques_server/rules.py`) como en el cliente (`ParquesRules.gd`), fiel a `requisitos_parques.pdf` y `PROJECT_RULES.md`:

- **Participantes y Facciones:**
  - De **2 a 4 participantes** individuales (humanos y/o Bots), cada uno con nombre propio (1–20 caracteres), color/facción único (`0: Rojo`, `1: Verde`, `2: Azul`, `3: Amarillo`) y **4 fichas** que inician en la cárcel (`-1`).
  - Al iniciar una partida, la sala queda bloqueada (`status = "playing"`) frente a nuevos ingresos hasta que finalice.
- **Tablero de 96 Casillas + Pasillos de Meta:**
  - Circuito compartido de **96 casillas** (4 sectores de 24 casillas) recorrido en sentido antihorario.
  - **16 casillas protegidas** en el circuito exterior: **4 salidas** y **12 seguros** (3 por sector).
  - **4 carriles finales de llegada** (10 casillas exclusivas por color, `100%` protegidas) + **meta central (`GOAL = 99`)**.
- **Ronda de Apertura (`opening`):**
  - Cada jugador lanza los dados para definir quién inicia; comienza el puntaje más alto.
  - En caso de empate en el puntaje máximo, solo los empatados vuelven a tirar. Mientras un jugador actúa, los demás tienen los controles bloqueados.
- **Salida de la Cárcel con Pares (`presadas`):**
  - Cuando todas las fichas pendientes de un jugador están en la cárcel, dispone de **hasta 3 intentos** por turno para sacar pares (ej. `2-2`, `5-5`).
  - Al obtener pares, libera una ficha a su casilla de `Salida` y conserva el derecho a lanzar nuevamente para mover.
- **Movimiento y Uso de Dados:**
  - Cada dado se consume completo: se pueden gastar ambos dados sumados en una sola ficha o repartirlos individualmente entre dos fichas distintas.
  - Los turnos avanzan por la derecha saltando colores vacíos; **solo sacar pares retiene el turno**.
  - **Premio por 3 pares consecutivos (`bonus`):** al obtener tres pares seguidos en el mismo turno, el jugador elige cualquier ficha pendiente (incluso en cárcel) para coronarla directamente en la meta.
- **Capturas y Coronación Exacta:**
  - Caer en una casilla ocupada por fichas rivales **no protegida** (que no sea `seguro`, `salida` ni carril final) envía inmediatamente las fichas rivales a su cárcel.
  - Llegar a la meta requiere **tirada exacta** (no se permite pasarse de `GOAL`). Gana el primer participante en llevar sus **4 fichas** a la meta (`game_over`).

---

## 3. Gestión de Salas, Reconexión e Inactividad (`rooms.py` y `NetworkManager.gd`)

- **Salas Múltiples Simultáneas:**
  - Creación de salas con código único de 5 caracteres (`create_room`), unión por código o desde el **explorador de salas públicas** (`list_rooms` / `join_room`), cambio de nombre (`set_name`), cambio de color (`set_color`), ajuste de capacidad 2–4 en vivo (`set_max_players`) y retiro de jugadores/bots por el anfitrión (`kick`).
  - Limpieza periódica automática de salas inactivas (`cleanup_idle_rooms`) y tope configurable (`--max-rooms`).
- **Temporizador de 60 Segundos por Jugada (`--turn-timeout 60`):**
  - Si el jugador en turno permanece inactivo durante **60 segundos**, el servidor ejecuta automáticamente su acción (`auto: true, reason: "timeout"`) usando el motor táctico para no bloquear a los demás clientes, conservando su asiento para los turnos siguientes.
- **Tolerancia a Fallos y Reconexión Automática (`resume`):**
  - Si un cliente pierde conexión, entra en ventana de gracia (`--grace 60` s), persiste su `session_token` en `user://network_session.cfg` y `NetworkManager.gd` reintenta reconectar automáticamente cada 2 s, restaurando su asiento y el estado exacto del tablero.
  - Si vence el tiempo de gracia o el jugador abandona voluntariamente (`leave_room`), el servidor marca el asiento en modo automático (`abandoned: true`) hasta terminar la partida.
- **Heartbeat y Diagnóstico de Red:**
  - Medición periódica de latencia (`ping`/`pong` en ms), timeout explícito de conexión (`7 s`) con opción de cancelar y cola **FIFO** de eventos en el cliente (`_network_event_queue`) para que ninguna animación rápida se superponga o desincronice el tablero.

---

## 4. Módulo de Recomendación Táctica — IA Heurística (`advisor.py` y `MoveAdvisor.gd`)

Disponible tanto en partidas **Multijugador** (calculado por el servidor en `state.recommendation`) como en partidas **Locales** (`MoveAdvisor.gd`):

- **Evaluación Multicriterio de Jugadas Legales:**
  1. **Coronación exacta en meta** (prioridad máxima).
  2. **Captura de fichas rivales** en casillas expuestas (ponderando cuántas fichas captura y qué tan avanzadas iban).
  3. **Liberación de fichas desde la cárcel** hacia casilla de salida protegida.
  4. **Ingreso al carril final propio** (protección definitiva).
  5. **Escape de peligro y búsqueda de seguros:** calcula la probabilidad real en `2d6` de que rivales situados a `1–12` casillas detrás capturen la ficha, premiando salir de casillas amenazadas y aterrizar en `seguros`/`salidas`, y penalizando destinos expuestos.
  6. **Aprovechamiento de ambos dados:** verifica que gastar el primer dado no desperdicie innecesariamente el segundo dado.
  7. **Selección óptima en `bonus` (3 pares):** recomienda coronar primero una ficha en cárcel (ahorra pares + 99 pasos) o la ficha más atrasada.
- **Interfaz en el HUD (`TacticalAdvisor`):**
  - Muestra la etiqueta táctica (`CAPTURA`, `CORONAR META`, `SALIR DE CÁRCEL`, `CASILLA SEGURA`, `ESCAPAR RIESGO`, `AVANCE`), la **justificación explicativa en español**, resalta en dorado el destino recomendado sobre el tablero 3D y ofrece un botón de **1 clic (`Aplicar jugada recomendada`)** (activable/desactivable desde el menú `Opciones`).

---

## 5. Servicio de Bots Inteligentes e Interacción (`advisor.py`, `rooms.py`, UI)

- **Bots como Participantes Reales en Sala (`add_bot`):**
  - El anfitrión puede añadir de **1 a 3 Bots** directamente en el lobby multijugador (`+ Agregar Bot (IA) a la Sala`), permitiendo partidas mixtas (ej. 1 humano + 3 Bots, 2 humanos + 2 Bots, etc.).
  - Cada Bot adopta el comandante de su facción (*Cmdr. Voss*, *Emb. Sael*, *LYRA-7*, *Cap. Reyes*) y toma decisiones en partida mediante el **motor táctico `recommend_action`**.
- **Interacción Jugador ↔ Jugador y Jugador ↔ Bot (`chat`):**
  - Canal de comunicación integrado tanto en el **Lobby** como **durante la Partida** (con botones rápidos `¡Hola!`, `¡Buena!`, `¿Cómo vas?` y entrada de texto libre).
  - Los Bots saludan al entrar, comentan eventos clave (capturas y llegadas a meta) y **responden contextualmente** a los mensajes de los jugadores informando cómo van en la partida o dando consejos tácticos.

---

## 6. Experiencia de Usuario e Interfaz 3D (`GameController.gd`, `CyberBoard.gd`, `DiceThrow.gd`, Menús)

- **Tablero 3D Procedural y Pines 2D Inteligentes (`CyberBoard.gd`, `MoveOverlay.gd`):**
  - Tablero 3D completo con bases de facción, hologramas, efectos de partículas (`ArenaEffects.gd`), audio reactivo (`ArenaAudio.gd`), cámara orbital/cenital (`ArenaCamera.gd`) y pines 2D sin solapamiento con línea de ruta proyectada.
- **Cámara de Dados Física 3D (`DiceThrow.gd`):**
  - Simulación física real con Jolt Physics e interpolación suave de rotación (`_smooth_align_to_targets`) hacia el resultado autoritativo del servidor, con soporte de animación rápida (`Fast Dice`) y salto (`Skip`).
- **HUD Multijugador Claro y Seguro (`SidebarHUD` + `GameController.gd`):**
  - Barra superior con código de sala, latencia en vivo y barra regresiva de **60 s** sincronizada.
  - Identificación `(TÚ)`, `HOST`, `BOT`, `AUTO` y `OFFLINE` en el roster, puntajes visibles en la ronda inicial, registro de jugadas en vivo, autoselección cuando solo una ficha puede moverse, atajo con `Espacio` para tirar y confirmación antes de abandonar una partida.
- **Pantalla Final y Revancha (`VictoryOverlay`):**
  - Clasificación final de los 2–4 participantes por fichas en meta y flujo coordinado de **Nueva Ronda en la misma sala** (`back_to_lobby`).

---

## 7. Pruebas Automatizadas

- **Servidor (`server/tests/`):**
  - `test_rules.py`: validación exhaustiva de apertura, desempates, cárcel, dobles, capturas, seguros, premio de 3 pares y partidas completas aleatorias.
  - `test_rooms.py`: salas, turnos, errores, reconexión dentro de gracia, autoplay, timeout de 60 s por inactividad, sincronización de relojes Berkeley, expulsión en lobby, recomendador táctico (`advisor.py`) e interacción con Bots.
  - `test_websocket_e2e.py`: pruebas de extremo a extremo sobre WebSocket real y `/health`.
  - Sincronización autoritativa autocurativa (`sync` / `reclaim`) ante `wrong_phase` / `not_your_turn` / `illegal_move`, protección de tweens asíncronos en `Piece.gd`, aislamiento de sesión entre múltiples instancias locales y recuperación inmediata del asiento (`event.type = "rejoined"`) al volver a una partida en curso.
