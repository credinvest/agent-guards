#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
load helpers

H=block-prod-flag-write.sh
P=https://us.posthog.com/api/projects
no() { expect block "$H" "$(bash_call "$1")"; }
ok() { expect allow "$H" "$(bash_call "$1")"; }
setup() { export AGENT_GUARDS_PROD_POSTHOG_PROJECT=1000; }

@test "writes to a production flag are blocked, whatever the client" {
  no "curl -s -X PATCH $P/1000/feature_flags/1/ -d '{\"active\":true}'"
  no "curl -s $P/1000/feature_flags/ --json '{\"key\":\"x\"}'"
  no "curl -sXpatch $P/1000/feature_flags/1/"
  no "wget --method=PATCH --body-data='{}' $P/1000/feature_flags/1/"
  no "http $P/1000/feature_flags/1/ active:=true"
  no "python3 -c 'import requests; requests.request(\"PATCH\", \"$P/1000/feature_flags/1/\")'"
  no "curl -X PATCH $P/1000/feature%5Fflags/1/ -d '{}'"
  no "curl -X POST $P/1000/experiments/7/launch"
}

@test "a project that is not named literally counts as production" {
  no "curl -X POST \"$P/\$PROJECT/feature_flags/\" -d @flag.json"
}

@test "without the setting, a write to any project is blocked" {
  unset AGENT_GUARDS_PROD_POSTHOG_PROJECT
  no "curl -X PATCH $P/2000/feature_flags/1/ -d '{}'"
  ok "curl -s $P/2000/feature_flags/"
}

@test "reads and writes to another project pass" {
  ok "curl -s '$P/1000/feature_flags/?search=chat'"
  ok "curl -s -X PATCH $P/2000/feature_flags/1/ -d '{}'"
  ok "git status"
}

@test "MCP tools that write a flag are blocked, and reads pass" {
  expect block "$H" "$(mcp_call mcp__posthog__update-feature-flag '{"projectId":2000,"flagKey":"x"}')"
  expect block "$H" "$(mcp_call mcp__posthog__feature-flags-destroy '{}')"
  expect block "$H" "$(mcp_call mcp__posthog__experiment-update '{"experimentId":7}')"
  expect allow "$H" "$(mcp_call mcp__posthog__feature-flag-get-all '{}')"
  expect allow "$H" "$(mcp_call mcp__other__update-thing '{}')"
}

@test "a single exec tool is read for the tool it calls" {
  local t=mcp__posthog__exec
  expect block "$H" "$(mcp_call $t '{"command":"call update-feature-flag {\"id\":1,\"active\":true}"}')"
  expect block "$H" "$(mcp_call $t '{"command":"call --format json feature-flag-enable {\"id\":1}"}')"
  expect block "$H" "$(mcp_call $t '{"command":"call -j"}')"
  expect allow "$H" "$(mcp_call $t '{"command":"call --json feature-flag-get-all {\"search\":\"new-flag-ui\"}"}')"
  expect allow "$H" "$(mcp_call $t '{"command":"info update-feature-flag"}')"
}

@test "a hook that cannot write a temp file refuses the call" {
  command -v sandbox-exec >/dev/null || skip "needs sandbox-exec (macOS)"
  [ "$(no_temp_files block-prod-flag-write.sh "$(bash_call "curl -X PATCH https://us.posthog.com/api/projects/1/feature_flags/2/ -d {}")")" = 2 ]
}
