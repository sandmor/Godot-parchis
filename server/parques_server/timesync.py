"""Algoritmo de Berkeley para sincronizar los relojes de una partida.

El servidor actua de maestro:

1. Envia `time_request` a cada cliente y apunta la hora (suya) del envio.
2. Cada cliente responde `time_response` con la hora de SU reloj.
3. Por cada cliente, el maestro estima su desfase respecto al reloj del
   maestro compensando la latencia con RTT/2:
       desfase = t_cliente + RTT/2 - t_recepcion
4. Promedia los desfases (el maestro cuenta como 0) descartando los relojes
   que se alejan mas de `max_skew` del maestro (relojes defectuosos).
5. A cada cliente le envia el *ajuste* que debe aplicar a su reloj
   (promedio - su desfase); el maestro mueve el suyo `promedio`.

Al terminar todos los relojes (el del servidor para esa sala, y los de los
clientes mas su ajuste) marcan la misma hora, la "hora de la sala", que se
usa para empezar la partida y reproducir las tiradas a la vez.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Hashable, Mapping

MAX_SKEW = 30.0  # segundos; relojes mas desviados no entran en el promedio


@dataclass(frozen=True)
class Sample:
    sent: float  # hora del maestro al enviar la peticion
    received: float  # hora del maestro al recibir la respuesta
    client: float  # hora del reloj del cliente indicada en la respuesta

    @property
    def rtt(self) -> float:
        return max(0.0, self.received - self.sent)

    @property
    def offset(self) -> float:
        """Cuanto adelanta (+) o atrasa (-) el reloj del cliente respecto al maestro."""
        return self.client + self.rtt / 2.0 - self.received


@dataclass(frozen=True)
class Result:
    master_adjust: float  # lo que el maestro suma a su reloj
    adjustments: dict  # cliente -> lo que suma a su reloj
    discarded: tuple  # clientes cuyo reloj no entro en el promedio


def berkeley(samples: Mapping[Hashable, Sample], max_skew: float = MAX_SKEW) -> Result:
    offsets = {key: s.offset for key, s in samples.items()}
    inliers = {key: off for key, off in offsets.items() if abs(off) <= max_skew}
    average = sum(inliers.values()) / (len(inliers) + 1)  # +1: el maestro, con desfase 0
    return Result(
        master_adjust=average,
        adjustments={key: average - off for key, off in offsets.items()},
        discarded=tuple(key for key in offsets if key not in inliers),
    )
