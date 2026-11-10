#!/usr/bin/env python3
"""Independent scalar implementation of the documented ising-q24-v1 contract.

Intentionally uses explicit coordinate loops and unbounded Python integers,
masking every random integer operation; imports no native implementation.
"""
import math

MASK = (1 << 32) - 1
Q = 1 << 24


def mix(x):
    x &= MASK
    x = ((x ^ (x >> 16)) * 0x85EBCA6B) & MASK
    x = ((x ^ (x >> 13)) * 0xC2B2AE35) & MASK
    return x ^ (x >> 16)


def thresholds(temp):
    values = []
    for field in (-4, -2, 0, 2, 4):
        z = 2 * field / temp
        e = math.exp(-abs(z))
        p = e / (1 + e) if z < 0 else 1 / (1 + e)
        values.append(math.floor(Q * p + 0.5))
    return values


def initialize(size, seed):
    state = []
    for _ in range(size * size):
        seed = (seed + 0x6D2B79F5) & MASK
        t = ((seed ^ (seed >> 15)) * (seed | 1)) & MASK
        t ^= (t + ((t ^ (t >> 7)) * (t | 61))) & MASK
        state.append(1 if (t ^ (t >> 14)) < (1 << 31) else -1)
    return state


def evolve(state, size, cutoffs, seed, step, parity):
    # Read a frozen half-step input: independence of same-colour cells must
    # make this agree with the native in-place update on an even periodic grid.
    before = state[:]
    for row in range(size):
        for col in range(size):
            if (row + col) % 2 != parity:
                continue
            field = sum(before[(r % size) * size + c % size] for r, c in (
                (row - 1, col), (row + 1, col), (row, col - 1), (row, col + 1)))
            key = (row * size + col) * 0x9E3779B9 + step * 0x6D2B79F5 + parity * 0x12345678 + mix(seed)
            state[row * size + col] = 1 if (mix(key) >> 8) < cutoffs[(field + 4) // 2] else -1


def encode(state):
    return bytes(int(s > 0) for s in state)


def energy(state, size):
    return -sum(state[r * size + c] * (state[r * size + (c + 1) % size] +
                state[((r + 1) % size) * size + c]) for r in range(size) for c in range(size))


def checksum(raw):
    h = 14695981039346656037
    for b in raw:
        h = ((h ^ b) * 1099511628211) & ((1 << 64) - 1)
    return f'{h:016x}'


def trajectory(size, temp, steps, seed):
    state = initialize(size, seed)
    p = thresholds(temp)
    trace = bytearray(encode(state))
    for step in range(steps):
        for parity in range(2):
            evolve(state, size, p, seed, step, parity)
            trace.extend(encode(state))
    raw = encode(state)
    return bytes(trace), raw, dict(cutoffs=p, magnetization_sum=sum(state),
                                  energy=energy(state, size), state_fnv1a64=checksum(raw))
