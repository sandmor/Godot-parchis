import collections
import math
import random

from parques_server import dice_sim as sim


def test_values_are_valid_and_match_final_pose():
    for seed in range(20):
        throw = sim.simulate_throw(random.Random(seed))
        assert all(1 <= v <= 6 for v in throw.values)
        size = 2 * sim.FRAME_STRUCT.size
        assert len(throw.data) == throw.frames * size
        # El ultimo cuadro es la pose final: sus caras superiores dan los valores.
        for die in range(2):
            pos, q = sim.unpack_frame(throw.data, (throw.frames - 1) * size + die * sim.FRAME_STRUCT.size)
            m = sim._quat_matrix(q)
            top = max(sim.FACE_AXES, key=lambda f: sim.FACE_AXES[f][1] * m[1][sim.FACE_AXES[f][0]])
            assert top == throw.values[die]
            assert abs(pos[1] - (sim.INNER + sim.CORNER_RADIUS)) < 0.02  # apoyado en el suelo


def test_same_seed_same_throw_different_seed_differs():
    a = sim.simulate_throw(random.Random(7))
    b = sim.simulate_throw(random.Random(7))
    c = sim.simulate_throw(random.Random(8))
    assert a.data == b.data and a.values == b.values
    assert a.data != c.data


def test_dice_stay_inside_the_chamber_and_never_sink():
    for seed in range(8):
        throw = sim.simulate_throw(random.Random(100 + seed))
        size = sim.FRAME_STRUCT.size
        for frame in range(throw.frames):
            for die in range(2):
                (x, y, z), q = sim.unpack_frame(throw.data, frame * 2 * size + die * size)
                assert abs(x) < sim.WALL_X and abs(z) < sim.WALL_Z
                assert y > 0.3  # el centro nunca atraviesa el suelo
                assert math.isclose(sum(c * c for c in q), 1.0, abs_tol=1e-3)


def test_throw_settles_in_reasonable_time_and_is_compact():
    sizes, durations = [], []
    for seed in range(25):
        throw = sim.simulate_throw(random.Random(200 + seed))
        durations.append(throw.duration)
        sizes.append(len(throw.to_payload()["data"]))
    assert max(durations) < sim.MAX_TIME
    assert sum(durations) / len(durations) < 5.5
    assert sum(sizes) / len(sizes) < 9000  # base64, bytes


def test_impact_events_are_ordered_and_bounded_by_duration():
    throw = sim.simulate_throw(random.Random(3))
    assert throw.events, "una tirada real tiene rebotes"
    times = [e[0] for e in throw.events]
    assert times == sorted(times)
    assert all(0 <= e[1] <= 1 and e[2] > 0.65 for e in throw.events)
    assert times[-1] <= throw.duration + 0.5


def test_faces_are_not_wildly_biased():
    counts = collections.Counter()
    rolls = 150
    for seed in range(rolls):
        counts.update(sim.simulate_throw(random.Random(1000 + seed)).values)
    expected = 2 * rolls / 6
    chi2 = sum((counts[f] - expected) ** 2 / expected for f in range(1, 7))
    assert chi2 < 25, counts  # df=5: p < 0.0002
