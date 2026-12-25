#!/usr/bin/env bash
#
# Tests for scripts/monitoring/retry-scheduled.sh: the issue of a starved run, and its closing.
#
# The issue this script opens for a run that never got a runner is closed when a later run passes,
# and only then: an issue of someone else, a real failure's issue and a failure after a pass stay open.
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
BOT='github-actions[bot]'

# --- the issue of a run that never got a runner ---------------------
#
# The runner queue is free again: the automation closes what it opened.

given healthy a.yml.schedule "$(run 2 completed success 1 $T)" "$(run 1 completed failure 3 2030-01-10T08:00:00Z)"
issue healthy open "$BOT" $OLD 1 "Scheduled run had no runner: a.yml"
go healthy a.yml:rerun
check "the issue of a run that never got a runner is closed when a later run passed" "1" \
	"$(count healthy 'issue close 7')"
check "and the comment says why" "1" "$(count healthy 'closed by the automation')"

given sick a.yml.schedule "$(run 2 completed failure 1 $T)"
issue sick open "$BOT" $OLD 1 "Scheduled run had no runner: a.yml"
go sick a.yml:rerun
check "the issue of a run that never got a runner is left open while the workflow still fails" "0" \
	"$(count sick 'issue close')"

given alreadyclosed a.yml.schedule "$(run 2 completed success 1 $T)"
issue alreadyclosed closed "$BOT" $OLD 1 "Scheduled run had no runner: a.yml"
go alreadyclosed a.yml:rerun
check "an issue that is already closed is not closed again" "0" \
	"$(count alreadyclosed 'issue close')"

given somebodyelse a.yml.schedule "$(run 2 completed success 1 $T)"
issue somebodyelse open outsider $OLD 1 "Scheduled run had no runner: a.yml"
go somebodyelse a.yml:rerun
check "an issue of the same title by someone else is not closed" "0" \
	"$(count somebodyelse 'issue close')"

given realissue a.yml.schedule "$(run 2 completed success 1 $T)"
issue realissue open "$BOT" $OLD 1
go realissue a.yml:rerun
check "the issue of a real failure is not closed by the automation" "0" \
	"$(count realissue 'issue close')"

given nomarker a.yml.schedule "$(run 2 completed success 1 $T)"
issue nomarker open "$BOT" $OLD none "Scheduled run had no runner: a.yml"
go nomarker a.yml:rerun
check "an issue of the bot without the marker is not closed" "0" \
	"$(count nomarker 'issue close')"

# No run passed since the failure, only one is running: nothing says the queue is free.

given running a.yml.schedule "$(run 2 in_progress null 1 $T)"
issue running open "$BOT" $OLD 1 "Scheduled run had no runner: a.yml"
go running a.yml:rerun
check "an issue is not closed when no later run has passed" "0" \
	"$(count running 'issue close')"

# A passed run closes the issue of a run that never got a runner; a failed close fails the pass, and
# nothing to close is quiet.

given cl a.yml.schedule "$(run 2 completed success 1 $T)"
issue cl open "$BOT" $OLD 1 "Scheduled run had no runner: a.yml"
touch "$WORK/cl/noclose"
go cl a.yml:rerun
check "a failed close fails the pass" "1 1" "$(cat "$WORK/cl/rc") $(count cl 'issue close 7')"

given nc a.yml.schedule "$(run 2 completed success 1 $T)"
go nc a.yml:rerun
check "nothing to close is quiet: the pass passes and closes nothing" "0 0" \
	"$(cat "$WORK/nc/rc") $(count nc 'issue close')"

# A failure after a pass keeps the issue open: the queue is not free again.

given relapsed a.yml.schedule "$(run 2 completed failure 1 $T)" "$(run 1 completed success 1 2030-01-10T08:00:00Z)"
with_jobs relapsed 2 "$(never_got_a_runner)"
issue relapsed open "$BOT" $OLD 1 "Scheduled run had no runner: a.yml"
go relapsed a.yml:rerun
check "a starved run that failed after a pass does not close its issue" "0 1" \
	"$(count relapsed 'issue close') $(count relapsed 'run rerun 2 -R o/r --failed')"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
