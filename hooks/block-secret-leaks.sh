#!/usr/bin/env bash
# block-secret-leaks: a Claude Code PreToolUse hook that refuses tool calls whose
# output would put a secret value in the transcript. It checks the shape of the
# call, not its output, so the value is never printed in the first place.
#   - a secret fetch (gcloud, aws, vault, op, kubectl, macOS security, .env) run
#     with an interpreter that reads its program from stdin
#   - a secret fetch run bare, so the value prints (not captured, piped or saved)
#   - any command naming AGENT_GUARDS_PROTECTED_DIR except ls without -R, test or mkdir
#   - gcloud run describe / list with an output format that includes env values
#   - a browser MCP tool that returns request headers (cookies and tokens)
#
# Settings (environment variables, both optional):
#   AGENT_GUARDS_PROTECTED_DIR  a folder under your home folder that holds
#                               credentials, for example ~/.config/myapp
#   AGENT_GUARDS_AUTH_ORIGINS   an extended regular expression; when set, request
#                               headers are refused only for matching URLs
#
# Reads the hook JSON on stdin. Exit 2 (stderr to the agent) blocks the call.
set -uo pipefail

if ! command -v jq >/dev/null 2>&1; then
  echo "block-secret-leaks: jq is not installed, so this guard cannot read the call. Install jq (brew install jq)." >&2
  exit 2
fi

input=$(cat)
# The checks below read here-strings, which bash may keep in a temp file. If it cannot write one
# (full disk, read-only temp folder), every check would read as "no match", so refuse instead.
if ! { : <<<"$input"; } 2>/dev/null; then
  echo "block-secret-leaks: cannot write a temp file, so the command cannot be checked. Free some disk space or fix the temp folder." >&2
  exit 2
fi
tool=$(jq -r '.tool_name // ""' <<<"$input")

block() {
  echo "block-secret-leaks: $1. This shape prints secret values into the transcript. Use the value without printing it (pass it by name to the tool that needs it), or ask a person." >&2
  exit 2
}

# Words may be split by spaces, quotes or commas: a subprocess argv list in a heredoc counts.
S='[[:space:]"'\'',]+'
# Any gcloud tokens (global flags like --project p, beta, alpha) may come before the subcommand.
SECRET_FETCH="gcloud(${S}[^[:space:]\"',|;&]+)*${S}secrets${S}versions${S}access|security${S}find-(generic|internet)-password|(^|[^[:alnum:]_-])op${S}(read|item${S}get)|vault${S}(kv${S})?(get|read)|aws${S}secretsmanager${S}get-secret-value|kubectl${S}get${S}secrets?|(^|[[:space:]/])\\.env(\\.[[:alnum:]_.-]+)?([[:space:]\"';|)]|\$)"
INTERP='(python[0-9.]*|node|deno|bun|ruby|perl|bash|sh|zsh)'
# Options (-u, --input-type=x, -) and /dev/stdin may follow the interpreter; a program file or -c does not read stdin.
OPTS='([[:space:]]+(-[^[:space:]|;&)<]*|/dev/stdin|/dev/fd/0|/proc/self/fd/0))*'
# Once the program is read from stdin (-, bash -s, /dev/stdin), any arguments may follow it.
STDIN_ARG='[[:space:]]+(-|-s|/dev/stdin|/dev/fd/0|/proc/self/fd/0)([[:space:]]|$)'
STDIN_PROGRAM="\\|[[:space:]]*${INTERP}${OPTS}([[:space:]]*(\$|[|;&)])|${STDIN_ARG})|(^|[[:space:];&|(])${INTERP}${OPTS}([[:space:]]*|${STDIN_ARG}[^;&|]*)<<"
# A fetch that writes the value to stdout (security -g writes it to stderr): run bare, its output lands in the transcript.
PRINT_FETCH="gcloud(${S}[^[:space:]\"',|;&]+)*${S}secrets${S}versions${S}access|(^|[^[:alnum:]_-])op${S}read|(^|[^[:alnum:]_-])op${S}item${S}get([[:space:]]+[^;&|[:space:]]+)*[[:space:]]+--(reveal|fields|format)|aws${S}secretsmanager${S}get-secret-value|vault${S}(kv${S})?(get|read)|security${S}find-(generic|internet)-password([[:space:]]+[^;&|[:space:]]+)*[[:space:]]+-[[:alpha:]]*[wg]"
# The only commands that may name the protected folder: ls without -R, test or [ with one -x operator, mkdir (names, not contents).
PROTECTED_SAFE='^[[:space:]]*(ls([[:space:]]+-[[:alnum:]]*)*|(test|\[)([[:space:]]+-[[:alpha:]])?|mkdir([[:space:]]+-p)?)[[:space:]]+[^-;&|<>$`({][^;&|<>$`({]*$'

# A pattern for the folder's name would miss spellings (a glob in each path part, a cd into
# half of it), so the hook reads each word as the path the shell would make of it and compares
# that, one path part at a time, with the real folder. Nothing in the command is expanded or run.
PROTECTED_DIR=${AGENT_GUARDS_PROTECTED_DIR:-}
# shellcheck disable=SC2088 # a literal ~ in the setting, filled in by hand
[[ $PROTECTED_DIR == '~/'* ]] && PROTECTED_DIR=$HOME/${PROTECTED_DIR#\~/}
PROTECTED_DIR=${PROTECTED_DIR%/}
if [ -n "$PROTECTED_DIR" ] && [[ $PROTECTED_DIR != "${HOME%/}"/?* ]]; then
  echo "block-secret-leaks: AGENT_GUARDS_PROTECTED_DIR must be a folder inside your home folder. Fix the setting." >&2
  exit 2
fi
PROTECTED_REAL=$(cd -P "$PROTECTED_DIR" 2>/dev/null && pwd -P) || PROTECTED_REAL=$PROTECTED_DIR
HOME_REAL=$(cd -P "$HOME" 2>/dev/null && pwd -P) || HOME_REAL=$HOME

# split_path <path>: sets PARTS to the path's parts, without empty ones and ".", ".." dropping the part before it.
# Plain parameter expansion, no subshell or here-string: it runs once per word of the command.
split_path() {
  local rest=$1/ s
  PARTS=()
  while [ -n "$rest" ]; do
    s=${rest%%/*}
    rest=${rest#*/}
    case "$s" in
      '' | .) ;;
      ..) [ "${#PARTS[@]}" -eq 0 ] || PARTS=("${PARTS[@]:0:${#PARTS[@]}-1}") ;;
      *) PARTS+=("$s") ;;
    esac
  done
}
split_path "$HOME"; HOME_N=${#PARTS[@]}
split_path "$HOME_REAL"; HOME_REAL_N=${#PARTS[@]}
split_path "$PROTECTED_DIR"; DIR_PARTS=(${PARTS[@]+"${PARTS[@]}"})
split_path "$PROTECTED_REAL"; REAL_PARTS=(${PARTS[@]+"${PARTS[@]}"})

# A reader that walks a folder tree (find -exec, tar, grep -r, cp -r, rsync, zip, rg): started at home
# it reads the protected files without naming any part of their path.
RECURSIVE_READER='(^|[^[:alnum:]_.-])(tar|zip|rsync|cpio|rg|ag)([[:space:]]|$)|(^|[^[:alnum:]_.-])[ef]?grep([[:space:]]+[^;&|[:space:]]+)*[[:space:]]+(-[[:alpha:]]*[rR]|--recursive|--directories=recurse)|(^|[^[:alnum:]_.-])cp([[:space:]]+[^;&|[:space:]]+)*[[:space:]]+(-[[:alpha:]]*[rRa]|--recursive|--archive)|(^|[^[:alnum:]_.-])find[[:space:]].*(-exec|-ok|xargs)'
RECURSIVE=0

# glob_names <home part count> <folder parts...>: succeeds when PARTS (a path or glob, split) could be the folder
# or anything in it, or, under a recursive reader, home or a folder between home and it. Call with nocasematch on
# (the macOS file system ignores case).
glob_names() {
  local home_n=$1 n i
  shift
  local -a want=("$@")
  n=${#want[@]}
  if [ "${#PARTS[@]}" -lt "$n" ]; then
    # Known limit: a folder above home (find / -exec cat) is not counted, so a tree walk of / or /Users passes.
    [ "$RECURSIVE" = 1 ] && [ "${#PARTS[@]}" -ge "$home_n" ] || return 1
    n=${#PARTS[@]}
  fi
  for ((i = 0; i < n; i++)); do
    # shellcheck disable=SC2053 # the right side is the command's glob, matched as a pattern on purpose
    [[ ${want[i]} == ${PARTS[i]} ]] || return 1
  done
  return 0
}

# path_names_protected <absolute path or glob>: glob_names against the folder as spelled and as resolved, and, for a
# path that exists, the same for where its symlinks lead.
path_names_protected() {
  local real
  split_path "$1"
  glob_names "$HOME_N" "${DIR_PARTS[@]}" && return 0
  glob_names "$HOME_REAL_N" "${REAL_PARTS[@]}" && return 0
  [[ $1 == *[*?[]* ]] && return 1
  [ -e "$1" ] || return 1
  real=$(cd -P "$(dirname -- "$1")" 2>/dev/null && printf '%s/%s' "$(pwd -P)" "$(basename -- "$1")") || return 1
  split_path "$real"
  glob_names "$HOME_N" "${DIR_PARTS[@]}" || glob_names "$HOME_REAL_N" "${REAL_PARTS[@]}"
}

# words_name_protected <command> <working folder>: succeeds when a word of the command, read as a path, names the
# folder or a file in it. Each distinct word is checked once, and a plain word (no / ~ . or glob) only when a
# base folder may already be beside the folder or in it, so a long heredoc stays fast (a timed-out hook allows the call). Quotes and backslashes are dropped; ~, $HOME, ${HOME} and simple VAR=value
# assignments are filled in; a {a,b} brace becomes *; a relative word is read from the working folder, from
# every cd / pushd target, and from home when the command has a cd (a tree walk of home itself only after a bare cd).
words_name_protected() {
  local text=$1 w prev='' base assign name cd_home=0 home_walk=0 b
  local -a words bases=("$2")
  # Only a bare cd / pushd (no target) really goes home, so only then may a tree walk count home itself.
  [[ $text =~ (^|[[:space:]\;\&\|\(])(cd|pushd)[[:space:]]*($|[\;\&\|\)]) ]] && home_walk=1
  text=${text//[\"\'\\]/}
  text=${text//\$\{HOME\}/$HOME}
  text=${text//\$HOME/$HOME}
  while IFS= read -r assign; do
    name=${assign%%=*}
    [[ -n $name && $name != HOME ]] || continue
    text=${text//\$\{$name\}/${assign#*=}}
    text=${text//\$$name/${assign#*=}}
  done < <(grep -Eo '[A-Za-z_][A-Za-z0-9_]*=[^[:space:];&|()<>]+' <<<"$text")
  text=$(sed -E 's/\{[^{}]*\}/*/g' <<<"$text" | tr ';&|()<>=`$,\n' '           ')
  read -ra words <<<"$text"
  [ "${#words[@]}" -gt 0 ] || return 1
  for w in "${words[@]}"; do
    # shellcheck disable=SC2088 # a literal ~ in the command's text, filled in by hand
    [[ $w == '~' || $w == '~/'* ]] && w=$HOME${w#\~}
    if [[ $prev == cd || $prev == pushd ]] && [[ $w != -* ]]; then
      if [[ $w == /* ]]; then bases+=("$w"); else bases+=("$2/$w"); fi
    fi
    [[ $w == cd || $w == pushd ]] && cd_home=1
    prev=$w
  done
  local plain=0
  [[ $RECURSIVE == 1 && $cd_home == 1 && $home_walk == 1 ]] && plain=1
  for base in "${bases[@]}"; do
    [[ $base == *[*?[]* || $base == "${PROTECTED_DIR%/*}"* || $base == "${PROTECTED_REAL%/*}"* ]] && plain=1
    # A tree walk from home or a folder above it can name home's path as a plain word (cd /Users && tar cf - alice).
    split_path "$base"; printf -v b '/%s' "${PARTS[@]}"
    [[ $RECURSIVE == 1 && ($PROTECTED_DIR == "$b"/* || $PROTECTED_REAL == "$b"/*) ]] && plain=1
  done
  IFS=$'\n' read -d '' -ra words < <(printf '%s\n' "${words[@]}" | sort -u)
  for w in "${words[@]}"; do
    [[ $w == -* ]] && continue
    [[ $plain == 1 || $w == *[/~.*?[]* ]] || continue
    # shellcheck disable=SC2088
    [[ $w == '~' || $w == '~/'* ]] && w=$HOME${w#\~}
    if [[ $w == /* ]]; then
      path_names_protected "$w" && return 0
    else
      for base in "${bases[@]}"; do
        path_names_protected "$base/$w" && return 0
      done
      # A cd to an unknown target may still land under home; read the word from there, but a word that is home
      # itself (.) counts only after a bare cd, so cd src && grep -r foo . passes.
      if [ "$cd_home" = 1 ]; then
        split_path "$HOME/$w"
        if [ "$home_walk" = 1 ] || [ "${#PARTS[@]}" -gt "$HOME_N" ]; then
          path_names_protected "$HOME/$w" && return 0
        fi
      fi
    fi
  done
  return 1
}

# Leaf fields a describe projection may print: none holds an env value.
SAFE_LEAVES=' name image url uid generation region latestReadyRevisionName latestCreatedRevisionName serviceAccountName timeoutSeconds containerConcurrency observedGeneration creationTimestamp percent revisionName tag status type reason message lastTransitionTime '

# sink_prints <text after a fetch>: succeeds unless the output goes through a pipe into a command known to use it
# without printing it, or (with no pipe) into a file (> or --out-file). Any other pipe target (an interpreter, a
# subshell, tee, nl, env cat) counts as printing, whatever a later > does with its stdout: it can write to stderr.
# A redirect to /dev/* (but /dev/null), /proc/*, a process substitution or a quoted target (blanked before this)
# counts as printing: /dev/stderr, /dev/tty and /proc/self/fd/2 land in the transcript.
# Known limit: a $variable target is taken as a file; security -g writes to stderr, which > does not move.
sink_prints() {
  local after=$1 next op target
  if [[ $after != *'|'* ]]; then
    target=$(grep -Eo -- '(>>?|--out-file[= ]+)[[:space:]]*[^[:space:];&]*' <<<"$after" | tail -n 1 | sed -E 's/^(>>?|--out-file[= ]+)[[:space:]]*//')
    [ -n "$target" ] || return 0
    [[ $target == /dev/null ]] && return 1
    [[ $target == /dev/* || $target == /proc/* || $target == [\(\>\&]* ]] && return 0
    return 1
  fi
  next=${after#*|}
  next=${next#&}
  next=${next%%|*}
  next=${next#"${next%%[![:space:]]*}"}
  op=${next%%[[:space:]]*}
  case "${op##*/}" in
    wc | pbcopy | shasum | sha*sum | md5sum | md5) return 1 ;;
    gh) [[ $next =~ --with-token|secret[[:space:]]+set ]] && return 1 ;;
    docker | podman | helm) [[ $next == *--password-stdin* ]] && return 1 ;;
    gcloud) [[ $next =~ --data-file[=[:space:]]+-([[:space:]]|$) ]] && return 1 ;;
    # A word after -e / -f / --regexp / --file / -- is a pattern, not a flag (grep -e -q prints), so any of them fails closed.
    grep | egrep | fgrep) [[ $next =~ [[:space:]](-[[:alpha:]]*[ef][[:alpha:]]*|--regexp|--file|--)([[:space:]=]|$) ]] && return 0
      [[ $next =~ [[:space:]](-[[:alpha:]]*[qcl][[:alpha:]]*|--quiet|--silent|--count|--files-with-matches)([[:space:]]|$) ]] && return 1 ;;
  esac
  return 0
}

HEREDOC_OP='(^|[^<])<<-?[[:space:]]*['"'"'"]?([A-Za-z_][A-Za-z0-9_]*)'
# shellcheck disable=SC2016 # $( and backticks are matched as text on purpose
SUB_RE='\$\(([^()]*)\)' BACKTICK_RE='`([^`]*)`'
PRINT_CMD='(^|[[:space:]|(])(echo|printf|print)([[:space:]]|$)'
# Commands that print a file they read, and interpreters (python3 -m json.tool < file).
# Known limit: only these names; any other command that reads the file is taken as keeping it.
READER='(^|[[:space:]|(])(cat|bat|head|tail|less|more|nl|tac|rev|xxd|od|hexdump|base64|strings|jq|awk|sed|cut|tr|sort|uniq|diff|grep|rg|column|fold|paste|python[0-9.]*|node|deno|bun|ruby|perl)([[:space:]]|$)'

# fetch_prints <command>: succeeds when a secret fetch in it writes the value to the transcript. A fetch is safe when
# its output goes into a variable (VAR=$(...)), into a command's argument (curl -H "...$(...)"), or a sink that does
# not print (sink_prints).
# Known limit: bash -c "fetch", eval and a function body are not read.
fetch_prints() {
  local c='' line seg sub delim='' bare
  # A heredoc body is text, not commands: skip its lines up to the terminator (an unclosed one to the end), then
  # read on. A terminator that closes a $( on the same line (EOF)) keeps the rest of that line.
  while IFS= read -r line; do
    if [ -n "$delim" ]; then
      bare=${line#"${line%%[!$'\t']*}"}
      if [[ $bare == "$delim" ]]; then
        delim=''
      elif [[ $bare == "$delim)"* ]]; then
        c+=${bare#"$delim"}$'\n'
        delim=''
      fi
      continue
    fi
    c+=$line$'\n'
    [[ $line =~ $HEREDOC_OP ]] && delim=${BASH_REMATCH[2]}
  done <<<"$1"
  # No terminator: the << may have been quoted text (echo "x <<EOF"), so read the whole command.
  [ -z "$delim" ] || c=$1
  # Innermost $(...) and backtick groups first: a group holding a fetch becomes FETCHSUB, any other is dropped.
  while [[ $c =~ $SUB_RE || $c =~ $BACKTICK_RE ]]; do
    sub=''
    grep -Eq "$PRINT_FETCH" <<<"${BASH_REMATCH[1]}" && sub=' FETCHSUB '
    c=${c/"${BASH_REMATCH[0]}"/$sub}
  done
  # A variable that holds a fetch is the fetch: X=$(fetch); echo "$X" prints it.
  # Y=$X copies it, so repeat until no new name turns up.
  local name names='' prev=x
  while [ "$names" != "$prev" ]; do
    prev=$names
    names=$(grep -Eo '[A-Za-z_][A-Za-z0-9_]*=[[:space:]"]*FETCHSUB' <<<"$c" | sed -E 's/=.*//' | sort -u)
    for name in $names; do
      c=$(sed -E 's/\$('"$name"'|\{'"$name"'[^}]*\})([^A-Za-z0-9_]|$)/ FETCHSUB \2/g' <<<"$c")
    done
  done
  # Quoted text is an argument, not a command (a commit message may name a fetch); a double-quoted FETCHSUB stays.
  c=$(sed -E 's/"[^"]*FETCHSUB[^"]*"/ FETCHSUB /g; s/"[^"]*"|'"'"'[^'"'"']*'"'"'/ /g' <<<"$c")
  # A capture into a variable is safe. stderr redirects do not move stdout; &> does.
  c=$(sed -E 's/[A-Za-z_][A-Za-z0-9_]*=[[:space:]]*FETCHSUB//g; s/&>/>/g; s/[0-9]*>&[0-9]//g; s/2>[[:space:]]*[^[:space:];&|]+//g' <<<"$c")
  c=${c//&&/$'\n'} c=${c//||/$'\n'} c=${c//;/$'\n'} c=${c//&/$'\n'}
  local files=() f
  while IFS= read -r seg; do
    # A substitution printed by echo / printf, unless that output goes to a sink that does not print.
    [[ $seg == *FETCHSUB* && $seg =~ $PRINT_CMD ]] && sink_prints "${seg##*FETCHSUB}" && return 0
    # A file a fetch was saved to, read back by a printing reader later in the command.
    for f in ${files[@]+"${files[@]}"}; do
      [[ $seg =~ $READER && " $seg " == *[[:space:]\<]"$f"[[:space:]]* ]] && return 0
    done
    [[ $seg =~ $PRINT_FETCH ]] || continue
    sink_prints "${seg#*"${BASH_REMATCH[0]}"}" && return 0
    f=$(grep -Eo -- '(>>?|--out-file[= ]+)[[:space:]]*[^[:space:];&|]+' <<<"$seg" | tail -n 1 | sed -E 's/^(>>?|--out-file[= ]+)[[:space:]]*//')
    [[ -n $f && $f != /dev/null ]] && files+=("$f")
  done <<<"$c"
  return 1
}

# describe_format_problem <segment>: prints why its --format is unsafe and succeeds, or fails when it is safe.
describe_format_problem() {
  local fmts fmt inner field leaf
  fmts=$(grep -Eo -- '--format[= ]+("[^"]*"|'\''[^'\'']*'\''|[^[:space:]]+)' <<<"$1" | sed -E 's/^--format[= ]+//; s/^["'\'']//; s/["'\'']$//')
  # gcloud uses the last --format, so a second one could replace a safe first one.
  [ "$(grep -c . <<<"$fmts")" -le 1 ] || { echo "gcloud run with more than one --format (gcloud uses the last)"; return 0; }
  grep -Eqi -- '--flatten[= ]+[^[:space:]]*env' <<<"$1" && { echo "gcloud run with a --flatten over env values"; return 0; }
  fmt=$fmts
  [ -n "$fmt" ] || { echo "gcloud run describe with no --format (it prints every env value)"; return 0; }
  grep -Eqi 'env' <<<"$fmt" && { echo "gcloud run describe with a --format that keeps env values"; return 0; }
  grep -Eq '^(value|get|table|csv)\(.*\)$' <<<"$fmt" || { echo "gcloud run describe with --format that is not a value()/table() projection"; return 0; }
  inner=$(sed -E 's/^[a-z]+\((.*)\)$/\1/' <<<"$fmt")
  while IFS= read -r field; do
    # Drop a column label or option (":label=x"), then keep the last path segment without [N].
    leaf=$(sed -E 's/:.*$//; s/\[[^]]*\]//g; s/^.*\.//; s/[[:space:]]//g' <<<"$field")
    [ -n "$leaf" ] || continue
    [[ "$SAFE_LEAVES" == *" $leaf "* ]] || { echo "gcloud run describe projecting '$leaf', which may hold env values (allowed leaves:$SAFE_LEAVES)"; return 0; }
  done < <(tr ',' '\n' <<<"$inner")
  return 1
}

case "$tool" in
  Bash)
    cmd=$(jq -r '.tool_input.command // ""' <<<"$input")
    # Join backslash-newline continuations, so a command split over lines is checked as one.
    cmd=${cmd//$'\\\n'/ }
    if grep -Eq "$SECRET_FETCH" <<<"$cmd" && grep -Eq "$STDIN_PROGRAM" <<<"$cmd"; then
      block "a secret fetch run by an interpreter that reads its program from stdin"
    fi
    if grep -Eq "$PRINT_FETCH" <<<"$cmd" && fetch_prints "$cmd"; then
      block "a secret fetch that prints the value (capture it with VAR=\$(...), pipe it to the tool that needs it, or use --out-file)"
    fi
    # Matched on the whole command as one line, so a safe first line cannot clear a later one.
    flat=$(printf '%s' "$cmd" | tr '\n' ';')
    if [ -n "$PROTECTED_DIR" ]; then
      # An empty quote pair ("" or '') splits a word without changing it, so drop them first.
      named=$(sed -E 's#""|'\'''\''##g' <<<"$flat")
      # $HOME is a fixed path, so the safe ls/test/mkdir form may spell it $HOME, ${HOME} or "$HOME".
      safe=$(sed -E 's#"\$HOME"|"\$\{HOME\}"|\$\{HOME\}|\$HOME([^[:alnum:]_]|$)#~\1#g' <<<"$flat")
      grep -Eq "$RECURSIVE_READER" <<<"$named" && RECURSIVE=1
      workdir=$(jq -r '.cwd // ""' <<<"$input")
      [ -n "$workdir" ] || workdir=$PWD
      if (shopt -s nocasematch; words_name_protected "$named" "$workdir") \
        && ! { grep -Eq "$PROTECTED_SAFE" <<<"$safe" && ! grep -Eq '(^|[[:space:]])ls([[:space:]]+-[[:alnum:]]*)*[[:space:]]+-[[:alnum:]]*R' <<<"$safe"; }; then
        block "a command that can read files in $PROTECTED_DIR"
      fi
    fi
    # Every gcloud run describe or list in the command (split on ; && || | and newlines) needs a safe projection.
    # Any tokens (global flags, beta, alpha) may sit between gcloud and run.
    RUN_CMD='gcloud([[:space:]]+[^[:space:]]+)*[[:space:]]+run[[:space:]]+(services|jobs|revisions|executions|jobs[[:space:]]+executions)[[:space:]]+'
    while IFS= read -r seg; do
      # --log-http prints every response body, env values included, whatever --format says.
      if grep -Eq "${RUN_CMD}" <<<"$seg" && grep -Eq -- '--log-http' <<<"$seg"; then
        block "gcloud run with --log-http (it prints the full response, env values included)"
      elif grep -Eq "${RUN_CMD}describe" <<<"$seg"; then
        describe_problem=$(describe_format_problem "$seg") && block "$describe_problem"
      elif grep -Eq "${RUN_CMD}list" <<<"$seg" && grep -Eq -- '--format' <<<"$seg"; then
        # list's default table prints no env; only a --format can.
        describe_problem=$(describe_format_problem "$seg") && block "list: $describe_problem"
      fi
    done < <(sed -E 's/(\|\||&&|;|\|)/\n/g' <<<"$cmd")
    exit 0
    ;;
  mcp__*)
    lower=$(tr '[:upper:]' '[:lower:]' <<<"$tool")
    [[ "$lower" == *browser_network_request* ]] || exit 0
    # Any truthy input key that names headers asks for them.
    wants=$(jq -r '[.tool_input // {} | to_entries[] | select((.key | test("header"; "i")) and .value != false and .value != null and .value != "")] | length' <<<"$input")
    [ "$wants" -gt 0 ] || exit 0
    # Only a URL or origin names where the request went (a filter does not).
    url=$(jq -r '.tool_input | (.url // .origin // "") | tostring' <<<"$input")
    # No URL named, or no list of origins set: treat the page as signed in.
    if [ -z "$url" ] || [ -z "${AGENT_GUARDS_AUTH_ORIGINS:-}" ] || grep -Eqi -- "$AGENT_GUARDS_AUTH_ORIGINS" <<<"$url"; then
      block "$tool with request headers (cookies and tokens)"
    fi
    exit 0
    ;;
esac
exit 0
