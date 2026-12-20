from __future__ import annotations
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

# unittest discover -s <tests> adds tests/, not its parent, to sys.path.
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ff_sequence as ff


class SequenceFrontierTests(unittest.TestCase):
    def test_factor_product_digits(self):
        factors = [
            {"base": "17", "digits": 2, "exponent": 3},
            {"base": "101", "digits": 3, "exponent": 1},
        ]
        self.assertEqual(ff.factor_product_digits(factors), len(str(17**3 * 101)))
        abbreviated = [{"base": "1234567890123456", "digits": 1001, "exponent": 1}]
        self.assertEqual(ff.factor_product_digits(abbreviated), 1001)
        self.assertIsNone(ff.factor_product_digits([]))

    def test_growth_metrics_are_extracted_from_sequence_listing(self):
        response = {"sequences": [{
            "start": "10", "digits": 2, "length": 6,
            "tracked": True, "end": {"kind": "open"},
            "factors": [
                {"base": "100000000000000000000000000001", "digits": 30,
                 "status": "C", "exponent": 1},
                {"base": "100003", "digits": 6, "status": "P", "exponent": 1},
            ],
        }]}
        row = ff.parse_walk_listing(response, 1, 30, 200)[0]
        self.assertEqual(row["sequence_start_digits"], 2)
        self.assertEqual(row["terminal_digits"], 35)
        self.assertEqual(row["growth_delta_digits"], 33)
        self.assertEqual(row["growth_per_term"], 33 / 5)

    def test_growth_ranking_prioritizes_terminal_size_then_growth(self):
        candidates = [
            {"sequence_type": 1, "sequence_start": "10", "sequence_length": 20,
             "terminal_digits": 100, "growth_per_term": 0.1, "min_c_digits": 70},
            {"sequence_type": 2, "sequence_start": "20", "sequence_length": 20,
             "terminal_digits": 80, "growth_per_term": 5.0, "min_c_digits": 75},
            {"sequence_type": 3, "sequence_start": "30", "sequence_length": 20,
             "terminal_digits": 80, "growth_per_term": -0.1, "min_c_digits": 77},
        ]
        ranked = ff.rank_candidates_by_growth(candidates)
        self.assertEqual([row["sequence_type"] for row in ranked], [3, 2, 1])

    def test_factor_leaderboard_points(self):
        self.assertEqual(ff.factor_leaderboard_points(29), 0.0)
        self.assertEqual(ff.factor_leaderboard_points(30), 1.0)
        self.assertEqual(ff.factor_leaderboard_points(40), 4.0)
        self.assertEqual(ff.factor_leaderboard_points(50), 16.0)
        self.assertEqual(ff.factor_leaderboard_points(60), 64.0)
        self.assertEqual(ff.factor_leaderboard_points(80), 128.0)
        self.assertEqual(ff.factor_leaderboard_points(100), 256.0)
        self.assertEqual(ff.factor_leaderboard_points(200), 8192.0)
        self.assertEqual(ff.factor_leaderboard_points(240), 8192.0)

    def test_factor_leaderboard_point_ceiling(self):
        self.assertEqual(ff.factor_leaderboard_point_ceiling(58), 0.0)
        self.assertEqual(ff.factor_leaderboard_point_ceiling(59), 1.0)
        self.assertEqual(ff.factor_leaderboard_point_ceiling(100), 16.0)
        self.assertEqual(ff.factor_leaderboard_point_ceiling(200), 256.0)

    def test_hunt_cli_is_unbounded_by_default(self):
        args = ff.build_parser().parse_args(["hunt", "--submit", "--credit"])
        self.assertEqual(args.max_cycles, 0)
        self.assertEqual(args.max_candidates_per_cycle, 100)
        self.assertFalse(hasattr(args, "max_attempts_per_sequence_per_cycle"))
        self.assertEqual(args.skip_sequence, [])
        self.assertEqual(args.min_factor_digits, 80)
        self.assertIsNone(args.reuse_discovery)
        self.assertFalse(args.no_refresh)
        self.assertEqual(args.keep_discovery_snapshots, 1)
        self.assertFalse(hasattr(args, "max_terms"))


    def test_save_attempt_removes_completed_yafu_artifacts(self):
        with tempfile.TemporaryDirectory() as tmp:
            results = Path(tmp) / "results"
            work = results / "factorization" / "51d-test" / "run"
            work.mkdir(parents=True)
            (work / "large.dat").write_bytes(b"x" * 1024)
            record = {
                "digits": 51,
                "yafu": {
                    "completed_normally": True,
                    "work_directory": str(work),
                    "stdout": str(work / "stdout.log"),
                    "stderr": str(work / "stderr.log"),
                    "factor_output": str(work / "factors.txt"),
                    "yafu_log": str(work / "yafu.log"),
                },
            }
            ff.save_attempt(results, record)
            self.assertFalse(work.exists())
            self.assertTrue((results / "attempts").is_dir())
            saved = next((results / "attempts").glob("attempt-*.json"))
            stored = json.loads(saved.read_text(encoding="utf-8"))
            self.assertFalse(stored["yafu"]["artifacts_retained"])
            self.assertNotIn("work_directory", stored["yafu"])

    def test_save_attempt_preserves_interrupted_yafu_artifacts(self):
        with tempfile.TemporaryDirectory() as tmp:
            results = Path(tmp) / "results"
            work = results / "factorization" / "51d-test" / "run"
            work.mkdir(parents=True)
            artifact = work / "session.dat"
            artifact.write_bytes(b"unfinished")
            record = {
                "digits": 51,
                "yafu": {
                    "completed_normally": False,
                    "work_directory": str(work),
                },
            }
            ff.save_attempt(results, record)
            self.assertTrue(artifact.is_file())
            saved = next((results / "attempts").glob("attempt-*.json"))
            stored = json.loads(saved.read_text(encoding="utf-8"))
            self.assertEqual(stored["yafu"]["work_directory"], str(work))

    def test_cleanup_results_preserves_incomplete_and_orphaned_jobs(self):
        with tempfile.TemporaryDirectory() as tmp:
            results = Path(tmp) / "results"
            attempts = results / "attempts"
            factorization = results / "factorization"
            discovery = results / "walk-discovery"
            attempts.mkdir(parents=True)
            discovery.mkdir(parents=True)

            done = factorization / "51d-done" / "run"
            incomplete = factorization / "80d-partial" / "run"
            orphan = factorization / "90d-orphan" / "run"
            for work in (done, incomplete, orphan):
                work.mkdir(parents=True)
                (work / "payload.bin").write_bytes(b"x" * 100)

            (attempts / "attempt-done.json").write_text(json.dumps({
                "yafu": {"completed_normally": True, "work_directory": str(done)}
            }), encoding="utf-8")
            (attempts / "attempt-partial.json").write_text(json.dumps({
                "yafu": {"completed_normally": False, "work_directory": str(incomplete)}
            }), encoding="utf-8")

            old_json = discovery / "walk-candidates-old.json"
            old_csv = discovery / "walk-candidates-old.csv"
            new_json = discovery / "walk-candidates-new.json"
            new_csv = discovery / "walk-candidates-new.csv"
            for item in (old_json, old_csv, new_json, new_csv):
                item.write_text("{}", encoding="utf-8")
            os.utime(old_json, (100, 100))
            os.utime(old_csv, (100, 100))
            os.utime(new_json, (200, 200))
            os.utime(new_csv, (200, 200))

            preview = ff.cleanup_results(results, keep_discovery_snapshots=1, apply=False)
            self.assertEqual(preview["work_directories"], 1)
            self.assertEqual(preview["snapshots"], 2)
            self.assertTrue(done.exists())
            self.assertTrue(old_json.exists())

            applied = ff.cleanup_results(results, keep_discovery_snapshots=1, apply=True)
            self.assertFalse(done.exists())
            self.assertTrue(incomplete.exists())
            self.assertTrue(orphan.exists())
            self.assertFalse(old_json.exists())
            self.assertFalse(old_csv.exists())
            self.assertTrue(new_json.exists())
            self.assertTrue(new_csv.exists())
            self.assertEqual(applied["preserved_incomplete"], 1)

    def test_cleanup_cli_defaults_to_dry_run(self):
        args = ff.build_parser().parse_args(["cleanup"])
        self.assertFalse(args.apply)
        self.assertEqual(args.keep_discovery_snapshots, 1)

    def test_hunt_cli_accepts_saved_discovery_options(self):
        args = ff.build_parser().parse_args([
            "hunt", "--submit", "--credit",
            "--reuse-discovery", "snapshot.json", "--no-refresh",
        ])
        self.assertEqual(args.reuse_discovery, "snapshot.json")
        self.assertTrue(args.no_refresh)

    def test_load_discovery_validates_scan_and_filters(self):
        expected = {
            "type_min": 1, "type_max": 144, "min_C_digits": 80,
            "max_C_digits": 110, "page_size": 500, "max_pages_per_type": 2,
        }
        metadata = {
            "filters": dict(expected),
            "scan": {"scan_complete": True, "rate_limited": False},
            "candidates": [{
                "sequence_type": 1, "sequence_start_arg": "123",
                "min_c_digits": 80, "blockers": [],
            }],
        }
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "snapshot.json"
            path.write_text(json.dumps(metadata), encoding="utf-8")
            candidates, loaded = ff.load_discovery(path, expected)
            self.assertEqual(len(candidates), 1)
            self.assertEqual(loaded["filters"], expected)

            wrong_filters = dict(expected, max_C_digits=120)
            with self.assertRaisesRegex(ValueError, "filter mismatch"):
                ff.load_discovery(path, wrong_filters)

            metadata["scan"]["scan_complete"] = False
            path.write_text(json.dumps(metadata), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "incomplete"):
                ff.load_discovery(path, expected)

    def test_hunt_continues_after_first_verified_factor_output(self):
        class FakeClient:
            def __init__(self):
                self.status_calls = 0

            def sequence_status(self, sequence_type, start):
                self.status_calls += 1
                return {"length": 1, "tracked": True}

            def sequence_view(self, sequence_type, start):
                return {"get": {"length": 1, "tracked": True, "terms": [{
                    "factors": [{"base": "105", "digits": 3, "status": "C", "exponent": 1}]
                }]}}

            def number_details(self, number):
                return {"status": "C"}

            def report_factors(self, number, factors, credit):
                return {"status": "FF", "credited": True}

        client = FakeClient()
        yafu_result = {
            "factors": ["3", "5"], "remaining_cofactor": "7",
            "completed_normally": True, "elapsed_seconds": 0.1,
            "work_directory": "test", "stdout": "test", "stderr": "test",
            "factor_output": "test", "yafu_log": "test",
        }
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(ff, "run_yafu", return_value=yafu_result) as run_yafu:
                with patch.object(ff.time, "sleep"):
                    attempted = ff.walk_sequence(
                        client, 1, "10", Path(tmp), Path(tmp) / "results",
                        1, 200, 1, 89, 10, 30, 0, 0, True, True, False,
                        0.0, 0, yield_on_stalled_factorization=True,
                    )

        self.assertEqual(attempted, {"105"})
        run_yafu.assert_called_once()
        self.assertEqual(client.status_calls, 3)

    def test_hunt_cools_partial_residual_after_runtime_limit(self):
        class FakeClient:
            def __init__(self):
                self.status_calls = 0

            def sequence_status(self, sequence_type, start):
                self.status_calls += 1
                return {"length": 1, "tracked": True}

            def sequence_view(self, sequence_type, start):
                return {"get": {"length": 1, "tracked": True, "terms": [{
                    "factors": [{"base": "105", "digits": 3, "status": "C", "exponent": 1}]
                }]}}

            def number_details(self, number):
                return {"status": "C"}

            def report_factors(self, number, factors, credit):
                return {"status": "CF", "credited": 0}

        client = FakeClient()
        yafu_result = {
            "factors": ["3"], "remaining_cofactor": "35",
            "completed_normally": False, "elapsed_seconds": 30.0,
            "work_directory": "test", "stdout": "test", "stderr": "test",
            "factor_output": "test", "yafu_log": "test",
        }
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(ff, "run_yafu", return_value=yafu_result):
                with patch.object(ff.time, "sleep"):
                    attempted = ff.walk_sequence(
                        client, 1, "10", Path(tmp), Path(tmp) / "results",
                        1, 200, 1, 89, 10, 30, 0, 0, True, True, False,
                        0.0, 0, yield_on_stalled_factorization=True,
                    )

        self.assertEqual(attempted, {"105", "35"})
        self.assertEqual(client.status_calls, 2)

    def test_hunt_cli_accepts_repeated_sequence_skips(self):
        args = ff.build_parser().parse_args([
            "hunt", "--submit", "--credit",
            "--skip-sequence", "1:20901328",
            "--skip-sequence", "1:5926335182",
        ])
        skipped = {ff.parse_sequence_skip(value) for value in args.skip_sequence}
        self.assertEqual(skipped, {(1, "20901328"), (1, "5926335182")})

    def test_parse_sequence_skip(self):
        self.assertEqual(ff.parse_sequence_skip("1:5926335182"), (1, "5926335182"))
        self.assertEqual(ff.parse_sequence_skip("8:id:12345"), (8, "id:12345"))
        with self.assertRaisesRegex(ValueError, "TYPE:START"):
            ff.parse_sequence_skip("5926335182")

    def test_leaderboard_cli(self):
        args = ff.build_parser().parse_args(["leaderboard"])
        self.assertEqual(args.contribution_limit, 1000)

    def test_wire_target(self):
        self.assertEqual(ff.wire_target("692"), {"expr": "692"})
        self.assertEqual(ff.wire_target("id:12345"), {"id": 12345})
        self.assertEqual(ff.wire_target("#12345^2"), {"expr": "#12345^2"})

    def test_out_of_range_abbreviated_factor_is_ignored(self):
        response = {"sequences": [{
            "start": "695", "length": 20, "end": {"kind": "open"},
            "factors": [{"base": "9" * 200, "digits": 1200, "exponent": 1, "status": "C"}],
        }]}
        self.assertEqual(ff.parse_walk_listing(response, 54, 30, 200), [])

    def test_in_range_digit_mismatch_is_rejected(self):
        response = {"sequences": [{
            "start": "695", "length": 20, "end": {"kind": "open"},
            "factors": [{"base": "1234567890", "digits": 30, "exponent": 1, "status": "C"}],
        }]}
        with self.assertRaisesRegex(ValueError, "digit mismatch"):
            ff.parse_walk_listing(response, 54, 30, 200)

    def test_listing_preserves_start_and_factor_metadata(self):
        response = {"sequences": [{
            "start": "692", "length": 181, "tracked": True, "end": {"kind": "open"},
            "factors": [
                {"base": "1234567890123456789012345678901", "digits": 31,
                 "status": "C", "exponent": 2, "fid": 77},
                {"base": "17", "digits": 2, "status": "P"},
            ],
        }]}
        rows = ff.parse_walk_listing(response, 144, 30, 200)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["sequence_start_arg"], "692")
        self.assertEqual(rows[0]["min_c_digits"], 31)
        self.assertEqual(rows[0]["blockers"][0]["exponent"], 2)
        self.assertEqual(rows[0]["blockers"][0]["factor_id"], "77")
        self.assertTrue(rows[0]["sequence_tracked"])

    def test_id_based_sequence_start(self):
        response = {"sequences": [{
            "start_id": 12345, "start_exp": 2, "length": 12, "end": {"kind": "open"},
            "factors": [{"base": "1234567890123456789012345678901", "digits": 31, "status": "C"}],
        }]}
        rows = ff.parse_walk_listing(response, 8, 30, 200)
        self.assertEqual(rows[0]["sequence_start_arg"], "#12345^2")

    def test_ranking_uses_minimum_c_then_type_rarity(self):
        candidates = [
            {"sequence_type": 1, "min_c_digits": 80, "sequence_length": 4},
            {"sequence_type": 2, "min_c_digits": 30, "sequence_length": 4},
            {"sequence_type": 2, "min_c_digits": 30, "sequence_length": 3},
            {"sequence_type": 3, "min_c_digits": 40, "sequence_length": 4},
        ]
        ranked = ff.rank_candidates(candidates)
        self.assertEqual([r["min_c_digits"] for r in ranked], [30, 30, 40, 80])
        self.assertEqual(ranked[0]["sequence_type"], 2)
        self.assertEqual(ranked[0]["type_sequence_count"], 2)

    def test_rank_cli_accepts_interactive_walk(self):
        args = ff.build_parser().parse_args([
            "rank", "--input-json", "snapshot.json", "--walk", "--candidate-index", "2",
        ])
        self.assertTrue(args.walk)
        self.assertEqual(args.candidate_index, 2)
        self.assertEqual(args.threads, 8)

    def test_start_value_digit_count(self):
        self.assertEqual(ff.start_value_digits("57534"), 5)
        self.assertEqual(ff.start_value_digits("31654158"), 8)
        self.assertEqual(ff.start_value_digits("00042"), 2)
        self.assertIsNone(ff.start_value_digits("#12345^2"))

    def test_ranking_prioritizes_small_original_sequence_start(self):
        candidates = [
            {"sequence_type": 1, "sequence_start": "31654158", "min_c_digits": 30},
            {"sequence_type": 2, "sequence_start": "57534", "min_c_digits": 31},
            {"sequence_type": 3, "sequence_start": "12345", "min_c_digits": 60},
            {"sequence_type": 4, "sequence_start": "#12345^2", "min_c_digits": 30},
        ]
        ranked = ff.rank_candidates_by_start_digits(candidates)
        self.assertEqual(
            [row["sequence_start"] for row in ranked],
            ["12345", "57534", "31654158", "#12345^2"],
        )
        self.assertEqual([row["start_digits"] for row in ranked], [5, 5, 8, None])

    def test_factor_list_validation(self):
        self.assertEqual(ff.validate_factor_list("105", ["3", "5"]), "7")
        self.assertEqual(ff.validate_factor_list("15", ["3", "5"]), "1")
        with self.assertRaisesRegex(ValueError, "does not divide"):
            ff.validate_factor_list("105", ["4"])
        with self.assertRaisesRegex(ValueError, "not nontrivial"):
            ff.validate_factor_list("105", ["105"])

    def test_parse_yafu_factor_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "factors.txt"
            path.write_text("105/3/5\n", encoding="utf-8")
            self.assertEqual(ff.parse_yafu_output(path, "105"), (["3", "5"], "7"))

    def test_parse_yafu_selects_matching_integer(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "factors.txt"
            path.write_text("99/3/3\n105/3/5\n", encoding="utf-8")
            self.assertEqual(ff.parse_yafu_output(path, "105"), (["3", "5"], "7"))
            self.assertIsNone(ff.parse_yafu_output(path, "106"))

    def test_parse_yafu_repeated_factor_exponents(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "factors.txt"
            path.write_text("360/2^3/3^2/5\n", encoding="utf-8")
            self.assertEqual(
                ff.parse_yafu_output(path, "360"),
                (["2", "2", "2", "3", "3", "5"], "1"),
            )

    def test_frontier_detects_c_outside_requested_window(self):
        view = {"get": {"terms": [{
            "index": 0,
            "factors": [{"base": "123", "digits": 3, "status": "C"}],
        }]}}
        self.assertTrue(ff.frontier_has_c(view))
        self.assertEqual(ff.extract_frontier_blockers(view, 30, 200), [])

    def test_frontier_uses_only_last_term(self):
        view = {"get": {"length": 2, "terms": [
            {"index": 0, "factors": [{"base": "91", "digits": 2, "status": "C"}]},
            {"index": 1, "factors": [{
                "base": "1234567890123456789012345678901", "digits": 31, "status": "C"
            }]},
        ]}}
        blockers = ff.extract_frontier_blockers(view, 30, 200)
        self.assertEqual([r["digits"] for r in blockers], [31])


if __name__ == "__main__":
    unittest.main()
