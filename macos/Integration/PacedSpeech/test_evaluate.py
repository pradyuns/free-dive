import contextlib
import io
import unittest

from evaluate import CASES, score, sequence


def trace():
    rows = ["cancelled 0"]
    for i, mode in sequence():
        hit = CASES[i].split()[-1] if i < 18 or 26 <= i < 44 else "-"
        wait = 1000 if mode == "silence" else 140
        rows.append(f"{i}\t{mode}\t{wait}\t10\t{wait+11}\t{hit}")
    return rows


class Scoring(unittest.TestCase):
    def test_complete_only(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertTrue(score(trace()))
            for index in (1, 37, 105):
                rows = trace()
                rows[index] = rows[index].rsplit("\t", 1)[0] + "\tMoon"
                self.assertFalse(score(rows))
            rows = trace()
            rows[1] = rows[1].replace("Atlas", "-")
            self.assertFalse(score(rows))

    def test_padding_modes_are_distinct(self):
        modes = ("release", "flush")
        rows = [trace()[0]]
        for i, mode in sequence(modes):
            hit = CASES[i].split()[-1] if i < 18 or 26 <= i < 44 else "-"
            wait = 140 if mode == "release" else 0
            rows.append(f"{i}\t{mode}\t{wait}\t10\t{wait+11}\t{hit}")
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertTrue(score(rows, modes))
        with self.assertRaises(ValueError):
            score(rows)
        rows[1] = rows[1].replace("140", "0")
        with self.assertRaises(ValueError):
            score(rows, modes)

    def test_reject_incomplete_or_forged_trace(self):
        rows = trace()
        for bad in (rows[:-1], rows[1:], rows + [rows[-1]], [rows[0], rows[2]] + rows[2:],
                    [rows[0], rows[1].replace("1011", "10")] + rows[2:]):
            with self.assertRaises(ValueError):
                score(bad)


if __name__ == "__main__":
    unittest.main()
