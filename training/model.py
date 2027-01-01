"""Hinted GRU, ~1M parameters. MLX for training; runtime.py is the numpy twin."""
import mlx.core as mx
import mlx.nn as nn
from hintspec import N_FID

VOCAB = 256


class HintedGRU(nn.Module):
    def __init__(self, d=64, hidden=512):
        super().__init__()
        self.d, self.hidden = d, hidden
        s = 1.0 / hidden ** 0.5
        self.E = mx.random.normal((VOCAB, d)) * 0.1
        self.Wx = mx.random.uniform(-s, s, (3 * hidden, d))
        self.Wh = mx.random.uniform(-s, s, (3 * hidden, hidden))
        self.bx = mx.zeros((3 * hidden,))
        self.bhn = mx.zeros((hidden,))
        self.P = mx.random.uniform(-s, s, (d, hidden))
        self.bo = mx.zeros((VOCAB,))
        # Trust: a learned scale on the hinted byte's embedding plus a learned
        # embedding, per (source, level, count bucket, purity bucket).
        self.a_in = mx.full((N_FID,), 0.1)
        self.a_out = mx.full((N_FID,), 0.1)
        self.T_in = mx.zeros((N_FID, d))
        self.T_out = mx.zeros((N_FID, d))
        self.s_in = mx.array(1.0)
        self.s_out = mx.array(1.0)

    def hint_vec(self, fid, hb, a, T):
        mask = (fid > 0).astype(mx.float32)[..., None]
        v = a[fid][..., None] * self.E[hb] + T[fid]
        return (v * mask).sum(axis=-2)

    def __call__(self, x, fid, hb, h=None):
        """x [B,T] bytes; fid, hb [B,T,S]. Returns logits [B,T,256]."""
        B, T = x.shape
        H = self.hidden
        inp = self.E[x] + self.s_in * self.hint_vec(fid, hb, self.a_in, self.T_in)
        gx = inp @ self.Wx.T + self.bx
        if h is None:
            h = mx.zeros((B, H))
        hs = []
        WhT = self.Wh.T
        for t in range(T):
            gh = h @ WhT
            g = gx[:, t]
            r = mx.sigmoid(g[:, :H] + gh[:, :H])
            z = mx.sigmoid(g[:, H:2 * H] + gh[:, H:2 * H])
            n = mx.tanh(g[:, 2 * H:] + r * (gh[:, 2 * H:] + self.bhn))
            h = (1 - z) * n + z * h
            hs.append(h)
        hs = mx.stack(hs, axis=1)
        o = hs @ self.P.T + self.s_out * self.hint_vec(fid, hb, self.a_out, self.T_out)
        return o @ self.E.T + self.bo


def n_params(model):
    from mlx.utils import tree_flatten
    return sum(v.size for _, v in tree_flatten(model.parameters()))
