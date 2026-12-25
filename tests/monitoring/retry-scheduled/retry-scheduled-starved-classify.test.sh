#!/usr/bin/env bash
#
# Tests for scripts/monitoring/retry-scheduled.sh: the runs that never got a runner, and when they are not one.
#
# A run that never got a runner is started again while it has attempts left, and the jobs that
# say so are told apart from a real failure and from a cancellation after a runner took them.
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

# --- a run that never got a runner ---------------------------------
#
# The job GitHub cancelled before a runner took it: cancelled, no
# runner, no step. The work never started, so the run is a run that did
# not happen, not a failed run.

given never a.yml.schedule "$(run 1 completed failure 1 $T)"
with_jobs never 1 "$(never_got_a_runner)" "$(job Commit skipped null '[]')"
go never a.yml:rerun
check "a run that never got a runner is started again, not written down" "1 0" \
	"$(count never 'run rerun 1 -R o/r --failed') $(count never 'issue create')"

given spent a.yml.schedule "$(run 1 completed failure 3 $T)"
with_jobs spent 1 "$(job "Validate on macOS" cancelled null '[]')" "$(job Commit skipped null '[]')"
go spent a.yml:rerun
check "a run that never got a runner is written down when its attempts are spent" "0 1" \
	"$(count spent 'run rerun') $(count spent 'issue create -R o/r --title Scheduled run had no runner: a.yml')"
check "and the issue says which job waited and for which runner" "1 1" \
	"$(count spent 'issue create .*Validate on macOS') $(count spent 'issue create .*macos-latest')"
check "and how many attempts it reached and how long it took" "1 1 1" \
	"$(count spent 'issue create .*reached 3 attempts') $(count spent 'issue create .*never got a runner either') $(count spent 'issue create .*waited 15 minutes for one')"

given starvedfailed a.yml.schedule "$(run 1 completed failure 2 $T)"
with_jobs starvedfailed 1 "$(job Validate failure '"GitHub Actions 9"' '[{"name":"a"}]')" "$(never_got_a_runner)"
go starvedfailed a.yml:rerun
check "a run with a real failure and a job that never got a runner is a real failure" "1 0" \
	"$(count starvedfailed 'issue create -R o/r --title Scheduled run failed: a.yml') $(count starvedfailed 'Scheduled run had no runner')"

given interrupted a.yml.schedule "$(run 1 completed failure 2 $T)"
with_jobs interrupted 1 "$(job "Validate on macOS" cancelled '"GitHub Actions 9"' '[]')" "$(never_got_a_runner)"
go interrupted a.yml:rerun
check "a job cancelled after a runner took it is a real failure too" "1 0" \
	"$(count interrupted 'issue create -R o/r --title Scheduled run failed: a.yml') $(count interrupted 'Scheduled run had no runner')"

given nojobs a.yml.schedule "$(run 1 completed failure 2 $T)"
touch "$WORK/nojobs/unreadable-jobs"
go nojobs a.yml:rerun
check "a run whose jobs cannot be read keeps today's behaviour" "1 0" \
	"$(count nojobs 'issue create -R o/r --title Scheduled run failed: a.yml') $(count nojobs 'Scheduled run had no runner')"

given twice a.yml.schedule "$(run 2 completed failure 2 $T)" "$(run 1 completed failure 1 2030-01-10T08:00:00Z)"
with_jobs twice 2 "$(never_got_a_runner)"
go twice a.yml:rerun
check "two failures since the last success keep today's behaviour" "1 0" \
	"$(count twice 'issue create -R o/r --title Scheduled run failed: a.yml') $(count twice 'Scheduled run had no runner')"

given quietnever a.yml.schedule "$(run 1 completed failure 3 $T)"
with_jobs quietnever 1 "$(never_got_a_runner)"
go quietnever a.yml:quiet
check "a workflow with its own issue gets none here" "0" "$(count quietnever 'issue create')"

# A job cancelled after a runner took it is a real cancellation, whichever of its two signs is present.

given interruptedsteps a.yml.schedule "$(run 1 completed failure 2 $T)"
with_jobs interruptedsteps 1 "$(job "Validate on macOS" cancelled '""' '[{"name":"a"}]')" "$(never_got_a_runner)"
go interruptedsteps a.yml:rerun
check "a job cancelled after its steps ran, with no runner name, is a real failure" "1 0" \
	"$(count interruptedsteps 'issue create -R o/r --title Scheduled run failed: a.yml') $(count interruptedsteps 'Scheduled run had no runner')"

# A jobs listing that cannot be read, or that is empty, says nothing about a runner: it is not starvation.

given unread1 a.yml.schedule "$(run 1 completed failure 1 $T)"
touch "$WORK/unread1/unreadable-jobs"
go unread1 a.yml:rerun
check "a first failure whose jobs cannot be read is started again once, not written down as starved" "1 0" \
	"$(count unread1 'run rerun 1 -R o/r --failed') $(count unread1 'Scheduled run had no runner')"

given nojobs1 a.yml.schedule "$(run 1 completed failure 1 $T)"
with_jobs nojobs1 1
go nojobs1 a.yml:rerun
check "a first failure whose listing of jobs is empty is started again once, not written down as starved" "1 0" \
	"$(count nojobs1 'run rerun 1 -R o/r --failed') $(count nojobs1 'Scheduled run had no runner')"

given nojobs2 a.yml.schedule "$(run 1 completed failure 2 $T)"
with_jobs nojobs2 1
go nojobs2 a.yml:rerun
check "a second failure whose listing of jobs is empty is written down as a failure" "1 0" \
	"$(count nojobs2 'issue create -R o/r --title Scheduled run failed: a.yml') $(count nojobs2 'Scheduled run had no runner')"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
