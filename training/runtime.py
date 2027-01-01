"""Numpy reference runtime: exactly what the Swift app computes while you type."""
import json, struct
import numpy as np
from hintspec import SEP, N_SLOTS, hints_for

NAMES = ["E", "Wx", "Wh", "bx", "bhn", "P", "bo", "a_in", "a_out", "T_in", "T_out", "s_in", "s_out"]
NOHINT = (np.zeros(N_SLOTS, np.uint16), np.zeros(N_SLOTS, np.uint8))


def save_gtw(path, weights: dict, meta: dict):
    """GTW1: magic, u32 header length, JSON header, raw little-endian float32."""
    tensors, blobs, off = {}, [], 0
    for k in NAMES:
        a = np.ascontiguousarray(np.asarray(weights[k], dtype="<f4"))
        tensors[k] = {"shape": list(a.shape), "offset": off, "count": int(a.size)}
        blobs.append(a.tobytes()); off += a.size
    header = json.dumps({"tensors": tensors, "meta": meta}).encode()
    with open(path, "wb") as f:
        f.write(b"GTW1" + struct.pack("<I", len(header)) + header + b"".join(blobs))


def load_gtw(path):
    with open(path, "rb") as f:
        raw = f.read()
    assert raw[:4] == b"GTW1"
    (hl,) = struct.unpack("<I", raw[4:8])
    header = json.loads(raw[8:8 + hl])
    data = np.frombuffer(raw, dtype="<f4", offset=8 + hl)
    w = {k: data[t["offset"]:t["offset"] + t["count"]].reshape(t["shape"]) for k, t in header["tensors"].items()}
    return w, header["meta"]


def _sig(x):
    return 1.0 / (1.0 + np.exp(-x))


class Model:
    def __init__(self, w, meta):
        self.w = {k: np.asarray(v, np.float32) for k, v in w.items()}
        self.H = self.w["Wh"].shape[1]
        self.temp = float(meta.get("temperature", 1.0))

    def zero(self):
        return np.zeros(self.H, np.float32)

    def step(self, h, byte, fid, hb):
        w, H = self.w, self.H
        m = fid > 0
        E = w["E"]
        vin = (w["a_in"][fid][:, None] * E[hb] + w["T_in"][fid])[m].sum(0)
        vout = (w["a_out"][fid][:, None] * E[hb] + w["T_out"][fid])[m].sum(0)
        x = E[byte] + w["s_in"] * vin
        gx = w["Wx"] @ x + w["bx"]
        gh = w["Wh"] @ h
        r = _sig(gx[:H] + gh[:H])
        z = _sig(gx[H:2 * H] + gh[H:2 * H])
        n = np.tanh(gx[2 * H:] + r * (gh[2 * H:] + w["bhn"]))
        h = ((1 - z) * n + z * h).astype(np.float32)
        o = w["P"] @ h + w["s_out"] * vout
        return h, (E @ o + w["bo"]).astype(np.float32)

    def probs(self, logits):
        x = logits.astype(np.float64) / self.temp
        x -= x.max()
        p = np.exp(x)
        return p / p.sum()


def rollout(model, h, logits, ctx, app, glob, floor=0.2, max_bytes=48, use_hints=True):
    """Greedy continuation. Returns (bytes, [(length, confidence)]) where each
    pair is a word boundary reached with that cumulative probability. The
    suggestion for a threshold tau is the longest length whose confidence >= tau.
    """
    out, cum, goods = [], 1.0, []
    ctx = list(ctx)
    while len(out) < max_bytes:
        p = model.probs(logits)
        b = int(p.argmax())
        cum *= float(p[b])
        if cum < floor:
            break
        if b in (32, 10, 9, SEP) and out and (not goods or goods[-1][0] != len(out)):
            goods.append((len(out), cum))
        if b in (10, SEP):
            break
        out.append(b)
        fid, hb = hints_for(app, glob, np.array(ctx + out, np.uint8)) if use_hints else NOHINT
        h, logits = model.step(h, b, fid, hb)
    return bytes(out), goods


def pick(out, goods, tau, min_len=2):
    best = 0
    for n, c in goods:
        if c >= tau:
            best = n
    s = out[:best]
    return s if len(s.strip()) >= min_len else b""
