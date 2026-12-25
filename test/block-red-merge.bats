#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
load helpers

H=block-red-merge.sh
GREEN='{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}'
RED='{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}'
PENDING='{"__typename":"CheckRun","name":"ci","status":"IN_PROGRESS"}'
no() { expect block "$H" "$(bash_call "$1" "$BATS_TEST_TMPDIR")"; }
ok() { expect allow "$H" "$(bash_call "$1" "$BATS_TEST_TMPDIR")"; }

# A stand-in gh that answers `gh pr view` from a file, so no test reaches GitHub.
setup() {
  unset AGENT_GUARDS_HOLD_LABELS AGENT_GUARDS_CLEAR_LABELS
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  export PR_JSON="$BATS_TEST_TMPDIR/pr.json"
  printf '#!/usr/bin/env bash\ncat "$PR_JSON"\n' > "$BATS_TEST_TMPDIR/bin/gh"
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}
# pr <check json> [label]: what the stand-in answers.
pr() { jq -cn --argjson c "[$1]" --arg l "${2:-}" '{labels:(if $l == "" then [] else [{name:$l}] end),statusCheckRollup:$c,url:"https://github.com/o/r/pull/1"}' > "$PR_JSON"; }

@test "green merges, failing and pending checks do not" {
  pr "$GREEN"; ok "gh pr merge 1 -R o/r --squash"
  pr "$RED"; no "gh pr merge 1 -R o/r --squash"
  pr "$GREEN,$RED"; no "cd . && gh pr merge 1 --squash"
  pr "$PENDING"; no "gh pr merge 1 -R o/r"
  pr "$PENDING"; ok "gh pr merge 1 -R o/r --auto"
}

@test "checks that cannot be read block the merge" {
  rm -f "$PR_JSON"
  no "gh pr merge 1 -R o/r"
}

@test "a hold label blocks a green PR; your own list replaces the default" {
  pr "$GREEN" do-not-merge; no "gh pr merge 1 -R o/r"
  pr "$GREEN" Hold; no "gh pr merge 1 -R o/r"
  export AGENT_GUARDS_HOLD_LABELS="frozen, wait"
  ok "gh pr merge 1 -R o/r"
  pr "$GREEN" wait; no "gh pr merge 1 -R o/r"
}

@test "a clear label allows a red PR only when you set one, and never beats a hold label" {
  pr "$RED" ship-it; no "gh pr merge 1 -R o/r"
  export AGENT_GUARDS_CLEAR_LABELS=ship-it
  ok "gh pr merge 1 -R o/r"
  AGENT_GUARDS_HOLD_LABELS=ship-it no "gh pr merge 1 -R o/r"
}

@test "a merge through the API is blocked, however it is spelled" {
  pr "$GREEN"
  no "gh api -X PUT repos/o/r/pulls/1/merge"
  no "gh api graphql -f query='mutation { mergePullRequest(input: {pullRequestId: \"x\"}) { clientMutationId } }'"
  no "eval \"gh api graphql -f query='mutation { merge''PullRequest(input: {}) { x } }'\""
  no 'gh api graphql -f query="$Q"'
  no 'X=curl; $X https://api.github.com/graphql -d @f'
}

@test "a merge at the start of a very long command is still blocked" {
  local pad
  pad=$(printf 'x%.0s' $(seq 1 100000))
  no "gh api graphql -f query='mutation { mergePullRequest(input: {}) { x } }' -f note='$pad'"
}

@test "reads and unrelated commands pass" {
  pr "$RED"
  ok "gh api 'repos/o/r/pulls?state=open'"
  ok "gh api graphql -f query='{ viewer { login } }'"
  ok "gh pr view 1"
  ok "git merge main"
  ok "echo 'gh pr merge 1'"
}
