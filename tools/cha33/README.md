# CHA-33 paired endpoint scorer

Companion to the [Smart Turn spike](../../docs/research/CHA-33-smart-turn.md).
Run locally from the repository root with Python 3.9+ and its standard library.

```sh
python3 -B tools/cha33/test_score.py -v
python3 -B tools/cha33/score.py --plan tools/cha33/synthetic-plan.txt < tools/cha33/synthetic.txt
```

The four invented pairs exercise arithmetic only. Expect one premature cut
per arm, one candidate miss and two comparable latency deltas. They provide
no evidence about model quality or device latency. This tool makes no
deployment decision.

## Input

Send one ASCII whitespace-separated line per paired trial on stdin, without
a header. Keep real metadata local. Never include names, paths, timestamps
from a wall clock, prompts, transcripts, audio or any other payload.

```text
speaker trial scenario pause_ms resume_ms end_ms probe baseline_reason baseline_ms candidate_reason candidate_ms
1 1 seven_nine 800 2100 3000 hold end 1800 end 3250
```

- Use anonymous speaker and trial numbers. Each (speaker, trial) is unique
  across scenarios. All numbers are unsigned decimal integers of 1–6 digits.
- Choose one scenario from `email`, `code`, `total`, `correction`, `seven_nine`
  (the specific digit pause), or `other`.
- Use one shared clock in milliseconds from trial start. Label the actual
  final speech end independently on the full trial, even when an arm cuts
  early. For a paused trial mark one target gap with
  `0 < pause_ms <= resume_ms - 200` and `resume_ms < end_ms`.
  For a finished probe use `- -` and a positive end time. The digit case
  always requires a gap.
- Supply the candidate decision on the fixed 200 ms silence window after
  the pause start or, for finished trials, after final speech. Use a single
  preselected threshold across the batch (e.g. P > 0.5 gives `complete`,
  otherwise `hold`). Use `abstain` for unavailable decisions. Evaluate the
  probe independently on full input if capture ended early.
- Run the existing 1 s silence policy and one fixed candidate on exactly
  the same trial. Supply each **observed first stop** as `end MS` for a
  normal endpoint (including silence fallback), `cap MS` for a forced
  hard stop, or `none -` for no stop through the observation horizon.
  Observe both arms through their deadlines. Never substitute an inferred
  stop from the probe or encode lost measurements as `none -`.

Missing fields, blank rows, invalid tokens, duplicate keys and empty input
fail the whole run without echoing rows or file paths.

## Checking the trial plan

Before collecting outcomes, save a separate local ASCII plan with one
whitespace-separated row per intended trial, without a header. Use the
same numeric IDs and scenarios as above. The fourth field is the intended
probe class, `paused` for a target gap or `finished` for a final ending.
Only `paused` is valid for `seven_nine`. Omit all timings and outcomes.

```text
1 1 seven_nine paused
1 2 correction finished
```

With `--plan PATH`, the scorer requires an exact match in any order.
Leading zeros do not distinguish IDs. An unreadable, empty, malformed or
duplicate plan, missing or extra trial, or changed scenario or probe class
causes a nonzero exit with no metrics. A match gives `"plan_status": "verified"`.

Record the plan digest before collecting outcomes. The scorer hashes the
plan sorted by numeric speaker and trial, with unpadded decimal IDs, one
ASCII space between fields and one LF after each row. For a plan already in
this canonical format, use `shasum -a 256 synthetic-plan.txt` from this
directory. Compare that earlier digest with `plan_sha256`. The digest
identifies the plan but cannot prove when it was created.

If either measurement was lost, replace the **whole pair** with its plan
row followed by `lost`, for example `1 2 correction finished lost`.
This requires `--plan`. Lost trials must still match the plan exactly.
Check `lost_pairs` and `lost_trials` before interpreting any results.
Verified membership can include losses, even a completely lost batch.
Only measured pairs contribute to metrics, groups and speaker counts.
A missing row without an explicit loss still fails. Record the observation
horizon separately and keep it identical for both arms. The format does
not record that horizon, so no-stop counts across differing windows
cannot be compared.

For exploration, omit `--plan PATH` and supply pairs on stdin as usual.
The report says `"plan_status": "unverified"` because omissions can go
undetected. Even a verified match cannot establish that the plan itself
was complete, policy settings were correct, or both arms saw identical
input. Swapping outcomes between otherwise identical labels is undetectable.

## Reading the JSON

Overall counts weight each trial equally. Inspect speaker/scenario groups
for imbalance. Empty fractions and medians are null.

- The probe table counts decisions separately for paused and finished
  trials. The complete fraction uses all rows in that class, including
  abstentions. It measures false completes on pauses and recall on finished
  trials. Check abstentions alongside both fractions.
- A stop before final speech ends is premature, including a forced cut.
  A missed ending means no stop or a forced stop at or after speech end.
  Caps and no-stop counts overlap these outcomes. A slow normal endpoint
  still counts as an endpoint. Only normal stops 0–500 ms after speech
  count toward `natural_within_500ms`.
- Post-speech latency includes every observed nonnegative stop minus final
  speech end, including forced stops. Arm medians can cover different
  trials. The paired median uses candidate minus baseline delay only where
  both delays exist. Negative means faster. Check sample counts and cuts
  before interpreting it.
- For each speaker, `seven_nine` reports probe holds and each arm's actual
  outcomes. A stop through the instant speech resumes counts as a cut,
  a later stop as held, and no observed stop as unknown. A held pause can
  still be followed by a premature cut or missed ending. Zero trials means
  no evidence for that speaker.
