import hashlib
import json
from pathlib import Path
import subprocess
import sys
import unittest
from tempfile import TemporaryDirectory

from score import read_plan, score

HERE = Path(__file__).parent
PAIR = b"1 1 seven_nine 800 2100 3000 hold end 1800 end 3250"


class ScoringTests(unittest.TestCase):
    def test_smoke(self):
        with (HERE / "synthetic.txt").open("rb") as data:
            result = score(data)
        total = result["overall"]
        self.assertEqual((result["speakers"], total["pairs"]), (2, 4))
        self.assertEqual(len(result["by_speaker_scenario"]), 4)
        self.assertEqual(total["baseline_1s"]["premature"], 1)
        self.assertEqual(total["candidate"]["premature"], 1)
        self.assertEqual(total["candidate"]["natural_within_500ms"], 2)
        self.assertEqual(total["candidate"]["post_speech"], {"n": 3, "median_ms": 500})
        self.assertEqual(total["paired_candidate_minus_baseline"], {"n": 2, "median_ms": 750})
        self.assertEqual(result["seven_nine"][1]["candidate"]["held"], 1)
        self.assertEqual(result["seven_nine"][2]["candidate"]["cut"], 1)

    def test_probe_is_independent_of_stop(self):
        result = score([PAIR.replace(b"hold", b"complete"),
                        b"1 2 seven_nine 800 2100 3000 abstain end 1800 none -"])
        group, = result["by_speaker_scenario"]
        self.assertEqual(group["probe_200ms"]["paused"]["complete_fraction"], 0.5)
        self.assertIsNone(group["probe_200ms"]["finished"]["complete_fraction"])
        self.assertEqual(group["candidate"]["missed"], 1)
        self.assertIsNone(group["paired_candidate_minus_baseline"]["median_ms"])
        self.assertEqual(result["seven_nine"][1]["candidate"], dict(held=1, cut=0, unknown=1))

    def test_caps_and_boundaries(self):
        result = score([b"2 1 code - - 20000 abstain none - cap 20000",
                        b"2 2 code - - 20100 hold end 21100 cap 20000",
                        b"2 3 code - - 900 complete end 1900 end 1401"])
        arm = result["overall"]["candidate"]
        self.assertEqual(arm, dict(caps=2, premature=1, missed=1, no_stop=0,
                                   natural_within_500ms=0, post_speech=dict(n=2, median_ms=250.5)))
        self.assertEqual(result["seven_nine"][2]["n"], 0)

    def test_pause_held_but_later_cut(self):
        result = score([b"1 1 seven_nine 500 700 1500 hold end 700 end 701"])
        self.assertEqual(result["seven_nine"][1]["baseline_1s"]["cut"], 1)
        self.assertEqual(result["seven_nine"][1]["candidate"]["held"], 1)
        self.assertEqual(result["overall"]["candidate"]["premature"], 1)

    def test_reject_whole_batch(self):
        for lines in ([], [PAIR, PAIR.replace(b"1 1 seven_nine", b"01 1 code")],
                      [PAIR, b""], [PAIR.rsplit(b" ", 2)[0]], [PAIR + b" extra"],
                      [PAIR.replace(b"800 2100", b"- -")]):
            with self.assertRaises(ValueError):
                score(lines)
        for field, bad in enumerate((b"name", b"-1", b"unknown", b"1901", b"3000",
                                     b"inf", b"yes", b"none", b"-", b"other", b"1.2")):
            tokens = PAIR.split()
            tokens[field] = bad
            with self.assertRaises(ValueError):
                score([b" ".join(tokens)])

    def test_cli_no_echo_or_partial_report(self):
        for bad in (b"PRIVATE", b"PRIVATE\xff"):
            run = subprocess.run([sys.executable, HERE / "score.py"],
                                 input=PAIR + b"\n" + bad, capture_output=True)
            self.assertNotEqual(run.returncode, 0)
            self.assertEqual(run.stdout, b"")
            self.assertEqual(run.stderr, b"invalid pair on line 2\n")


class PlanTests(unittest.TestCase):
    pairs = (HERE / "synthetic.txt").read_bytes().splitlines()
    plan = HERE / "synthetic-plan.txt"

    def invoke(self, rows, *args):
        return subprocess.run([sys.executable, "-B", HERE / "score.py", *args],
                              input=b"\n".join(rows), capture_output=True)

    def reject(self, rows, *args):
        run = self.invoke(rows, *args)
        self.assertNotEqual(run.returncode, 0)
        self.assertEqual(run.stdout, b"")
        self.assertNotIn(b"PRIVATE", run.stderr)
        self.assertNotIn(b"Traceback", run.stderr)

    def test_match_in_any_order_and_exploration(self):
        run = self.invoke(reversed(self.pairs), "--plan", self.plan)
        self.assertEqual(run.returncode, 0, run.stderr)
        verified = json.loads(run.stdout)
        exploratory = json.loads(self.invoke(self.pairs).stdout)
        self.assertEqual(verified.pop("plan_status"), "verified")
        self.assertEqual(exploratory.pop("plan_status"), "unverified")
        self.assertEqual(verified.pop("plan_sha256"),
                         hashlib.sha256(self.plan.read_bytes()).hexdigest())
        self.assertIsNone(exploratory.pop("plan_sha256"))
        self.assertEqual(verified, exploratory)

    def test_lost_pair_is_accounted_for_without_inventing_a_stop(self):
        plan = read_plan([b"02 01 code paused", b"1 1 seven_nine paused"])
        report = score([PAIR, b"2 1 code paused lost"], plan)
        canonical = b"1 1 seven_nine paused\n2 1 code paused\n"
        self.assertEqual(report["plan_sha256"], hashlib.sha256(canonical).hexdigest())
        self.assertEqual(report["lost_pairs"], 1)
        self.assertEqual(report["lost_trials"], [
            dict(speaker=2, trial=1, scenario="code", kind="paused")])
        self.assertEqual(report["overall"]["pairs"], 1)
        self.assertEqual(report["overall"]["candidate"]["no_stop"], 0)
        self.assertEqual(report["speakers"], 1)
        for bad in (b"2 1 code finished lost", b"2 1 code paused lost extra",
                    b"2 1 code paused PRIVATE", b"1 1 seven_nine paused lost"):
            with self.assertRaises(ValueError):
                score([PAIR, bad], plan)
        with self.assertRaises(ValueError):
            score([PAIR, b"2 1 code paused lost"])

    def test_all_lost_is_explicit(self):
        report = score([b"1 1 code finished lost"], {(1, 1): ("code", "finished")})
        self.assertEqual(report["lost_pairs"], 1)
        self.assertEqual(report["overall"]["pairs"], 0)
        self.assertIsNone(report["overall"]["candidate"]["post_speech"]["median_ms"])

    def test_non_digit_pause_and_zero_end(self):
        with self.assertRaises(ValueError):
            score([b"1 1 code - - 0 hold end 800 end 900"])
        probes = score([PAIR.replace(b"seven_nine", b"email")])["overall"]["probe_200ms"]
        self.assertEqual(probes["paused"]["hold"], 1)
        self.assertEqual(probes["finished"]["n"], 0)

    def test_missing_extra_duplicate_and_substitution(self):
        a, b, c, d = self.pairs
        extra = d.replace(b"2 2", b"2 3", 1)
        for rows in ([a, b, c], [a, b, c, d, extra], [a, b, c, c],
                     [a, b, c, extra], [a, b, c, d.replace(b"2 2", b"3 2", 1)],
                     [a, b.replace(b"correction", b"total"), c, d.replace(b"total", b"correction")],
                     [a, b.replace(b"- -", b"100 400"), c, d]):
            with self.subTest(rows=rows):
                self.reject(rows, "--plan", self.plan)

    def test_bad_plan_and_arguments(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "PRIVATE"
            self.reject(self.pairs, "--plan", path)
            self.reject(self.pairs, "--plan")
            self.reject(self.pairs, "--PRIVATE", path)
            for bad in (b"", b"PRIVATE\xff", b"1 1 PRIVATE paused", b"1 1 code hold",
                        b"1 1 seven_nine finished", b"-1 1 code paused", b"1 1234567 code paused",
                        b"1 1 code paused end 900", b"1 1 code paused\n01 1 total finished"):
                with self.assertRaises(ValueError):
                    read_plan(bad.splitlines())
                path.write_bytes(bad)
                self.reject(self.pairs, "--plan", path)


if __name__ == "__main__":
    unittest.main()
