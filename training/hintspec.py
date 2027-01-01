"""Hint index: the single source of truth for hint semantics.

The Swift runtime (Sources/GhostCore/HintIndex.swift) is a line-for-line port of
this file, and Tests/GhostCoreTests checks it against vectors generated here.
Training-time and typing-time hints must be bit-identical, so change both or neither.

Structure: an LZ77-style hash chain over a byte stream. Appending is O(1), so the
index is current the moment text is committed. A query walks the most recent
MAX_CAND earlier places where the last 3 bytes matched, measures how far back
each match extends, and reports, per match-length level, the most common next
byte with its count and purity.
"""
import numpy as np

try:
    from numba import njit
except ImportError:  # works without numba, just slowly
    def njit(*a, **k):
        if a and callable(a[0]):
            return a[0]
        return lambda f: f

SEP = 0x1E            # record separator: start of a new typing session / end of text
MIN_MATCH = 3
LEVELS = np.array([3, 5, 8, 12, 20], dtype=np.int64)   # match length >= level
N_LEVELS = 5
MAX_MATCH = 20
MAX_CAND = 64
HASH_BITS = 18
N_CNT, N_PUR, N_SRC = 6, 5, 2      # sources: 0 = this app, 1 = all apps
N_SLOTS = N_SRC * N_LEVELS         # 10 hint slots per position
N_FID = 1 + N_SRC * N_LEVELS * N_CNT * N_PUR   # 301; fid 0 = empty slot


@njit(cache=True)
def hash3(b0, b1, b2):
    key = np.int64(b0) | (np.int64(b1) << 8) | (np.int64(b2) << 16)
    return ((key * 2654435761) & 0xFFFFFFFF) >> (32 - HASH_BITS)


@njit(cache=True)
def count_bucket(n):
    if n <= 1: return 0
    if n == 2: return 1
    if n <= 4: return 2
    if n <= 8: return 3
    if n <= 16: return 4
    return 5


@njit(cache=True)
def purity_bucket(top, n):   # integer arithmetic only, so Swift matches exactly
    if top == n: return 4
    if top * 10 >= 9 * n: return 3
    if top * 10 >= 7 * n: return 2
    if top * 10 >= 5 * n: return 1
    return 0


@njit(cache=True)
def index_append(buf, prev, head, n, b):
    buf[n] = b
    if n >= MIN_MATCH:
        h = hash3(buf[n - 3], buf[n - 2], buf[n - 1])
        prev[n] = head[h]
        head[h] = n
    else:
        prev[n] = -1
    return n + 1


@njit(cache=True)
def index_query(buf, prev, head, n, ctx, cstart, cend, src, out_fid, out_hb, off):
    """Hints for the byte that follows ctx[cstart:cend]. Writes N_LEVELS slots at `off`."""
    for j in range(N_LEVELS):
        out_fid[off + j] = 0
        out_hb[off + j] = 0
    L = cend - cstart
    if L < MIN_MATCH or n <= MIN_MATCH:
        return
    counts = np.zeros((N_LEVELS, 256), dtype=np.int32)
    tot = np.zeros(N_LEVELS, dtype=np.int32)
    topc = np.zeros(N_LEVELS, dtype=np.int32)
    topb = np.zeros(N_LEVELS, dtype=np.int32)
    p = head[hash3(ctx[cend - 3], ctx[cend - 2], ctx[cend - 1])]
    steps = 0
    while p >= 0 and steps < MAX_CAND:
        steps += 1
        maxk = min(MAX_MATCH, min(p, L))
        k = 0
        while k < maxk and buf[p - 1 - k] == ctx[cend - 1 - k]:
            k += 1
        if k >= MIN_MATCH:
            nb = buf[p]
            for j in range(N_LEVELS):
                if k < LEVELS[j]:
                    break
                tot[j] += 1
                counts[j, nb] += 1
                if counts[j, nb] > topc[j]:   # ties: the more recent byte keeps the top
                    topc[j] = counts[j, nb]
                    topb[j] = nb
        p = prev[p]
    for j in range(N_LEVELS):
        if tot[j] > 0:
            out_fid[off + j] = (1 + src * (N_LEVELS * N_CNT * N_PUR) + j * (N_CNT * N_PUR)
                                + count_bucket(tot[j]) * N_PUR + purity_bucket(topc[j], tot[j]))
            out_hb[off + j] = topb[j]


@njit(cache=True)
def build_hints(stream, doc_start, doc_end, doc_app, n_apps, commit_mask):
    """Causal hints for a whole author stream, simulating delayed commits.

    stream[doc_start[d]] is SEP. Text only becomes visible to the indexes at
    commit points, as in the app, where typing is committed on pause/newline.
    """
    N = stream.shape[0]
    fid = np.zeros((N, N_SLOTS), dtype=np.uint16)
    hb = np.zeros((N, N_SLOTS), dtype=np.uint8)
    H = 1 << HASH_BITS
    abuf = np.zeros((n_apps, N), dtype=np.uint8)
    aprev = np.full((n_apps, N), -1, dtype=np.int32)
    ahead = np.full((n_apps, H), -1, dtype=np.int32)
    an = np.zeros(n_apps, dtype=np.int64)
    gbuf = np.zeros(N, dtype=np.uint8)
    gprev = np.full(N, -1, dtype=np.int32)
    ghead = np.full(H, -1, dtype=np.int32)
    gn = 0
    for d in range(doc_start.shape[0]):
        s, e, a = doc_start[d], doc_end[d], doc_app[d]
        committed = s
        for i in range(s, e):
            cs = max(s, i + 1 - MAX_MATCH)
            index_query(abuf[a], aprev[a], ahead[a], an[a], stream, cs, i + 1, 0, fid[i], hb[i], 0)
            index_query(gbuf, gprev, ghead, gn, stream, cs, i + 1, 1, fid[i], hb[i], N_LEVELS)
            if commit_mask[i] or i == e - 1:
                for q in range(committed, i + 1):
                    an[a] = index_append(abuf[a], aprev[a], ahead[a], an[a], stream[q])
                    gn = index_append(gbuf, gprev, ghead, gn, stream[q])
                committed = i + 1
    return fid, hb


class HintIndex:
    """Growable wrapper used by the numpy runtime, evaluation and test vectors."""

    def __init__(self, cap=1 << 12):
        self.buf = np.zeros(cap, dtype=np.uint8)
        self.prev = np.full(cap, -1, dtype=np.int32)
        self.head = np.full(1 << HASH_BITS, -1, dtype=np.int32)
        self.n = 0

    def append(self, data: bytes):
        need = self.n + len(data)
        if need > len(self.buf):
            cap = max(need, 2 * len(self.buf))
            self.buf = np.concatenate([self.buf, np.zeros(cap - len(self.buf), np.uint8)])
            self.prev = np.concatenate([self.prev, np.full(cap - len(self.prev), -1, np.int32)])
        for b in data:
            self.n = index_append(self.buf, self.prev, self.head, self.n, b)


def hints_for(app, glob, ctx: np.ndarray):
    """ctx: uint8 array, the bytes before the cursor (SEP-prefixed at field start)."""
    fid = np.zeros(N_SLOTS, dtype=np.uint16)
    hb = np.zeros(N_SLOTS, dtype=np.uint8)
    cs = max(0, len(ctx) - MAX_MATCH)
    if app is not None:
        index_query(app.buf, app.prev, app.head, app.n, ctx, cs, len(ctx), 0, fid, hb, 0)
    if glob is not None:
        index_query(glob.buf, glob.prev, glob.head, glob.n, ctx, cs, len(ctx), 1, fid, hb, N_LEVELS)
    return fid, hb
