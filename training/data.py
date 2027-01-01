"""Prepare training data: per-author byte streams with causal n-gram hints.

Why per-author: the model must learn how far to trust a hint with a given
count and purity *when the index is a small, growing, one-person corpus*.
So each author gets their own indexes, built causally, starting empty.
Each author's documents are also spread over 1-3 pseudo-apps so the model
sees both the per-app and the all-apps hint source.

  python data.py --source synthetic --out data/syn
  python data.py --source dir --path ~/corpus --out data/mine       # corpus/<author>/*.txt
  python data.py --source hf --dataset corbt/enron-emails --out data/enron
"""
import argparse, os, re, glob, random, json
import numpy as np
from hintspec import SEP, build_hints

CUT = re.compile(r"(-{2,}\s*Original Message|-{2,}\s*Forwarded by|^\s*From:\s|^\s*>|_{10,}|^On .{5,80} wrote:)", re.M | re.I)


def clean(text):
    """Keep only what the author typed: cut quoted replies and forwards."""
    m = CUT.search(text)
    if m:
        text = text[:m.start()]
    text = text.replace("\r\n", "\n").replace("\x1e", " ")
    text = re.sub(r"[ \t]+", " ", text)
    text = re.sub(r"\n{3,}", "\n\n", text).strip()
    return text if 20 <= len(text) <= 4000 else None


def load_dir(path):
    authors = {}
    for d in sorted(glob.glob(os.path.join(path, "*"))):
        if os.path.isdir(d):
            docs = [clean(open(f, errors="ignore").read()) for f in sorted(glob.glob(os.path.join(d, "*")))]
            authors[os.path.basename(d)] = [x for x in docs if x]
    return authors


def load_hf(name, text_col, author_col, split):
    from datasets import load_dataset
    ds = load_dataset(name, split=split)
    cols = ds.column_names
    text_col = text_col or next((c for c in ("body", "text", "content", "message") if c in cols), None)
    author_col = author_col or next((c for c in ("from", "sender", "author", "user") if c in cols), None)
    if not text_col or not author_col:
        raise SystemExit(f"Pass --text-col/--author-col. Columns are: {cols}")
    authors = {}
    for row in ds:
        t = clean(row[text_col] or "")
        if t:
            authors.setdefault(str(row[author_col]), []).append(t)
    return authors


def load_parquet(path, text_col, author_col):
    import pyarrow.parquet as pq
    authors = {}
    text_col, author_col = text_col or "body", author_col or "from"
    for batch in pq.ParquetFile(path).iter_batches(columns=[text_col, author_col]):
        for row in batch.to_pylist():
            t = clean(row[text_col] or "")
            if t:
                authors.setdefault(str(row[author_col]), []).append(t)
    return authors


def synthetic(n_authors=60, seed=0):
    """Toy corpus for smoke tests: shared filler words plus per-author names,
    phrases and sign-offs that only that author's index can predict."""
    rng = random.Random(seed)
    cons, vow = "bcdfghjklmnprstvw", "aeiou"
    word = lambda: "".join(rng.choice(cons) + rng.choice(vow) for _ in range(rng.randint(1, 3)))
    common = [word() for _ in range(300)]
    authors = {}
    for a in range(n_authors):
        names = [word().capitalize() + " " + word().capitalize() for _ in range(6)]
        phrases = [" ".join(word() for _ in range(rng.randint(3, 7))) for _ in range(15)]
        sign = rng.choice(["Best,", "Thanks,", "Cheers,", "Regards,"]) + "\n" + names[0]
        docs = []
        for _ in range(rng.randint(40, 120)):
            parts = ["Hi " + rng.choice(names[1:]).split()[0] + ","]
            for _ in range(rng.randint(1, 5)):
                r = rng.random()
                if r < 0.35:
                    parts.append(rng.choice(phrases) + ".")
                elif r < 0.5:
                    parts.append("ask " + rng.choice(names) + " about it.")
                else:
                    parts.append(" ".join(rng.choice(common) for _ in range(rng.randint(4, 10))) + ".")
            docs.append(" ".join(parts) + "\n\n" + sign)
        authors[f"a{a}"] = docs
    return authors


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", choices=["synthetic", "dir", "hf", "parquet"], required=True)
    ap.add_argument("--path"); ap.add_argument("--dataset"); ap.add_argument("--split", default="train")
    ap.add_argument("--text-col"); ap.add_argument("--author-col")
    ap.add_argument("--out", required=True)
    ap.add_argument("--max-chars", type=int, default=20_000_000)
    ap.add_argument("--max-author-chars", type=int, default=1_000_000)
    ap.add_argument("--min-docs", type=int, default=10)
    ap.add_argument("--val-frac", type=float, default=0.05)
    ap.add_argument("--seed", type=int, default=0)
    a = ap.parse_args()

    authors = {"synthetic": synthetic, "dir": lambda: load_dir(a.path),
               "parquet": lambda: load_parquet(a.path, a.text_col, a.author_col),
               "hf": lambda: load_hf(a.dataset, a.text_col, a.author_col, a.split)}[a.source]()
    # Mail archives contain duplicate copies in multiple mailboxes. Remove
    # exact duplicates globally before splitting authors to avoid leakage.
    seen = set()
    for name in sorted(authors):
        unique = []
        for doc in authors[name]:
            if doc not in seen:
                seen.add(doc)
                unique.append(doc)
        authors[name] = unique
    rng = np.random.default_rng(a.seed)
    names = sorted(k for k, v in authors.items() if len(v) >= a.min_docs)
    rng.shuffle(names)
    if len(names) < 2:
        raise SystemExit("Need at least two authors after cleaning and deduplication")
    n_val = max(1, int(len(names) * a.val_frac))
    order = names[n_val:] + names[:n_val]            # validation authors go last

    toks, fids, hbs, commits, meta_docs, total, val_start = [], [], [], [], [], 0, None
    for ai, name in enumerate(order):
        if ai == len(order) - n_val:
            val_start = total
        elif total >= a.max_chars and val_start is None:
            continue
        stream, ds, de, size = [], [], [], 0
        for doc in authors[name]:
            b = doc.encode("utf-8")
            if size + len(b) > a.max_author_chars:
                break
            ds.append(size); stream.append(bytes([SEP]) + b); size += len(b) + 1; de.append(size)
        s = np.frombuffer(b"".join(stream), dtype=np.uint8)
        n_apps = int(rng.integers(1, 4))
        app = rng.integers(0, n_apps, len(ds))
        commit = (rng.random(len(s)) < 1 / 60) | (s == 10)
        fid, hb = build_hints(s, np.array(ds, np.int64), np.array(de, np.int64), app.astype(np.int64), n_apps, commit)
        toks.append(s); fids.append(fid); hbs.append(hb)
        meta_docs += [(total + x, total + y, ai, int(p)) for x, y, p in zip(ds, de, app)]
        commits.append(commit)
        total += len(s)
    os.makedirs(a.out, exist_ok=True)
    np.savez(os.path.join(a.out, "data.npz"), tok=np.concatenate(toks), fid=np.concatenate(fids),
             hb=np.concatenate(hbs), docs=np.array(meta_docs, np.int64), commit=np.concatenate(commits),
             val_start=np.int64(val_start))
    train_authors = len({author for s, _, author, _ in meta_docs if s < val_start})
    val_authors = len({author for s, _, author, _ in meta_docs if s >= val_start})
    with open(os.path.join(a.out, "preparation.json"), "w") as f:
        json.dump({"arguments": vars(a), "train_authors": train_authors,
                   "validation_authors": val_authors, "train_bytes": val_start,
                   "validation_bytes": total - val_start,
                   "deduplicated": True}, f, indent=2)
    fid = np.concatenate(fids)
    print(f"{train_authors} training authors ({val_authors} val), {total:,} bytes, val from {val_start:,}; "
          f"positions with any hint: {(fid > 0).any(1).mean():.1%}")


if __name__ == "__main__":
    main()
