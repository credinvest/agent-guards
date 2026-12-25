# Shared helpers. Every secret, project and path in these tests is made up.
HOOKS="$BATS_TEST_DIRNAME/../hooks"

# bash_call <command> [cwd]: the hook input of a Bash tool call.
bash_call() { jq -cn --arg c "$1" --arg d "${2:-}" '{tool_name:"Bash",tool_input:{command:$c}} + (if $d == "" then {} else {cwd:$d} end)'; }
# mcp_call <tool> <input json>: the hook input of an MCP tool call.
mcp_call() { jq -cn --arg t "$1" --argjson i "$2" '{tool_name:$t,tool_input:$i}'; }

# no_temp_files <hook> <hook input>: the hook's exit code when it can write no file at all (macOS only).
no_temp_files() {
  local rc=0
  printf '%s' "$2" | sandbox-exec -p '(version 1)(allow default)(deny file-write*)(allow file-write* (subpath "/dev"))' \
    /bin/bash "$HOOKS/$1" >/dev/null 2>&1 || rc=$?
  echo "$rc"
}

# expect <block|allow> <hook> <hook input>: runs the hook and names the call when the answer is wrong.
expect() {
  local rc=0 got
  printf '%s' "$3" | "$HOOKS/$2" >/dev/null 2>&1 || rc=$?
  case "$rc" in 0) got=allow ;; 2) got=block ;; *) got="error $rc" ;; esac
  [ "$got" = "$1" ] || { echo "expected $1, got $got: $3" >&2; return 1; }
}
