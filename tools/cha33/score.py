"""Score paired endpoint metadata from stdin. See README.md for the row contract."""

from __future__ import annotations

import hashlib
import json
import statistics
import sys
from collections import Counter, defaultdict
from dataclasses import dataclass

SCENARIOS = ("email", "code", "total", "correction", "seven_nine", "other")
ARMS = ("baseline_1s", "candidate")


def number(token):
    if not token.isascii() or not token.isdecimal() or len(token) > 6:
        raise ValueError
    return int(token)


@dataclass(frozen=True)
class Endpoint:
    reason: str
    stop: int | None

    def latency(self, end):
        if self.stop is not None and self.stop >= end:
            return self.stop - end
        return None


def endpoint(reason, stop):
    if reason == "none" and stop == "-":
        return Endpoint(reason, None)
    if reason not in ("end", "cap"):
        raise ValueError
    return Endpoint(reason, number(stop))


@dataclass(frozen=True)
class Trial:
    speaker: int
    trial: int
    scenario: str
    resume: int | None
    end: int
    probe: str
    baseline_1s: Endpoint
    candidate: Endpoint


def parse(line):
    speaker, trial, scenario, pause, resume, end, probe, br, bt, cr, ct = line.split()
    if scenario not in SCENARIOS or probe not in ("complete", "hold", "abstain"):
        raise ValueError
    end = number(end)
    if not end:
        raise ValueError
    if pause == resume == "-":
        if scenario == "seven_nine":
            raise ValueError
        resume = None
    else:
        resume = number(resume)
        if not 0 < number(pause) <= resume - 200 or resume >= end:
            raise ValueError
    return Trial(number(speaker), number(trial), scenario, resume, end, probe,
                 endpoint(br, bt), endpoint(cr, ct))


def distribution(values):
    return {"n": len(values), "median_ms": statistics.median(values) if values else None}


def summarize(rows):
    probes = {}
    for truth, paused in (("paused", True), ("finished", False)):
        counts = Counter(r.probe for r in rows if (r.resume is not None) == paused)
        n = sum(counts.values())
        probes[truth] = dict(n=n, complete=counts["complete"], hold=counts["hold"],
                             abstain=counts["abstain"],
                             complete_fraction=counts["complete"] / n if n else None)

    result = {"pairs": len(rows), "probe_200ms": probes}
    for arm in ARMS:
        cuts = missed = caps = absent = fast = 0
        delays = []
        for row in rows:
            event = getattr(row, arm)
            delay = event.latency(row.end)
            caps += event.reason == "cap"
            if event.stop is None:
                absent += 1
                missed += 1
            elif delay is None:
                cuts += 1
            else:
                delays.append(delay)
                missed += event.reason == "cap"
                fast += event.reason == "end" and delay <= 500
        result[arm] = dict(premature=cuts, missed=missed, caps=caps, no_stop=absent,
                           post_speech=distribution(delays),
                           natural_within_500ms=fast)

    deltas = []
    for row in rows:
        baseline = row.baseline_1s.latency(row.end)
        candidate = row.candidate.latency(row.end)
        if baseline is not None and candidate is not None:
            deltas.append(candidate - baseline)
    result["paired_candidate_minus_baseline"] = distribution(deltas)
    return result


def digit_pause(rows):
    digits = [r for r in rows if r.scenario == "seven_nine"]
    result = {"n": len(digits), "probe_hold": sum(r.probe == "hold" for r in digits)}
    for arm in ARMS:
        counts = Counter()
        for row in digits:
            stop = getattr(row, arm).stop
            if stop is None:
                counts["unknown"] += 1
            elif stop <= row.resume:
                counts["cut"] += 1
            else:
                counts["held"] += 1
        result[arm] = {key: counts[key] for key in ("held", "cut", "unknown")}
    return result


def read_plan(lines):
    plan = {}
    for index, line in enumerate(lines, 1):
        try:
            speaker, trial, scenario, kind = line.decode("ascii").split()
            key = number(speaker), number(trial)
            if scenario not in SCENARIOS or kind not in ("paused", "finished"):
                raise ValueError
            if scenario == "seven_nine" and kind != "paused":
                raise ValueError
        except ValueError:
            raise ValueError(f"invalid plan on line {index}") from None
        if key in plan:
            raise ValueError(f"duplicate plan entry on line {index}")
        plan[key] = scenario, kind
    if not plan:
        raise ValueError("empty plan")
    return plan


def plan_digest(plan):
    digest = hashlib.sha256()
    for (speaker, trial), (scenario, kind) in sorted(plan.items()):
        digest.update(f"{speaker} {trial} {scenario} {kind}\n".encode("ascii"))
    return digest.hexdigest()


def score(lines, plan=None):
    lost = []
    seen = {}
    groups = defaultdict(list)
    speakers = defaultdict(list)
    rows = []
    for index, line in enumerate(lines, 1):
        try:
            fields = line.split()
            if plan is not None and len(fields) == 5 and fields[-1] == b"lost":
                entry = read_plan([b" ".join(fields[:4])])
                (key, (scenario, kind)), = entry.items()
                if key in seen:
                    raise ValueError
                seen.update(entry)
                lost.append(dict(speaker=key[0], trial=key[1], scenario=scenario, kind=kind))
                continue
            row = parse(line.decode("ascii"))
        except ValueError:
            raise ValueError(f"invalid pair on line {index}") from None
        key = row.speaker, row.trial
        if key in seen:
            raise ValueError(f"duplicate pair on line {index}")
        seen[key] = row.scenario, "paused" if row.resume is not None else "finished"
        rows.append(row)
        speakers[row.speaker].append(row)
        groups[row.speaker, row.scenario].append(row)
    if not seen:
        raise ValueError("no pairs")
    if plan is not None and seen != plan:
        raise ValueError("pairs do not match plan")
    return {
        "plan_status": "verified" if plan is not None else "unverified",
        "plan_sha256": plan_digest(plan) if plan is not None else None,
        "lost_pairs": len(lost),
        "lost_trials": lost,
        "overall": summarize(rows),
        "speakers": len(speakers),
        "seven_nine": {s: digit_pause(speakers[s]) for s in sorted(speakers)},
        "by_speaker_scenario": [
            dict(speaker=s, scenario=c, **summarize(groups[s, c])) for s, c in sorted(groups)
        ],
    }


if __name__ == "__main__":
    plan = None
    try:
        if len(sys.argv) == 3 and sys.argv[1] == "--plan":
            with open(sys.argv[2], "rb") as source:
                plan = read_plan(source)
        elif len(sys.argv) != 1:
            sys.exit("usage: score.py [--plan PATH] < pairs")
        print(json.dumps(score(sys.stdin.buffer, plan), indent=2))
    except OSError:
        sys.exit("metadata I/O error")
    except ValueError as error:
        sys.exit(str(error))
