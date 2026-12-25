#!/usr/bin/env bash
#
# The shared fixture of the retry suites of scripts/monitoring/retry-scheduled.sh. It is sourced
# by every part of the suite and is not a suite itself: a stand-in for gh that answers from files
# and records what it was asked to change, the helpers that plant a run, a job, an issue or a
# comment, and the counters the parts report with.
#
# Requires: bash, jq.
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERE="$(cd "$here/../../.." && pwd)"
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

# shellcheck disable=SC2034 # read by the parts of the suite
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

# shellcheck disable=SC2034 # read by the parts of the suite
OLD=2030-01-01T00:00:00Z

# shellcheck disable=SC2034 # read by the parts of the suite
NEWS=2030-01-10T11:00:00Z

second() { given "$1" a.yml.schedule "$(run 5 completed failure 2 $T)"; }
