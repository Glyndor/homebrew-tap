#!/usr/bin/env bash
#
# Tests for scripts/monitoring/retry-scheduled.sh: the issue of a second failure, and what a later run does to it.
#
# The issue that a second failure opens or reopens, and the comments that say what was reported.
#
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
OLD=2030-01-01T00:00:00Z
NEWS=2030-01-10T11:00:00Z
BOT='github-actions[bot]'
MARK='<!-- retry-scheduled: https://x/r/'

second closed
issue closed closed "$BOT" $OLD 1
go closed a.yml:rerun
check "a closed issue is reopened and commented, not doubled" "1 1 0" "$(count closed 'issue reopen 7') $(count closed 'issue comment 7') $(count closed 'issue create')"

second known
issue known closed "$BOT" $OLD 1
comment known "$BOT" $OLD "${MARK}5 -->"
go known a.yml:rerun
check "a run the bot wrote down is not written twice, closed or not" "0" "$(did known)"

second incomment
issue incomment open "$BOT" $OLD 1
comment incomment "$BOT" $OLD "${MARK}5 -->"
go incomment a.yml:rerun
check "a run the bot wrote in a comment counts too" "0" "$(did incomment)"

second bodyedit
issue bodyedit open "$BOT" $OLD 5
go bodyedit a.yml:rerun
check "a marker put into the body hides nothing" "1" "$(count bodyedit 'issue comment 7')"

second reworked
issue reworked open "$BOT" $OLD 1
comment reworked "$BOT" $OLD "${MARK}5 -->" $NEWS
go reworked a.yml:rerun
check "nor does a comment of the bot that was edited" "1" "$(count reworked 'issue comment 7')"
check "and the pass ends well with nothing to trust" "0" "$(cat "$WORK/reworked/rc")"

second forged
issue forged open "$BOT" $OLD 1
comment forged outsider $OLD "${MARK}5 -->"
go forged a.yml:rerun
check "the marker written by someone else counts for nothing" "1" "$(count forged 'issue comment 7')"

second chatter
issue chatter closed "$BOT" $OLD 1
comment chatter outsider $NEWS "any news?"
go chatter a.yml:rerun
check "someone else's news does not hide the failure" "1 1" "$(count chatter 'issue reopen 7') $(count chatter 'issue comment 7')"

second busy
issue busy closed "$BOT" $OLD 1
comment busy "$BOT" $NEWS "${MARK}4 -->"
go busy a.yml:rerun
check "the bot wrote in the last day: reopened, no comment" "1 0" "$(count busy 'issue reopen 7') $(count busy 'issue comment')"

# A history long enough that `cut` is still writing when `grep` has matched the first line. A
# pipeline into `grep -q` under pipefail then fails with SIGPIPE and the run is written again.

second bigcomments
issue bigcomments open "$BOT" $OLD 1
jq -n --arg a "$BOT" --arg c "$OLD" --arg m "$MARK" \
	'[range(0; 20000) | {user: {login: $a}, created_at: $c, updated_at: $c, body: (if . == 0 then $m + "5 -->" else $m + "r\(.) -->" end)}]' \
	>"$WORK/bigcomments/comments.7.json"
go bigcomments a.yml:rerun
check "a long history whose first line matches is still already reported" "0" "$(did bigcomments)"

second foreign
issue foreign open outsider $OLD 5
go foreign a.yml:rerun
check "an issue of the same title by someone else is not the report" "1" "$(count foreign 'issue create')"

second unmarked
issue unmarked open "$BOT" $OLD none
go unmarked a.yml:rerun
check "nor is one of the bot without the marker" "1" "$(count unmarked 'issue create')"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
