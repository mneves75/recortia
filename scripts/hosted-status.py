#!/usr/bin/env python3
"""Write tests.json: what every hosted workflow concluded for one commit.

The newest run of a workflow counts. After an E2E run of one scenario, run all of them before you use this.
"""

import argparse
import json
import subprocess
from pathlib import Path


def output(*command: str) -> str:
    answer = subprocess.run(command, check=True, text=True, stdout=subprocess.PIPE).stdout
    if not answer.strip():
        raise SystemExit(f"hosted-status: no answer from {' '.join(command)}")
    return answer


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("commit", nargs="?", default="origin/main")
    commit = output("git", "rev-parse", "--verify", parser.parse_args().commit + "^{commit}").strip()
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
