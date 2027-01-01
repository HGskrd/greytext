"""Replay held-out authors the way the app would see them and measure
suggestion rate vs exact-match precision, with and without hints.

  python evaluate.py --data data/enron --model out/model.gtw
"""
import argparse, os, json
import numpy as np
from hintspec import HintIndex
from runtime import Model, load_gtw, rollout, pick, NOHINT

TAUS = [0.2, 0.35, 0.5, 0.7, 0.9]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", required=True); ap.add_argument("--model", required=True)
    ap.add_argument("--positions", type=int, default=5000); ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--max-bytes", type=int, default=0, help="Bound replay to a prefix of validation documents (0 = all)")
    ap.add_argument("--json", help="Write machine-readable validation results")
    a = ap.parse_args()
    d = np.load(os.path.join(a.data, "data.npz"))
    tok, fid, hb, commit, vs = d["tok"], d["fid"], d["hb"], d["commit"], int(d["val_start"])
    docs = d["docs"][d["docs"][:, 0] >= vs]
    if a.max_bytes > 0:
        docs = docs[docs[:, 0] < vs + a.max_bytes]
    replay_bytes = int(sum(e - s for s, e, _, _ in docs))
    model = Model(*load_gtw(a.model))
    rng = np.random.default_rng(a.seed)
    q = min(1.0, a.positions / max(1, replay_bytes))
    stats = {m: {t: [0, 0, 0] for t in TAUS} for m in ("hints", "plain")}   # shown, right, chars
    n_pos, cur_author, apps, glob = 0, None, {}, None
    for s, e, author, app_id in docs:
        if author != cur_author:
            cur_author, apps, glob = author, {}, HintIndex()
        app = apps.setdefault(app_id, HintIndex())
        h, h0, committed = model.zero(), model.zero(), s
        for i in range(s, e):
            h, lg = model.step(h, tok[i], fid[i], hb[i])
            h0, lg0 = model.step(h0, tok[i], *NOHINT)
            if i + 1 < e and rng.random() < q:
                n_pos += 1
                ctx = tok[s:i + 1]
                for mode, (hh, ll, use) in (("hints", (h, lg, True)), ("plain", (h0, lg0, False))):
                    out, goods = rollout(model, hh, ll, ctx, app, glob, floor=min(TAUS), use_hints=use)
                    for t in TAUS:
                        sug = pick(out, goods, t)
                        if sug:
                            st = stats[mode][t]
                            st[0] += 1
                            if tok[i + 1:min(e, i + 1 + len(sug))].tobytes() == sug:
                                st[1] += 1; st[2] += len(sug)
            if commit[i] or i == e - 1:
                chunk = tok[committed:i + 1].tobytes()
                app.append(chunk); glob.append(chunk); committed = i + 1
    if not n_pos:
        raise SystemExit("No evaluation positions; increase --positions or provide more validation data")
    print(f"{n_pos} positions from {len(set(docs[:, 2]))} held-out authors ({replay_bytes} bytes)")
    if a.json:
        with open(a.json, "w") as f:
            json.dump({"positions": n_pos, "authors": len(set(docs[:, 2])),
                       "replay_bytes": replay_bytes, "counts_shown_correct_correct_bytes": stats,
                       "arguments": vars(a)}, f, indent=2)
    print(f"{'cutoff':>6} | {'with hints':^34} | {'model alone':^34}")
    print(f"{'':>6} | {'shown':>8} {'right':>8} {'right chars/100':>16} | {'shown':>8} {'right':>8} {'right chars/100':>16}")
    for t in TAUS:
        row = f"{t:>6.2f} |"
        for m in ("hints", "plain"):
            sh, ok, ch = stats[m][t]
            row += f" {sh / n_pos:>8.1%} {(ok / sh if sh else 0):>8.1%} {100 * ch / n_pos:>16.1f} |"
        print(row)


if __name__ == "__main__":
    main()
