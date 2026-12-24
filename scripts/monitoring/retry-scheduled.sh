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

# The jobs of one run, as one array with the fields the decision reads. The listing is asked for once,
# with the same page size as the listing of runs above, and read again when it comes back empty or fails.
jobs() { # <run id>
	local id="$1" attempt out=""
	for attempt in 1 2 3; do
		out="$(gh api "repos/${REPO}/actions/runs/${id}/jobs?per_page=100" |
			jq -c '[.jobs[] | {name, conclusion, runner_name, labels, steps, started_at, completed_at}]')" || out=""
		if [ -n "$out" ] && [ "$out" != "[]" ]; then break; fi
		[ "$attempt" -eq 3 ] || sleep "$RETRY_SECONDS"
	done
	[ -n "$out" ] || return 1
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

# "<when> <marker line>" for every marker line of a comment.
marked='(.body // "") | split("\n")[] | sub("\r$"; "") | select(startswith("<!-- retry-scheduled: "))'

report() { # <title> <workflow> <run url> <what happened>
	local title="$1" wf="$2" run="$3" what="$4" line body label
	local issues issue number history url last
	line="${MARK}$run -->"
	body="$what $run"$'\n\n'"$line"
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
	if [ -n "$last" ] && [ $((NOW - $(date -u -d "$last" +%s))) -lt 86400 ]; then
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
	job="$(jq -r .job <<<"$facts")"
	label="$(jq -r .label <<<"$facts")"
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
	body="The scheduled run of $wf never got a runner: the job \"$job\" ($label)${waited_text} and was cancelled with no step run. The run reached $attempt attempts over $minutes minutes and never got a runner either. This is the runner queue, not a defect of this repository."
	report "$(starved_title "$wf")" "$wf" "$url" "$body"
}

# What the script does with a run that never got a runner.
#
# It is not a failed run: the work never started. The bound is the number of attempts the run may
# reach; while it has fewer, the run is started again, and when it has reached the bound it is written
# down. The spacing between two attempts is the duration of the attempt before, which is the time the
# job spent waiting for a runner: this script never sleeps to wait for one.
starved_run() { # <workflow> <mode> <run id> <attempt> <created> <url>
	local wf="$1" mode="$2" id="$3" attempt="$4" created="$5" url="$6"
	local list facts real starved
	list="$(jobs "$id")" || return 1
	facts="$(jobs_facts "$list")"
	real="$(jq -r .real <<<"$facts")"
	starved="$(jq -r .starved <<<"$facts")"
	# A job that failed for a real reason is a failure, whatever else never got a runner: this is not a
	# run that did not happen.
	[ "$real" = 0 ] || return 1
	# A job that was cancelled after a runner took it is a real cancellation, not a job that never ran.
	[ "$(jq -r .interrupted <<<"$facts")" = 0 ] || return 1
	[ "$starved" -gt 0 ] || return 1
	recent "$created" || return 0
	if [ "$attempt" -ge "$STARVED_ATTEMPTS" ]; then
		[ "$mode" = quiet ] || report_starved "$wf" "$facts" "$attempt" "$created" "$url"
		return 0
	fi
	if gh run rerun "$id" -R "$REPO" --failed; then
		say "$wf: run $id started again, it never got a runner"
		return 0
	fi
	say "$wf: run $id could not be started again"
	return 0
}

# The one run that failed since the last success, when it is the only one that failed: two failures,
# one of them starved, are a failure and not a run that did not happen.
starved_once() { # <workflow> <mode> <runs json>
	local wf="$1" mode="$2" list="$3"
	local failures count id attempt created url
	failures="$(failures_since_success "$list")"
	count="$(printf '%s\n' "$failures" | grep -c . || true)"
	[ "$count" = 1 ] || return 1
	read -r id attempt created url <<<"$failures"
	starved_run "$wf" "$mode" "$id" "$attempt" "$created" "$url"
}

# The issue this script opened for a run that never got a runner, when it is still open. Only an issue
# of the bot's own, with the marker in its body, counts: anyone can write a title, and an issue nobody
# edited since is the only record of what was reported.
starved_issue() { # <workflow>
	local issues issue
	issues="$(gh api --paginate "repos/${REPO}/issues?state=all&creator=github-actions%5Bbot%5D&per_page=100" \
		--jq '.[] | select(.pull_request == null)' | jq -cs .)"
	issue="$(jq -c --arg t "$(starved_title "$1")" --arg b "$BOT" --arg m "$MARK" '[.[] | select(.user.login == $b and .title == $t
		and ((.body // "") | contains($m)) and .state == "open")] | max_by(.number) // empty' <<<"$issues")"
	[ -n "$issue" ] || return 1
	printf '%s\n' "$issue"
}

# Close the issue of a run that never got a runner when a later run of the same workflow passed: the
# runner queue is free again and the failure the issue reported is over. The comment says so.
close_starved() { # <workflow> <runs json>
	local wf="$1" list="$2" failures passed issue number
	# Nothing failed since the last success: only then is the queue free again.
	failures="$(failures_since_success "$list")"
	[ -z "$failures" ] || return 0
	passed="$(jq -r '[.[] | select(.conclusion == "success")][0].html_url // empty' <<<"$list")"
	# A listing with no passed run says nothing about the queue.
	[ -n "$passed" ] || return 0
	issue="$(starved_issue "$wf")" || return 0
	number="$(jq -r .number <<<"$issue")"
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
	local wf mode list
	IFS=: read -r wf mode <<<"$1"
	list="$(runs "$wf" schedule)"
	# A run that never got a runner is not a failed run: it is started again while it has attempts left,
	# and written down when it has none. A workflow that publishes is never started again, so it keeps
	# today's behaviour.
	case "$mode" in
	rerun | quiet)
		if starved_once "$wf" "$mode" "$list"; then
			return 0
		fi
		;;
	esac
	# Nothing failed since the last success: an issue this script opened for a run that never got a
	# runner is closed by the automation.
	close_starved "$wf" "$list" || true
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
