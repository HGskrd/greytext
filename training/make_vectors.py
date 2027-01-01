"""Write parity fixtures for the Swift tests from the Python reference.

  python make_vectors.py ../Tests/GhostCoreTests/Fixtures
"""
import json, os, sys
import numpy as np
from hintspec import HintIndex, hints_for, N_FID, SEP
from runtime import Model, save_gtw, load_gtw, rollout

out_dir = sys.argv[1]
os.makedirs(out_dir, exist_ok=True)
rng = np.random.default_rng(7)

S = bytes([SEP])
docs_a = [b"Hi Marta,\nthe quarterly numbers are attached.\n\nBest regards,\nSam",
          b"Hi Jonas,\nthe quarterly review is on Friday.\n\nBest regards,\nSam",
          b"Hi Marta,\nthanks for the update.\n\nBest regards,\nSam",
          "Café Zoë at noon? Café Zoë is closed on Mondays.".encode()]
docs_b = [b"lgtm, the quarterly numbers look fine", b"lgtm, ship it", b"the quarterly numbers changed again"]
app, glob = HintIndex(cap=16), HintIndex(cap=16)
for d in docs_a:
    app.append(S + d); glob.append(S + d)
for d in docs_b:
    glob.append(S + d)

ctxs = [S + b"Hi ", S + b"Hi Ma", b"the quarterly ", b"\n\nBest regards,\nSa", b"lgtm, ", b"xyz", b"ab",
        "at Café Zo".encode(), b"the quarterly numbers ", S + b"Hi Marta,\nthe quarterly numbers are attached.\n\nBest regards,\nSam"]
queries = []
for c in ctxs:
    fid, hb = hints_for(app, glob, np.frombuffer(c, np.uint8))
    queries.append({"ctx": list(c), "fid": fid.tolist(), "hb": hb.tolist()})
assert any(any(q["fid"]) for q in queries)

d, H = 8, 16
w = {"E": rng.normal(0, 0.5, (256, d)), "Wx": rng.normal(0, 0.3, (3 * H, d)), "Wh": rng.normal(0, 0.3, (3 * H, H)),
     "bx": rng.normal(0, 0.1, 3 * H), "bhn": rng.normal(0, 0.1, H), "P": rng.normal(0, 0.05, (d, H)),
     "bo": rng.normal(0, 0.1, 256), "a_in": rng.normal(0.5, 0.2, N_FID), "a_out": np.full(N_FID, 40.0),
     "T_in": rng.normal(0, 0.1, (N_FID, d)), "T_out": rng.normal(0, 0.02, (N_FID, d)),
     "s_in": np.array(0.9), "s_out": np.array(1.1)}
w["E"] /= np.linalg.norm(w["E"], axis=1, keepdims=True)   # unit rows: the hinted byte wins the tied head
save_gtw(os.path.join(out_dir, "tiny.gtw"), w, {"temperature": 0.8})
model = Model(*load_gtw(os.path.join(out_dir, "tiny.gtw")))

ctx = S + b"Hi Marta,\nthe quar"
h, steps = model.zero(), []
for i in range(len(ctx)):
    fid, hb = hints_for(app, glob, np.frombuffer(ctx[:i + 1], np.uint8))
    h, logits = model.step(h, ctx[i], fid, hb)
    steps.append({"byte": ctx[i], "argmax": int(logits.argmax()), "logits": [float(x) for x in logits[::32]]})
out, goods = rollout(model, h, logits, ctx, app, glob, floor=0.0, max_bytes=24)
json.dump({"docs_app": [list(S + d) for d in docs_a], "docs_global_extra": [list(S + d) for d in docs_b],
           "queries": queries, "ctx": list(ctx), "steps": steps,
           "rollout": {"out": list(out), "goods": [g[0] for g in goods], "final_h": [float(x) for x in h]}},
          open(os.path.join(out_dir, "vectors.json"), "w"))
print("rollout:", out, [g[0] for g in goods])
print("queries with hints:", sum(1 for q in queries if any(q["fid"])), "/", len(queries))
