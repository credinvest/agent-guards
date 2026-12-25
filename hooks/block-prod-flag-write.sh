#!/usr/bin/env bash
# block-prod-flag-write: a Claude Code PreToolUse hook that stops an agent from
# changing PostHog feature flags in production. Reads pass.
#
# Setting (environment variable):
#   AGENT_GUARDS_PROD_POSTHOG_PROJECT  the numeric id of your production project.
#                                      Without it, writes to every project are refused.
#
# Blocks a Bash command that sends a write (POST/PATCH/PUT/DELETE or a request
# body) to a PostHog feature flag path, unless it names a literal project id
# other than production; and every PostHog MCP tool that writes a flag, because
# those write to the session's active project, which the call does not name.
# Experiments and early access features count as flags: launching one turns its
# flag on.
#
# Reads the hook JSON on stdin. Exit 2 (stderr to the agent) blocks the call.
set -uo pipefail

PROD_PROJECT=${AGENT_GUARDS_PROD_POSTHOG_PROJECT:-}

if ! command -v jq >/dev/null 2>&1; then
  echo "block-prod-flag-write: jq is not installed, so this guard cannot read the call. Install jq (brew install jq)." >&2
  exit 2
fi

input=$(cat)
# The checks below read here-strings, which bash may keep in a temp file. If it cannot write one
# (full disk, read-only temp folder), every check would read as "no match", so refuse instead.
if ! { : <<<"$input"; } 2>/dev/null; then
  echo "block-prod-flag-write: cannot write a temp file, so the command cannot be checked. Free some disk space or fix the temp folder." >&2
  exit 2
fi
tool=$(jq -r '.tool_name // ""' <<<"$input")

block() {
  echo "block-prod-flag-write: $1. Agents do not change production flags; ask a person to do it." >&2
  exit 2
}

case "$tool" in
  Bash)
    cmd=$(jq -r '.tool_input.command // ""' <<<"$input")
    # Also check it with every %XX escape decoded: PostHog routes feature%5Fflags as feature_flags.
    # Double every backslash first, so %b decodes only the %XX escapes: a \c already in the
    # command would otherwise stop the decoded copy before the URL.
    dec=${cmd//\\/\\\\}
    cmd+=$'\n'$(printf '%b' "${dec//%/\\x}")
    # Not a flag API call: nothing to check. An experiment launch or an early access stage change turns
    # its linked flag on, so they count as flag writes.
    grep -Eqi 'feature_flags|/experiments|early_access_feature' <<<"$cmd" || exit 0
    grep -Eqi 'posthog|/api/(projects|environments)/' <<<"$cmd" || exit 0
    write=0
    # A write method as its own upper-case word: curl -X, wget --method=, httpie, requests.request("PATCH"), fetch.
    grep -Eq -- '(^|[^[:alnum:]_])(POST|PATCH|PUT|DELETE)([^[:alnum:]_]|$)' <<<"$cmd" && write=1
    grep -Eqi -- '(-X|--request|--method)[[:space:]]*=?[[:space:]]*["'\'']?(post|patch|put|delete)' <<<"$cmd" && write=1
    # -X inside a short-option cluster (curl -sXpatch, -sX PATCH).
    grep -Eqi -- '(^|[[:space:]])-[[:alpha:]]*X[[:space:]]*["'\'']?(post|patch|put|delete)' <<<"$cmd" && write=1
    # A request body: curl -d (also unspaced, -d'{..}', or in a cluster, -sd), --data*, --json, -F; wget --post-*/--body-*.
    grep -Eq -- '(^|[[:space:]])(-d|--data[a-z-]*|--json|-F|--form|--(post|body)-(data|file))([[:space:]=]|$)|(^|[[:space:]])-d[^[:space:]]|(^|[[:space:]])-[[:alpha:]]+[dF]' <<<"$cmd" && write=1
    grep -Eqi -- '(requests|httpx)\.(post|patch|put|delete)|\.request\([[:space:]]*["'\''](post|patch|put|delete)|method[\"'\'' ]*[:=][[:space:]]*["'\''](post|patch|put|delete)' <<<"$cmd" && write=1
    # httpie/xh: a data item (key=value or key:=json) makes it a POST.
    grep -Eq -- '(^|[[:space:];&|(])(https?|xhs?)[[:space:]].*[[:space:]][[:alnum:]_][[:alnum:]_.-]*:?=([^=]|$)' <<<"$cmd" && write=1
    [ "$write" = 1 ] || exit 0
    # Every project id the command names literally; a variable or none counts as prod.
    ids=$(grep -Eo '/api/(projects|environments)/[^/[:space:]"'\'']+' <<<"$cmd" | sed -E 's#.*/##' | sort -u)
    [ -n "$ids" ] || block "a PostHog flag write whose project is not named literally"
    while read -r id; do
      [[ "$id" =~ ^[0-9]+$ ]] || block "a PostHog flag write to project '$id', which is not a literal id"
      [ -n "$PROD_PROJECT" ] || block "a PostHog flag write while AGENT_GUARDS_PROD_POSTHOG_PROJECT is not set"
      [ "$id" = "$PROD_PROJECT" ] && block "a PostHog flag write to project $PROD_PROJECT"
    done <<<"$ids"
    exit 0
    ;;
  mcp__*)
    lower=$(tr '[:upper:]' '[:lower:]' <<<"$tool")
    [[ "$lower" == *posthog* ]] || exit 0
    # Only a plain read passes without a project: a tool with a write verb, or no read verb, counts as a write.
    # Verbs are whole words of the tool's own name (after the server prefix), so "posthog" is not "post".
    write_re='(^|[-_])(create|update|delete|patch|edit|toggle|enable|disable|rollout|destroy|remove|set|partial|schedule|put|post|archive|restore|copy|launch)([-_]|$)'
    read_re='(^|[-_])(get|list|retrieve|search|evaluate|read|view|fetch|definition|all)([-_]|$)'
    # is_flag_write <name> <verbs>: <name> is about a flag, and <verbs> is not a plain read.
    is_flag_write() {
      [[ "$1" =~ flag|experiment|early.access ]] || return 1
      if ! [[ "$2" =~ $write_re ]] && [[ "$2" =~ $read_re ]]; then return 1; fi
      return 0
    }
    action="${lower##*__}"
    writes=0
    if [ "$action" = exec ]; then
      # The claude.ai PostHog connector has one tool, exec, that runs `call [options] <tool> <json>`:
      # the PostHog tool it calls is the action (help, info, search, learn and schema pass).
      # Fail closed: every word of a call line before its JSON argument is checked (options come in many
      # shapes: --json=true, -j, --opt value), and a call line with no word besides options counts as a write.
      # Words inside the JSON (a key such as new-flag-ui, "flagKey") are arguments, not tool names.
      while read -r inner; do
        [ -n "$inner" ] || continue
        if [ "$inner" = "?" ]; then writes=1; continue; fi
        is_flag_write "$inner" "$inner" && writes=1
      done < <(jq -r '.tool_input.command // ""' <<<"$input" | tr '[:upper:]' '[:lower:]' |
        sed -nE 's/^[[:space:]]*call([[:space:]]+(.*))?$/\2/p;' | tr -d '\r' | sed -E 's/\{.*$//' |
        awk '{ n = 0; for (i = 1; i <= NF; i++) if ($i !~ /^-/) { print $i; n++ } if (n == 0) print "?" }')
    else
      is_flag_write "$lower" "$action" && writes=1
    fi
    [ "$writes" = 1 ] || exit 0
    # The PostHog MCP writes to the session's active project, not to an input
    # argument, so nothing in the call proves the write misses production.
    block "$tool writes a PostHog flag in the session's active project"
    ;;
esac
exit 0
