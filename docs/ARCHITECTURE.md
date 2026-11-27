# Architecture

Online Parqués: Godot clients (desktop, web, Android) talk over WebSocket to a
Python server that owns the rules, the dice, the turn order, the accounts and the
statistics. Clients draw the board and send requests.

```mermaid
flowchart LR
    subgraph Clients["Godot clients (desktop / web / Android)"]
        MM[MultiplayerMenu<br/>account · rooms · stats]
        GC[GameController<br/>3D board · HUD · chat]
        NC[NetClient autoload<br/>session · clock offset]
        DT[DiceThrow<br/>replays server throws]
        MM --> NC
        GC --> NC
        GC --> DT
    end
    subgraph Server["Python server (asyncio + thread pool)"]
        WS[server.py<br/>WebSocket transport]
        RM[rooms.py<br/>RoomManager: rooms, turns, bots, chat]
        RU[rules.py<br/>ParquesRules]
        ST[strategy.py<br/>recommender + bot brain]
        TS[timesync.py<br/>Berkeley]
        DS[dice_sim.py<br/>physical dice]
        DB[(SQLite<br/>users · matches)]
        WS --> RM
        RM --> RU
        RM --> ST
        RM --> TS
        RM -->|worker thread| DS
        RM -->|worker thread| DB
    end
    NC <-->|JSON over ws:// or wss://| WS
```

Threads: the network loop is `asyncio` (sockets). Everything slow runs in a
`ThreadPoolExecutor` (`--workers`): the physical dice simulation (~100 ms), password
hashing (scrypt) and every SQLite query, so one player's roll never stalls the others.

## A dice roll

```mermaid
sequenceDiagram
    participant A as Client A (turn)
    participant S as Server
    participant W as Worker thread
    participant B as Client B
    A->>S: roll
    S->>W: simulate throw (random launch)
    W-->>S: faces + 60 Hz playback + impacts
    S->>S: rules.roll(faces)
    S-->>A: game_state(rolled, throw, play_at)
    S-->>B: game_state(rolled, throw, play_at)
    Note over A,B: each waits for play_at on the synchronized clock,<br/>then replays the same poses (sounds at the recorded impacts)
```

The result is never chosen: it is whatever faces the simulated cubes land on.
Playback format and the rest of the protocol: [server/PROTOCOL.md](../server/PROTOCOL.md).

## Clock synchronization (Berkeley)

```mermaid
sequenceDiagram
    participant H as Host
    participant S as Server (master)
    participant G as Guest
    H->>S: start_game
    S->>H: time_request
    S->>G: time_request
    H-->>S: time_response(t_H)
    G-->>S: time_response(t_G)
    Note over S: offset_i = t_i + RTT_i/2 − t_recv<br/>average over {server = 0, clients within 30 s}
    S-->>H: time_adjust(avg − offset_H)
    S-->>G: time_adjust(avg − offset_G)
    S->>H: game_state(started, start_at)
    S->>G: game_state(started, start_at)
```

## Classes

```mermaid
classDiagram
    class RoomManager {
      +handle(member, message)
      -_start_roll()
      -_begin_sync()
      -_record_match()
    }
    class Room { code; status; seats; clock_offset }
    class Member { player_id; user_id; is_bot; connected }
    class ParquesRules { +roll(a,b) +play(pawn,mask) +claim_bonus(pawn) +legal_moves() }
    class Database { +register() +login() +record_match() +user_stats() +leaderboard() +win_probability() }
    class Strategy { <<module>> +evaluate_moves() +recommend() +choose_move() }
    class Berkeley { <<module>> +berkeley(samples) Result }
    class DiceSim { <<module>> +simulate_throw(rng) Throw }
    RoomManager "1" o-- "*" Room
    Room "1" o-- "*" Member
    Room --> ParquesRules
    RoomManager --> Database
    RoomManager --> Strategy
    RoomManager --> Berkeley
    RoomManager --> DiceSim

    class NetClient { +send(type, fields) +now() +wait_until(t) }
    class MultiplayerMenu
    class GameController { -_apply_net_message() -_roll_sequence() }
    class DiceThrow { +play(...) +play_recorded(playback) }
    class DicePlayback { +from_payload() +pose(die, t) }
    class ParquesRulesGD["ParquesRules (GDScript)"] { +load_snapshot(state) }
    MultiplayerMenu --> NetClient
    GameController --> NetClient
    GameController --> DiceThrow
    GameController --> ParquesRulesGD
    DiceThrow --> DicePlayback
```

`ParquesRules.gd` and `rules.py` implement the same rules. In an online match the local
copy is only a mirror used to animate; after every event the server's snapshot
corrects it if the two ever differ.

## Requirements coverage

| Requirement (course project) | Where |
|---|---|
| Server in Python, clients in any language | `server/` (Python 3, `websockets`); Godot clients |
| Threads and sockets | WebSocket sockets (`server.py`); worker pool (`--workers`) for dice, hashing, SQLite |
| 2–4 players, lobby locked while a match runs | `rooms.py` (`room_full`, `game_in_progress`) |
| Username on entry, visible to others | accounts (`db.py`), names in `room_state` |
| Distinct colors | `color_taken`, color picker in the room lobby |
| First turn decided by dice, others blocked | `opening` phase; `not_your_turn`; client input gating |
| Rules (doubles, jail, captures, safe squares, 3 doubles) | `rules.py` / `ParquesRules.gd` |
| Board drawn on the client, logic on the server | Godot 3D board; server is the only authority |
| Clock sync with the server (Berkeley) | `timesync.py`, `NetClient` (sequence above) |
| Register users, stats of recent matches | `register`/`login`, `stats` |
| Stats module: top winners, win probability | `leaderboard`, `win_probability` (Bayesian estimate) |
| Move recommendation with justification | `recommend` (`strategy.py`): ranked moves with reasons, es/en |
| Bot as one more player; players interact | `add_bot`, `chat`, bots comment on the game |
| Graphical board (+20%), Unity-class engine (+50%) | Godot 4 3D |
| Cloud deployment (+30%), web client | Web export, `server/Dockerfile`, `wss://` reverse proxy (not deployed yet) |
| Mobile client | Android export preset (`export_presets.cfg`; not tested on a device) |
| Class and architecture diagrams, AI references | this file; "AI-assisted work" in the README |
