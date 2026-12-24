#!/usr/bin/env bash
#
# judge-merged.yml records a verdict of the guard on a commit a job token merged. It must ask about
# the commit main had exactly as the guard does, on values it has checked itself, judge only the
# merge of a Dependabot pull request made by the job token, and write its verdict on the check the
# merge job left, never over one already judged. Its `run:` blocks are run here with a stand-in gh.
#
# Requires: bash, jq, python3 with PyYAML.
set -u
export LC_ALL=C
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# "yes" once the merge job is in the tree.
MERGE_JOB=yes
pass=0
fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then
		echo "ok    $1"
		pass=$((pass + 1))
	else
		echo "FAIL  $1"
		echo "        expected: $2"
		echo "        actual:   $3"
		fail=$((fail + 1))
	fi
}

# What the files say, one line per property.
python3 -I - "$HERE" "$WORK" <<'PY'
import pathlib, re, sys, yaml
here, work = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
flows = here / ".github/workflows"
text = (flows / "judge-merged.yml").read_text(encoding="utf-8")
judge = yaml.safe_load(text)
job = judge["jobs"]["judge"]
steps = job["steps"]
guard = yaml.safe_load((flows / "pushes-to-main.yml").read_text(encoding="utf-8"))["jobs"]["guard"]
asked, trusted = steps[1], guard["steps"][0]
def says(name, value):
    (work / name).write_text("yes" if value else "no")
says("same_script", asked["run"] == trusted["run"])
says("no_expression", "${{" not in trusted["run"])
env = dict(trusted["env"], BEFORE="${{ steps.commit.outputs.before }}")
says("same_inputs", asked["env"] == env)
events = [k for k, v in trusted["env"].items() if "github.event" in str(v)]
says("one_event_field", events == ["BEFORE"] and trusted["env"]["BEFORE"] == "${{ github.event.before }}")
# Every expression and every runner variable the file uses: another one is added here on purpose.
says("expressions", set(re.findall(r"\$\{\{\s*(.*?)\s*\}\}", text)) == {
    "github.token", "github.repository", "inputs.commit", "steps.commit.outputs.before"})
says("variables", set(re.findall(r"GITHUB_[A-Z_]+", "".join(x.get("run", "") for x in [steps[0], steps[3]]))) == {
    "GITHUB_REF", "GITHUB_OUTPUT"})
says("no_if", not any("if" in x for x in [job, *steps]))
says("trigger", list(judge.get("on", judge.get(True))) == ["workflow_dispatch"])
says("checkout", steps[2]["with"]["ref"] == "${{ steps.commit.outputs.before }}")
says("input_by_env", all("inputs." not in s.get("run", "") for s in steps))
last = steps[3]["env"]
says("judged_on", (last.get("BEFORE"), last.get("AFTER")) == ("${{ steps.commit.outputs.before }}", "${{ inputs.commit }}"))
# The judging step against the guard's: its script, its inputs, and a pusher written out.
theirs = [s for s in guard["steps"] if "check-push-to-main.sh" in s.get("run", "")][0]
def call(run):
    return [l.split("||")[0].strip() for l in run.splitlines() if "check-push-to-main.sh" in l]
says("judging_script", call(steps[3]["run"]) == call(theirs["run"]) != [])
says("judging_inputs", set(theirs["env"]) <= set(last) and all(last[k] == theirs["env"][k] for k in ("GH_TOKEN", "REPO")))
says("pusher", last.get("PUSHER") == "github-actions[bot]" and '= "github-actions[bot]" ]' in steps[0]["run"])
# The env of the judging step as written, expressions apart: the run below gets exactly this.
(work / "judge.env").write_text("".join(f"{k}={v}\n" for k, v in last.items() if "${{" not in str(v)))
names = {last["GUARD_JOB"], trusted["env"]["GUARD_JOB"], guard["name"]}
line = re.compile(r"^\s*(DEPENDABOT='.*')$", re.M)
predicate = set(line.findall(text))
merge = flows / "dependabot-merge.yml"
script = here / "scripts/ci/dependabot/merge.sh"
says("merge_job", merge.is_file() and script.is_file())
if merge.is_file() and script.is_file():
    m = yaml.safe_load(merge.read_text(encoding="utf-8"))["jobs"]["merge"]["steps"]
    names |= {s["env"]["GUARD_JOB"] for s in m if "GUARD_JOB" in s.get("env", {})}
    predicate |= set(line.findall(script.read_text(encoding="utf-8")))
says("one_name", len(names) == 1)
says("one_predicate", len(predicate) == 1)
(work / "read.sh").write_text(steps[0]["run"])
(work / "judge.sh").write_text(steps[3]["run"])
(work / "name").write_text(guard["name"])
PY
is() { cat "$WORK/$1" 2>/dev/null || echo unread; }
check "the question about the commit main had is the guard's own script" yes "$(is same_script)"
check "which takes nothing by expression" yes "$(is no_expression)"
check "on the same inputs, the commit main had apart" yes "$(is same_inputs)"
check "the only field of the push the guard's step reads is before" yes "$(is one_event_field)"
check "no expression is used but the four it needs" yes "$(is expressions)"
check "and no runner variable but the branch and the output" yes "$(is variables)"
check "the commit main had and the one judged are the validated ones" yes "$(is judged_on)"
check "the judging step runs the script as the guard runs it" yes "$(is judging_script)"
check "with every input the guard gives it" yes "$(is judging_inputs)"
check "the pusher is who merged, written out" yes "$(is pusher)"
check "what is checked out is the commit main had" yes "$(is checkout)"
check "the input reaches a script only through env" yes "$(is input_by_env)"
check "no job or step has an if" yes "$(is no_if)"
check "it is only started by hand or by the merge job" yes "$(is trigger)"
check "the guard has one name wherever it is written" yes "$(is one_name)"
check "who is Dependabot is said one way" yes "$(is one_predicate)"
check "the merge job is in the tree when this says so" "$MERGE_JOB" "$(is merge_job)"

mkdir -p "$WORK/bin" "$WORK/run/scripts/monitoring"
cat >"$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
filter=. url=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
	case "${args[i]}" in
	--jq) filter="${args[i + 1]}" ;;
	repos/*) url="${args[i]}" ;;
	esac
done
if [ "$2" = -X ]; then
	echo "$*" >>"$CASE/writes"
	exit 0
fi
case "$url" in
*/compare/*) echo "{\"status\":\"$(cat "$CASE/on")\"}" ;;
*/check-runs*) cat "$CASE/runs.json" ;;
*/pulls\?*) cat "$CASE/of.json" ;;
*/pulls/9) echo "{\"merged_by\":{\"login\":\"$(cat "$CASE/by")\"}}" ;;
*/commits/*) cat "$CASE/commit.json" ;;
*) exit 1 ;;
esac | jq -r "$filter"
GH
chmod +x "$WORK/bin/gh"
A=1111111111111111111111111111111111111111
B=2222222222222222222222222222222222222222
read_case() { # <case> [status on main] [parents] [author of the pull request] [merger]
	mkdir -p "$WORK/$1"
	echo "${2:-ahead}" >"$WORK/$1/on"
	jq -n --argjson n "${3:-1}" --arg b "$B" '{parents:[range($n)|{sha:$b}]}' >"$WORK/$1/commit.json"
	jq -n --arg a "${4:-dependabot[bot]}" --arg s "$A" '[{number:9,merge_commit_sha:$s,base:{ref:"main"},user:{login:$a}}]' >"$WORK/$1/of.json"
	echo "${5:-github-actions[bot]}" >"$WORK/$1/by"
}
reads() { # <case> [ref] [commit] : status and what was handed on
	local rc=0
	: >"$WORK/$1/output"
	PATH="$WORK/bin:$PATH" CASE="$WORK/$1" REPO=o/r COMMIT="${3:-$A}" GITHUB_REF="${2:-refs/heads/main}" \
		GITHUB_OUTPUT="$WORK/$1/output" bash -e "$WORK/read.sh" >/dev/null 2>&1 || rc=$?
	echo "$rc $(cat "$WORK/$1/output")"
}
read_case job
check "a merge of the job is judged from its parent" "0 before=$B" "$(reads job)"
check "not when started from another branch" "1 " "$(reads job refs/heads/x)"
read_case short
sed -i "s/$A/1111/" "$WORK/short/of.json"
check "not for what is not a full hash" "1 " "$(reads short refs/heads/main 1111)"
read_case off diverged
check "not for a commit that is not on main" "1 " "$(reads off)"
read_case two ahead 2
check "not for a commit with two parents" "1 " "$(reads two)"
read_case other ahead 1 a-person
check "not for a pull request of somebody else" "1 " "$(reads other)"
read_case byhand ahead 1 'dependabot[bot]' a-person
check "not for one a person merged" "1 " "$(reads byhand)"

# shellcheck disable=SC2016 # the stand-in expands it, not this file
printf '#!/usr/bin/env bash\necho "$PUSHER $BEFORE $AFTER" >"$CASE/read"\n[ -n "$PUSHER" ] && [ ! -e "$CASE/refused" ]\n' >"$WORK/run/scripts/monitoring/check-push-to-main.sh"
judges() { # <case> <status> <conclusion> <mark> [refused] : status, then the writes
	local rc=0
	mkdir -p "$WORK/$1"
	: >"$WORK/$1/writes"
	[ -z "${5:-}" ] || touch "$WORK/$1/refused"
	jq -n --arg s "$2" --arg c "$3" --arg e "$4" \
		'{check_runs:[{id:77,app:{id:15368},status:$s,conclusion:$c,external_id:$e}]}' >"$WORK/$1/runs.json"
	local -a written=()
	mapfile -t written <"$WORK/judge.env"
	(cd "$WORK/run" && env -u PUSHER -u GUARD_JOB "${written[@]}" PATH="$WORK/bin:$PATH" CASE="$WORK/$1" REPO=o/r \
		BEFORE="$B" AFTER="$A" bash "$WORK/judge.sh") >/dev/null 2>&1 || rc=$?
	echo "$rc $(sed -E 's/ -f name=.* -f head_sha=[0-9a-f]+//; s#repos/o/r/##; s/^api -X //' "$WORK/$1/writes" | tr '\n' ';')"
}
done_as() { echo "PATCH check-runs/77 -f status=completed -f conclusion=$1 -f external_id=judged;"; }
new_as() { echo "POST check-runs -f status=completed -f conclusion=$1 -f external_id=judged;"; }
check "the check the merge job left running gets the verdict" "0 $(done_as success)" "$(judges running in_progress '' unjudged)"
check "and the script reads the pusher and the two commits" "github-actions[bot] $B $A" "$(cat "$WORK/running/read")"
check "one closed for want of a judge gets it too" "0 $(done_as success)" "$(judges expired completed failure unjudged)"
check "a refusal is written there and fails the run" "1 $(done_as failure)" "$(judges refused completed failure unjudged yes)"
check "a verdict already given is not written over" "0 $(new_as success)" "$(judges twice completed success judged)"
check "nor a failed one" "0 $(new_as success)" "$(judges twicefailed completed failure judged)"
check "a run without the mark is not the merge job's to close" "0 $(new_as success)" "$(judges unmarked in_progress '' '')"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
