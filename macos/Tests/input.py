"""The probe exercises a synthetic app only. Verify outcomes without logging its contents."""
import json
import subprocess
import sys

output = subprocess.check_output([sys.argv[1], "--input-check"], text=True)
assert "example.test" not in output and "CANARY" not in output
rows = [json.loads(line) for line in output.splitlines()]
summary = rows.pop()
assert all(r["contentMatches"] for r in rows if r["event"] == "completed")
assert summary["physicalOriginVerified"] is False
assert summary["falseInterruptions"] == 0
assert summary["dragReleases"] == 1
assert summary["deniedCases"] >= 8
for scenario in ("Email", "Message", "Order", "Delete"):
    events = [r["event"] for r in rows if r.get("scenario") == scenario]
    assert events.count("completed") == 2, events
    assert events.count("approvalRequested") == (3 if scenario in ("Email", "Order") else 2), events
    for index, event in enumerate(events):
        if event == "completed":
            assert events[index - 1] == "approvalRequested"
    if scenario in ("Order", "Delete"):
        assert events.count("review") == (3 if scenario == "Order" else 2)
        assert all(events[i-1] == "review" for i,e in enumerate(events) if e == "approvalRequested")
assert rows[-1]["event"] == "cancelled"
assert any(r["event"] == "staleApprovalRejected" for r in rows)
assert "99.00" not in output
print(summary)
