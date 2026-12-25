#!/usr/bin/env bash
#
# Tests for scripts/monitoring/retry-scheduled.sh: the writes of a starved run, the bound and a cancelled run.
#
# What a starved run writes and when it does not: a re-run GitHub refuses, a bound that is reached,
# a publication, a cancelled run, and an attempt the run has reached but the listing does not show.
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
OLD=2030-01-01T00:00:00Z
NEWS=2030-01-10T11:00:00Z
BOT='github-actions[bot]'
MARK='<!-- retry-scheduled: https://x/r/'

# --- the writes of a run that never got a runner are never silent ----
#
# A re-run that cannot be started fails the pass while the run is young, as a run that failed for a
# reason does; once it is old it is written down, and quiet mode writes nothing.

given rfy a.yml.schedule "$(run 1 completed failure 1 $T)"
with_jobs rfy 1 "$(never_got_a_runner)"
touch "$WORK/rfy/norerun"
go rfy a.yml:rerun
check "a re-run that cannot be started while the run is young fails the pass, with no issue" "1 0" \
	"$(cat "$WORK/rfy/rc") $(count rfy 'issue create')"

given rfo a.yml.schedule "$(run 1 completed failure 1 2030-01-10T01:00:00Z)"
with_jobs rfo 1 "$(never_got_a_runner)"
touch "$WORK/rfo/norerun"
go rfo a.yml:rerun
check "a re-run that cannot be started once the run is old is written down, saying so" "0 1 1" \
	"$(cat "$WORK/rfo/rc") $(count rfo 'issue create -R o/r --title Scheduled run had no runner: a.yml') $(count rfo 'issue create .*could not be started again')"

given rfq a.yml.schedule "$(run 1 completed failure 1 2030-01-10T01:00:00Z)"
with_jobs rfq 1 "$(never_got_a_runner)"
touch "$WORK/rfq/norerun"
go rfq a.yml:quiet
check "in quiet mode an old run that cannot be started again writes nothing and passes" "0 0" \
	"$(cat "$WORK/rfq/rc") $(count rfq 'issue create')"

# A write that fails in the path of a starved run fails the pass, and is never taken for handled.

given cf a.yml.schedule "$(run 1 completed failure 3 $T)"
with_jobs cf 1 "$(never_got_a_runner)"
touch "$WORK/cf/nocreate"
go cf a.yml:rerun
check "a starved run at the bound whose issue cannot be created fails the pass" "1" "$(cat "$WORK/cf/rc")"

given cc a.yml.schedule "$(run 1 completed failure 3 $T)"
with_jobs cc 1 "$(never_got_a_runner)"
touch "$WORK/cc/nocomment"
go cc a.yml:rerun
check "a starved run whose issue was created but whose comment failed fails the pass, as the failure path does" "1 1" \
	"$(cat "$WORK/cc/rc") $(count cc 'issue create')"

given ce a.yml.schedule "$(run 1 completed failure 2 $T)"
touch "$WORK/ce/nocomment"
go ce a.yml:rerun
check "the failure path itself fails the pass when its comment fails after the create" "1 1" \
	"$(cat "$WORK/ce/rc") $(count ce 'issue create')"

# A publication is never started again, whatever its jobs say: its first failure is written down.

given pubs p.yml.schedule "$(run 1 completed failure 1 $T)"
with_jobs pubs 1 "$(never_got_a_runner)"
go pubs p.yml:report
check "a publication whose run never got a runner is not started again, and its failure is written down" "0 1" \
	"$(count pubs 'run rerun') $(count pubs 'issue create -R o/r --title Scheduled run failed: p.yml')"

# --- the bound is the attempt the run has reached, not a stale listing -----

# The listing of the runs may be stale: the run itself is asked for the attempt it has reached.

given staleattempt a.yml.schedule "$(run 1 completed failure 1 $T)"
with_jobs staleattempt 1 "$(never_got_a_runner)"
echo 3 >"$WORK/staleattempt/attempt.1"
go staleattempt a.yml:rerun
check "a stale listing cannot start a run that already reached its bound" "0 1" \
	"$(count staleattempt 'run rerun') $(count staleattempt 'issue create -R o/r --title Scheduled run had no runner: a.yml')"

# A run that cannot be asked for its attempt is not started again on a guess: the pass fails.

given unrun a.yml.schedule "$(run 1 completed failure 1 $T)"
with_jobs unrun 1 "$(never_got_a_runner)"
touch "$WORK/unrun/unreadable-run"
go unrun a.yml:rerun
check "a run whose attempt cannot be read is started again by no pass, and the pass fails" "1 0" \
	"$(cat "$WORK/unrun/rc") $(count unrun 'run rerun')"

# --- a starvation at the bound is written down, whatever the last comment ----

# The issue names the first starvation; the comment of the bot is less than a day old. A second
# starvation, which passed a success, is written down too: the one-day rule is for repeated failures.

given twiceover a.yml.schedule "$(run 2 completed failure 3 $T)" "$(run 1 completed success 1 2030-01-10T08:00:00Z)"
with_jobs twiceover 2 "$(never_got_a_runner)"
issue twiceover open "$BOT" $OLD 1 "Scheduled run had no runner: a.yml"
comment twiceover "$BOT" $NEWS "${MARK}1 -->"
go twiceover a.yml:rerun
check "a second starvation of the same day is written down too" "1" "$(count twiceover 'issue comment 7')"

# --- a run that a person cancelled as a whole is neither re-run nor reported --------

# The run itself concluded cancelled: its jobs read as starved, but no pass starts it again or writes it
# down, because a cancelled run is left out of the runs the retry reads.

given cancelrun a.yml.schedule "$(run 1 completed cancelled 1 $T)"
with_jobs cancelrun 1 "$(never_got_a_runner)"
go cancelrun a.yml:rerun
check "a starved run whose own conclusion is cancelled is neither started again nor written down" "0 0 0" \
	"$(count cancelrun 'run rerun') $(count cancelrun 'issue create') $(cat "$WORK/cancelrun/rc")"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
