#!/usr/bin/env bash
#
# Tests for scripts/monitoring/retry-scheduled.sh: the re-run of a failed run, and the publication modes.
#
# A failed scheduled run is started again once, and a second failure is written down. The first
# part of the retry suite: the path of a failed run that never got a runner is in the parts beside it.
#
# Requires: bash, jq.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091 # the fixture is sourced from a path built at run time
. "$here/../fixtures/retry-scheduled/retry-scheduled-fixture.sh"
# The counters and the literals the cases read are the fixture's: they are declared here too,
# so that the linter sees them assigned and the values stay the fixture's.
pass=0
fail=0
T=2030-01-10T09:00:00Z

given first a.yml.schedule "$(run 1 completed failure 1 $T)"
go first a.yml:rerun
check "a first failure is started again, failed jobs only" "1" "$(count first 'run rerun 1 -R o/r --failed')"
check "a first failure opens no issue" "0" "$(count first 'issue')"

given ok a.yml.schedule "$(run 2 completed success 1 $T)" "$(run 1 completed failure 1 2030-01-10T08:00:00Z)"
go ok a.yml:rerun
check "a failure older than a success is left alone" "0" "$(did ok)"

given second a.yml.schedule "$(run 1 completed failure 2 $T)"
go second a.yml:rerun
check "a second failure opens an issue" "1" "$(count second 'issue create -R o/r --title Scheduled run failed: a.yml --label type:bug --label prio:P1')"
check "with the run written in a comment of its own" "1" "$(count second 'issue comment https://github.com/o/r/issues/7 -R o/r')"
check "a second failure is not started a third time" "0" "$(count second 'run rerun')"

given buried a.yml.schedule "$(run 3 in_progress null 1 $T)" "$(run 1 completed failure 2 2030-01-10T08:00:00Z)"
go buried a.yml:rerun
check "a second failure behind a newer run is still written down" "1" "$(count buried 'issue create')"

given hush a.yml.schedule "$(run 1 completed failure 2 $T)"
go hush a.yml:quiet
check "a workflow with its own issue gets none here" "0" "$(did hush)"

given old a.yml.schedule "$(run 1 completed failure 1 2030-01-01T09:00:00Z)"
go old a.yml:rerun
check "an old failure is left alone" "0" "$(did old)"

given cancelled a.yml.schedule "$(run 2 completed cancelled 1 $T)" "$(run 1 completed success 1 2030-01-10T08:00:00Z)"
go cancelled a.yml:rerun
check "a cancelled run is not a failure" "0" "$(did cancelled)"

given unordered a.yml.schedule "$(run 1 completed failure 1 2030-01-10T08:00:00Z)" "$(run 2 completed success 1 $T)"
go unordered a.yml:rerun
check "the newest run is found wherever the page puts it" "0" "$(did unordered)"

given noruner a.yml.schedule "$(run 1 completed startup_failure 1 2030-01-10T01:00:00Z)"
touch "$WORK/noruner/norerun"
go noruner a.yml:rerun
check "a run that cannot be started again for hours is written down" "1" "$(count noruner 'issue create')"
check "and the whole run is never asked for" "1" "$(count noruner 'run rerun')"

given blip a.yml.schedule "$(run 1 completed failure 1 $T)"
touch "$WORK/blip/norerun"
go blip a.yml:rerun
check "a passing error writes nothing and fails the pass" "0 1" "$(count blip 'issue') $(cat "$WORK/blip/rc")"

given stale a.yml.schedule "$(run 1 completed failure 1 $T)"
touch "$WORK/stale/stale"
go stale a.yml:rerun
check "an empty listing is read again" "1" "$(count stale 'run rerun 1')"

given already a.yml.schedule "$(run 1 completed failure 1 $T)"
echo 2 >"$WORK/already/attempt.1"
go already a.yml:rerun
check "a stale listing cannot start a second attempt again" "0" "$(did already)"

given pub p.yml.schedule "$(run 1 completed failure 1 $T)"
go pub p.yml:report
check "a publication is written down at its first failure" "1" "$(count pub 'issue create -R o/r --title Scheduled run failed: p.yml')"
check "and nothing is started" "0 0" "$(count pub 'run rerun') $(count pub 'workflow run')"
check "with the marker of the run in the issue and in its comment" "2" "$(count pub '<!-- retry-scheduled: https://x/r/1 -->')"

given mended p.yml.schedule "$(run 2 completed success 1 $T)" "$(run 1 completed failure 1 2030-01-10T08:00:00Z)"
go mended p.yml:report
check "a publication that passed since is left alone" "0" "$(did mended)"

given behind p.yml.schedule "$(run 2 in_progress null 1 $T)" "$(run 1 completed failure 1 2030-01-10T08:00:00Z)"
go behind p.yml:report
check "a failed publication behind a running one is written down" "1" "$(count behind 'issue create')"

given unread b.yml.schedule "$(run 1 completed failure 1 $T)"
touch "$WORK/unread/unreadable.a.yml"
go unread 'a.yml:rerun b.yml:rerun'
check "a workflow that cannot be read fails the pass" "1" "$(cat "$WORK/unread/rc")"
check "and the others are still handled" "1" "$(count unread 'run rerun 1')"

given bad a.yml.schedule
go bad a.yml:again
check "an unknown mode is an error" "1" "$(cat "$WORK/bad/rc")"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
