"""Training/export contracts. Run: .venv/bin/python -m unittest discover -s training."""
import tempfile
import unittest
import numpy as np
import mlx.core as mx
from mlx.utils import tree_flatten
from model import HintedGRU
from hintspec import N_FID, N_SLOTS
from runtime import Model, save_gtw, load_gtw
from train import batch


class TrainingTests(unittest.TestCase):
    def test_export_matches_training_with_real_hint_slots(self):
        mx.random.seed(7)
        model = HintedGRU(d=8, hidden=16)
        rng = np.random.default_rng(8)
        x = rng.integers(0, 256, (1, 12), dtype=np.int32)
        fid = rng.integers(0, N_FID, (1, 12, N_SLOTS), dtype=np.int32)
        fid[:, :, ::2] = 0
        hb = rng.integers(0, 256, fid.shape, dtype=np.int32)
        expected = np.array(model(mx.array(x), mx.array(fid), mx.array(hb)))[0]
        weights = {k: np.array(v) for k, v in tree_flatten(model.parameters())}
        with tempfile.TemporaryDirectory() as folder:
            path = folder + "/model.gtw"
            save_gtw(path, weights, {"temperature": 1.0})
            runtime = Model(*load_gtw(path))
            h = runtime.zero()
            actual = []
            for i, byte in enumerate(x[0]):
                h, logits = runtime.step(h, byte, fid[0, i], hb[0, i])
                actual.append(logits)
        np.testing.assert_allclose(actual, expected, atol=1e-5)

    def test_batch_accepts_exactly_one_sequence_without_crossing_split(self):
        d = {"tok": np.arange(20, dtype=np.uint8),
             "fid": np.zeros((20, N_SLOTS), np.uint16),
             "hb": np.zeros((20, N_SLOTS), np.uint8)}
        x, y, _, _ = batch(d, 5, 10, 2, 4, np.random.default_rng(0), "off")
        np.testing.assert_array_equal(np.array(x), [[5, 6, 7, 8]] * 2)
        np.testing.assert_array_equal(np.array(y), [[6, 7, 8, 9]] * 2)
        with self.assertRaises(ValueError):
            batch(d, 5, 9, 2, 4, np.random.default_rng(0))


if __name__ == "__main__":
    unittest.main()
