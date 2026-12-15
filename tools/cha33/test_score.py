from pathlib import Path
import subprocess
import sys
import unittest

from score import score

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


if __name__ == "__main__":
    unittest.main()
