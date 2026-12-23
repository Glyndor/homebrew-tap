#!/usr/bin/env bash
#
# Report any commit on `main` that a person authored without a `Signed-off-by:`
# trailer.
#
# Detection, not prevention: by the time this runs the commit is already on the
# branch `brew install` reads. See .github/workflows/dco-on-main.yml for why
# this repository cannot have a gate here and what prevention would take.
#
# Commits the bot made are exempt. DCO is a person's attestation about their
# right to submit code; a bot regenerating a formula from an already-verified
# release is not contributing in that sense, and emitting a trailer on its
# behalf would manufacture an attestation nobody made.
#
# "The bot made it" is decided by WHO PUSHED, not by what the commit says about
# itself. The author name and email are set by whoever ran `git commit`:
# `git -c user.name='github-actions[bot]' commit` produces a commit this script
# exempted in its first version. The pusher comes from GitHub's event payload
# and cannot be set in a local git config.
#
# When the pusher is not supplied -- running by hand, or an event shape that
# does not carry one -- it falls back to the author field and SAYS SO in the
# log, rather than silently applying the weaker signal. A fallback nobody can
# see is how the weaker rule becomes the real one.
#
# Usage: check-dco-on-main.sh <before-sha> <after-sha> [pusher-login]
#
# A zero <before-sha> (a branch's first push, or a force push GitHub reports
# that way) means there is no range to walk, so the tip alone is checked rather
# than the repository's whole history.

set -euo pipefail

BEFORE="${1:?usage: check-dco-on-main.sh <before-sha> <after-sha> [pusher]}"
AFTER="${2:?usage: check-dco-on-main.sh <before-sha> <after-sha> [pusher]}"
PUSHER="${3-}"

# Two bots: github-actions[bot] for anything a workflow does with its own
# token, and glyndor-updater[bot], the app update.yml commits through since
# main gained required status checks (an app can be a bypass actor, the
# built-in bot cannot). Both are exempt for the same reason.
is_bot() { # $1=login
	case "$1" in
		"github-actions[bot]"|"glyndor-updater[bot]") return 0 ;;
		*) return 1 ;;
	esac
}

if [ -n "$PUSHER" ]; then
	if is_bot "$PUSHER"; then
		echo "pushed by $PUSHER, whose commits are exempt from DCO"
		exempt_all=yes
	else
		echo "pushed by $PUSHER; every commit in this push needs a trailer"
		exempt_all=no
	fi
else
	echo "::warning::no pusher supplied; falling back to the commit author field, which whoever made the commit controls" >&2
	exempt_all=fallback
fi

case "$BEFORE" in
	0000000000000000000000000000000000000000|"") range="$AFTER -1" ;;
	*) range="$BEFORE..$AFTER" ;;
esac

# rev-list failing is the answer to "could the range be walked?". A
# shallow clone, a SHA the checkout does not have, a history rewrite all
# return non-zero. The previous shape swallowed that with `2>/dev/null ||
# true` and exited 0 with "no commits in range", which is not the same
# answer: a range that cannot be enumerated is "we do not know", and this
# gate is not the place to confuse that with "empty". Drop both, exit 1,
# and let git's own reason reach stderr so the next run that hits this
# says what was wrong.
# shellcheck disable=SC2086 # `range` is either "A..B" or "SHA -1", both intended
if ! commits="$(git rev-list --no-merges $range)"; then
	echo "::error::could not enumerate $range; the range could not be checked, which is not the same as empty" >&2
	exit 1
fi
[ -n "$commits" ] || { echo "no commits in range; nothing to check"; exit 0; }

missing=""
checked=0
for c in $commits; do
	author="$(git log -1 --format='%an' "$c")"
	case "$exempt_all" in
		yes)
			echo "skip $(git log -1 --format='%h' "$c")  pushed by $PUSHER"
			continue ;;
		fallback)
			if is_bot "$author"; then
				echo "skip $(git log -1 --format='%h' "$c")  author field says $author (weak signal)"
				continue
			fi ;;
	esac
	checked=$((checked + 1))
	# A trailer, not a line: a Signed-off-by in the middle of the body is prose,
	# and so is one without a name and an address. interpret-trailers reads the
	# block at the end of the message the way git itself does.
	if grep -qE '^Signed-off-by: .+ <[^<>@ ]+@[^<>@ ]+>$' \
		< <(git log -1 --format='%B' "$c" | git interpret-trailers --parse); then
		echo "ok   $(git log -1 --format='%h %s' "$c")"
	else
		missing="$missing $c"
	fi
done

if [ -n "$missing" ]; then
	echo "::error::a human commit reached main without a Signed-off-by trailer" >&2
	for c in $missing; do
		echo "  $(git log -1 --format='%h  %an  %s' "$c")" >&2
	done
	echo "This is detection, not prevention -- the commit is already on main." >&2
	echo "Add the trailer to any follow-up work; the history stays as it is." >&2
	exit 1
fi

echo "$checked human commit(s) checked, all signed off"
