# Free Dive development workflow

Use this as a default. Adapt it to the risk and uncertainty of the change. No particular plugin or test order is required.

## Continue the Mac integration

- Read [the engineering handoff](docs/MAC_HANDOFF.md) and [the pilot guide](macos/LOCAL_PILOT.md). Check the current branch, local edits and remote main before choosing a base. A setup-only checkout can predate the connected app. If the handoff is missing locally, use `git show origin/main:docs/MAC_HANDOFF.md` after fetching.
- The packaged app is the `SpokenActions` target built by `macos/build-pilot`. `Run.swift` starts the application, `Pilot.swift` coordinates each turn, and `LocalRequest.swift` parses local requests. The standalone host, setup demo and benchmarks exercise separate paths.
- Check the relevant Linear issue and the latest handoff on CHA-31 for ownership before editing a shared interface. Coordinate new work in a scoped ticket. Keep implementation evidence on the ticket and post only material decisions or dependencies to CHA-31.
- Prefer an isolated build directory when concurrent runs would overwrite one another. Remove only your own finished scratch builds. Preserve source, test evidence, installed applications and worktrees in use.

## Start with intended behavior

- Use the user's request, Linear acceptance criteria and agreed product behavior to define what a user should observe. Identify what must happen, what must never happen and how to tell the difference.
- Derive tests from those expectations independently of the implementation. Include a realistic failure that could look like success. For example, a draft must contain the requested text and recipient, with zero sends and zero approval prompts. A requested send needs exactly one approval at the final step. Changing the recipient invalidates that approval.
- Prefer observable outcomes over internal call sequences. Keep benchmark answers out of model inputs.

## Choose the right evidence

- For well-defined behavior, especially privacy, approvals, interruption, intent and coordinates, prefer test-first development. Write a focused failing test, verify it fails for the expected reason, implement the change, then refactor and rerun it.
- For bugs, try to reproduce the failure first and retain a regression test. If a test conflicts with intended behavior, explain the discrepancy and correct the expectation. Avoid weakening assertions just to get a passing run.
- For latency and model experiments, establish a baseline and compare equivalent trials. Measure first-try accuracy, verified actions and latency together. Separate first and later actions, and report trial counts and user wait time.
- For UI exploration or uncertain integrations, prototype when useful. Once behavior is clear, capture it in automated checks or a reproducible manual scenario.

## Before handoff

Run relevant checks and look for regressions. For consequential changes, seek an independent review when available and authorized. Ask what could go wrong while the tests still pass. Summarize the evidence, limitations and any unverified live behavior in the PR or handoff.

For Mac integration work, **test every supported workflow end to end on the final release bundle**. Follow the [release checklist](docs/MAC_HANDOFF.md#end-to-end-release-checks) regardless of which model or tools you use. Run authorized tests yourself, verify each destination, fix failures and rerun the suite. Record results and blockers on CHA-20. Keep simulated and live evidence separate. A skipped or unverified workflow stays open.

Start with these synthetic checks.

```sh
cargo test --offline --workspace --locked
bash macos/Integration/PacedSpeech/build.sh check
macos/build-pilot --release
python3 -B macos/Tests/pilot_bundle.py "macos/.build/Free Dive Local.app"
python3 -B macos/Tests/test_pilot_report.py
```

Keep local draft text separate from executable instructions. A revised draft needs a fresh review. A system composer request does not establish that the correct fields appeared or that anything was sent. Preserve explicit cloud consent, cancellation, window identity checks and redacted logging.

Use the [live test instructions](macos/LOCAL_PILOT.md#real-app-checks) for authorized, isolated fixtures. A previous one-time authorization to create or delete a test item does not carry over to another run. Keep permissions, real microphone tests, synthetic speech and app readbacks separate in the report.
