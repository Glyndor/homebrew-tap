#!/usr/bin/env bash
#
# Tests for scripts/monitoring/retry-scheduled.sh: text from the API, made inert in an issue and in a comment.
#
# A job name, a runner label and a run URL reach an issue as code, cut and with control characters
# removed, and an empty name as (unnamed).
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

# --- text from the API is made inert in an issue and in a comment --------
#
# A job name, a label and a run URL come from GitHub: they reach the body of an issue as code, with
# their control characters removed and their length cut, and an empty name as (unnamed).

bt="$(printf '\x60')"

long="$(printf '%500s' '' | tr ' ' a)"

a80="${long:0:80}"

given nlname a.yml.schedule "$(run 1 completed failure 3 $T)"
with_jobs nlname 1 "$(job 'Validate\nthe runner' cancelled '""' '[]')" "$(job Commit skipped null '[]')"
go nlname a.yml:rerun
check "a job name with a newline is written as one line of code, in the issue and in its comment" "1 1" \
	"$(count nlname "issue create .*the job ${bt}Validatethe runner${bt} (runner label ${bt}macos-latest${bt})") $(count nlname "issue comment .*the job ${bt}Validatethe runner${bt} (runner label ${bt}macos-latest${bt})")"

given btname a.yml.schedule "$(run 1 completed failure 3 $T)"
with_jobs btname 1 "$(job "Validate ${bt}whoami${bt}" cancelled '""' '[]')" "$(job Commit skipped null '[]')"
go btname a.yml:rerun
check "a job name with a backtick cannot end the code of the body" "1 1" \
	"$(count btname "issue create .*the job ${bt}Validate whoami${bt} (runner label") $(count btname "issue comment .*the job ${bt}Validate whoami${bt} (runner label")"

given herename a.yml.schedule "$(run 1 completed failure 3 $T)"
with_jobs herename 1 "$(job 'Validate @here' cancelled '""' '[]')" "$(job Commit skipped null '[]')"
go herename a.yml:rerun
check "a job name with an @ mention is shown as code, where it does not ping" "1 1" \
	"$(count herename "issue create .*the job ${bt}Validate @here${bt} (runner label") $(count herename "issue comment .*the job ${bt}Validate @here${bt} (runner label")"

given longname a.yml.schedule "$(run 1 completed failure 3 $T)"
with_jobs longname 1 "$(job "$long" cancelled '""' '[]')" "$(job Commit skipped null '[]')"
go longname a.yml:rerun
check "a job name of 500 characters is cut at 80 and shown as code" "1 1" \
	"$(count longname "issue create .*the job ${bt}$a80${bt} (runner label") $(count longname "issue comment .*the job ${bt}$a80${bt} (runner label")"

given ctrlname a.yml.schedule "$(run 1 completed failure 3 $T)"
with_jobs ctrlname 1 "$(job '\u0001\u0002' cancelled '""' '[]')" "$(job Commit skipped null '[]')"
go ctrlname a.yml:rerun
check "a job name of control characters only is shown as (unnamed)" "1 1" \
	"$(count ctrlname 'issue create .*the job (unnamed) (runner label') $(count ctrlname 'issue comment .*the job (unnamed) (runner label')"

given labelname a.yml.schedule "$(run 1 completed failure 3 $T)"
with_jobs labelname 1 "$(job "Validate on macOS" cancelled '""' '[]' 'macOS | rm -rf /')" "$(job Commit skipped null '[]')"
go labelname a.yml:rerun
check "a runner label with a bar and spaces is shown as code" "1 1" \
	"$(count labelname "issue create .*the job ${bt}Validate on macOS${bt} (runner label ${bt}macOS | rm -rf /${bt})") $(count labelname "issue comment .*the job ${bt}Validate on macOS${bt} (runner label ${bt}macOS | rm -rf /${bt})")"

given urlcase a.yml.schedule '{"id":1,"status":"completed","conclusion":"failure","run_attempt":2,"created_at":"2030-01-10T09:00:00Z","html_url":"https://x/r/1@here`x","actor":{"login":"someone"}}'
go urlcase a.yml:rerun
check "a run URL in the body of the failure path is shown as code" "1" \
	"$(count urlcase "issue create .*${bt}https://x/r/1@herex${bt}")"

given closenamed a.yml.schedule "$(run 2 completed success 1 $T)"
issue closenamed open "$BOT" $OLD 1 "Scheduled run had no runner: a.yml"
go closenamed a.yml:rerun
check "the comment that closes the issue names the run that passed as code" "1" \
	"$(count closenamed "issue close 7 .*passed again (${bt}https://x/r/2${bt})")"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
