#!/usr/bin/env bash
#
# Tests for scripts/monitoring/retry-scheduled.sh: the attempts of a run, and the listing of its jobs.
#
# A run is decided on every attempt it has had, and a listing of the jobs is read whole: a failure
# in an earlier attempt, a listing past one hundred jobs, and a listing cut short are all kept.
#
# Requires: bash, jq.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091 # the fixture is sourced from a path built at run time
. "$here/../../fixtures/retry-scheduled/retry-scheduled-fixture.sh"
# The counters and the literals the cases read are the fixture's: they are declared here too,
# so that the linter sees them assigned and the values stay the fixture's.
pass=0
fail=0
T=2030-01-10T09:00:00Z

# --- the attempts of a run, not only the latest one ----------------
#
# The API answers the jobs of the run with its latest attempt only: a failure of an earlier attempt is
# only in that attempt. The jobs of every attempt are read, and a run is starved only when none of them
# holds a real failure or an interruption.

given earlier a.yml.schedule "$(run 1 completed failure 2 $T)"
with_jobs earlier 1 "$(never_got_a_runner)"
printf '{"jobs":[%s]}' "$(job Validate failure '"GitHub Actions 9"' '[{"name":"a"}]')" >"$WORK/earlier/jobs.1.1.json"
printf '{"jobs":[%s]}' "$(never_got_a_runner)" >"$WORK/earlier/jobs.1.2.json"
go earlier a.yml:rerun
check "a run whose first attempt failed for a real reason is a failure, not a run that did not happen" "1 0" \
	"$(count earlier 'issue create -R o/r --title Scheduled run failed: a.yml') $(count earlier 'Scheduled run had no runner')"

given earlierint a.yml.schedule "$(run 1 completed failure 2 $T)"
with_jobs earlierint 1 "$(never_got_a_runner)"
printf '{"jobs":[%s]}' "$(job "Validate on macOS" cancelled '"GitHub Actions 9"' '[]')" >"$WORK/earlierint/jobs.1.1.json"
printf '{"jobs":[%s]}' "$(never_got_a_runner)" >"$WORK/earlierint/jobs.1.2.json"
go earlierint a.yml:rerun
check "a job cancelled after a runner took it, in an earlier attempt, is a real failure too" "1 0" \
	"$(count earlierint 'issue create -R o/r --title Scheduled run failed: a.yml') $(count earlierint 'Scheduled run had no runner')"

# An attempt that cannot be read is not a run that did not happen: the run is decided as it is today.

given unreadattempt a.yml.schedule "$(run 1 completed failure 2 $T)"
with_jobs unreadattempt 1 "$(never_got_a_runner)"
touch "$WORK/unreadattempt/unreadable-attempt.1"
go unreadattempt a.yml:rerun
check "an attempt whose jobs cannot be read is not called starved" "1 0" \
	"$(count unreadattempt 'issue create -R o/r --title Scheduled run failed: a.yml') $(count unreadattempt 'Scheduled run had no runner')"

# Past the number of attempts the jobs are read for, the run is not called starved.

given beyondcap a.yml.schedule "$(run 1 completed failure 7 $T)"
with_jobs beyondcap 1 "$(never_got_a_runner)"
go beyondcap a.yml:rerun
check "a run past the attempts that may be read is not called starved" "1 0" \
	"$(count beyondcap 'issue create -R o/r --title Scheduled run failed: a.yml') $(count beyondcap 'Scheduled run had no runner')"

given allstarved a.yml.schedule "$(run 1 completed failure 2 $T)"
with_jobs allstarved 1 "$(never_got_a_runner)"
printf '{"jobs":[%s]}' "$(never_got_a_runner)" >"$WORK/allstarved/jobs.1.1.json"
printf '{"jobs":[%s]}' "$(never_got_a_runner)" >"$WORK/allstarved/jobs.1.2.json"
go allstarved a.yml:rerun
check "a run that never got a runner in every attempt is still started again" "1 0" \
	"$(count allstarved 'run rerun 1 -R o/r --failed') $(count allstarved 'issue create')"

# --- a listing of the jobs is read whole, page by page ------------

# 101 jobs: the first hundred never got a runner, the hundred and first is the last one: a failure, or
# never got a runner too. The API counts the total given.

many() { # <file> <total count> <conclusion of the last job: failure, or never>
	jq -n --argjson t "$2" --arg c "$3" '{total_count: $t, jobs: [range(0; 101) as $i
		| if $i < 100 or $c == "never" then {name: "Job \($i)", conclusion: "cancelled", runner_name: "", labels: ["macos-latest"], steps: [], started_at: "2030-01-10T09:04:49Z", completed_at: "2030-01-10T09:19:57Z"}
		else {name: "Last", conclusion: $c, runner_name: "GitHub Actions 9", labels: ["ubuntu-26.04"], steps: [{name: "a"}], started_at: "2030-01-10T09:04:49Z", completed_at: "2030-01-10T09:19:57Z"} end]}' >"$1"
}

given manyreal a.yml.schedule "$(run 1 completed failure 2 $T)"
many "$WORK/manyreal/jobs.1.json" 101 failure
go manyreal a.yml:rerun
check "a failure past the hundredth job is a failure, not a run that did not happen" "1 0" \
	"$(count manyreal 'issue create -R o/r --title Scheduled run failed: a.yml') $(count manyreal 'Scheduled run had no runner')"

given manynever a.yml.schedule "$(run 1 completed failure 3 $T)"
many "$WORK/manynever/jobs.1.json" 101 never
go manynever a.yml:rerun
check "a run that never got a runner in every job of a listing past a hundred is written down" "0 1" \
	"$(count manynever 'run rerun') $(count manynever 'issue create -R o/r --title Scheduled run had no runner: a.yml')"

# 101 jobs read of 150 counted: the listing is cut off, so the run is not called starved.

given truncated a.yml.schedule "$(run 1 completed failure 3 $T)"
many "$WORK/truncated/jobs.1.json" 150 never
go truncated a.yml:rerun
check "a listing that holds fewer jobs than the API counts is not called starved" "1 0" \
	"$(count truncated 'issue create -R o/r --title Scheduled run failed: a.yml') $(count truncated 'Scheduled run had no runner')"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
