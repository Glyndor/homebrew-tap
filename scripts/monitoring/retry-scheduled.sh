#!/usr/bin/env bash
#
# Start a failed scheduled run again once, and open an issue when the second attempt fails too.
#
# The answer comes from the run history of this repository and from nothing the caller passes, so
# the run that wakes this script cannot steer it: a finished scheduled run and the sweep on the
# clock ask the same questions and get the same answers.
#
# Usage: WATCHED="audit.yml:rerun publish.yml:report" retry-scheduled.sh
#
# WATCHED is a list of <workflow file>:<mode>:
#   rerun   run the failed jobs of the same run again; an issue when that attempt fails. The only
#           record of the retry is the attempt number GitHub keeps: at attempt 1 and never after.
#   quiet   the same, without an issue: the workflow opens its own.
#   report  for a workflow that must not run twice (it publishes): never started again; an issue at
#           its first failure, and its next scheduled run is the retry.
# Every watched workflow of `scheduled-retry.yml` is in the `rerun` mode today; the `report` mode is not used.
# Nothing here starts a new run.
#
# A run whose only non-successful jobs never got a runner is a run that did not happen, not a failed
# run: GitHub cancelled those jobs before a runner took them, and no step of them ran. Such a run is
# started again while it has fewer than STARVED_ATTEMPTS attempts (3), and written down in an issue
# that names the cause once it has that many. A run with any other failure, or with a job cancelled
# after a runner took it, is handled as described above.
#
# The issue written for a run that never got a runner is closed by the automation when a later run of
# the same workflow passes and nothing has failed since. Only an open issue of the bot's own, with the
# marker in its body, is closed; a real failure's issue stays open.
#
# Of the issues, only the comments this repository's Actions bot wrote, and nobody edited since,
# say what was already reported: nothing anyone else writes, edits or closes can hide a new failure.
#
# Environment: GH_TOKEN and REPO. LABELS (comma separated) for the issues, MAX_AGE_HOURS (48),
# NOW (epoch seconds), RETRY_SECONDS (20) between the three reads of a listing that came back
# empty, and STUCK_HOURS (8).
set -euo pipefail
export LC_ALL=C

: "${REPO:?REPO is required}"
: "${WATCHED:?WATCHED is required}"
LABELS="${LABELS:-type:bug,prio:P1}"
MAX_AGE_HOURS="${MAX_AGE_HOURS:-48}"
NOW="${NOW:-$(date -u +%s)}"
RETRY_SECONDS="${RETRY_SECONDS:-20}"
STUCK_HOURS="${STUCK_HOURS:-8}"
STARVED_ATTEMPTS="${STARVED_ATTEMPTS:-3}"
MAX_ATTEMPT_READS="${MAX_ATTEMPT_READS:-6}"
MAX_JOB_PAGES="${MAX_JOB_PAGES:-3}"
BRANCH=main
BOT="github-actions[bot]"
MARK="<!-- retry-scheduled: "

say() { printf 'retry-scheduled: %s\n' "$*"; }
failed() { case "$1" in failure | timed_out | startup_failure) return 0 ;; *) return 1 ;; esac; }
recent() { [ $((NOW - $(date -u -d "$1" +%s))) -le $((MAX_AGE_HOURS * 3600)) ]; }

# The runs of one workflow on main for one event inside the window, newest first. The listing has
# come back stale or out of order before (see reusable-schedule-freshness.yml), so it is asked for a
# window of creation dates, ordered here, and read again twice when it is empty or fails. A cancelled
# or skipped run says nothing either way and is left out.
runs() { # <workflow> <event>
	local since attempt out=""
	since="$(date -u -d "@$((NOW - MAX_AGE_HOURS * 3600))" +%Y-%m-%dT%H:%M:%SZ)"
	for attempt in 1 2 3; do
		out="$(gh api "repos/${REPO}/actions/workflows/$1/runs?branch=${BRANCH}&event=$2&created=%3E%3D${since}&per_page=100" |
			jq -c '[.workflow_runs[] | select(.conclusion != "cancelled" and .conclusion != "skipped")]
				| sort_by(.created_at) | reverse')" || out=""
		if [ -n "$out" ] && [ "$out" != "[]" ]; then break; fi
		[ "$attempt" = 3 ] || sleep "$RETRY_SECONDS"
	done
	[ -n "$out" ] || return 1
	printf '%s\n' "$out"
}

# The jobs of one attempt of a run, read page by page, at most MAX_JOB_PAGES pages. Asked for the run,
# the API answers its latest attempt only, and a failure of an earlier attempt is only in the attempt it
# happened in. A listing that is empty, or that holds fewer jobs than the API counts, cannot be decided
# on: that is a read that failed.
attempt_jobs() { # <run id> <attempt>
	local id="$1" attempt="$2" p raw page total n got="[]"
	for p in $(seq 1 "$MAX_JOB_PAGES"); do
		raw="$(gh api "repos/${REPO}/actions/runs/${id}/attempts/${attempt}/jobs?per_page=100&page=${p}")" || return 1
		page="$(jq -c '{total: (.total_count // 0), jobs: [.jobs[] | {name, conclusion, runner_name, labels, steps, started_at, completed_at}]}' <<<"$raw")" || return 1
		total="$(jq -r .total <<<"$page")" || return 1
		n="$(jq '.jobs | length' <<<"$page")" || return 1
		got="$(jq -c --argjson b "$(jq -c .jobs <<<"$page")" '. + $b' <<<"$got")" || return 1
		[ "$n" -gt 0 ] && [ "$(jq length <<<"$got")" -lt "$total" ] || break
	done
	[ "$(jq length <<<"$got")" -gt 0 ] && [ "$(jq length <<<"$got")" -ge "$total" ] || return 1
	printf '%s\n' "$got"
}

# The jobs of every attempt of a run, as one array. A read that fails, for any attempt, fails the whole.
all_attempts_jobs() { # <run id> <attempts>
	local id="$1" attempts="$2" attempt out="[]" list
	for attempt in $(seq 1 "$attempts"); do
		list="$(attempt_jobs "$id" "$attempt")" || return 1
		out="$(jq -c --argjson b "$list" '. + $b' <<<"$out")" || return 1
	done
	printf '%s\n' "$out"
}

# What the jobs of a run say, in one read: how many failed for a real reason, how many never got a
# runner, how many were cancelled after a runner took them, and the first job that never got a runner.
#
# A job that never got a runner is `cancelled`, has no `runner_name` (GitHub answers an empty string or
# null) and has no step: GitHub gave up on it before a runner took it. The three fields together say so;
# one of them alone does not. A `skipped` job is neither.
jobs_facts() { # <jobs json>
	jq -c 'def never_got_a_runner: .conclusion == "cancelled" and ((.runner_name // "") | length) == 0 and (.steps | length) == 0;
		def interrupted: .conclusion == "cancelled" and (((.runner_name // "") | length) > 0 or (.steps | length) > 0);
		def failed: .conclusion | IN("failure", "timed_out", "startup_failure");
		{real: [.[] | select(failed)] | length,
		 starved: [.[] | select(never_got_a_runner)] | length,
		 interrupted: [.[] | select(interrupted)] | length,
		 job: ([.[] | select(never_got_a_runner)][0].name // ""),
		 label: ([.[] | select(never_got_a_runner)][0].labels[0] // ""),
		 started: ([.[] | select(never_got_a_runner)][0].started_at // ""),
		 ended: ([.[] | select(never_got_a_runner)][0].completed_at // "")}' <<<"$1"
}

# Every run that failed since the last success, as "<id> <attempt> <created> <url>".
failures_since_success() { # <runs json>
	jq -r '. as $r | (map(.conclusion == "success") | index(true)) as $ok
		| [$r[:($ok // length)] | .[] | select(.conclusion | IN("failure", "timed_out", "startup_failure"))]
		| .[] | "\(.id) \(.run_attempt) \(.created_at) \(.html_url)"' <<<"$1"
}

# Text that GitHub answered, made inert before it goes into an issue or a comment: a job name, a runner
# label or a run URL is written by whoever wrote the workflow, and an issue is read by people. Control
# characters are removed, backticks are removed, the text is cut at MAX characters (80 by default), and
# what is left is shown as code, so that Markdown and an @ mention in it are not read as such. A text
# that is empty after that is shown as (unnamed). The script's own values (the workflow file, the
# titles, the attempt numbers and the times) are not passed through it.
neutral() { # <value> [max characters]
	local out
	out="$(jq -Rrs --argjson m "${2:-80}" 'gsub("[[:cntrl:]]"; "") | gsub("`"; "") | .[0:$m]' <<<"$1")" || return 1
	if [ -z "$out" ]; then
		printf '(unnamed)'
	else
		printf '\x60%s\x60' "$out"
	fi
}

# "<when> <marker line>" for every marker line of a comment.
marked='(.body // "") | split("\n")[] | sub("\r$"; "") | select(startswith("<!-- retry-scheduled: "))'

report() { # <title> <workflow> <run url> <what happened> [always]
	local title="$1" wf="$2" run="$3" what="$4" always="${5:-}" line body label
	local issues issue number history url last
	line="${MARK}$run -->"
	body="$what $(neutral "$run" 200)"$'\n\n'"$line"
	issues="$(gh api --paginate "repos/${REPO}/issues?state=all&creator=github-actions%5Bbot%5D&per_page=100" \
		--jq '.[] | select(.pull_request == null)' | jq -cs .)"
	issue="$(jq -c --arg t "$title" --arg b "$BOT" --arg m "$MARK" '[.[] | select(.title == $t and .user.login == $b
		and ((.body // "") | contains($m)))] | max_by(.number) // empty' <<<"$issues")"
	if [ -z "$issue" ]; then
		local -a flags=()
		local IFS=,
		for label in $LABELS; do flags+=(--label "$label"); done
		url="$(gh issue create -R "$REPO" --title "$title" "${flags[@]}" --body "$body")"
		# Anyone with write access can edit the body, so what was reported is kept in a comment.
		gh issue comment "$url" -R "$REPO" --body "$body" >/dev/null
		say "$wf: issue opened"
		return 0
	fi
	number="$(jq -r .number <<<"$issue")"
	# An edited comment is no longer only the bot's text.
	history="$(gh api --paginate "repos/${REPO}/issues/$number/comments?per_page=100" \
		--jq ".[] | select(.user.login == \"$BOT\" and .updated_at == .created_at) | .created_at as \$c | $marked | \"\(\$c) \(.)\"")"
	if grep -qxF -- "$line" < <(cut -d' ' -f2- <<<"$history"); then
		say "$wf: $run is already reported"
		return 0
	fi
	# A failure nobody has been told about reopens the issue, however it was closed.
	[ "$(jq -r .state <<<"$issue")" = open ] || gh issue reopen "$number" -R "$REPO" >/dev/null
	last="$(cut -d' ' -f1 <<<"$history" | { grep . || true; } | LC_ALL=C sort | tail -n 1)"
	if [ "$always" != always ] && [ -n "$last" ] && [ $((NOW - $(date -u -d "$last" +%s))) -lt 86400 ]; then
		say "$wf: issue #$number was written in the last day, no comment"
		return 0
	fi
	gh issue comment "$number" -R "$REPO" --body "$body" >/dev/null
	say "$wf: commented on #$number"
}

# The newest failure since the last success with at least this attempt, as "<created> <url>".
failure() { # <runs json> <lowest attempt>
	jq -r --argjson a "$2" '. as $r | (map(.conclusion == "success") | index(true)) as $ok
		| [$r[:($ok // length)][] | select(.run_attempt >= $a and (.conclusion | IN("failure", "timed_out", "startup_failure")))][0]
		| if . == null then empty else "\(.created_at) \(.html_url)" end' <<<"$1"
}

# The title of the issue that says a scheduled run never got a runner.
starved_title() { printf 'Scheduled run had no runner: %s' "$1"; }

# The issue that says a scheduled run never got a runner.
#
# The text names the cause, so that nobody looks for a defect in this repository: the job that waited
# for a runner, the runner it waited for, how long it waited, how many attempts the run reached and
# over how many minutes.
report_starved() { # <workflow> <jobs facts> <attempt> <created> <url>
	local wf="$1" facts="$2" attempt="$3" created="$4" url="$5"
	local job label started ended waited waited_text minutes body
	job="$(neutral "$(jq -r .job <<<"$facts")")" || return 1
	label="$(neutral "$(jq -r .label <<<"$facts")")" || return 1
	started="$(jq -r .started <<<"$facts")"
	ended="$(jq -r .ended <<<"$facts")"
	waited=""
	if [ -n "$started" ] && [ -n "$ended" ]; then
		waited=$(( ($(date -u -d "$ended" +%s) - $(date -u -d "$started" +%s)) / 60 ))
		waited_text=" waited $waited minutes for one"
	else
		waited_text=" waited for one"
	fi
	minutes=$(( (NOW - $(date -u -d "$created" +%s)) / 60 ))
	body="The scheduled run of $wf never got a runner: the job $job (runner label $label)${waited_text} and was cancelled with no step run. The run reached $attempt attempts over $minutes minutes and never got a runner either. This is the runner queue, not a defect of this repository."
	report "$(starved_title "$wf")" "$wf" "$url" "$body" always
}

# What the script does with a run that never got a runner.
#
# It is not a failed run: the work never started. The bound is the number of attempts the run may
# reach; while it has fewer, the run is started again, and when it has reached the bound it is written
# down. The spacing between two attempts is the duration of the attempt before, which is the time the
# job spent waiting for a runner: this script never sleeps to wait for one.
#
# starved_plan decides and reads only, and writes nothing, so that it may be called in a condition
# where set -e does not reach. It prints one TAB-separated line:
#   none
#   rerun   <run id> <attempt> <created> <url>
#   report  <run id> <attempt> <created> <url> <jobs facts>
#   close   <issue number> <url of the run that passed>
# A read that fails fails the pass; a run whose jobs cannot be read is handled as it is today.
starved_plan() { # <workflow> <mode> <runs json>
	local wf="$1" mode="$2" list="$3"
	local failures count id attempt created url joblist facts real starved
	failures="$(failures_since_success "$list")" || return 1
	count="$(printf '%s\n' "$failures" | grep -c . || true)"
	if [ "$count" = 0 ]; then
		close_plan "$wf" "$list"
		return 0
	fi
	if [ "$count" != 1 ]; then
		echo none
		return 0
	fi
	case "$mode" in
	rerun | quiet) ;;
	*)
		echo none
		return 0
		;;
	esac
	read -r id attempt created url <<<"$failures"
	recent "$created" || { echo none; return 0; }
	# The listing of the runs may be stale, so the run itself is asked for the attempt it has reached: the
	# bound and the reads of the jobs are decided on that number. A read that fails fails the pass.
	attempt="$(gh api "repos/${REPO}/actions/runs/$id" --jq .run_attempt)" || return 1
	[ "$attempt" -le "$MAX_ATTEMPT_READS" ] || { echo none; return 0; }
	joblist="$(all_attempts_jobs "$id" "$attempt")" || { echo none; return 0; }
	facts="$(jobs_facts "$joblist")" || return 1
	real="$(jq -r .real <<<"$facts")" || return 1
	starved="$(jq -r .starved <<<"$facts")" || return 1
	# A job that failed for a real reason is a failure, whatever else never got a runner: this is not a
	# run that did not happen.
	[ "$real" = 0 ] || { echo none; return 0; }
	# A job that was cancelled after a runner took it is a real cancellation, not a job that never ran.
	[ "$(jq -r .interrupted <<<"$facts")" = 0 ] || { echo none; return 0; }
	[ "$starved" -gt 0 ] || { echo none; return 0; }
	if [ "$attempt" -ge "$STARVED_ATTEMPTS" ]; then
		printf 'report\t%s\t%s\t%s\t%s\t%s\n' "$id" "$attempt" "$created" "$url" "$facts"
		return 0
	fi
	printf 'rerun\t%s\t%s\t%s\t%s\n' "$id" "$attempt" "$created" "$url"
}

# The close of the issue of a run that never got a runner: nothing failed since the last success (the
# caller checked that), a run passed, and an open issue of this script says so. Reads only.
close_plan() { # <workflow> <runs json>
	local wf="$1" list="$2" passed issue
	passed="$(jq -r '[.[] | select(.conclusion == "success")][0].html_url // empty' <<<"$list")" || return 1
	[ -n "$passed" ] || { echo none; return 0; }
	issue="$(starved_issue "$wf")" || return 1
	[ -n "$issue" ] || { echo none; return 0; }
	printf 'close\t%s\t%s\n' "$(jq -r .number <<<"$issue")" "$passed"
}

# The issue this script opened for a run that never got a runner, when it is still open. Only an issue
# of the bot's own, with the marker in its body, counts: anyone can write a title, and an issue nobody
# edited since is the only record of what was reported. Prints nothing when there is none; a failed
# read is a failure.
starved_issue() { # <workflow>
	local issues issue
	issues="$(gh api --paginate "repos/${REPO}/issues?state=all&creator=github-actions%5Bbot%5D&per_page=100" \
		--jq '.[] | select(.pull_request == null)' | jq -cs .)" || return 1
	issue="$(jq -c --arg t "$(starved_title "$1")" --arg b "$BOT" --arg m "$MARK" '[.[] | select(.user.login == $b and .title == $t
		and ((.body // "") | contains($m)) and .state == "open")] | max_by(.number) // empty' <<<"$issues")" || return 1
	[ -z "$issue" ] || printf '%s\n' "$issue"
}

# Starts a run that never got a runner again. When GitHub refuses, the pass fails while the run is
# younger than STUCK_HOURS, as it does for a run that failed for a reason; once it is older, it is
# written down with that cause, unless the workflow has its own issue. Called as a plain command, so
# that set -e fails the pass on any write that fails.
starved_restart() { # <workflow> <mode> <run id> <created> <url>
	local wf="$1" mode="$2" id="$3" created="$4" url="$5"
	if gh run rerun "$id" -R "$REPO" --failed; then
		say "$wf: run $id started again, it never got a runner"
		return 0
	fi
	say "$wf: run $id could not be started again"
	# A passing error of GitHub is tried again by the next pass; one that lasts is written down.
	[ $(( (NOW - $(date -u -d "$created" +%s)) / 3600 )) -ge "$STUCK_HOURS" ] || return 1
	[ "$mode" != quiet ] || return 0
	report_unstartable "$wf" "$url"
}

# The issue of a run that never got a runner and could not be started again.
report_unstartable() { # <workflow> <run url>
	report "$(starved_title "$1")" "$1" "$2" "The scheduled run of $1 never got a runner, and it could not be started again:" always
}

# Closes the issue of a run that never got a runner, once a later run passed and nothing failed since.
# Called as a plain command, so that set -e fails the pass when the close fails.
close_starved() { # <workflow> <issue number> <url of the run that passed>
	local wf="$1" number="$2" passed
	passed="$(neutral "$3" 200)" || return 1
	gh issue close "$number" -R "$REPO" --comment \
		"The scheduled run of $wf passed again ($passed). The runner queue is free again, so this issue is closed by the automation." >/dev/null
	say "$wf: issue #$number closed, a later run passed"
}

report_first() { # <workflow> <runs json>
	local first
	first="$(failure "$2" 1)"
	[ -n "$first" ] && recent "${first%% *}" || return 0
	report "Scheduled run failed: $1" "$1" "${first#* }" "The scheduled run of $1 failed. It is not started again; its next scheduled run is the retry:"
}

rerun_once() { # <workflow> <mode> <runs json>
	local wf="$1" mode="$2" list="$3" second id conclusion status attempt created url
	second="$(failure "$list" 2)"
	if [ -n "$second" ] && [ "$mode" != quiet ] && recent "${second%% *}"; then
		report "Scheduled run failed: $wf" "$wf" "${second#* }" "The scheduled run of $wf failed, and so did the second attempt:"
	fi
	read -r id status conclusion attempt created url < <(jq -r '.[0]
		| if . == null then "- - - - - -" else "\(.id) \(.status) \(.conclusion) \(.run_attempt) \(.created_at) \(.html_url)" end' <<<"$list")
	[ "$status" = completed ] && failed "$conclusion" || return 0
	[ "$attempt" = 1 ] && recent "$created" || return 0
	# The listing may be stale, so the run itself is asked before anything is started.
	[ "$(gh api "repos/${REPO}/actions/runs/$id" --jq .run_attempt)" = 1 ] || return 0
	# The failed jobs and the jobs that depend on them run again; the others keep their result. A
	# workflow that publishes is not started again at all (mode `report`).
	if gh run rerun "$id" -R "$REPO" --failed; then
		say "$wf: run $id started again"
		return 0
	fi
	say "$wf: run $id could not be started again"
	# A passing error of GitHub is tried again by the next pass; one that lasts is written down.
	[ $((NOW - $(date -u -d "$created" +%s))) -ge $((STUCK_HOURS * 3600)) ] || return 1
	[ "$mode" = quiet ] || report "Scheduled run failed: $wf" "$wf" "$url" "The scheduled run of $wf failed and could not be started again:"
}

one() { # <entry>
	local wf mode list plan kind rest id attempt created url facts number passed
	IFS=: read -r wf mode <<<"$1"
	list="$(runs "$wf" schedule)"
	# What the runs say about a run that never got a runner is read first. The writes below are plain
	# commands, so that set -e fails the pass on a write that fails; none of them sits in a condition.
	plan="$(starved_plan "$wf" "$mode" "$list")" || return 1
	IFS=$'\t' read -r kind rest <<<"$plan"
	case "$kind" in
	rerun)
		IFS=$'\t' read -r id attempt created url <<<"$rest"
		starved_restart "$wf" "$mode" "$id" "$created" "$url"
		return 0
		;;
	report)
		IFS=$'\t' read -r id attempt created url facts <<<"$rest"
		if [ "$mode" != quiet ]; then
			report_starved "$wf" "$facts" "$attempt" "$created" "$url"
		fi
		return 0
		;;
	close)
		IFS=$'\t' read -r number passed <<<"$rest"
		close_starved "$wf" "$number" "$passed"
		;;
	esac
	case "$mode" in
	rerun | quiet) rerun_once "$wf" "$mode" "$list" ;;
	report) report_first "$wf" "$list" ;;
	*)
		echo "::error::unknown mode '$mode' for $wf" >&2
		return 1
		;;
	esac
}

rc=0
for entry in $WATCHED; do
	# Run apart, so that one workflow that cannot be read does not hide the others.
	set +e
	(set -e; one "$entry")
	status=$?
	set -e
	if [ "$status" -ne 0 ]; then
		echo "::error::$entry was not handled" >&2
		rc=1
	fi
done
exit "$rc"
