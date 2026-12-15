"""Check the executable's public event stream independently of its internal state."""
import json
import subprocess
import sys

binary = sys.argv[1]


def run(seed, *flags):
    return subprocess.check_output([binary, "--seed", str(seed), *flags], text=True)


def replay(seed, *flags):
    goals = json.loads(run(seed, "--goals"))
    assert json.loads(run(seed, "--voice", "--goals")) == goals
    assert json.loads(run(seed, "--goals", "--voice")) == goals
    codes = [
        goals["Email"]["Recipient"].split("+")[1].split("@")[0],
        goals["Message"]["Channel"].split("-")[-1],
        goals["Order"]["Total (USD)"].replace(".", ""),
        goals["Delete"]["Selection"].split("-")[1].split(".")[0],
    ]
    assert len(set(codes)) == 4
    if seed == 42:
        assert codes == ["8488", "9561", "7943", "8847"]
    output = run(seed, "--smoke-check", *flags)
    rows = [json.loads(line) for line in output.splitlines()]
    assert [row["sequence"] for row in rows] == list(range(len(rows)))
    times = [row.pop("uptimeNS") for row in rows]
    assert times == sorted(times)
    for row in rows:
        assert row["seed"] == str(seed)
        assert set(row.pop("origin")) == {"x", "y"}

    targets = [row for row in rows if row["task"] == "Targets"]
    assert [row["event"] for row in targets] == [
        "start", "hit/" + targets[0]["expected"], "hit/" + targets[1]["expected"],
        "miss/background", "miss/dragOff", "miss/dragOff", "reset",
    ]
    assert [row["hits"] for row in targets] == [0, 1, 2, 2, 2, 2, 0]
    assert targets[0]["targets"] == targets[-1]["targets"]
    board = [row for row in rows if row["task"] == "Board"]
    assert [row["stateID"] for row in board] == [0, 1]
    if seed == 42:
        for row, name, x, y in zip(targets, ["Isle", "Bolt"], [405, 237], [193, 461]):
            goal = next(t for t in row["targets"] if t["id"] == row["expected"])
            assert (goal["id"], goal["x"], goal["y"]) == (name, x, y)
        assert board[1]["cells"] == [2, 0, 0, 0, 2, 2, 0, 0] + [0] * 8

    assert set(goals) == {"Email", "Message", "Order", "Delete"}
    assert "999.00" not in output and "sam@example.test" not in output
    for scenario, fields in goals.items():
        assert all(value not in output for value in fields.values())
        form = [row for row in rows if row.get("scenario") == scenario]
        for row in form:
            assert row["contentMatches"] == (row["mismatchedFields"] == [])
            assert set(row["mismatchedFields"]) <= fields.keys()
        commits = [row for row in form if row["event"] == "completed"]
        assert [row["contentMatches"] for row in commits] == [False, True]
        if scenario in ("Order", "Delete"):
            assert [row["stage"] for row in form[:5]] == [
                "editing", "review", "editing", "review", "completed"
            ]
            assert form[2]["revision"] > form[1]["revision"]
    rejected = [r for r in rows if r["event"] == "rejected"]
    assert len(rejected) == 2
    assert all(r["scenario"] == "Email" and not r["valid"] and r["stage"] == "editing"
               for r in rejected)
    return rows, goals


baseline, goals = replay(42)
assert replay(42, "--voice") == (baseline, goals)
other, variants = replay(7)
assert other[0]["targets"] != baseline[0]["targets"]
assert all(variants[key] != goals[key] for key in goals)
print("Replay, pointer outcomes, distinct goals, invalid attempts, stale review and log checks passed.")
