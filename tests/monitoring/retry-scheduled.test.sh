#!/usr/bin/env bash
#
# A failed scheduled run is started again once, and the second failure is written down.
# A stand-in for gh answers from files and records what it was asked to change.
#
# Requires: bash, jq.
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$HERE/scripts/monitoring/retry-scheduled.sh"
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

mkdir -p "$WORK/bin"
cat >"$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
filter=.
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do [ "${args[i]}" != --jq ] || filter="${args[i + 1]}"; done
url=""
for a in "$@"; do case "$a" in repos/*) url="$a" ;; esac; done
case "$1 $2" in
"api "*)
	case "$url" in
	*/actions/runs/*/attempts/*/jobs*)
		# The jobs of one attempt: jobs.<run>.<attempt>.json, or the run's own file (the latest attempt)
		# for an attempt that has none of its own.
		rest="${url#*/actions/runs/}"
		id="${rest%%/*}"
		n="${rest#*/attempts/}"
		n="${n%%/*}"
		[ -e "$CASE/unreadable-jobs" ] && exit 1
		[ -e "$CASE/unreadable-attempt.$n" ] && exit 1
		f="$CASE/jobs.$id.$n.json"
		[ -e "$f" ] || f="$CASE/jobs.$id.json"
		[ -e "$f" ] || f=/dev/null
		# A page of at most 100 jobs, as the API answers it, with the number of jobs the API counts.
		pg=1
		case "$url" in *'&page='*) pg="${url##*&page=}" ;; esac
		jq -c --argjson p "$pg" '{total_count: (.total_count // (.jobs | length)), jobs: .jobs[(($p - 1) * 100):($p * 100)]}' "$f"
		;;
	*/actions/runs/*/jobs*)
		rest="${url#*/actions/runs/}"
		id="${rest%%/*}"
		[ -e "$CASE/unreadable-jobs" ] && exit 1
		cat "$CASE/jobs.$id.json" 2>/dev/null || echo '{"jobs":[]}'
		;;
	*/actions/runs/*)
		[ ! -e "$CASE/unreadable-run" ] || exit 1
		cat "$CASE/attempt.${url##*/}" 2>/dev/null || echo 1
		;;
	*/comments*)
		number="${url%/comments*}"
		jq -r "$filter" "$CASE/comments.${number##*/}.json" 2>/dev/null || true
		;;
	*/issues\?*) jq "$filter" "$CASE/issues.json" 2>/dev/null || true ;;
	*)
		event="${url##*event=}"
		event="${event%%&*}"
		wf="${url%/runs*}"
		[ -e "$CASE/unreadable.${wf##*/}" ] && exit 1
		if [ -e "$CASE/stale" ]; then
			rm "$CASE/stale"
			echo '{"workflow_runs":[]}'
			exit 0
		fi
		cat "$CASE/${wf##*/}.$event.json" 2>/dev/null || echo '{"workflow_runs":[]}'
		;;
	esac
	;;
"issue create" | "issue comment" | "issue reopen" | "issue close")
	echo "$*" | tr '\n' ' ' >>"$CASE/done"
	echo >>"$CASE/done"
	case "$2" in
	create) [ ! -e "$CASE/nocreate" ] || exit 1 ;;
	comment) [ ! -e "$CASE/nocomment" ] || exit 1 ;;
	close) [ ! -e "$CASE/noclose" ] || exit 1 ;;
	esac
	[ "$2" != create ] || echo https://github.com/o/r/issues/7
	;;
"run rerun")
	echo "$*" >>"$CASE/done"
	[ ! -e "$CASE/norerun" ]
	;;
*) echo "$*" >>"$CASE/done"; exit 1 ;;
esac
GH
chmod +x "$WORK/bin/gh"

NOW="$(date -u -d 2030-01-10T12:00:00Z +%s)"
run() { # <id> <status> <conclusion> <attempt> <created> [actor]
	printf '{"id":%s,"status":"%s","conclusion":"%s","run_attempt":%s,"created_at":"%s","html_url":"https://x/r/%s","actor":{"login":"%s"}}' \
		"$1" "$2" "$3" "$4" "$5" "$1" "${6:-someone}"
}
# The jobs of one run, as the API returns them.
job() { # <name> <conclusion> <runner json> <steps json> [label]
	printf '{"name":"%s","status":"completed","conclusion":"%s","runner_name":%s,"labels":["%s"],"steps":%s,"started_at":"2030-01-10T09:04:49Z","completed_at":"2030-01-10T09:19:57Z"}' \
		"$1" "$2" "$3" "${5:-macos-latest}" "$4"
}
# The job GitHub cancelled before a runner took it, as the API answered it: an empty runner name.
never_got_a_runner() { job "Validate on macOS" cancelled '""' '[]'; }
with_jobs() { # <case> <run id> <job json>...
	local dir="$WORK/$1" id="$2" IFS=,
	shift 2
	mkdir -p "$dir"
	printf '{"jobs":[%s]}' "$*" >"$dir/jobs.$id.json"
}

given() { # <case> <workflow.event> <run>...
	local dir="$WORK/$1" file="$2"
	shift 2
	mkdir -p "$dir"
	local IFS=, r rid rattempt
	printf '{"workflow_runs":[%s]}' "$*" >"$dir/$file.json"
	# The run itself answers the attempt it has reached: the listing's number, unless a case writes another.
	for r in "$@"; do
		IFS=' ' read -r rid rattempt < <(jq -r '"\(.id) \(.run_attempt)"' <<<"$r")
		[ -e "$dir/attempt.$rid" ] || echo "$rattempt" >"$dir/attempt.$rid"
	done
}
go() { # <case> <watched>
	mkdir -p "$WORK/$1"
	touch "$WORK/$1/done"
	PATH="$WORK/bin:$PATH" CASE="$WORK/$1" REPO=o/r WATCHED="$2" NOW="$NOW" RETRY_SECONDS=0 \
		bash "$SCRIPT" >"$WORK/$1/out" 2>&1 && echo 0 >"$WORK/$1/rc" || echo $? >"$WORK/$1/rc"
}
count() { grep -c -- "$2" "$WORK/$1/done" || true; }
did() { wc -l <"$WORK/$1/done" | tr -d ' '; }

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

BOT='github-actions[bot]'
MARK='<!-- retry-scheduled: https://x/r/'
issue() { # <case> <state> <author> <created> <run in the body, or none> [title]
	local body="text" title="${6:-Scheduled run failed: a.yml}"
	[ "$5" = none ] || body="text
$MARK$5 -->"
	jq -n --arg s "$2" --arg a "$3" --arg c "$4" --arg b "$body" --arg t "$title" \
		'[{number:7,title:$t,state:$s,user:{login:$a},created_at:$c,body:$b}]' >"$WORK/$1/issues.json"
}
comment() { # <case> <author> <created> <body>
	jq -n --arg a "$2" --arg c "$3" --arg b "$4" --arg u "${5:-$3}" \
		'[{user:{login:$a},created_at:$c,updated_at:$u,body:$b}]' >"$WORK/$1/comments.7.json"
}
OLD=2030-01-01T00:00:00Z
NEWS=2030-01-10T11:00:00Z
second() { given "$1" a.yml.schedule "$(run 5 completed failure 2 $T)"; }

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

# A publication is never started again, whatever its jobs say: its first failure is written down.
given pubs p.yml.schedule "$(run 1 completed failure 1 $T)"
with_jobs pubs 1 "$(never_got_a_runner)"
go pubs p.yml:report
check "a publication whose run never got a runner is not started again, and its failure is written down" "0 1" \
	"$(count pubs 'run rerun') $(count pubs 'issue create -R o/r --title Scheduled run failed: p.yml')"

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
