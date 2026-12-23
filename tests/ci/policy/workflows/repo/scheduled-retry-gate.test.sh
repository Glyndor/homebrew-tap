#!/usr/bin/env bash
#
# scheduled-retry.yml is woken by a workflow_run of other workflows, so its gate must refuse
# everything that is not a failed scheduled run of main in this repository. The job carries no
# job-level or step-level `if:` (the switch checks refuse them); the gate is the first step, its
# answer is the output `go`, and the later steps read GO and end without doing anything when it
# is not true. This runs the gate's own run block for each kind of trigger and checks the answer,
# and checks that the structure stays as described.
#
# Requires: bash and python3 with PyYAML.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../.." && pwd)"
WF="$HERE/.github/workflows/scheduled-retry.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0
fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then
		pass=$((pass + 1))
		echo "ok    $1"
	else
		fail=$((fail + 1))
		echo "FAIL  $1"
		echo "        expected: $2"
		echo "        actual:   $3"
	fi
}

# structure <key>: prints one fact about the workflow, read with PyYAML.
structure() {
	python3 -I - "$WF" "$1" <<'PY'
import sys
import yaml

doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
job = doc["jobs"]["retry"]
steps = job["steps"]
key = sys.argv[2]
if key == "job-if":
    print("present" if "if" in job else "absent")
elif key == "step-ifs":
    print(sum(1 for s in steps if "if" in s))
elif key == "first-step-is-gate":
    print(steps[0].get("id"))
elif key == "script-reads-go":
    script = [s for s in steps if "bash ./scripts/monitoring/retry-scheduled.sh" in s.get("run", "")][0]
    print("yes" if script["env"].get("GO") == "${{ steps.gate.outputs.go }}"
          and script["run"].lstrip().startswith("#") and "[ \"$GO\" = true ] || exit 0" in script["run"] else "no")
elif key == "gate-run":
    gate = steps[0]
    print(gate["run"])
PY
}

check "the retry job has no job-level if" "absent" "$(structure job-if)"
check "no step has an if (the switch checks refuse them)" "0" "$(structure step-ifs)"
check "the first step is the gate" "gate" "$(structure first-step-is-gate)"
check "the script step reads GO and ends early when it is not true" "yes" "$(structure script-reads-go)"

structure gate-run >"$WORK/gate.sh"

# gate <default branch> <event> <ref> <workflow_run event> <branch> <repository> <conclusion>:
# prints the go output the gate step writes.
gate() {
	local out="$WORK/out.$RANDOM"
	: >"$out"
	env -i PATH="$PATH" GITHUB_OUTPUT="$out" DEFAULT_BRANCH="$1" EVENT="$2" REF="$3" REPO=o/r \
		WR_EVENT="$4" WR_BRANCH="$5" WR_REPO="$6" WR_CONCLUSION="$7" bash "$WORK/gate.sh" >/dev/null
	sed -n 's/^go=//p' "$out"
}

check "a scheduled run of the default branch goes on" "true" "$(gate main schedule refs/heads/main "" "" "" "")"
check "a manual run of the default branch goes on" "true" "$(gate main workflow_dispatch refs/heads/main "" "" "" "")"
check "a manual run of another branch stops" "false" "$(gate main workflow_dispatch refs/heads/feat "" "" "" "")"
check "a scheduled run of another branch stops" "false" "$(gate main schedule refs/heads/feat "" "" "" "")"
check "with an empty default branch a manual run stops" "false" "$(gate "" workflow_dispatch refs/heads/main "" "" "" "")"
check "with an empty default branch a scheduled run stops" "false" "$(gate "" schedule refs/heads/main "" "" "" "")"
check "with an empty default branch a woken failed run stops" "false" \
	"$(gate "" workflow_run refs/heads/main schedule "" o/r failure)"
check "a failed scheduled run of the default branch in this repository goes on" "true" \
	"$(gate main workflow_run refs/heads/main schedule main o/r failure)"
check "a run that passed is refused" "false" "$(gate main workflow_run refs/heads/main schedule main o/r success)"
check "a run from a push is refused" "false" "$(gate main workflow_run refs/heads/main push main o/r failure)"
check "a run of another branch is refused" "false" "$(gate main workflow_run refs/heads/main schedule feat o/r failure)"
check "a run from a fork is refused" "false" "$(gate main workflow_run refs/heads/main schedule main x/fork failure)"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
