"""Train the hinted GRU once, on generic text. No personal data involved.

  python train.py --data data/enron --out out --steps 40000
"""
import argparse, os, time, math, json
import numpy as np
import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optim
from mlx.utils import tree_flatten
from model import HintedGRU, n_params
from runtime import save_gtw, NAMES


def batch(d, lo, hi, B, T, rng, hints="train"):
    if hi - lo <= T:
        raise ValueError("Each data split must contain more bytes than --seq")
    s = rng.integers(lo, hi - T, B)
    idx = s[:, None] + np.arange(T)[None]
    x, y = d["tok"][idx], d["tok"][idx + 1]
    fid, hb = d["fid"][idx].astype(np.int32), d["hb"][idx].astype(np.int32)
    if hints == "off":
        fid[:] = 0
    elif hints == "train":
        # Hint dropout. A new user has an empty index, and the app replays
        # context without hints after a cursor jump, so the backbone must stay
        # useful on its own and cope with hints switching on mid-sequence.
        u = rng.random(B)
        for b in range(B):
            if u[b] < 0.10:
                fid[b] = 0
            elif u[b] < 0.40:
                fid[b, :rng.integers(1, T)] = 0
    return (mx.array(x.astype(np.int32)), mx.array(y.astype(np.int32)), mx.array(fid), mx.array(hb))


def loss_fn(model, x, y, fid, hb):
    return nn.losses.cross_entropy(model(x, fid, hb), y, reduction="mean")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", required=True); ap.add_argument("--out", default="out")
    ap.add_argument("--steps", type=int, default=40000); ap.add_argument("--batch", type=int, default=64)
    ap.add_argument("--seq", type=int, default=256); ap.add_argument("--lr", type=float, default=2e-3)
    ap.add_argument("--hidden", type=int, default=512); ap.add_argument("--d", type=int, default=64)
    ap.add_argument("--eval-every", type=int, default=1000); ap.add_argument("--seed", type=int, default=0)
    a = ap.parse_args()
    d = np.load(os.path.join(a.data, "data.npz"))
    d = {k: d[k] for k in d.files}
    N, vs = len(d["tok"]), int(d["val_start"])
    rng = np.random.default_rng(a.seed); mx.random.seed(a.seed)
    model = HintedGRU(a.d, a.hidden)
    print(f"params: {n_params(model):,}  train bytes: {vs:,}  val bytes: {N - vs:,}")
    sched = optim.join_schedules([optim.linear_schedule(0, a.lr, 200),
                                  optim.cosine_decay(a.lr, max(1, a.steps - 200), a.lr * 0.05)], [200])
    opt = optim.AdamW(learning_rate=sched, weight_decay=0.01)
    lg = nn.value_and_grad(model, loss_fn)

    os.makedirs(a.out, exist_ok=True)
    metrics = []

    def export(step, temperature=1.0):
        w = {k.replace(".", "_"): np.array(v) for k, v in tree_flatten(model.parameters())}
        assert set(w) == set(NAMES), sorted(w)
        target = os.path.join(a.out, "model.gtw")
        save_gtw(target + ".tmp", w, {"temperature": float(temperature),
                 "hidden": a.hidden, "d": a.d, "steps": step})
        os.replace(target + ".tmp", target)

    def evaluate(hints, n=8):
        r = np.random.default_rng(1)
        return float(np.mean([loss_fn(model, *batch(d, vs, N, a.batch, a.seq, r, hints)).item() for _ in range(n)]))

    t0 = time.time()
    for step in range(1, a.steps + 1):
        loss, grads = lg(model, *batch(d, 0, vs, a.batch, a.seq, rng))
        grads, _ = optim.clip_grad_norm(grads, 1.0)
        opt.update(model, grads)
        mx.eval(model.parameters(), opt.state, loss)
        if step % 50 == 0:
            print(f"step {step} loss {loss.item():.4f} ({time.time() - t0:.0f}s)", flush=True)
        if step % a.eval_every == 0 or step == a.steps:
            on, off = evaluate('on'), evaluate('off')
            metrics.append({"step": step, "validation_hints": on, "validation_plain": off})
            print(f"  val nats/byte: hints on {on:.4f} | hints off {off:.4f}", flush=True)
            export(step)

    # Temperature calibration on validation authors: the app thresholds on
    # probability, so the probabilities have to mean what they say.
    r = np.random.default_rng(2)
    logits, ys = [], []
    for _ in range(8):
        x, y, fid, hb = batch(d, vs, N, a.batch, a.seq, r, "on")
        logits.append(np.array(model(x, fid, hb)).reshape(-1, 256).astype(np.float64)); ys.append(np.array(y).reshape(-1))
    logits, ys = np.concatenate(logits), np.concatenate(ys)

    def nll(T):
        z = logits / T
        z -= z.max(1, keepdims=True)
        return float(np.mean(np.log(np.exp(z).sum(1)) - z[np.arange(len(ys)), ys]))
    temp = min(np.arange(0.6, 1.81, 0.05), key=nll)
    print(f"temperature {temp:.2f} (nll {nll(1.0):.4f} -> {nll(temp):.4f})")

    export(a.steps, temp)
    with open(os.path.join(a.out, "metrics.json"), "w") as f:
        json.dump({"arguments": vars(a), "parameters": n_params(model),
                   "train_bytes": vs, "validation_bytes": N - vs,
                   "seconds": time.time() - t0, "validation": metrics,
                   "temperature": float(temp), "calibrated_nll": nll(temp)}, f, indent=2)
    print("wrote", os.path.join(a.out, "model.gtw"))


if __name__ == "__main__":
    main()
