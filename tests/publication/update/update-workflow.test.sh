#!/usr/bin/env bash
# Execute the update workflow's shipped shell against isolated repositories.
set -euo pipefail
HERE_FIXTURE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../fixtures/publication" && pwd)"
# shellcheck disable=SC1091
. "$HERE_FIXTURE/update-fixture.sh"
pass=0
fail=0

check "the render step was extracted from the workflow" "1" \
	"$(grep -c 'render-formulae.sh' "$RENDER")"
check "the validate step was extracted from the workflow" "1" \
	"$(grep -c 'refusing to commit an empty tap' "$VALIDATE")"
check "the commit step was extracted from the workflow" "2" \
	"$(grep -c 'createCommitOnBranch' "$COMMIT")"

# --- the commit runs as the updater app, not as GITHUB_TOKEN -----------------
#
# main has required status checks and a direct push carries none, so the
# commit only lands through a bypass actor, and the app is the only one GitHub
# accepts. A commit step back on github.token would fail on every scheduled
# run with a rule violation, and nothing else here would say why.
check "the updater app token is minted before the commit" "1" \
	"$(grep -c 'uses: actions/create-github-app-token@' "$WORKFLOW")"
# shellcheck disable=SC2016 # the ${{ }} is Actions syntax to grep for, not shell expansion
check "the commit step authenticates with the app token" "1" \
	"$(grep -c 'GH_TOKEN: ${{ steps.app.outputs.token }}' "$WORKFLOW")"
check "and no step commits with github.token" "0" \
	"$(awk '/name: Commit the update to main/,/run: \|/' "$WORKFLOW" | grep -c 'github.token')"
# The token is narrowed where it is minted. Left out, it carries every permission
# the installation has, and nothing in this tree can see what those are.
mint="$(awk '/uses: actions\/create-github-app-token@/,/^$/' "$WORKFLOW")"
check "the app token is asked for with contents: write" "1" \
	"$(printf '%s\n' "$mint" | grep -c '^ *permission-contents: write$')"
check "and with no other permission" "1" \
	"$(printf '%s\n' "$mint" | grep -c '^ *permission-[a-z-]*:')"

# --- the app is named by its client id ---------------------------------------
#
# actions/create-github-app-token deprecated `app-id` in v3.5.0 and prints a
# warning on every run. The client id is a public identifier held in a variable,
# so the step names the app with it and nothing else. Each function counts the
# lines of the mint step that break one rule; the real workflow must count 0
# for the two refusals and 1 for the form that passes.
mint_step() { awk '/uses: actions\/create-github-app-token@/,/^$/' "$1"; }
# shellcheck disable=SC2016 # the ${{ }} is Actions syntax to grep for, not shell expansion
client_id_lines() { mint_step "$1" | grep -c '^ *client-id: ${{ vars.UPDATER_CLIENT_ID }}$' || true; }
app_id_lines() { mint_step "$1" | grep -c '^ *app-id:' || true; }
secret_client_id_lines() { mint_step "$1" | grep -c 'client-id:.*secrets\.' || true; }

check "the updater app is named by client-id from vars.UPDATER_CLIENT_ID" "1" \
	"$(client_id_lines "$WORKFLOW")"
check "and the mint step carries no app-id" "0" "$(app_id_lines "$WORKFLOW")"
check "and reads no client id from a secret" "0" "$(secret_client_id_lines "$WORKFLOW")"

# Planted mint steps, written here rather than copied from the workflow, so each
# case holds whatever the shipped file holds. Each one carries one identifier
# line; the control carries the form that passes, and must count 1.
planted() { # <name> <the one identifier line of the mint step> -> path of the planted step
	local f="$WORK/planted-$1.yml"
	# shellcheck disable=SC2016 # the ${{ }} is Actions syntax written to the planted file, not expanded
	printf '%s\n' \
		'      - name: Mint a token for the updater app' \
		'        id: app' \
		'        uses: actions/create-github-app-token@acaece7d8da19e4b5d04e168913c70a76932682e # v3.5.0' \
		'        with:' \
		"          $2" \
		'          private-key: ${{ secrets.UPDATER_APP_PRIVATE_KEY }}' \
		'          permission-contents: write' \
		'' > "$f"
	printf '%s' "$f"
}
# shellcheck disable=SC2016 # the ${{ }} is Actions syntax to grep for, not shell expansion
check "the planted control with the passing form counts 1" "1" \
	"$(client_id_lines "$(planted control 'client-id: ${{ vars.UPDATER_CLIENT_ID }}')")"
# shellcheck disable=SC2016 # the ${{ }} is Actions syntax, not shell expansion
check "a planted app-id is refused" "1" \
	"$(app_id_lines "$(planted app-id 'app-id: ${{ vars.UPDATER_APP_ID }}')")"
# shellcheck disable=SC2016
check "a planted client id read from a secret is refused" "1" \
	"$(secret_client_id_lines "$(planted secret 'client-id: ${{ secrets.UPDATER_CLIENT_ID }}')")"
check "a planted client id written in the file is refused" "0" \
	"$(client_id_lines "$(planted literal 'client-id: Iv23liPlantedClientId')")"

# --- exit code becomes `partial` -------------------------------------------

sandbox "$WORK/a" 0 yes
rc=0; run_step "$RENDER" "$WORK/a" || rc=$?
check "a clean render exits 0" "0" "$rc"
check "and reports partial=0" "0" "$(output partial)"
check "and reports changed=1 when the formula moved" "1" "$(output changed)"

sandbox "$WORK/b" 0 no
rc=0; run_step "$RENDER" "$WORK/b" || rc=$?
check "an unchanged render reports changed=0" "0" "$(output changed)"
check "and says so in the log" "1" "$(grep -c 'No formula changed' "$WORK/out")"

sandbox "$WORK/c" 3 yes
rc=0; run_step "$RENDER" "$WORK/c" || rc=$?
check "exit 3 does NOT abort the step" "0" "$rc"
check "and reports partial=1" "1" "$(output partial)"
check "and still reports the products that rendered" "1" "$(output changed)"

# Anything else is a failure before any product was reached, and must stop the
# run rather than be mistaken for a partial success.
sandbox "$WORK/d" 5 no
rc=0; run_step "$RENDER" "$WORK/d" || rc=$?
check "an unexpected exit code aborts the step" "5" "$rc"
check "and sets no partial output" "" "$(output partial)"
check "and sets no changed output" "" "$(output changed)"

sandbox "$WORK/e" 1 no
rc=0; run_step "$RENDER" "$WORK/e" || rc=$?
check "exit 1 also aborts rather than committing" "1" "$rc"

# --- the empty-tap guard ----------------------------------------------------

# The guard fires before brew is set up, which is what lets it be exercised at
# all outside a runner: brew is not installed here, so reaching `brew style`
# would exit 127 instead. A 1 with the message is proof the guard ran first.
sandbox "$WORK/f" 0 no
# The validate step runs after the generator, so empty the directory here
# rather than through the stub, because this step never invokes it.
rm -f "$WORK/f"/Formula/*.rb
rc=0; run_step "$VALIDATE" "$WORK/f" || rc=$?
check "an emptied Formula/ fails validation" "1" "$rc"
check "and the error says why" "1" \
	"$(grep -c 'refusing to commit an empty tap' "$WORK/out")"

# The mirror image: with a formula present the guard must NOT fire, and the step
# must go on to brew.
#
# What happens once it gets there is deliberately not asserted. The exit code
# past the guard depends on whether brew is installed -- 127 where it is absent,
# 1 where it rejects a stub formula -- so pinning it would test the machine
# rather than the workflow. This assertion WAS written as `127`: it passed
# locally and failed on the runner, where brew exists.
sandbox "$WORK/g" 0 no
rc=0; run_step "$VALIDATE" "$WORK/g" || rc=$?
check "a populated Formula/ does not trip the empty-tap guard" "0" \
	"$(grep -c 'refusing to commit an empty tap' "$WORK/out")"
check "and the step got past the guard to brew" "yes" \
	"$(grep -qiE 'brew|linuxbrew' "$WORK/out" && echo yes || echo no)"

# --- the commit step uses createCommitOnBranch, not git push -----------------
# The workflow commits straight to main, with no PR review between the commit
# and `brew install`. The only thing between a refactor that swaps the GraphQL
# mutation for a plain `git push` and an unsigned commit hitting main is this
# test: a plain `git push` would push the re-rendered formulae, but main's
# `require-signed-commits` rule rejects the unsigned commit in CI, and the
# bot does not recover until the next manual run. Audit Hallazgo 4.
#
# Strategy: stub `gh` on PATH so the step's `gh api graphql --input -` call
# captures its stdin instead of hitting the network; assert on the captured
# payload's shape. If someone replaces the call with `git push`, the stub is
# never invoked and the assertions go red.

stub_gh "$WORK/gh"
sandbox "$WORK/h" 0 yes	# the generator changes the formula so commit is non-empty

# The commit step's body uses REPO and GH_TOKEN; REPO is the GitHub slug, GH_TOKEN
# is the job-scoped GITHUB_TOKEN. We pass dummies and the stub on PATH. The `||
# true` swallows the subshell's exit code: a mutated step that calls `git push`
# fails here for lack of a remote, and we want to assert on what the step did
# try to do, not on its success. The assertions below distinguish the two.
( cd "$WORK/h" && \
	PATH="$WORK/gh:$PATH" \
	STUB_DIR="$WORK/gh" \
	REPO="Glyndor/homebrew-tap" \
	GH_TOKEN="dummy" \
	bash "$COMMIT" ) > "$WORK/out" 2>&1 || true

check "the commit step invokes gh (not git push)" "yes" \
	"$(test -s "$WORK/gh/.args" && echo yes || echo no)"
check "and the invocation is 'gh api graphql'" "yes" \
	"$(grep -q 'api graphql' "$WORK/gh/.args" 2>/dev/null && echo yes || echo no)"
check "and the payload uses createCommitOnBranch" "yes" \
	"$(grep -q 'createCommitOnBranch' "$WORK/gh/.stdin" 2>/dev/null && echo yes || echo no)"
check "and pins expectedHeadOid" "yes" \
	"$(grep -q 'expectedHeadOid' "$WORK/gh/.stdin" 2>/dev/null && echo yes || echo no)"
# $branch is literal on purpose: jq does not expand inside the GraphQL
# query string, so the captured payload contains the literal text
# `branchName:$branch`. Single quotes preserve it for grep -F.
# shellcheck disable=SC2016
check "and references branch main in the GraphQL argument" "yes" \
	"$(branch_re='branchName:$branch'; grep -qF "$branch_re" "$WORK/gh/.stdin" 2>/dev/null && echo yes || echo no)"

# The checks above only look for NAMES in the query. What matters is the values
# the step sends: a mutation whose parent is not the checked-out HEAD, or whose
# branch or repository is wrong, would still contain every one of those words
# (measured: replacing the head with a constant left every check above green).
payload="$WORK/gh/.stdin"
check "the expected parent is the HEAD the step rendered from" \
	"$(git -C "$WORK/h" rev-parse HEAD)" "$(jq -r '.variables.head' "$payload" 2>/dev/null)"
check "and the branch it commits to is main" "main" \
	"$(jq -r '.variables.branch' "$payload" 2>/dev/null)"
check "and the repository is the one the job runs in" "Glyndor/homebrew-tap" \
	"$(jq -r '.variables.repo' "$payload" 2>/dev/null)"

# The query must tie each argument to the variable that carries its value.
# shellcheck disable=SC2016 # $head, $branch and $repo are GraphQL variables, literal on purpose
{
	check "expectedHeadOid is bound to the head variable" "yes" \
		"$(grep -qF 'expectedHeadOid:$head' "$payload" && echo yes || echo no)"
	check "the branch name is bound to the branch variable" "yes" \
		"$(grep -qF 'branchName:$branch' "$payload" && echo yes || echo no)"
	check "the repository is bound to the repo variable" "yes" \
		"$(grep -qF 'repositoryNameWithOwner:$repo' "$payload" && echo yes || echo no)"
}

# --- two updates racing for the same parent -------------------------------------
#
race_gh "$WORK/race"
git -C "$WORK/h" rev-parse HEAD > "$WORK/race/.remote-head"
: > "$WORK/race/.accepted"

# The stub itself must be able to tell: a query pinning another variable is
# refused even though variables.head carries the current head.
good_head="$(cat "$WORK/race/.remote-head")"
# shellcheck disable=SC2016 # GraphQL variable names, literal on purpose
mismatch="$(jq -cn --arg h "$good_head" '{query:"mutation($head:GitObjectID!,$zero:GitObjectID!){createCommitOnBranch(input:{expectedHeadOid:$zero})}",variables:{head:$h,zero:"0000000000000000000000000000000000000000"}}')"
rc=0; printf '%s' "$mismatch" | STUB_DIR="$WORK/race" "$WORK/race/gh" >/dev/null 2>&1 || rc=$?
check "the race stub refuses a query that pins a different variable than head" "1" "$rc"
check "and the branch did not move" "$good_head" "$(cat "$WORK/race/.remote-head")"

rc=0; run_race || rc=$?
check "the first update from a head is accepted" "0" "$rc"
check "and says so" "1" "$(grep -c 'Committed the' "$WORK/out")"
rc=0; run_race || rc=$?
check "a second update from the same head is refused" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
check "and does not claim to have committed" "0" "$(grep -c 'Committed the' "$WORK/out")"
check "and the branch moved exactly once" "1" "$(wc -l < "$WORK/race/.accepted")"

# --- a brand-new (untracked) formula ----------------------------------------
# Every case above modifies or removes a tracked file. The first formula of a
# newly added product is untracked at this point, and the old `git diff`-only
# checks on both the change gate and the additions list were blind to it. The
# brief calls out that this case is the one shape the harness never produced.
#
# Two assertions, both keyed off the shape that went missing: the render step
# must report `changed=1` so the commit step fires, and the captured
# createCommitOnBranch payload must list the path under `additions`. The payload
# is the contract; the log line is not what proves the fix.

sandbox "$WORK/i" 0 new
rc=0; run_step "$RENDER" "$WORK/i" || rc=$?
check "an untracked formula still flips the change gate to 1" "1" "$(output changed)"

# Reuse the same sandbox so the working tree is exactly the state the render
# step produced: `Formula/podup.rb` tracked, `Formula/zzz.rb` untracked.
stub_gh "$WORK/gh-new"
( cd "$WORK/i" && \
	PATH="$WORK/gh-new:$PATH" \
	STUB_DIR="$WORK/gh-new" \
	REPO="Glyndor/homebrew-tap" \
	GH_TOKEN="dummy" \
	bash "$COMMIT" ) > "$WORK/out" 2>&1 || true
adds_paths="$(jq -r '.variables.changes.additions[].path' "$WORK/gh-new/.stdin" 2>/dev/null || true)"
check "the commit payload's additions include the untracked path" "1" \
	"$(printf '%s' "$adds_paths" | grep -cFx 'Formula/zzz.rb')"

# --- a path git would print quoted --------------------------------------------
# With the default core.quotePath git lists "Formula/caf\303\251.rb" in quotes, which
# is not a file: the base64 of it failed inside an argument, was ignored, and an
# empty file named with literal quotes was committed to main.
sandbox "$WORK/u" 0 new
printf 'class Cafe < Formula\nend\n' > "$WORK/u/Formula/café.rb"
stub_gh "$WORK/gh-utf"
rc=0
( cd "$WORK/u" && \
	PATH="$WORK/gh-utf:$PATH" \
	STUB_DIR="$WORK/gh-utf" \
	REPO="Glyndor/homebrew-tap" \
	GH_TOKEN="dummy" \
	bash "$COMMIT" ) > "$WORK/out" 2>&1 || rc=$?
check "a non-ASCII path does not stop the commit step" "0" "$rc"
check "its path is sent as the file name, without quotes" "1" \
	"$(jq -r '.variables.changes.additions[].path' "$WORK/gh-utf/.stdin" 2>/dev/null | grep -cFx 'Formula/café.rb')"
check "and its contents are the file's, not empty" "$(wc -c < "$WORK/u/Formula/café.rb" | tr -d ' ')" \
	"$(jq -r '.variables.changes.additions[] | select(.path == "Formula/café.rb") | .contents' "$WORK/gh-utf/.stdin" 2>/dev/null | base64 -d | wc -c | tr -d ' ')"

# --- a deletion-only render --------------------------------------------------
# A deletion-only render is a render whose only effect is to remove a tracked
# formula from the working tree. The gate at update.yml:117 only counted
# modifications and additions (`--diff-filter=ACMR` plus untracked), so a
# deletion-only render set `changed=0` and the commit step never ran. The
# formula for the product the channel no longer carries stayed published.
#
# The observation that must hold: a render whose only difference from HEAD
# is a removed file produces a non-zero change count, and the commit payload
# carries that removal. The gate and the payload are separate steps, so they
# are asserted separately: a fix that makes the gate fire while the payload
# still drops the deletion would pass a single combined assertion.

# `del-multi` starts with two tracked formulae and the stub deletes one, so
# the channel survives the deletion; this exercises the deletion-only path
# without also tripping the empty-channel refusal below.
sandbox "$WORK/j" 0 del-multi
rc=0; run_step "$RENDER" "$WORK/j" || rc=$?
check "a deletion-only render flips the change gate to 1" "1" "$(output changed)"

# Reuse the same sandbox so the working tree is exactly the state the render
# step produced: `Formula/zzz.rb` tracked, `Formula/podup.rb` removed.
stub_gh "$WORK/gh-del"
( cd "$WORK/j" && \
	PATH="$WORK/gh-del:$PATH" \
	STUB_DIR="$WORK/gh-del" \
	REPO="Glyndor/homebrew-tap" \
	GH_TOKEN="dummy" \
	bash "$COMMIT" ) > "$WORK/out" 2>&1 || true
dels_paths="$(jq -r '.variables.changes.deletions[].path' "$WORK/gh-del/.stdin" 2>/dev/null || true)"
check "the commit payload's deletions include the removed path" "1" \
	"$(printf '%s' "$dels_paths" | grep -cFx 'Formula/podup.rb')"

# --- a deletion that would empty the channel ---------------------------------
# A deletion-only render whose deletions remove the LAST tracked formula
# would leave Formula/ empty. The validate step's empty-tap guard would
# still catch it, but only after the render step has run; on the cron, that
# becomes a red that nobody can clear with no pull request to fix. The render
# step refuses it here, with an explicit message that names the cause and
# the action.
#
# `del` is the case with one tracked formula; the stub removes it, so the
# deletion would empty the channel. This is the case that turns into the
# permanent hourly red without this refusal.
sandbox "$WORK/k" 0 del
rc=0; run_step "$RENDER" "$WORK/k" || rc=$?
check "a deletion that would empty the channel refuses the render step" "1" "$rc"
check "and the error names the empty-channel cause" "1" \
	"$(grep -c 'the render would empty the channel' "$WORK/out")"
check "and says the commit was refused" "1" \
	"$(grep -c 'refusing to commit an empty tap' "$WORK/out")"
check "and sets no changed output" "" "$(output changed)"

# --- the wiring, asserted by reading the workflow ---------------------------
# These conditions are evaluated by the Actions engine, so they can be read but
# not executed here. Reading them still catches the wiring being dropped.

# The steps live in four jobs now, so each condition is read off its own step
# rather than counted across the file: a count cannot tell which step lost it.
step_if() { # $1=step name substring; prints that step's `if:` value, or nothing
	awk -v want="name: $1" '
		index($0, want) { inside = 1; next }
		inside && /^      - / { exit }
		inside && /^        if: / { sub(/^        if: /, ""); print; exit }
	' "$WORKFLOW"
}
# shellcheck disable=SC2016 # the ${{ }} is Actions syntax to grep for, not shell expansion
check "the render job hands its change and partial flags to the others" "2" \
	"$(grep -cE '^      (changed: \$\{\{ steps\.render\.outputs\.changed \}\}|partial: \$\{\{ steps\.render\.outputs\.partial \}\})$' "$WORKFLOW")"
check "the validate step is gated on changed" "needs.render.outputs.changed == '1'" \
	"$(step_if "Validate the re-rendered formulae")"
check "the commit step is gated on changed" "needs.render.outputs.changed == '1'" \
	"$(step_if "Commit the update to main")"
check "the failure step is gated on partial" "needs.render.outputs.partial == '1'" \
	"$(step_if "Fail if any product was skipped")"
check "the failure step is last, after the commit" "1" \
	"$(awk '/name: Commit the update/ { c = NR } /name: Fail if any product was skipped/ { f = NR } END { print (c && f && f > c) ? 1 : 0 }' "$WORKFLOW")"
# The mint step has no `if:` on purpose. A removed installation or an invalid
# private key used to stay invisible until the next run that had something to
# publish; reading the step's own block confirms the gate is not there.
check "the mint step has no if: so a broken credential fails the next scheduled run" "0" \
	"$(awk '/name: Mint a token/,/uses: actions\/create-github-app-token/' "$WORKFLOW" | grep -c 'if:')"

# --- the repository_dispatch trigger carries nothing the run reads ------------
#
# The workflow accepts a repository_dispatch event so a product could start the
# run ahead of the hourly schedule. That is safe to leave in place only while
# the run takes nothing from the event: the formulae come from the signed
# releases, and a payload that reached a step would be input from whoever holds
# a token with write access. README.md and docs/threat-model.md both say the
# event cannot change what is published; this is what holds them to it.
check "the update workflow reads nothing from a repository_dispatch payload" "0" \
	"$(grep -c 'client_payload' "$WORKFLOW")"
check "and the trigger is still there for the sentence that describes it" "1" \
	"$(grep -c '^  repository_dispatch:' "$WORKFLOW")"

echo
echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
