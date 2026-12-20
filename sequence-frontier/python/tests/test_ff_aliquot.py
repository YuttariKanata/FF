from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

# unittest discover -s <tests> adds tests/, not its parent, to sys.path.
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ff_aliquot as aliquot


class PrimalityTests(unittest.TestCase):
    def test_primes(self):
        for n in (2, 3, 97, 1_000_000_007, 2**61 - 1, 18_446_744_073_709_551_557):
            with self.subTest(n=n):
                self.assertTrue(aliquot.is_probable_prime(n))

    def test_composites_and_strong_pseudoprimes(self):
        for n in (
            0, 1, 4, 9, 25, 49, 561, 1105, 1729,
            341_550_071_728_321, 318_665_857_834_031_151_167_461,
        ):
            with self.subTest(n=n):
                self.assertFalse(aliquot.is_probable_prime(n))


class AliquotMathTests(unittest.TestCase):
    def test_known_values(self):
        self.assertEqual(aliquot.aliquot_sum(1, []), 0)
        self.assertEqual(aliquot.aliquot_sum(2, [2]), 1)
        self.assertEqual(aliquot.aliquot_sum(12, [2, 2, 3]), 16)
        self.assertEqual(aliquot.aliquot_sum(28, [2, 2, 7]), 28)
        self.assertEqual(aliquot.aliquot_sum(220, [2, 2, 5, 11]), 284)
        self.assertEqual(aliquot.aliquot_sum(284, [2, 2, 71]), 220)
        self.assertEqual(aliquot.aliquot_sum(6, [2, 3]), 6)

    def test_invalid_factorization_rejected(self):
        with self.assertRaises(ValueError):
            aliquot.aliquot_sum(12, [2, 5])
        with self.assertRaises(ValueError):
            aliquot.aliquot_sum(12, [2, 6])

    def test_small_trial_factorization(self):
        self.assertEqual(aliquot.trial_factor_small(31_398_804), [2, 2, 3, 3, 872_189])
        self.assertIsNone(aliquot.trial_factor_small(10**13))

    def test_factorization_format(self):
        self.assertEqual(
            aliquot.format_factorization([2, 2, 3, 3, 3, 7]),
            "2^2 × 3^3 × 7",
        )
        self.assertEqual(aliquot.format_factorization([]), "1")


class FactorizationTests(unittest.TestCase):
    def test_yafu_leaves_are_combined_and_verified(self):
        fake_yafu = {
            "factors": ["1000003"],
            "remaining_cofactor": "1000033",
            "completed_normally": True,
            "work_directory": None,
        }
        with tempfile.TemporaryDirectory() as temp, \
             patch.object(aliquot, "run_yafu", return_value=fake_yafu), \
             patch.object(aliquot, "save_attempt") as save:
            factors, runs = aliquot.factor_completely(
                1_000_036_000_099, index=0, repo_root=Path(temp), results_root=Path(temp),
                threads=1, xover_digits=89, nfs_seconds=1, max_seconds=1,
                max_factor_runs=0,
            )
        self.assertEqual(factors, [1_000_003, 1_000_033])
        self.assertEqual(runs, 1)
        save.assert_called_once()

    def test_no_factor_output_stops(self):
        fake_yafu = {
            "factors": None,
            "remaining_cofactor": None,
            "completed_normally": True,
            "work_directory": None,
        }
        with tempfile.TemporaryDirectory() as temp, \
             patch.object(aliquot, "run_yafu", return_value=fake_yafu), \
             patch.object(aliquot, "save_attempt"):
            with self.assertRaises(aliquot.FactorizationStalled):
                aliquot.factor_completely(
                    1_000_036_000_099, index=0, repo_root=Path(temp), results_root=Path(temp),
                    threads=1, xover_digits=89, nfs_seconds=1, max_seconds=1,
                    max_factor_runs=0,
                )

    def test_recovers_previous_yafu_output_without_rerunning(self):
        n = 1_000_036_000_099
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            work = root / "factorization" / f"{len(str(n))}d-{str(n)[:16]}" / "old-run"
            work.mkdir(parents=True)
            (work / "factors.txt").write_text(
                f"{n}/1000003/1000033\\n", encoding="utf-8"
            )
            with patch.object(aliquot, "run_yafu", side_effect=AssertionError("must reuse output")), \
                 patch.object(aliquot, "save_attempt"):
                factors, runs = aliquot.factor_completely(
                    n, index=0, repo_root=root, results_root=root,
                    threads=1, xover_digits=89, nfs_seconds=1, max_seconds=1,
                    max_factor_runs=0,
                )
        self.assertEqual(factors, [1_000_003, 1_000_033])
        self.assertEqual(runs, 1)


class StateTests(unittest.TestCase):
    def test_state_round_trip(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "state.json"
            state = aliquot.load_state(path, 220)
            state["current"] = "284"
            state["index"] = 1
            state["seen"]["284"] = 1
            aliquot.write_json_atomic(path, state)
            loaded = aliquot.load_state(path, 220)
        self.assertEqual(loaded["current"], "284")
        self.assertEqual(loaded["index"], 1)

    def test_state_rejects_different_start(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "state.json"
            aliquot.write_json_atomic(path, aliquot.load_state(path, 220))
            with self.assertRaises(ValueError):
                aliquot.load_state(path, 284)


if __name__ == "__main__":
    unittest.main()
