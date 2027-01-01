#!/bin/bash
# Replay only the local validation split, with no access to the app's store.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/toolchain.sh
mkdir -p build
swiftc -O -whole-module-optimization Sources/GhostCore/*.swift scripts/replay/main.swift -o build/greytext-replay
"${PYTHON:-training/.venv/bin/python}" - "${DATA:-training/data/enron/data.npz}" <<'PY' | build/greytext-replay "${MODEL:-training/out/model.gtw}"
import json
import sys
import numpy as np

with np.load(sys.argv[1]) as data:
    start = int(data["val_start"])
    tokens = data["tok"].tobytes()
    # The first byte in each document is the session separator.
    json.dump([dict(text=tokens[int(a)+1:int(b)].decode("utf8"), group=int(g), bundle=str(app))
               for a, b, g, app in data["docs"] if a >= start], sys.stdout)
PY
