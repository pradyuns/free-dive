import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from pilot_report import main, report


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

    def timeline(self, *turns, totals=False):
        rows = []
        for turn, events in enumerate(turns):
            for entry in events.split():
                event, _, target = entry.partition("@")
                i = len(rows)
                rows.append(json.dumps(dict(v=3, seq=i, turn=turn, ms=i*10,
                                            event=event, target=target, text="secret")))
        return list(report(rows, totals=totals))

    def test_shortcut_navigation_and_checked_proposal(self):
        immediate, preview, accepted, missing = self.timeline(
            "shortcutStart permission shortcutPinned starting listening shortcutRelease released recognized "
            "routed@Safari navigate attached actionStart stepVerified actionComplete shortcutReturnRequested",
            "shortcutStart shortcutPinned listening shortcutRelease released recognized navigate previewOnly",
            "proposalAccepted navigate actionStart stepVerified actionComplete shortcutReturnRequested",
            "proposalAccepted navigate")
        for label in ["shortcut window pinned", "press to listening 40.0 ms", "mic start 10.0 ms",
                      "dictation 10.0 ms", "recognition to action start 40.0 ms",
                      "release to first step 70.0 ms", "focus return requested, unverified"]:
            self.assertIn(label, immediate)
        self.assertIn("release to outcome 40.0 ms", preview)
        self.assertIn("preview only", preview)
        self.assertNotIn("action complete", preview)
        self.assertIn("proposal accepted", accepted)
        self.assertIn("acceptance to first step 30.0 ms", accepted)
        self.assertNotIn("release to", accepted)
        self.assertIn("proposal outcome missing", missing)

    def test_shortcut_without_window_can_still_draft(self):
        draft, blocked, early, interrupted = self.timeline(
            "shortcutStart shortcutUnbound listening shortcutRelease released recognized prepare drafted",
            "shortcutStart shortcutPinned listening shortcutRelease released recognized shortcutUnbound",
            "shortcutStart shortcutUnbound listening", "stopped shortcutAbandoned")
        self.assertIn("no shortcut window", draft)
        self.assertIn("release to outcome 40.0 ms", draft)
        self.assertNotIn("navigation blocked", draft)
        self.assertIn("shortcut navigation blocked", blocked)
        self.assertIn("release to outcome 30.0 ms", blocked)
        self.assertNotIn("missing", blocked + early)
        self.assertIn("shortcut abandoned", interrupted)
        no_result, = self.timeline("shortcutStart shortcutUnbound listening")
        self.assertIn("shortcut release missing", no_result)

    def test_recipient_and_edits_distinguish_a_review_from_an_effect(self):
        pending, invalidated, resolved, incomplete, unrelated = self.timeline(
            "released recognized prepare awaitingRecipient",
            "typed prepare drafted editing reviewInvalidated",
            "typed prepare editedDraft awaitingRecipient recipientResolved draftReady composerRequested",
            "typed prepare awaitingRecipient recipientResolved", "typed prepare draftReady")
        self.assertIn("awaiting recipient", pending)
        self.assertIn("release to outcome 30.0 ms", pending)
        self.assertNotIn("draft intent only", pending)
        self.assertIn("review invalidated", invalidated)
        self.assertIn("draft edited", resolved)
        self.assertIn("recipient resolved", resolved)
        self.assertIn("recipient wait 10.0 ms", resolved)
        self.assertIn("composer requested, unverified", resolved)
        self.assertIn("draft review missing", incomplete)
        self.assertNotIn("recipient wait", unrelated)
        self.assertNotIn("sent", resolved + incomplete)

    def test_totals_only_count_verified_work(self):
        *turns, totals = self.timeline(
            "typed actionStart stepVerified stepVerified actionComplete",
            "permission listening released recognized actionStart stepVerified actionFailed",
            "stepVerified actionComplete createVerified insertVerified",
            "typed prepare drafted createRequested createVerified",
            "typed prepare drafted confirmedInsert insertVerified",
            "typed prepare draftReady reviewInvalidated",
            "typed prepare draftReady composerRequested", "createRequested", totals=True)
        for label in ["typed 5", "voice 1", "verified steps 3", "navigation completed 1",
                      "creations verified 1", "inserts verified 1", "reviews invalidated 1",
                      "composer requests (unverified) 1", "incomplete turns 2"]:
            self.assertIn(label, totals)
        self.assertNotIn("sent", totals)
        self.assertIn("outcome unknown", turns[-1])
        self.assertNotIn("secret", "".join(turns) + totals)

    def test_missing_stages_do_not_borrow_a_later_result(self):
        typed, mic, plan, completed, summary = self.timeline(
            "typed navigate", "permission starting", "planStart",
            "typed prepare drafted createRequested createVerified", totals=True)
        self.assertIn("typed outcome missing", typed)
        self.assertIn("voice startup incomplete", mic)
        self.assertIn("planner outcome missing", plan)
        self.assertIn("review to creation request 10.0 ms", completed)
        self.assertIn("incomplete turns 3", summary)
        interrupted = self.timeline("typed cancel", "stopped", "permission", "inputFailed", totals=True)
        self.assertIn("incomplete turns 0", interrupted[-1])
        self.assertFalse(any("missing" in line for line in interrupted))

    def test_cli_separates_synthetic_and_personal_logs(self):
        with TemporaryDirectory() as tmp, patch("pilot_report.Path.home", return_value=Path(tmp)):
            logs = Path(tmp) / "Library/Logs/FreeDive"
            for name, event in [("Pilot", "flagged"), ("PilotTests", "shortcutPinned")]:
                directory = logs / name
                directory.mkdir(parents=True)
                (directory / "secret.jsonl").write_text(json.dumps(
                    dict(seq=0, turn=0, event=event, ms=0, text="secret")))
            (directory / "wrong.jsonl").symlink_to(logs / "Pilot/secret.jsonl")
            for args, expected, excluded in [([], "FLAGGED", "window pinned"),
                                              (["--tests"], "window pinned", "FLAGGED")]:
                with patch("builtins.print") as output:
                    main(args)
                    text = output.call_args[0][0]
                    self.assertIn(expected, text)
                    self.assertNotIn(excluded, text)
                    self.assertNotIn("secret", text)
            (directory / "secret.jsonl").unlink()
            with self.assertRaises(SystemExit):
                main(["--tests"])

    def test_steps_reset_and_partial_failure(self):
        first, later, partial = self.timeline(
            "released recognized actionStart stepVerified stepVerified flagged stepVerified actionComplete",
            "actionStart flagged stepVerified actionFailed actionComplete",
            "actionStart stepVerified")
        self.assertIn("first step 10.0 ms", first)
        self.assertIn("release to first step 30.0 ms", first)
        self.assertIn("later step 10.0 ms", first)
        self.assertIn("later step 20.0 ms", first)
        self.assertIn("from action start 40.0 ms", first)
        self.assertIn("release to outcome 70.0 ms", first)
        self.assertIn("action duration 50.0 ms", first)
        self.assertIn("first step 20.0 ms", later)
        self.assertIn("action failed", later)
        self.assertNotIn("action duration", later)
        self.assertIn("action completion missing", partial)
        self.assertNotIn("action complete", partial)

    def test_no_inferred_success(self):
        empty, orphan, partial = self.timeline(
            "actionStart", "actionComplete", "released actionStart stepVerified")
        self.assertIn("no verified step", empty)
        self.assertIn("without verification", orphan)
        self.assertIn("voice outcome missing", partial)
        self.assertNotIn("release to outcome", partial)

    def test_routing_and_composer(self):
        requested, failed = self.timeline(
            "shortcutStart@Home shortcutRelease released recognized routed@Compose prepare draftReady editedDraft composerRequested",
            "typed@Home routed@Notes routed@Compose composerUnavailable")
        self.assertIn("routed Home to Compose", requested)
        self.assertIn("dictation 10.0 ms", requested)
        self.assertIn("release to outcome 50.0 ms", requested)
        self.assertIn("composer requested, unverified", requested)
        self.assertNotIn("sent", requested)
        self.assertNotIn("intent only", requested)
        self.assertIn("routed Notes to Compose", failed)
        self.assertIn("composer unavailable", failed)
        self.assertNotIn("composer requested", failed)

    def test_interruption_and_invalidation(self):
        for reason, label in [("focusLost", "focus lost"), ("editing", "editing"),
                              ("selectedTarget", "target selected"), ("activationLost", "activation lost"),
                              ("shortcutAbandoned", "shortcut abandoned"), ("speechGap", "speech gap")]:
            line, = self.timeline("released " + reason)
            self.assertIn("interruption " + label, line)
            self.assertIn("release to outcome 10.0 ms", line)
        voice, failed, pending, unrelated = self.timeline(
            "listening released", "failed", "released recognized", "typed drafted")
        self.assertIn("dictation failed", voice)
        self.assertIn("release to outcome 10.0 ms", voice)
        self.assertIn("dictation failed", failed)
        self.assertIn("voice outcome missing", pending)
        self.assertNotIn("release to outcome", unrelated)

    def test_planned_and_legacy_events(self):
        lines = self.timeline("preflight permissionMissing", "shortcutUnavailable",
                              "shortcutStart", "listening", "released recognized awaitingRecipient",
                              "bridgeUnavailable", "autoEndpoint released recognized previewOnly",
                              "planStart planReady", "confirmedInsert insertVerified")
        self.assertEqual(len(lines), 9)
        for line, label in zip(lines, ["permission missing", "shortcut unavailable",
                                       "shortcut release missing", "voice release missing",
                                       "awaiting recipient", "bridge unavailable", "preview only",
                                       "planner 10.0 ms", "insert 10.0 ms"]):
            self.assertIn(label, line)

    def test_cli_error_is_fixed(self):
        with patch("pilot_report.Path.home", side_effect=OSError("secret")), patch("builtins.print") as output:
            with self.assertRaises(SystemExit) as error:
                main()
            output.assert_not_called()
            self.assertEqual(str(error.exception), "Pilot log missing or incomplete. No report generated.")

    def test_faults_and_unverified_insert(self):
        lines = [json.dumps(dict(seq=i, turn=0, event=event, ms=i, desktopFault=fault))
                 for i, (event, fault) in enumerate([
                     ("confirmedInsert", None), ("targetChanged", None), ("actionFailed", "unverified")])]
        line, = report(lines)
        self.assertIn("interruption target changed", line)
        self.assertIn("action failed | unverified", line)
        self.assertIn("insert requested, outcome unknown", line)
        self.assertNotIn("insert verified", line)

    def test_no_untrusted_output(self):
        base = dict(seq=0, turn=0, event="actionFailed", ms=0, target="secret\nHome",
                    desktopFault=["secret"], audioFault="secret", secret="secret")
        self.assertEqual(list(report([json.dumps(base)])), ["Turn 0 | action failed"])
        self.assertEqual(self.timeline("secret@secret routed@secret"), ["Turn 0 | routed unknown to unknown"])
        for bad in [dict(event=["secret"]), dict(turn=True), dict(seq=False), dict(ms=-1),
                    dict(ms=float("nan")), dict(ms=float("inf")), dict(ms=10**500)]:
            with self.assertRaisesRegex(ValueError, "^Invalid pilot log$"):
                list(report([json.dumps({**base, **bad})]))
        for line in ["secret", "{}", "[]", "[" * 2000 + "secret"]:
            with self.assertRaisesRegex(ValueError, "^Invalid pilot log$"):
                list(report([line]))


if __name__ == "__main__":
    unittest.main()
