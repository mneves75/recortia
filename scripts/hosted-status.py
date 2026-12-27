#!/usr/bin/env python3
"""Write tests.json: what every hosted workflow concluded for one commit.

Usage: scripts/hosted-status.py [COMMIT]   (default: origin/main)

The newest run of a workflow counts. After an E2E run of one scenario, run all of them before you use this.
"""

import json
import subprocess
import sys
from pathlib import Path


def output(*command: str) -> str:
    return subprocess.run(command, check=True, text=True, stdout=subprocess.PIPE).stdout


def main() -> None:
    commit = output("git", "rev-parse", "--verify", (sys.argv[1:] or ["origin/main"])[0] + "^{commit}").strip()
    runs = json.loads(output("gh", "run", "list", "--commit", commit, "--json", "databaseId,workflowName"))
    workflows = {}
    for run in sorted(runs, key=lambda run: run["databaseId"]):  # the latest run of a workflow wins
        found = json.loads(output("gh", "run", "view", str(run["databaseId"]), "--json", "conclusion,jobs,status,url"))
        workflows[run["workflowName"]] = {
            "status": found["conclusion"] or found["status"],
            "url": found["url"],
            "jobs": {job["name"]: job["conclusion"] or job["status"] for job in found["jobs"]},
        }
    if not workflows:
        raise SystemExit(f"hosted-status: no hosted run for {commit}")
    Path(__file__).resolve().parent.parent.joinpath("tests.json").write_text(
        json.dumps({"commit": commit, "workflows": workflows}, indent=2) + "\n")
    print(*(f"{name}: {workflow['status']}" for name, workflow in workflows.items()), sep="\n")


if __name__ == "__main__":
    main()
