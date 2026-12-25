#!/usr/bin/env bash
# block-red-merge: a Claude Code PreToolUse hook (matcher Bash) that refuses
# `gh pr merge` while the pull request has failing or pending checks, and
# refuses merges through the GitHub API that would skip that test.
#
# Settings (environment variables, both optional; comma-separated label names):
#   AGENT_GUARDS_HOLD_LABELS   never merge a PR with one of these
#                              (default: do-not-merge,hold)
#   AGENT_GUARDS_CLEAR_LABELS  merge a PR with one of these whatever its checks
#                              say (default: none)
#
# Claude Code pipes the hook JSON on stdin. For each `gh pr merge` in
# tool_input.command (also inside `cd x && ...` chains) the hook runs
#   gh pr view [<selector>] [-R <repo>] --json labels,statusCheckRollup,url
# in the folder the merge would run in (the session's cwd plus any earlier
# `cd`/`pushd` in the command) and decides:
#   - a hold label                                -> block
#   - a clear label                               -> allow
#   - any red check (failure, error, cancelled, timed out, action required)
#                                                 -> block
#   - any pending check, unless --auto            -> block (--auto waits for them)
#   - otherwise                                   -> allow
# A blocked call exits 2 with the reason on stderr, which Claude Code shows the
# model instead of running the command. When the checks cannot be read (gh
# missing, not signed in, offline) the merge is blocked too: an unknown state
# is not green. Commands without `gh pr merge` exit 0 at once, without calling
# gh. A merge without -R or a PR URL whose folder cannot be worked out (`cd $X`,
# `cd -`, a folder that does not exist, a `( ... )` subshell, `popd`, a
# `cd` in a pipe or in the background, a GH_REPO=/GH_HOST= setting) is blocked
# too. The hook never prints
# environment values.

set -uo pipefail

payload=$(cat)

# Loose fast path on the raw JSON (`gh pr  merge`, `\t` escapes, and anything
# that may hide an API call: `api`, `eval`, `-c`, `xargs`, any `$` or backtick
# (a hidden command name), `curl` (its -K config file can hold the URL and the
# body) and `host` (a Host header on a raw IP)); the parsers below decide
# whether it really is a merge. Every word the target check below can count
# must pass this case, or that check never runs.
case "$payload" in
  *merge* | *Merge* | *[Gg][Rr][Aa][Pp][Hh][Qq][Ll]* | *api* | *API* | *eval* | *-c* | *xargs* | \
    *'$'* | *'`'* | *[Cc][Uu][Rr][Ll]* | *[Hh][Oo][Ss][Tt]*) ;;
  *) exit 0 ;;
esac

block() {
  printf 'block-red-merge: %s\n' "$1" >&2
  exit 2
}

command -v jq >/dev/null 2>&1 || block "jq is not installed, so the PR's checks cannot be read; not merging. Install jq (brew install jq), then retry."
command -v python3 >/dev/null 2>&1 || block "python3 is not installed, so the command cannot be parsed; not merging."

cmd=$(printf '%s' "$payload" | jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
[ -n "$cmd" ] || exit 0
cwd=$(printf '%s' "$payload" | jq -r '.cwd // empty' 2>/dev/null || true)

# API merge checks: a merge through the API never reaches the `gh pr merge`
# checks further down.
#
# 1. Every layer of quoting is removed (`merge''PullRequest`, and the inner
#    string of `eval "..."` / `bash -c "..."`, up to 6 levels). A merge
#    mutation or the REST merge endpoint in any layer is refused.
# 2. A command that may target GraphQL (`gh api` with any endpoint that is
#    not a plain REST path, or `curl` to api.github.com in any form) is allowed
#    only when the hook can read its whole query. This is an allowlist, not a
#    list of shell tricks to refuse:
#      - one plain command: `gh api ...` or `curl -q ...` (no `;`, `&&`, `|`,
#        redirects, subshells, `eval`, `bash -c`, `xargs`, or VAR=x prefix);
#      - no shell expansion outside single quotes (`$`, backticks);
#      - only options the hook knows; for curl, `-q` first so ~/.curlrc is
#        not read;
#      - a literal `gh api` endpoint; a curl URL with no {} or [] glob
#        unless -g; no \u escape in an inline curl JSON body;
#      - each query is inline, or a file reference (`-F query=@f`,
#        `--input f`, `curl -d @f`) to a file the hook can read, with no
#        merge mutation and no `\u` escape in it.
#    Everything else is refused. Branch protection is the real
#    backstop for what a static check cannot see (for example a file that a
#    background job rewrites after the hook has read it).
read -r -d '' APICHECK <<'PY'
import os, re, shlex, sys, urllib.parse
cmd = sys.argv[1]
src = cmd.replace("\n", " ; ")

texts, todo = [src], [src]
for _ in range(6):
    nxt = []
    for t in todo:
        try:
            words = shlex.split(t, posix=True)
        except ValueError:
            continue
        for w in [" ".join(words)] + [w for w in words if any(c in w for c in " '\"\\")]:
            if w not in texts:
                texts.append(w)
                nxt.append(w)
    todo = nxt
    if not todo:
        break
for t in texts:
    print("TEXT\t" + t.replace("\t", " "))

def is_op(t):
    return t != "" and all(c in ";&|()<>" for c in t)

try:
    lex = shlex.shlex(src, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    toks = list(lex)
except ValueError:
    toks = None

GH_VALUE = {"-X", "--method", "-F", "--field", "-f", "--raw-field", "-H", "--header", "--input",
            "-q", "--jq", "-t", "--template", "--hostname", "-p", "--preview", "--cache"}
GH_FLAG = {"--paginate", "--slurp", "-i", "--include", "--silent", "--verbose"}
CURL_VALUE = {"-X", "--request", "-H", "--header", "-d", "--data", "--data-binary", "--data-raw",
              "--json", "--url"}
CURL_FLAG = {"-q", "--disable", "-g", "--globoff", "-s", "--silent", "-S", "--show-error", "-sS", "-Ss", "-f", "--fail",
             "-i", "--include", "-v", "--verbose"}

# Which commands are GraphQL calls is decided the allowlist way, on the parsed
# words of every quoting layer, not by looking for the text "graphql":
#   - `gh api <endpoint>`: anything but a plain REST path (letters, digits,
#     `_./-` and gh's `{owner}`-style placeholders) counts, so `graphq?`,
#     `[g]raphql`, `graph{q..q}l`, `"$EP"` and `graph%71l` all do;
#     A literal query string after the path is fine (`pulls?state=open`). It
#     must hold `=`, so an unquoted `graphq?` (a shell glob that can expand to
#     `graphql`) still counts: whatever a glob expands it to keeps the `=`,
#     and gh treats only the exact endpoint `graphql` as GraphQL;
#   - `curl`: any URL whose host is api.github.com in any form (port, case,
#     trailing dot, user@) or is hidden (`$`, globs, unparsable), and any
#     curl with -K/--config, whose file can hold the URL and the body;
#   - any command with a `Host: api.github.com` header word (a raw IP URL);
#   - any other command, whatever runs it: a word naming api.github.com (so a
#     hidden command name such as `X=curl; $X ...`, `"$(which curl)" ...` or
#     `$(echo curl) ...` still counts), or a `://` URL whose host is hidden;
#   - a hidden command name, also behind env/command/xargs and the like, with
#     any expanded, URL, graphql or -K/--config word after it.
# Known limit: a raw IP for api.github.com or another HTTP client is not seen;
# branch protection is the backstop.
QS = r"(?:\?[A-Za-z0-9_.%,-]*=[A-Za-z0-9_.=&%,-]*)?"
REST = re.compile(r"(?:[A-Za-z0-9_./-]|\{[A-Za-z_]+\})+" + QS)
def lex(t):
    try:
        x = shlex.shlex(t, posix=True, punctuation_chars=True)
        x.whitespace_split = True
        return list(x)
    except ValueError:
        return []
def gh_endpoint(words, i):
    j = i + 2
    while j < len(words) and words[j].startswith("-") and not is_op(words[j]):
        j += 2 if words[j] in GH_VALUE else 1
    return words[j] if j < len(words) and not is_op(words[j]) else ""
def github_host(u):
    if "://" not in u:
        u = "http://" + u
    try:
        h = urllib.parse.urlsplit(u).hostname or ""
    except ValueError:
        return True
    return h.rstrip(".") == "api.github.com" or any(c in h for c in "$`{}[]*?%")
def names_github_api(w):
    # Any word, whatever command it follows. A `://` URL counts when its host is
    # api.github.com or hidden; a bare word only when its host is literally
    # api.github.com (so `$GITHUB_TOKEN` or `git@github.com:o/r` do not).
    w = re.sub(r"^[A-Za-z_][A-Za-z0-9_]*=", "", w)  # `U=https://api.github.com/graphql`
    if "://" in w:
        return github_host(w)
    if "github" not in w.lower():
        return False
    try:
        h = urllib.parse.urlsplit("http://" + w).hostname or ""
    except ValueError:
        return False
    return h.rstrip(".") == "api.github.com"
# Value options of curl that are not URLs (so `-w '%{http_code}'` is not one).
CURL_OTHER_VALUE = {"-o", "--output", "-w", "--write-out", "-u", "--user", "-A", "--user-agent",
                    "-e", "--referer", "-b", "--cookie", "-c", "--cookie-jar", "-m", "--max-time",
                    "--connect-timeout", "--retry", "-x", "--proxy", "-F", "--form", "-T", "--upload-file",
                    "-K", "--config", "--data-urlencode", "-r", "--range", "--cacert", "--cert", "--key"}
def curl_urls(words, i):
    j = i + 1
    while j < len(words) and not is_op(words[j]):
        t = words[j]
        if t in CURL_VALUE or t in CURL_OTHER_VALUE:
            if t == "--url" and j + 1 < len(words):
                yield words[j + 1]
            j += 2
            continue
        if t.startswith("--url="):
            yield t[6:]
        elif not t.startswith("-"):
            yield t
        j += 1

def rest_of_cmd(w, i):
    out = []
    for x in w[i + 1:]:
        if is_op(x):
            break
        out.append(x)
    return out
# Commands that run the command after them (`env $X ...`, `command $X ...`).
WRAPPERS = {"env", "command", "exec", "builtin", "nice", "nohup", "time", "sudo", "doas", "xargs",
            "stdbuf", "timeout", "caffeinate", "arch"}
# Each wrapper's options, as (options that take the next word as their value,
# options that take none), from the macOS and GNU/Linux man pages. An option in
# neither set is read both ways (see hidden_cmd), so a missing entry can only
# cause a false block, never let a hidden command through.
def _opts(value, none):
    return (set(value.split()), set(none.split()))
WRAPPER_OPTS = {
    "sudo": _opts("-u -g -C -D -h -p -r -t -U -T -R --user --group --close-from --chdir --host"
                  " --prompt --role --type --other-user --command-timeout --chroot",
                  "-A -B -b -E -e -H -i -K -k -l -N -n -P -S -s -V -v --askpass --bell --background"
                  " --preserve-env --edit --set-home --login --remove-timestamp --reset-timestamp"
                  " --list --non-interactive --preserve-groups --stdin --shell --version --validate"),
    "doas": _opts("-u -C", "-L -n -s"),
    "env": _opts("-u -C -S -P --unset --chdir --split-string",
                 "-i -0 -v --ignore-environment --null --debug"),
    "command": _opts("", "-p -v -V"),
    "builtin": _opts("", ""),
    "exec": _opts("-a", "-c -l"),
    "nice": _opts("-n --adjustment", " ".join("-%d" % d for d in range(10))),
    "nohup": _opts("", ""),
    "time": _opts("-o -f --output --format", "-a -h -l -p -q -v --append --portability --quiet --verbose"),
    "xargs": _opts("-I -L -P -d -a -s -n -E -J -R -S --replace --max-lines --max-procs --delimiter"
                   " --arg-file --max-chars --max-args --eof",
                   "-0 -o -p -r -t -x --null --open-tty --interactive --no-run-if-empty --verbose --exit"),
    "stdbuf": _opts("-i -o -e --input --output --error", ""),
    "timeout": _opts("-s -k --signal --kill-after", "-f -p -v --foreground --preserve-status --verbose"),
    "caffeinate": _opts("-t -w", "-d -i -m -s -u"),
    # arch's options are whole words (-arch, -x86_64), never bundles.
    "arch": _opts("-arch -d -e", "-32 -64 -c -h -i386 -x86_64 -x86_64h -arm64 -arm64e"),
}
WRAPPERS = set(WRAPPER_OPTS)
ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
DURATION = re.compile(r"[0-9.]+[smhd]?")
def opt_kind(wrapper, x):
    # "value": the next word is this option's value. "none": it takes no next
    # word (no value, or the value is inline: -ubob, --user=bob, -I{}).
    # "unknown": not in the table; the caller reads it both ways.
    value, none = WRAPPER_OPTS[wrapper]
    if x.startswith("--"):
        if "=" in x:
            return "none"
        return "value" if x in value else "none" if x in none else "unknown"
    if x in value:
        return "value"
    if x in none:
        return "none"
    if wrapper == "arch":
        return "unknown"
    # A short bundle (`-Eu bob`, `-0I {}`, `-ubob`): read letters until one
    # takes a value. As the last letter it takes the next word; otherwise the
    # rest of the bundle is its value.
    body = x[1:]
    for k, ch in enumerate(body):
        if "-" + ch in value:
            return "value" if k == len(body) - 1 else "none"
        if "-" + ch not in none:
            return "unknown"
    return "none"
def command_positions(w, start, end):
    # Every index in w[start:end] that can be a command name: the first word
    # after NAME=value words, and again after each wrapper, its options and
    # any durations. An unknown wrapper option is read both as taking a value
    # and as not taking one, so both readings' command words count.
    found, seen = set(), set()
    def at_cmd(j):
        while j < end and ASSIGN.match(w[j]):
            j += 1
        if j >= end:
            return
        found.add(j)
        b = os.path.basename(w[j])
        if b in WRAPPERS:
            opts(b, j + 1)
    def opts(wrapper, j):
        while j < end:
            if (wrapper, j) in seen:
                return
            seen.add((wrapper, j))
            x = w[j]
            if x == "--":
                j += 1
                break
            if not x.startswith("-") or x == "-":
                break
            kind = opt_kind(wrapper, x)
            if kind == "unknown":
                opts(wrapper, j + 2)
            j += 2 if kind == "value" else 1
        while j < end and DURATION.fullmatch(w[j]):
            j += 1
        at_cmd(j)
    at_cmd(start)
    return found
def hidden_cmd(w, i):
    # A command word holding $ or a backtick, at the start of a simple command
    # (after any NAME=value words, wrappers such as env/command/xargs and their
    # options or durations), whose real name the hook cannot see. A visible
    # command after a value-less flag (`sudo -E python3 $A $B`, `time -p ./run
    # $A`) or a visible command's arguments (`sudo cp $A $B`) never count.
    if not any(c in w[i] for c in "$`"):
        return False
    start = i
    while start > 0 and not is_op(w[start - 1]):
        start -= 1
    end = i
    while end < len(w) and not is_op(w[end]):
        end += 1
    return i in command_positions(w, start, end)
# curl's -K/--config reads the URL and the body from a file the hook does not
# read, so a curl command that has it (bundled too: -sK, -Kfile) counts.
CURL_CONFIG = re.compile(r"^(?:--config(?:=.*)?|-[A-Za-z]*K.*)$")
# `-H 'Host: api.github.com'` sends a request to GitHub through a raw IP.
HOST_HEADER = re.compile(r"(?i)^host\s*:\s*api\.github\.com\.?(?::\d+)?\s*$")

target = False
for t in texts:
    w = lex(t)
    for i in range(len(w)):
        b = os.path.basename(w[i])
        if b == "gh" and w[i + 1:i + 2] == ["api"]:
            ep = gh_endpoint(w, i)
            if ep and (not REST.fullmatch(ep) or "graphql" in ep.lower()):
                target = True
        elif b == "curl" and (any(github_host(u) for u in curl_urls(w, i))
                              or any(CURL_CONFIG.match(x) for x in rest_of_cmd(w, i))):
            target = True
        elif HOST_HEADER.match(w[i]):
            target = True
        elif not w[i].startswith("-") and names_github_api(w[i]):
            target = True
        elif hidden_cmd(w, i) and any("$" in x or "`" in x or "://" in x or "graphql" in x.lower()
                                      or CURL_CONFIG.match(x) for x in rest_of_cmd(w, i)):
            # `X=curl; $X ... $H.com/${G}ql` or `env $X -q -K cfg`: a hidden command with any
            # expansion, URL, graphql or config-file word counts, whatever way curl gets its body.
            target = True
if not target:
    sys.exit(0)

def refuse(why):
    print("BLOCK\trefusing a GraphQL call: " + why + " Run 'gh api graphql' (or 'curl -q') on its own with the query inline or in a readable file, or use 'gh pr merge'. Keep branch protection on as the backstop.")
    sys.exit(0)

if not toks:
    refuse("the hook cannot parse the command.")
if any(is_op(t) for t in toks):
    refuse("it is not a single command on its own (no ;, &&, |, redirects or subshells), so the hook cannot tell what runs before it.")
state, i = "n", 0
while i < len(cmd):
    c = cmd[i]
    if state == "s":
        if c == "'":
            state = "n"
    elif c == "\\":
        i += 1
    elif c in "$`":
        refuse("it uses shell expansion ($, backticks), so the hook cannot see the query.")
    elif state == "d" and c == '"':
        state = "n"
    elif state == "n" and c == "'":
        state = "s"
    elif state == "n" and c == '"':
        state = "d"
    i += 1

first = os.path.basename(toks[0])
if first == "gh" and toks[1:2] == ["api"]:
    args, VALUE, FLAG = toks[2:], GH_VALUE, GH_FLAG
elif first == "curl":
    if toks[1:2] not in (["-q"], ["--disable"]):
        refuse("curl must start with -q so that it does not read a query from ~/.curlrc.")
    args, VALUE, FLAG = toks[2:], CURL_VALUE, CURL_FLAG
else:
    refuse(f"it runs through '{toks[0]}'; only a plain 'gh api' or 'curl' command is allowed.")

refs, pos = [], []
def value(opt, v):
    if opt in ("-d", "--data", "--data-binary", "--data-raw", "--json") and not v.startswith("@") and "\\u" in v:
        refuse("its inline JSON body holds \\u escapes, which can spell a merge mutation the hook does not see.")
    if opt == "--url":
        pos.append(v)
    if opt == "--input":
        refs.append(v)
    elif opt in ("-F", "--field") and "=@" in v:
        refs.append(v.split("=@", 1)[1])
    elif opt in ("-d", "--data", "--data-binary", "--json") and v.startswith("@"):
        refs.append(v[1:])
k = 0
while k < len(args):
    t = args[k]
    if not t.startswith("-") or t == "-":
        pos.append(t)
        k += 1
        continue
    if t in FLAG:
        k += 1
        continue
    if t in VALUE:
        if k + 1 >= len(args):
            refuse(f"option {t} has no value.")
        value(t, args[k + 1])
        k += 2
        continue
    m = re.match(r"^(--[A-Za-z-]+)=(.*)$", t) or re.match(r"^(-[A-Za-z])(@.*)$", t) or re.match(r"^(--[A-Za-z-]+)(@.*)$", t)
    if m and m.group(1) in VALUE:
        value(m.group(1), m.group(2))
        k += 1
        continue
    refuse(f"option {t} is not on the hook's list of options it can read.")
if first == "gh":
    if pos and not re.fullmatch(r"(?:[A-Za-z0-9_./:-]|\{[A-Za-z_]+\})+" + QS, pos[0]):
        refuse(f"its endpoint '{pos[0]}' is not a plain literal (glob, brace or % characters).")
elif not ({"-g", "--globoff"} & set(args)) and any(c in u for u in pos for c in "{}[]"):
    refuse("its URL holds {} or [] that curl expands as a glob; add -g (--globoff) or spell the URL out.")
for r in refs:
    print(f"REF\t{r}")
PY
api=$(python3 -I -c "$APICHECK" "$cmd") || block "could not check the command for a merge through the GitHub API; not running it."
texts=$(printf '%s\n' "$api" | grep '^TEXT' | cut -f2-)
# A here-string, not a pipe: with pipefail, grep -q leaving a pipe early would read as "no match".
if grep -qiE 'gh[[:space:]]+api|graphql|api\.github\.com' <<<"$texts" &&
  grep -qiE 'mergePullRequest|enablePullRequestAutoMerge|/pulls/[^/[:space:]]+/merge([^A-Za-z]|$)' <<<"$texts"; then
  block "refusing a pull request merge through the GitHub API; use 'gh pr merge', which this hook checks."
fi
why=$(printf '%s\n' "$api" | grep '^BLOCK' | cut -f2- | head -1)
[ -z "$why" ] || block "$why"
while IFS= read -r ref; do
  [ -n "$ref" ] || continue
  [ "$ref" != "-" ] || block "refusing a GraphQL call whose query comes from stdin: the hook cannot see whether it merges a pull request; use 'gh pr merge'. Keep branch protection on as the backstop."
  # shellcheck disable=SC2088 # a literal ~ in the command's text, filled in by hand
  case "$ref" in
    /*) path=$ref ;;
    "~/"*) path="$HOME/${ref#\~/}" ;;
    *) path="${cwd:-$PWD}/$ref" ;;
  esac
  [ -f "$path" ] && [ -r "$path" ] || block "refusing a GraphQL call whose query file '$ref' the hook cannot read: it cannot tell whether it merges a pull request."
  if grep -qiE 'mergePullRequest|enablePullRequestAutoMerge' "$path"; then
    block "refusing a pull request merge through the GitHub API (in '$ref'); use 'gh pr merge', which this hook checks."
  fi
  # A JSON \u escape can spell the mutation name so that grep does not see it.
  if grep -qF '\u' "$path"; then
    block "refusing a GraphQL call whose query file '$ref' holds \\u escapes: the hook cannot tell whether it merges a pull request."
  fi
done <<< "$(printf '%s\n' "$api" | grep '^REF' | cut -f2-)"

# One JSON line per `gh pr merge` in the command: {sel, repo, auto, dir}.
# shlex keeps quoted text whole, so `echo "gh pr merge"` is not a merge.
# dir is the folder the merge runs in after any earlier `cd`/`pushd`; null when
# it cannot be worked out statically.
read -r -d '' PARSE <<'PY'
import json, os, shlex, sys
src = sys.argv[1].replace("\n", " ; ")
here = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else os.getcwd()
lex = shlex.shlex(src, posix=True, punctuation_chars=True)
lex.whitespace_split = True
try:
    toks = list(lex)
except ValueError:
    print(json.dumps({"error": "unparsable"}))
    sys.exit(0)
VALUE = {"-R", "--repo", "-t", "--subject", "-b", "--body", "-F", "--body-file",
         "-A", "--author-email", "--match-head-commit"}
def is_op(t):
    return t != "" and all(c in ";&|()<>" for c in t)
def cd_to(cur, arg):
    if cur is None or arg is None:
        return None
    if arg == "" or arg == "-" or any(c in arg for c in "$`*?["):
        return None
    if arg.startswith("~"):
        arg = os.path.expanduser(arg)
        if arg.startswith("~"):
            return None
    return os.path.normpath(os.path.join(cur, arg))
def unsure(t):
    # Subshells `( ... )` / `$( ... )` undo their cd at `)`, popd moves back,
    # and GH_REPO=/GH_HOST= point gh at another repo than the folder's. The
    # hook does not model these: once seen, the folder is unknown (an unknown
    # state is not green), so a merge without -R or a PR URL is blocked.
    if is_op(t) and ("(" in t or ")" in t):
        return True
    return t.startswith(("GH_REPO=", "GH_HOST="))
def piped(t):
    # `cd x | ...` and `cd x & ...` run in a subshell: the cd does not stick.
    # Redirects such as `>&` end in `&` too but are not a background `&`.
    if not is_op(t) or t.startswith((">", "<")):
        return False
    return ("|" in t and "||" not in t) or (t.endswith("&") and not t.endswith("&&"))
i = 0
while i < len(toks):
    starts = i == 0 or is_op(toks[i - 1])
    if unsure(toks[i]):
        here = None
    if not starts and toks[i] in ("cd", "pushd", "popd"):
        # After a keyword or `{` (`if cd x`, `{ cd x; }`, `builtin cd x`) the
        # cd may or may not run; the hook does not model this, so the folder
        # is unknown (fail closed) rather than left at the session folder.
        here = None
    if starts and toks[i] == "popd":
        here = None
        i += 1
        continue
    if starts and toks[i] in ("cd", "pushd"):
        if i > 0 and piped(toks[i - 1]):
            here = None
        j = i + 1
        while j < len(toks) and toks[j] in ("-L", "-P", "-e", "--"):
            j += 1
        if j < len(toks) and not is_op(toks[j]):
            here = cd_to(here, toks[j])
            i = j + 1
        else:
            here = cd_to(here, os.path.expanduser("~"))
            i = j
        if i < len(toks) and piped(toks[i]):
            here = None
        continue
    if i < len(toks) - 2 and os.path.basename(toks[i]) == "gh" and toks[i + 1] == "pr" and toks[i + 2] == "merge":
        j, sel, repo, auto, disable = i + 3, "", "", False, False
        while j < len(toks) and not is_op(toks[j]):
            t = toks[j]
            if t in VALUE:
                if t in ("-R", "--repo") and j + 1 < len(toks):
                    repo = toks[j + 1]
                j += 2
                continue
            if t.startswith("--repo="):
                repo = t.split("=", 1)[1]
            elif t == "--auto":
                auto = True
            elif t == "--disable-auto":
                disable = True
            elif not t.startswith("-") and not sel:
                sel = t
            j += 1
        if not disable:
            print(json.dumps({"sel": sel, "repo": repo, "auto": auto, "dir": here}))
        i = j
    else:
        i += 1
PY

session_cwd=""
if [ -n "$cwd" ] && [ -d "$cwd" ]; then
  session_cwd=$cwd
fi

merges=$(python3 -I -c "$PARSE" "$cmd" "$session_cwd") || block "could not parse the command; not merging."
[ -n "$merges" ] || exit 0

# Classify the checks of one PR: prints "<verdict>\t<detail>".
read -r -d '' CLASSIFY <<'JQ'
def kind:
  if (.__typename == "StatusContext") or (has("context") and (has("conclusion") | not)) then
    (.state // "" | ascii_upcase) as $s
    | if $s == "SUCCESS" then "green" elif ($s == "PENDING" or $s == "EXPECTED" or $s == "") then "pending" else "red" end
  else
    (.status // "" | ascii_upcase) as $st
    | (.conclusion // "" | ascii_upcase) as $c
    | if $st != "COMPLETED" then "pending"
      elif ($c == "SUCCESS" or $c == "NEUTRAL" or $c == "SKIPPED") then "green"
      else "red" end
  end;
def names($k): [.[] | select(kind == $k) | (.name // .context // "unnamed")];
def listed($csv): ($csv | split(",") | map(gsub("^\\s+|\\s+$"; "") | ascii_downcase) | map(select(. != ""))) as $want
  | map(select(ascii_downcase as $l | $want | index($l)));
([.labels[]?.name]) as $labels
| (.statusCheckRollup // []) as $checks
| ($checks | names("red")) as $red
| ($checks | names("pending")) as $pending
| if ($labels | listed($hold) | length) > 0 then
    "block\tit carries \($labels | listed($hold) | join(" and "))"
  elif ($labels | listed($clear) | length) > 0 then
    "allow\tclear label"
  elif ($red | length) > 0 then
    "red\t\($red | length) red check(s): \($red[:5] | join(", "))\(if ($red | length) > 5 then ", ..." else "" end)"
  elif ($pending | length) > 0 then
    "pending\t\($pending | length) pending check(s): \($pending[:5] | join(", "))\(if ($pending | length) > 5 then ", ..." else "" end)"
  else
    "allow\tgreen"
  end
JQ

RULE="Merge only when every check is green. Fix it on its branch, or report it blocked and leave the PR open."
HOLD=${AGENT_GUARDS_HOLD_LABELS-do-not-merge,hold}
CLEAR=${AGENT_GUARDS_CLEAR_LABELS-}

while IFS= read -r line; do
  [ -n "$line" ] || continue
  if [ "$(printf '%s' "$line" | jq -r '.error // empty')" != "" ]; then
    block "could not parse the command; not merging."
  fi
  sel=$(printf '%s' "$line" | jq -r '.sel')
  repo=$(printf '%s' "$line" | jq -r '.repo')
  auto=$(printf '%s' "$line" | jq -r '.auto')
  dir=$(printf '%s' "$line" | jq -r '.dir // empty')
  label="gh pr merge${sel:+ $sel}${repo:+ -R $repo}"

  # Without -R or a PR URL, gh resolves the PR from the folder's git repo, so
  # it must be read in the folder the merge runs in.
  needs_dir=1
  if [ -n "$repo" ]; then needs_dir=0; fi
  case "$sel" in https://*|http://*) needs_dir=0 ;; esac
  run_dir=""
  if [ -n "$dir" ] && [ -d "$dir" ]; then
    run_dir=$dir
  elif [ "$needs_dir" = 1 ]; then
    block "cannot tell which repository '$label' runs in (the command changes folder or sets GH_REPO/GH_HOST in a way the hook cannot follow); not merging. Pass the PR URL or -R <owner/repo>."
  fi

  command -v gh >/dev/null 2>&1 || block "gh is not installed, so the checks of '$label' cannot be read; not merging."
  args=(pr view)
  [ -n "$sel" ] && args+=("$sel")
  [ -n "$repo" ] && args+=(-R "$repo")
  args+=(--json 'labels,statusCheckRollup,url')
  if ! view=$( { [ -z "$run_dir" ] || cd "$run_dir"; } && GH_PROMPT_DISABLED=1 gh "${args[@]}" 2>/dev/null); then
    block "could not read the checks of '$label' (gh pr view failed: check gh auth status and the PR selector); not merging."
  fi
  if ! result=$(printf '%s' "$view" | jq -r --arg hold "$HOLD" --arg clear "$CLEAR" "$CLASSIFY" 2>/dev/null) || [ -z "$result" ]; then
    block "could not read the checks of '$label'; not merging."
  fi
  verdict=${result%%$'\t'*}
  detail=${result#*$'\t'}
  url=$(printf '%s' "$view" | jq -r '.url // empty' 2>/dev/null || true)
  case "$verdict" in
    allow) ;;
    pending)
      if [ "$auto" != "true" ]; then
        block "refusing '$label'${url:+ ($url)}: $detail. Wait for them to finish, or use --auto. $RULE"
      fi
      ;;
    red) block "refusing '$label'${url:+ ($url)}: $detail. $RULE" ;;
    block) block "refusing '$label'${url:+ ($url)}: $detail. Leave it for a person to merge." ;;
    *) block "could not read the checks of '$label'; not merging." ;;
  esac
done <<< "$merges"

exit 0
