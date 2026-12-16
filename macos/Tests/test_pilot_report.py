import json
import unittest
from pilot_report import report


class TestReport(unittest.TestCase):
    def test_creation_needs_readback(self):
        def row(i, t, event):
            return json.dumps(dict(seq=i, turn=t, ms=10*i, event=event, desktopFault="private title"))
        lines = [row(0, 1, "released"), row(1, 1, "drafted"), row(2, 1, "createRequested"),
                 row(3, 1, "flagged"), row(4, 2, "createRequested"), row(5, 2, "createVerified"),
                 row(6, 2, "private text")]
        first, second = list(report(lines))
        self.assertIn("outcome unknown", first)
        self.assertIn("FLAGGED", first)
        self.assertNotIn("verified", first)
        self.assertIn("creation 10.0 ms", second)
        self.assertNotIn("unknown", second)
        self.assertNotIn("private", first + second)
        with self.assertRaises(ValueError):
            list(report(lines[:2]+lines[3:]))


if __name__ == "__main__":
    unittest.main()
