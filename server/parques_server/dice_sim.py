"""Simulacion fisica de los dados en el servidor.

El servidor lanza dos cubos con parametros aleatorios (los mismos rangos que
`DiceThrow._launch` en Godot), los deja caer dentro de la camara y devuelve:

* el valor de cada dado (la cara que queda arriba: es la unica fuente de azar),
* una reproduccion compacta (poses muestreadas) que todos los clientes siguen,
* los impactos fuertes, para sonidos y destellos.

No se elige el resultado: el resultado es lo que dicte la fisica.

Cada cubo es una esfera de radio `CORNER_RADIUS` en cada una de las 8 esquinas
de un cubo interior (el equivalente a un cubo biselado). Se integra a paso
fijo con impulsos secuenciales (rebote + friccion de Coulomb).
"""
from __future__ import annotations

import base64
import math
import random
import struct
from dataclasses import dataclass, field

# ------------------------------------------------------------------ geometria
HALF = 0.67  # semilado del cubo (1.34 / 2)
CORNER_RADIUS = 0.105  # bisel
INNER = HALF - CORNER_RADIUS
MASS = 1.0
INERTIA = MASS * (2 * HALF) ** 2 / 6.0  # cubo macizo, isotropo
INV_INERTIA = 1.0 / INERTIA

GRAVITY = 9.8 * 1.35
FLOOR_Y = 0.0
WALL_X = 4.08
WALL_Z = 2.74

RESTITUTION = 0.5  # die vs. superficie (la bola pierde energia en cada golpe)
FRICTION = 0.5
BOUNCE_THRESHOLD = 1.0  # por debajo de esta velocidad de impacto no rebota

STEP = 1.0 / 120.0
FPS = 60  # muestreo de la reproduccion
SAMPLE_EVERY = round(1.0 / STEP / FPS)
MAX_TIME = 10.0
REST_TIME = 0.25
ITERATIONS = 3
REST_DAMPING = 0.96  # por paso, solo para dados planos apoyados en el suelo

# Cara -> eje local (indice, signo). Debe coincidir con ReactorCube.NORMALS:
# 1:+Y 2:+Z 3:+X 4:-X 5:-Z 6:-Y
FACE_AXES = {1: (1, 1), 2: (2, 1), 3: (0, 1), 4: (0, -1), 5: (2, -1), 6: (1, -1)}

_CORNERS = [
    (sx * INNER, sy * INNER, sz * INNER)
    for sx in (-1, 1)
    for sy in (-1, 1)
    for sz in (-1, 1)
]

# ------------------------------------------------------------------ cuantizacion
POS_SCALE = 4096.0
QUAT_SCALE = 32767.0 / (math.sqrt(0.5))
FRAME_STRUCT = struct.Struct("<hhhBhhh")  # pos xyz, indice del mayor, 3 componentes


# ------------------------------------------------------------------ algebra minima
def _quat_mul(a, b):
    aw, ax, ay, az = a
    bw, bx, by, bz = b
    return (
        aw * bw - ax * bx - ay * by - az * bz,
        aw * bx + ax * bw + ay * bz - az * by,
        aw * by - ax * bz + ay * bw + az * bx,
        aw * bz + ax * by - ay * bx + az * bw,
    )


def _quat_norm(q):
    n = math.sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3])
    return (q[0] / n, q[1] / n, q[2] / n, q[3] / n)


def _quat_matrix(q):
    w, x, y, z = q
    return (
        (1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y)),
        (2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x)),
        (2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y)),
    )


def _random_quat(rng: random.Random):
    # Euler uniforme como el cliente (no hace falta que sea uniforme en SO(3)).
    ex, ey, ez = (rng.uniform(-math.pi, math.pi) for _ in range(3))
    qx = (math.cos(ex / 2), math.sin(ex / 2), 0.0, 0.0)
    qy = (math.cos(ey / 2), 0.0, math.sin(ey / 2), 0.0)
    qz = (math.cos(ez / 2), 0.0, 0.0, math.sin(ez / 2))
    return _quat_norm(_quat_mul(_quat_mul(qy, qx), qz))


class Die:
    __slots__ = ("p", "v", "w", "q", "m", "offsets", "cooldown")

    def __init__(self, p, v, w, q) -> None:
        self.p = list(p)
        self.v = list(v)
        self.w = list(w)
        self.q = q
        self.m = _quat_matrix(q)
        self.cooldown = 0.0
        self.refresh()

    def refresh(self) -> None:
        """Recalcula las esquinas (solo cambian cuando el dado gira)."""
        m = self.m
        self.offsets = [
            (
                m[0][0] * cx + m[0][1] * cy + m[0][2] * cz,
                m[1][0] * cx + m[1][1] * cy + m[1][2] * cz,
                m[2][0] * cx + m[2][1] * cy + m[2][2] * cz,
            )
            for cx, cy, cz in _CORNERS
        ]

    def corner_offsets(self):
        return self.offsets

    def top_face(self) -> int:
        best, best_up = 1, -2.0
        for face, (axis, sign) in FACE_AXES.items():
            up = sign * self.m[1][axis]
            if up > best_up:
                best, best_up = face, up
        return best

    def flatness(self) -> float:
        return max(sign * self.m[1][axis] for axis, sign in FACE_AXES.values())


@dataclass
class Throw:
    """Resultado de una tirada lista para enviar."""

    values: list[int]
    fps: int
    frames: int
    duration: float
    data: bytes
    events: list[list] = field(default_factory=list)  # [t, dado, fuerza]

    def to_payload(self) -> dict:
        return {
            "fps": self.fps,
            "frames": self.frames,
            "duration": round(self.duration, 3),
            "data": base64.b64encode(self.data).decode("ascii"),
            "events": self.events,
        }


def _apply_impulse(die: Die, point, n, other: Die | None, e: float, mu: float, events, time, index, other_index):
    """Impulso normal + friccion en `point` (mundo) con normal `n` hacia el dado."""
    ra = (point[0] - die.p[0], point[1] - die.p[1], point[2] - die.p[2])
    va = (
        die.v[0] + die.w[1] * ra[2] - die.w[2] * ra[1],
        die.v[1] + die.w[2] * ra[0] - die.w[0] * ra[2],
        die.v[2] + die.w[0] * ra[1] - die.w[1] * ra[0],
    )
    rb = (0.0, 0.0, 0.0)
    if other is not None:
        rb = (point[0] - other.p[0], point[1] - other.p[1], point[2] - other.p[2])
        va = (
            va[0] - (other.v[0] + other.w[1] * rb[2] - other.w[2] * rb[1]),
            va[1] - (other.v[1] + other.w[2] * rb[0] - other.w[0] * rb[2]),
            va[2] - (other.v[2] + other.w[0] * rb[1] - other.w[1] * rb[0]),
        )
    vn = va[0] * n[0] + va[1] * n[1] + va[2] * n[2]
    if vn >= 0:
        return 0.0
    bounce = e if -vn > BOUNCE_THRESHOLD else 0.0

    def effective(r):
        cx = r[1] * n[2] - r[2] * n[1]
        cy = r[2] * n[0] - r[0] * n[2]
        cz = r[0] * n[1] - r[1] * n[0]
        return INV_INERTIA * (cx * cx + cy * cy + cz * cz)

    inv_mass = 1.0 / MASS + effective(ra) + (1.0 / MASS + effective(rb) if other is not None else 0.0)
    jn = -(1.0 + bounce) * vn / inv_mass
    _impulse(die, ra, n, jn, 1.0)
    if other is not None:
        _impulse(other, rb, n, jn, -1.0)
    # Friccion: opone la velocidad tangencial, limitada por Coulomb.
    t = (va[0] - vn * n[0], va[1] - vn * n[1], va[2] - vn * n[2])
    tl = math.sqrt(t[0] * t[0] + t[1] * t[1] + t[2] * t[2])
    if tl > 1e-6:
        t = (t[0] / tl, t[1] / tl, t[2] / tl)

        def effective_t(r):
            cx = r[1] * t[2] - r[2] * t[1]
            cy = r[2] * t[0] - r[0] * t[2]
            cz = r[0] * t[1] - r[1] * t[0]
            return INV_INERTIA * (cx * cx + cy * cy + cz * cz)

        inv_t = 1.0 / MASS + effective_t(ra) + (1.0 / MASS + effective_t(rb) if other is not None else 0.0)
        jt = min(tl / inv_t, mu * jn)
        _impulse(die, ra, t, -jt, 1.0)
        if other is not None:
            _impulse(other, rb, t, -jt, -1.0)
    if jn > 0.65:
        for d, i in ((die, index), (other, other_index)):
            if d is not None and d.cooldown <= 0:
                d.cooldown = 0.09
                events.append([round(time, 3), i, round(jn, 2)])
    return jn


def _impulse(die: Die, r, direction, magnitude, sign) -> None:
    jx, jy, jz = (direction[0] * magnitude * sign, direction[1] * magnitude * sign, direction[2] * magnitude * sign)
    die.v[0] += jx / MASS
    die.v[1] += jy / MASS
    die.v[2] += jz / MASS
    die.w[0] += INV_INERTIA * (r[1] * jz - r[2] * jy)
    die.w[1] += INV_INERTIA * (r[2] * jx - r[0] * jz)
    die.w[2] += INV_INERTIA * (r[0] * jy - r[1] * jx)


_WALLS = (
    # (eje, signo del limite, limite): la normal apunta al interior
    (1, 1, FLOOR_Y),
    (0, 1, -WALL_X),
    (0, -1, WALL_X),
    (2, 1, -WALL_Z),
    (2, -1, WALL_Z),
)


def _collide_surfaces(die: Die, index: int, events, time: float) -> None:
    for off in die.corner_offsets():
        center = (die.p[0] + off[0], die.p[1] + off[1], die.p[2] + off[2])
        for axis, sign, limit in _WALLS:
            gap = (center[axis] - limit) * sign - CORNER_RADIUS
            if gap >= 0:
                continue
            n = [0.0, 0.0, 0.0]
            n[axis] = float(sign)
            point = (center[0] - n[0] * CORNER_RADIUS, center[1] - n[1] * CORNER_RADIUS, center[2] - n[2] * CORNER_RADIUS)
            _apply_impulse(die, point, n, None, RESTITUTION, FRICTION, events, time, index, -1)
            push = -gap * 0.8
            die.p[axis] += sign * push


def _collide_dice(a: Die, b: Die, ia: int, ib: int, events, time: float) -> None:
    """Esferas de las esquinas de un dado contra el cubo biselado del otro."""
    reach = 2 * CORNER_RADIUS
    for first, second, i1, i2 in ((a, b, ia, ib), (b, a, ib, ia)):
        mt = second.m
        for off in first.offsets:
            c = (first.p[0] + off[0], first.p[1] + off[1], first.p[2] + off[2])
            d = (c[0] - second.p[0], c[1] - second.p[1], c[2] - second.p[2])
            # Coordenadas locales en el segundo dado (matriz ortonormal: traspuesta).
            local = [
                mt[0][0] * d[0] + mt[1][0] * d[1] + mt[2][0] * d[2],
                mt[0][1] * d[0] + mt[1][1] * d[1] + mt[2][1] * d[2],
                mt[0][2] * d[0] + mt[1][2] * d[1] + mt[2][2] * d[2],
            ]
            nearest = [max(-INNER, min(INNER, v)) for v in local]
            delta = [local[k] - nearest[k] for k in range(3)]
            dist = math.sqrt(delta[0] ** 2 + delta[1] ** 2 + delta[2] ** 2)
            if dist >= reach:
                continue
            if dist < 1e-9:  # centro dentro del cubo interior: sale por la cara mas cercana
                axis = min(range(3), key=lambda k: INNER - abs(local[k]))
                delta = [0.0, 0.0, 0.0]
                delta[axis] = 1.0 if local[axis] >= 0 else -1.0
                dist = 0.0
            else:
                delta = [v / dist for v in delta]
            # Normal en mundo: del segundo dado hacia el primero.
            n = (
                mt[0][0] * delta[0] + mt[0][1] * delta[1] + mt[0][2] * delta[2],
                mt[1][0] * delta[0] + mt[1][1] * delta[1] + mt[1][2] * delta[2],
                mt[2][0] * delta[0] + mt[2][1] * delta[1] + mt[2][2] * delta[2],
            )
            point = (c[0] - n[0] * CORNER_RADIUS, c[1] - n[1] * CORNER_RADIUS, c[2] - n[2] * CORNER_RADIUS)
            _apply_impulse(first, point, n, second, RESTITUTION, FRICTION, events, time, i1, i2)
            push = (reach - dist) * 0.4
            for k in range(3):
                first.p[k] += n[k] * push
                second.p[k] -= n[k] * push


def _integrate(die: Die, time: float) -> None:
    die.v[1] -= GRAVITY * STEP
    braking = min(max((time - 2.8) / 2.0, 0.0), 1.0)
    lin = 0.08 + (1.4 - 0.08) * braking
    ang = 0.18 + (2.2 - 0.18) * braking
    k_l = max(0.0, 1.0 - lin * STEP)
    k_a = max(0.0, 1.0 - ang * STEP)
    if die.p[1] < 0.69 and die.flatness() > 0.99:
        # Equivalente al "sleep" de un motor: un dado plano apoyado pierde energia rapido.
        k_l = min(k_l, REST_DAMPING)
        k_a = min(k_a, REST_DAMPING)
    die.v[0] *= k_l
    die.v[1] *= k_l
    die.v[2] *= k_l
    die.w[0] *= k_a
    die.w[1] *= k_a
    die.w[2] *= k_a
    die.p[0] += die.v[0] * STEP
    die.p[1] += die.v[1] * STEP
    die.p[2] += die.v[2] * STEP
    wx, wy, wz = die.w
    if wx or wy or wz:
        half = STEP * 0.5
        dq = _quat_mul((0.0, wx, wy, wz), die.q)
        die.q = _quat_norm(
            (die.q[0] + dq[0] * half, die.q[1] + dq[1] * half, die.q[2] + dq[2] * half, die.q[3] + dq[3] * half)
        )
        die.m = _quat_matrix(die.q)
        die.refresh()
    die.cooldown = max(0.0, die.cooldown - STEP)


def _launch(rng: random.Random) -> list[Die]:
    dice = []
    for index in range(2):
        side = -1.0 if index == 0 else 1.0
        p = (
            side * rng.uniform(1.8, 2.65),
            rng.uniform(2.4, 3.0),
            rng.uniform(-1.45, -0.65),
        )
        q = _random_quat(rng)
        v = (-side * rng.uniform(1.8, 3.6), rng.uniform(2.0, 3.4), rng.uniform(0.9, 2.7))
        w = (rng.uniform(-12, 12), rng.uniform(-10, 10), rng.uniform(-12, 12))
        dice.append(Die(p, v, w, q))
    return dice


def _pack_die(die: Die) -> bytes:
    q = die.q
    largest = max(range(4), key=lambda k: abs(q[k]))
    sign = -1.0 if q[largest] < 0 else 1.0  # q y -q son la misma rotacion
    rest = [sign * q[k] for k in range(4) if k != largest]
    return FRAME_STRUCT.pack(
        *(max(-32767, min(32767, round(c * POS_SCALE))) for c in die.p),
        largest,
        *(max(-32767, min(32767, round(c * QUAT_SCALE))) for c in rest),
    )


def unpack_frame(blob: bytes, offset: int = 0):
    """Decodifica una pose (posicion, cuaternion w,x,y,z). Para tests y clientes de referencia."""
    px, py, pz, largest, a, b, c = FRAME_STRUCT.unpack_from(blob, offset)
    rest = [a / QUAT_SCALE, b / QUAT_SCALE, c / QUAT_SCALE]
    biggest = math.sqrt(max(0.0, 1.0 - sum(r * r for r in rest)))
    q = [0.0] * 4
    it = iter(rest)
    for k in range(4):
        q[k] = biggest if k == largest else next(it)
    return (px / POS_SCALE, py / POS_SCALE, pz / POS_SCALE), tuple(q)


def simulate_throw(rng: random.Random | None = None) -> Throw:
    """Tira dos dados. Devuelve valores y reproduccion; el azar viene de `rng`."""
    rng = rng or random.Random()
    dice = _launch(rng)
    events: list[list] = []
    frames = bytearray()
    time = 0.0
    step = 0
    settled_for = 0.0
    next_nudge = 5.0
    while time < MAX_TIME:
        if step % SAMPLE_EVERY == 0:
            frames += _pack_die(dice[0]) + _pack_die(dice[1])
        for index, die in enumerate(dice):
            _integrate(die, time)
        for _ in range(ITERATIONS):
            for index, die in enumerate(dice):
                _collide_surfaces(die, index, events, time)
            _collide_dice(dice[0], dice[1], 0, 1, events, time)
        time += STEP
        step += 1
        quiet = time > 0.7
        for die in dice:
            speed = math.sqrt(die.v[0] ** 2 + die.v[1] ** 2 + die.v[2] ** 2)
            spin = math.sqrt(die.w[0] ** 2 + die.w[1] ** 2 + die.w[2] ** 2)
            if not (die.flatness() > 0.995 and die.p[1] < 0.8 and speed < 0.16 and spin < 0.22):
                quiet = False
        settled_for = settled_for + STEP if quiet else 0.0
        if settled_for >= REST_TIME:
            break
        if time > next_nudge and not quiet:
            # Dados apoyados uno en otro o ladeados: empujon fisico pequeno,
            # sin tocar el numero de ninguna cara (como en el cliente).
            next_nudge = time + 1.0
            for die in dice:
                if die.flatness() <= 0.995:
                    angle = rng.uniform(0, math.tau)
                    die.v[0] += 1.4 * math.cos(angle)
                    die.v[2] += 1.4 * math.sin(angle)
                    die.v[1] += 1.6
    frames += _pack_die(dice[0]) + _pack_die(dice[1])  # pose final exacta
    count = len(frames) // (2 * FRAME_STRUCT.size)
    return Throw(
        values=[dice[0].top_face(), dice[1].top_face()],
        fps=FPS,
        frames=count,
        duration=(count - 1) / FPS,
        data=bytes(frames),
        events=events,
    )
