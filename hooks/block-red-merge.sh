#!/usr/bin/env bash
# block-red-merge: a Claude Code PreToolUse hook (matcher Bash) that refuses
# `gh pr merge` while the pull request has failing or pending checks, and
# refuses merges through the GitHub API or a gh alias that would skip that test.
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
# is not green. Commands with no merge or gh word exit 0 at once, without calling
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
# body), `host` (a Host header on a raw IP) and any `gh ` call (a saved gh
# alias such as `gh m 7` names no merge)); the parsers below decide
# whether it really is a merge. Every word the target check below can count
# must pass this case, or that check never runs.
# Words that can run a string as a shell program (used again by the alias check).
# eval, source and xargs as words; `.` only where a command starts (not `find .`);
# a shell name as a whole word, digits allowed (bash, ksh93, /bin/sh; not push, ssh, x.sh);
# a glob/brace word with an h that can build one (ba[s]h, {bash,}).
RUNS_STRING='(^|[^[:alnum:]_.-])(eval|source|xargs)([[:space:]]|$)|(^|[;&|({]|(then|do|else|builtin|command)[[:space:]])[[:space:]]*\.([[:space:]]|$)|(^|[^[:alnum:]_.-])(ba|z|k|da|c|tc|a|mk|pdk|ya|po|fi|r|lk)?sh[0-9]*([^[:alnum:]_.-]|$)|[][{}*?][^[:space:]]*h|h[^[:space:]]*[][{}*?]'
case "$payload" in
  *merge* | *Merge* | *[Gg][Rr][Aa][Pp][Hh][Qq][Ll]* | *api* | *API* | *eval* | *-c* | *xargs* | \
    *'$'* | *'`'* | *[Cc][Uu][Rr][Ll]* | *[Hh][Oo][Ss][Tt]* | *'gh '* | *'gh\t'*) ;;
  # A shell fed a string on stdin (`echo 'g''h m 7' | bash`, `bash <<<...`) passes none of
  # those words; the raw JSON always holds `Bash` and `{`, so test the command itself.
  # `< <(...)`, not a pipe: see matches below.
  *) grep -qE "$RUNS_STRING|(^|[^[:alnum:]_.-])gh[[:space:]]" < <(printf '%s' "$payload" | jq -r '.tool_input.command // empty' 2>/dev/null |
       tr -d "'\"\\\\") || exit 0 ;;
esac

block() {
  printf 'block-red-merge: %s\n' "$1" >&2
  exit 2
}

# The checks below read here-strings, which bash may keep in a temp file. If it cannot write one
# (full disk, read-only temp folder), every check would read as "no match", so refuse instead.
{ : <<<"$payload"; } 2>/dev/null || block "cannot write a temp file, so the command cannot be checked; not running it. Free some disk space or fix the temp folder."

# matches <text> <grep options and pattern>: never `printf ... | grep -q`. With
# pipefail that reads as "no match" when grep finds an early match in a text
# longer than the pipe buffer and leaves (printf gets SIGPIPE). Not a here-string
# either: it needs a temp file, and failing to write one reads as "no match" too.
matches() { local text=$1; shift; grep -q "$@" < <(printf '%s' "$text"); }

command -v jq >/dev/null 2>&1 || block "jq is not installed, so the PR's checks cannot be read; not merging. Install jq (brew install jq), then retry."
command -v python3 >/dev/null 2>&1 || block "python3 is not installed, so the command cannot be parsed; not merging."

cmd=$(printf '%s' "$payload" | jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
[ -n "$cmd" ] || exit 0
cwd=$(printf '%s' "$payload" | jq -r '.cwd // empty' 2>/dev/null || true)

# Shared by the two parsers below: reading a shell command into words.
read -r -d '' COMMON <<'PY'
import functools, json, os, re, shlex, signal, sys, urllib.parse

# Claude Code runs a call anyway when a hook takes too long, so give up first: that refuses the command.
signal.signal(signal.SIGALRM, lambda *_: sys.exit("the command takes too long to read; split it up"))
signal.alarm(8)

def is_op(t):
    return t != "" and all(c in ";&|()<>" for c in t)

PLAIN = re.compile(r"[A-Za-z_./=:,@%+-][\w./=:,@%+-]*")  # not a leading digit: it may belong to a redirect
IN_QUOTES = re.compile(r"[^\\$`\"'}]+")
# An apostrophe in "${x#...}" and the other pattern operators opens a quote in every shell. After `:-` and
# the like it does in bash and zsh, but not in POSIX mode, so the checks below read the command both ways.
PATTERN_OP = re.compile(r"\$\{[#!]?(?:\w+|[@*#?$!-])(?:\[[^]]*\])?[#%/^,]")
PAIRS = True
def other_reading(on):
    global PAIRS
    PAIRS = not on
    after.cache_clear()
def piece(s, k, quoted=False):
    # (end, [$(...) and backtick spans]) of what starts at k: a quoted string, ${...}, $(...), backticks,
    # an escape or one character. The end is past len(s) when it is never closed. `quoted`: inside "...".
    c, two = s[k], s[k:k + 2]
    if c == "\\":
        return k + 2, []
    if c == "'" and not quoted:
        return (s.find("'", k + 1) + 1 or len(s) + 1), []
    if two == "$$" and not quoted:
        return k + 2, []  # the shell's PID: a quote after it is a plain one
    if two == "$'" and not quoted:
        k += 2
        while k < len(s) and s[k] != "'":
            k += 2 if s[k] == "\\" else 1
        return k + 1, []
    if two == "$(" or c == "`":
        e = (after(s, k + 2, ")") if two == "$(" else after(s, k + 1, "`"))[0]
        return e, [(k, e)]
    if two == "${" or c == '"' and not quoted:
        pairs = PAIRS or not quoted or PATTERN_OP.match(s, k)
        close, subs, k = ("}", [], k + 2) if two == "${" else ('"', [], k + 1)
        while k < len(s) and s[k] != close:
            m = IN_QUOTES.match(s, k)
            if m:
                k = m.end()
                continue
            more = []
            if close == '"':
                k, more = piece(s, k, True)
            elif not pairs and s[k] == "'":
                k += 1
            elif s[k:k + 3] == "$$'" or quoted and s[k] in "$'" and "'" in s[k:k + 2]:
                # "${x:-'...'}": bash and zsh pair the apostrophes even inside "...", and $(...) between
                # them still runs. They disagree on where $'...' ends here when it holds \'.
                a = s.index("'", k)
                e = s.find("'", a + 1) + 1 or len(s) + 1
                if a > k and piece(s, a - 1 if s[k:k + 2] == "$'" else k + 1)[0] != e:
                    raise ValueError("shells read this quote in different ways")
                if quoted:
                    more = [(i + a + 1, j + a + 1) for i, j in doc_subs(s[a + 1:e - 1])]
                k = e
            elif s[k:k + 2] == "$$":
                k += 1
            else:
                k, more = piece(s, k, quoted and s[k:k + 2] == "${")
            subs += more
        return k + 1, subs
    return k + 1, []

DOC = re.compile(r"<<(-?)(?:[ \t]|\\\n)*(?!<)")
def word_end(s, k, close=""):
    # (end, subs) of the shell word at k, quotes and all. close: a backtick, when inside a pair of them.
    subs = []
    while k < len(s) and s[k] not in " \t\n;&|()<>" and s[k] != close:
        k, more = piece(s, k)
        subs += more
    return k, subs
def delimiter(s, k, close=""):
    # (end, word, body is raw, tabs before the word) of the heredoc operator at k, or None.
    m = DOC.match(s, k)
    e = word_end(s, m.end(), close)[0] if m else 0
    if not m or e == m.end() or e > len(s):
        return None
    w = s[m.end():e].replace("\\\n", "")
    try:
        return e, "".join(shlex.split(w)), any(c in w for c in "'\"\\"), m.group(1) == "-"
    except ValueError:
        return None
REDIRECT = re.compile(r"\d*(?:&>>?|>>?[&|]?(?!\()|<&|<>|<(?![<(]))[ \t]*")
CASE = re.compile(r"case\s+(?:\"[^\"]*\"|\S+)\s+in\b")
def walk(s, k=0, close=""):
    # The pieces of shell text from k on, as (kind, start, end, subs), up to an unquoted `close`:
    # text, quote, open (a quote that is never closed), sub ($(...) or backticks), comment, newline,
    # join (`\`+newline), redirect (operator and target), heredoc or rawdoc (a body; rawdoc runs no
    # $(...)) and end. subs: the $(...) and backtick spans in the piece.
    docs, cases, prev, words = [], 0, "\n", []  # words: for each open `(`, is it part of a word: a=( or @(
    while k < len(s):
        c, kind = s[k], "text"
        blank = prev in " \t\n;&|()<>"
        if s[k:k + 2] == "\\\n":
            yield "join", k, k + 2, []
            k += 2
            continue
        if close == ")" and blank:
            cases += bool(CASE.match(s, k)) - (cases > 0 and re.match(r"esac\b", s[k:k + 5]) is not None)
        if close and c == close and not cases:
            yield "end", k, k + 1, []
            return
        if c == "\n":
            yield "newline", k, k + 1, []
            k += 1
            for word, raw, tabs in docs:
                m = re.compile((r"^\t*" if tabs else "^") + re.escape(word) + r"$", re.M).search(s, k)
                if m:
                    subs = [] if raw else [x for i in doc_subs(s[k:m.start()]) for x in [(i[0] + k, i[1] + k)]]
                    yield ("rawdoc" if raw else "heredoc"), k, m.start(), subs
                    k = m.end()
            docs, prev = [], "\n"
            continue
        m = PLAIN.match(s, k)
        if m:
            yield kind, k, m.end(), []
            k, prev = m.end(), "x"
            continue
        e, subs = piece(s, k)
        if c in "'\"" or s[k:k + 2] == "$'":
            kind = "open" if e > len(s) else "quote"
        elif c in "<>" and s[k + 1:k + 2] == "(" and prev != "<":
            (e, _), kind = after(s, k + 2, ")"), "sub"
            subs = [(k, e)]
        elif subs and subs[0][0] == k:
            kind = "sub"
        elif c == "(" and close == ")" and not cases:
            e, subs = after(s, k + 1, ")")
            words.append(k > 0 and s[k - 1] in "=@?*+!")
        elif c == "#" and blank:
            kind, e = "comment", s.find("\n", k)
            e = len(s) if e < 0 else e
        elif c == "<" and prev != "<" and delimiter(s, k, close):
            e, *doc = delimiter(s, k, close)
            docs.append(doc)
        elif prev != "<" and (blank or not c.isdigit()) and REDIRECT.match(s, k):
            kind, e = "redirect", REDIRECT.match(s, k).end()
            e, more = word_end(s, e, close)  # the target
            subs = subs + more
        elif c == "(":
            words.append(k > 0 and s[k - 1] in "=@?*+!")
        e = min(e, len(s))
        yield kind, k, e, subs
        k, prev = e, s[e - 1] if c not in "\\$'\"`" and kind not in ("sub", "open") else "x"
        if kind == "text" and prev == ")" and words and words.pop() and s[k:k + 1] == "#":
            raise ValueError("shells read a # here in different ways")
@functools.lru_cache(None)
def after(s, k, close):
    # (end, subs) of the text that starts at k and ends with `close`; past the end of s when it is not closed.
    subs = []
    for kind, _, e, more in walk(s, k, close):
        if kind == "end":
            return e, subs
        subs += more
    return len(s) + 1, subs
def doc_subs(s):
    # Quotes and ${...} mean nothing in a heredoc body, but its $(...) and backticks run.
    out, k = [], 0
    while k < len(s):
        m = IN_QUOTES.match(s, k)
        k, more = (m.end(), []) if m else (k + 1, []) if s[k] in "\"'}" or s[k:k + 2] == "${" else piece(s, k, True)
        out += more
    return out

# The escapes of $'...', read with bash's digit counts: (\cX, \x{..}, \x, \u, \U, octal, any other).
ANSI = re.compile(r"\\(?:c(.)|x\{([0-9a-fA-F]*)\}?|x([0-9a-fA-F]{1,2})|u([0-9a-fA-F]{1,4})|U([0-9a-fA-F]{1,8})|([0-7]{1,3})|(.))", re.S)
NAMED = dict(zip("abeEfnrtv\\'\"?", "\a\b\x1b\x1b\f\n\r\t\v\\'\"?"))
def ansi(m):
    c, braced, x, u, U, octal, other = m.groups()
    if c is not None:
        return chr(ord(c) & 31)
    if other is not None:
        return NAMED.get(other, m[0])
    if u or U:
        return chr(int(u or U, 16))  # past Unicode: ValueError, so the command is refused
    # \x and octal are one byte: bash keeps the low 8 bits (\555 is m).
    return chr((int(octal, 8) if octal else int(braced or x or "0", 16)) & 255)
def plain(q):
    # A closed quoted string as one word shlex reads the way bash does.
    if q[0] == "'":
        return q
    if q[0] == "$":
        t = ANSI.sub(ansi, q[2:-1]).split("\0")[0]  # bash ends the string at a NUL
    else:
        t = re.sub(r"\\([\\\"$`\n])", lambda m: m.group(1).strip("\n"), q[1:-1])
    return shlex.quote(t)
def braces(t):
    # A closed ${...} with the quoted strings in it as plain() writes them.
    out, k = [t[:2]], 2
    while k < len(t) - 1:
        e = min(piece(t, k)[0], len(t) - 1)
        q = t[k:e]
        out.append(braces(q) if q[:2] == "${" else plain(q) if len(q) > 1 and (q[0] in "'\"" or q[:2] == "$'") else q)
        k = e
    return "".join(out) + "}"
# A comment right after another word, that goes on, after an operator, with a gh or curl command that
# merges: more likely misread than a real comment, so it is kept as a command.
NOT_COMMENT = re.compile(r"[;&|)]\s*(.*?\b(?:gh|curl|graphql)\b.*merge.*)", re.I | re.S)

def clean(s, docs=True, redirects=True, lines=False):
    # The command on one line, without comments; a newline ends a command. docs=False and
    # redirects=False also leave out heredoc bodies, and redirects with their target. lines=True
    # keeps the newlines inside quoted words.
    out = []
    for kind, a, b, _ in walk(s):
        t = s[a:b]
        if kind == "newline":
            t = " ; "
        elif kind in ("heredoc", "rawdoc"):
            try:
                t = " ; " + clean(t, lines=lines) + " ; " if docs else ""
            except ValueError:  # not shell, or read in different ways: keep every word in sight
                t = " ; " + re.sub(r"['\"\\]", "", t.replace("\\\n", "")) + " ; "
        elif kind == "redirect":
            k = REDIRECT.match(s, a).end()
            t = s[a:k] + clean(s[k:b], lines=lines) if redirects else " "
        elif kind == "comment":
            m = a > 0 and s[a - 1] not in " \t\n" and NOT_COMMENT.search(t)
            t = " ; " + m.group(1) if m else ""
        elif kind == "join":
            t = ""
        elif t[:2] == "${" and piece(t, 0)[0] == len(t):
            t = braces(t)
        elif kind == "quote":
            t = plain(t)
            if lines:
                out.append(t)
                continue
            t = re.sub(r"\\(.)", lambda m: "" if m.group(1) == "\n" else m.group(), t, flags=re.S)
        elif kind == "sub":
            t = t[:2] + clean(t[2:-1], docs, redirects, lines) + ")" if t[0] != "`" else "`" + clean(t[1:-1], docs, redirects, lines) + "`"
        out.append(t.replace("\n", " ; "))
    return "".join(out)

def split(t):
    # Shell words, with operators as words of their own. Raises ValueError when a quote is left open.
    x = shlex.shlex(t, posix=True, punctuation_chars=True)
    x.whitespace_split = True
    x.commenters = ""
    return list(x)

# Commands that run the command after them (`env $X ...`, `command $X ...`).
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

def path_at(words, names):
    # Where the gh subcommand `names` sits in the words after `gh`, or None. Options may come
    # before or between (`gh -R o/r pr merge`, `gh pr -R o/r merge`). An option may take the
    # next word as its value, so both readings count.
    at = {0: []}  # each position the next name can be at -> where the names before it were
    for name in names:
        k, found = 0, {}
        while at and k <= max(at):
            if k in at and k < len(words):
                if words[k].startswith("-"):
                    at.setdefault(k + 1, at[k])
                    at.setdefault(k + 2, at[k])
                elif words[k] == name:
                    found[k + 1] = at[k] + [k]
            k += 1
        at = found
    return next(iter(at.values()), None)
PY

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
#    Everything else is refused. A read-only `gh api` REST call (GET, no
#    fields) whose endpoint holds `$name` is not a GraphQL call when each
#    variable is set in the same command by a plain assignment at its start
#    or a literal `for` list around the call, and every value it can take is
#    a plain REST path (date loops and endpoint variables).
#    Branch protection is the real
#    backstop for what a static check cannot see (for example a file that a
#    background job rewrites after the hook has read it).
read -r -d '' APICHECK <<'PY'
cmd = sys.argv[1]
try:
    src = clean(cmd)
    other_reading(True)
    other = clean(cmd)
    other_reading(False)
except ValueError as e:
    sys.exit("%s; quote the text another way" % e)

texts = list(dict.fromkeys([src, other]))
todo, flat = list(texts), set()
for _ in range(6):
    nxt = []
    for t in todo:
        try:
            words = shlex.split(t, posix=True)
        except ValueError:
            continue
        for n, w in enumerate([" ".join(words)] + [w for w in words if any(c in w for c in " '\"\\")]):
            if w not in texts:
                if n == 0:
                    flat.add(w)  # quotes are gone: it repeats the layer it came from
                texts.append(w)
                nxt.append(w)
    todo = nxt
    if not todo:
        break
for t in texts:
    print("TEXT\t" + t.replace("\t", " "))

try:
    toks = split(src)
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
        return split(t)
    except ValueError:
        return []
def gh_endpoint(words, i):
    # Index of the endpoint word of the `gh api` at i, or -1.
    j = i + 2
    while j < len(words) and words[j].startswith("-") and not is_op(words[j]):
        j += 2 if words[j] in GH_VALUE else 1
    return j if j < len(words) and not is_op(words[j]) else -1
# A read-only `gh api` REST call may hold $name / ${name} in its endpoint
# (`ep=repos/o/r/runs; gh api "$ep"`, `for d in a b; do gh api "x?d=$d"; done`).
# The hook resolves each one to every value it can hold and checks those as
# literal endpoints. It resolves only when it is sure: see var_values.
EXP = re.compile(r"\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))")
def var_values(w, name, at):
    # Values shell variable `name` can hold at word `at`: plain `name=v` words
    # in the run of assignments that starts the command (each followed by `;`,
    # `&&` or the end), and a literal `for name in a b; do ... done` list whose
    # body holds `at`. None when anything else names it (read, export, `+=`,
    # ${name:-x}, a prefix `name=v cmd`), when a value holds an expansion, or
    # when nothing sets it here (its value would come from the environment).
    occ = re.compile(r"(?<![A-Za-z0-9_])" + re.escape(name) + r"(?![A-Za-z0-9_])")
    vals, lead, k = [], True, 0
    while k < len(w):
        t = w[k]
        if lead and t.startswith(name + "=") and w[k + 1:k + 2] in ([], [";"], ["&&"]):
            v = t[len(name) + 1:]
            if "$" in v or "`" in v:
                return None
            vals.append(v)
            k += 1
            continue
        if not (t in (";", "&&") or ASSIGN.match(t)):
            lead = False
        if (t == "for" and w[k + 1:k + 3] == [name, "in"]
                and (k == 0 or is_op(w[k - 1]) or w[k - 1] in ("do", "then", "else", "{"))):
            j, words = k + 3, []
            while j < len(w) and w[j] != ";":
                words.append(w[j])
                j += 1
            # Loop words are globbed and brace-expanded: only plain words count.
            if (w[j + 1:j + 2] != ["do"] or not words
                    or any(is_op(x) or any(c in x for c in "$`*?[]{}") for x in words)):
                return None
            depth, e = 1, j + 2
            while e + 1 < len(w) and depth:
                e += 1
                if is_op(w[e - 1]) and w[e] in ("do", "done"):
                    depth += 1 if w[e] == "do" else -1
            if depth or not (j + 1 < at < e):
                return None
            vals += words
            k = j + 2
            continue
        for m in occ.finditer(t):
            s = m.start()
            if not (t[s - 1:s] == "$" or t[s - 2:s] == "${" and t[m.end():m.end() + 1] == "}"):
                return None
        k += 1
    return vals or None
def unquoted_names(t):
    # Names of the $name / ${name} expansions in raw text t outside double quotes.
    out, q, k = set(), False, 0
    while k < len(t):
        c = t[k]
        if c == "\\":
            k += 2
            continue
        if c == "'" and not q:
            e = t.find("'", k + 1)
            k = len(t) if e < 0 else e + 1
            continue
        if c == '"':
            q = not q
        elif c == "$" and not q:
            m = EXP.match(t, k)
            if m:
                out.add(m.group(1) or m.group(2))
        k += 1
    return out
def resolved_endpoints(w, i, j, t):
    # Every literal endpoint the read-only `gh api` at i can call, or None.
    # An unquoted expansion is re-split by IFS, which bash can set from a name
    # built at run time: so every expansion must sit in double quotes in the
    # raw text t (None for a flattened layer that repeats one already checked). source/./eval can set a variable unseen.
    if any(x in ("source", ".", "eval") for x in w):
        return None
    if t is not None and any((m.group(1) or m.group(2)) in unquoted_names(t) for m in EXP.finditer(w[j])):
        return None
    args = rest_of_cmd(w, i)[1:]
    ep = w[j]
    method, fields = None, False
    for k, x in enumerate(args):
        if k + i + 2 == j:
            continue
        if "$" in x or "`" in x:
            return None
        if x in ("-X", "--method"):
            method = args[k + 1] if k + 1 < len(args) else ""
        elif x.startswith("--method="):
            method = x[9:]
        elif x.startswith(("-f", "-F", "--field", "--raw-field", "--input")):
            fields = True
        elif x.startswith("-") and not x.startswith("--") and any(c in x[1:] for c in "XfF"):
            return None  # a short bundle (-iX PUT, -XPUT) the hook does not read
    if (method.upper() != "GET") if method is not None else fields:
        return None
    if "`" in ep:
        return None
    out, last = [""], 0
    for m in EXP.finditer(ep):
        lit = ep[last:m.start()]
        vals = None if "$" in lit else var_values(w, m.group(1) or m.group(2), j)
        if vals is None:
            return None
        out = [o + lit + v for o in out for v in vals]
        if len(out) > 256:
            return None
        last = m.end()
    if "$" in ep[last:]:
        return None
    return [o + ep[last:] for o in out]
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
            j = gh_endpoint(w, i)
            if j >= 0 and (not REST.fullmatch(w[j]) or "graphql" in w[j].lower()):
                eps = resolved_endpoints(w, i, j, None if t in flat else t) if "$" in w[j] else None
                if eps is None or any(not REST.fullmatch(e) or "graphql" in e.lower() for e in eps):
                    target = True
                else:
                    for e in eps:  # so the REST merge-endpoint check below sees them
                        print("TEXT\tgh api " + e)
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
MUTATIONS='(mergePullRequest|enablePullRequestAutoMerge|enqueuePullRequest|mergeBranch)([^A-Za-z]|$)'
api=$(python3 -I -c "$COMMON
$APICHECK" "$cmd") || block "could not check the command for a merge through the GitHub API; not running it."
texts=$(printf '%s\n' "$api" | grep '^TEXT' | cut -f2-)
if matches "$texts" -iE 'gh[[:space:]]+api|graphql|api\.github\.com' &&
  matches "$texts" -iE "$MUTATIONS"'|/pulls/[^/[:space:]]+/merge([^A-Za-z]|$)|(^|[/[:space:]"'"'"'])repos/[^/[:space:]]+/[^/[:space:]]+/merges(["'"'"'?[:space:]]|$)'; then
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
  if grep -qiE "$MUTATIONS" "$path"; then
    block "refusing a pull request merge through the GitHub API (in '$ref'); use 'gh pr merge', which this hook checks."
  fi
  # A JSON \u escape can spell the mutation name so that grep does not see it.
  if grep -qF '\u' "$path"; then
    block "refusing a GraphQL call whose query file '$ref' holds \\u escapes: the hook cannot tell whether it merges a pull request."
  fi
done <<< "$(printf '%s\n' "$api" | grep '^REF' | cut -f2-)"

# One JSON line per thing the checks below must look at:
#   {sel, repo, auto, dir}  a `gh pr merge` the hook can read. dir is the folder it
#                           runs in after any earlier `cd`/`pushd`; null when that
#                           cannot be worked out.
#   {call}                  the words of any other gh call, which may use a saved alias
#   {hidden}                why a merge in the command cannot be read
#   {error}                 the command cannot be parsed
# Quoted text stays whole, so `echo "gh pr merge"` is not a merge.
read -r -d '' PARSE <<'PY'
cmd = sys.argv[1]
session = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else os.getcwd()

said = set()
def emit(**kw):
    line = json.dumps(kw)
    if line not in said:
        print(line)
    said.add(line)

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

def merge_args(words):
    # {sel, repo, auto} of a merge from its options, or None for --disable-auto.
    sel, repo, auto, k = "", "", False, 0
    while k < len(words):
        t = words[k]
        k += 1
        if t == "--disable-auto":
            return None
        if t == "--auto":
            auto = True
        elif t.startswith("--repo="):
            repo = t[7:]
        elif t in ("--repo", "--subject", "--body", "--body-file", "--author-email", "--match-head-commit"):
            if t == "--repo" and k < len(words):
                repo = words[k]
            k += 1
        elif re.match(r"-[A-Za-z]", t):
            # A short bundle: -R o/r, -Ro/r, -sR o/r. The first letter that takes a value ends it.
            m = re.search(r"[RtbFA]", t[1:])
            if m:
                v = t[1 + m.end():]
                if not v:
                    v = words[k] if k < len(words) else ""
                    k += 1
                if m.group() == "R":
                    repo = v[1:] if v.startswith("=") else v
        elif not t.startswith("-") and not sel:
            sel = t
    return {"sel": sel, "repo": repo, "auto": auto}

SHELL = re.compile(r"(ba|z|k|da|c|tc|a|mk|pdk|ya|po|fi|r|lk)?sh[0-9]*$")
RUNS_FLAG = re.compile(r"(" + SHELL.pattern[:-1] + r"|python[0-9.]*|su|script|node|perl|ruby|osascript)$")
KEYWORDS = {"if", "then", "elif", "else", "while", "until", "do", "{", "!"}
def runs_string(name, args):
    # Can this command run text as a program, or is its own name hidden?
    b = os.path.basename(name)
    if any(c in name for c in "$`") or (name not in ("[", "[[", "{", "}") and any(c in name for c in "*?[{")):
        return True
    if b in ("eval", "xargs", "alias", "trap", "parallel", "watch", "ssh"):
        return True
    if b == "env":
        k = 0
        while k < len(args) and (args[k].startswith("-") or ASSIGN.match(args[k])):
            x = args[k]
            if re.match(r"-[A-Za-z0]*S|--s", x):  # GNU env also takes a shortened --split-string
                return True
            # An option's value is not the end of env's options; an unknown option may take one.
            kind = opt_kind("env", x) if x.startswith("-") else "none"
            k += 2 if kind == "value" or kind == "unknown" and not "".join(args[k + 1:k + 2]).startswith("-") else 1
        return False
    if b == "gh":
        sub = [x for x in args if not x.startswith("-")][:2]
        return sub in (["alias", "set"], ["alias", "import"])
    if b in ("source", "."):
        return not args or args[0].startswith("/dev/")
    has_c = any(re.match(r"-[A-Za-z]*c", x) for x in args)
    if re.match(r"(python[0-9.]*|su|script)$", b):
        return has_c
    if b in ("node", "perl", "ruby", "osascript"):
        return any(re.match(r"-[A-Za-z]*[eEp]|--(eval|print)", x) for x in args)
    if not SHELL.match(b):
        return False
    # A shell runs a string with -c, or stdin when it is given no script file.
    k = 0
    while k < len(args) and args[k].startswith(("-", "+")):
        # Each o in -euo takes a word: pipefail.
        k += 2 if re.match(r"--?(rcfile|init-file)$", args[k]) else 1 if args[k].startswith("--") else 1 + args[k].lower().count("o")
    return has_c or any(re.match(r"-[A-Za-z]*s", x) for x in args[:k]) or k >= len(args) or args[k].startswith("/dev/")

def commands(w):
    # (name, args) of each command in the words, also behind keywords and wrappers such as env.
    start = 0
    while start < len(w):
        if is_op(w[start]) or w[start] in KEYWORDS:
            start += 1
            continue
        end = start
        while end < len(w) and not is_op(w[end]):
            end += 1
        at = command_positions(w, start, end)
        for p in range(start, end):
            # Any other word can be a command behind a wrapper the hook does not know (`timeout2 60
            # bash -c ...`): it counts when it plainly runs text, or text is fed to it.
            b, args = os.path.basename(w[p]), w[p + 1:end]
            fed = w[start - 1:start] in (["|"], ["|&"]) or w[end:end + 1] in (["<<<"], ["<<"], ["<("])
            hidden = any(c in w[p] for c in "$`*?[{") and args[:1] and re.match(r"-[A-Za-z]*c$", args[0])
            if p in at or hidden or b in ("eval", "xargs", "ssh", "parallel") or RUNS_FLAG.match(b) and (
                    any(x.startswith("-") for x in args) or fed):
                yield w[p], args
        start = end

def inner(s):
    # The programs in $(...) and backticks that run: not those in single quotes or a comment.
    return [s[a + 1:b - 1].replace("\\`", "`") if s[a] == "`" else s[a + 2:b - 1]
            for p in walk(s) for a, b in p[3]]

# `pr merge` in text that a shell may run, also with options between the words.
PR_MERGE = re.compile(r"(?<![\w-])pr(\s+-\S+(\s+[^\s-]\S*)?)*\s+merge(?![\w-])")
MERGE_LINE = re.compile(r"(?:^|[;&|({])[ \t]*(?:\S*/)?gh[ \t][^\n;|&]*?" + PR_MERGE.pattern, re.M)
# A program in another language can hand a merge to a shell, and it can reach its interpreter in many
# ways (a pipe, a heredoc, a file written first, a nested command). So when the command names one of
# these languages anywhere, and anywhere a way to start a shell, no text in it may hold a merge. That
# also refuses a few commands that only mention one.
ESCAPE = re.compile(r"\\(?:x[0-9a-fA-F]{1,2}|u[0-9a-fA-F]{1,4}|U[0-9a-fA-F]{1,8}|[0-7]{1,3}|[a-zA-Z])")
def readings(t, gap):
    # t as written, without its quotes and backslashes, and also with each escape (`\n`) as a space.
    return "\n;\n".join([t] + [re.sub(r"\\\n|['\"\\]", gap, x) for x in (t, ESCAPE.sub(" ", t))])
languages = set(re.findall(r"(?<![\w.-])(python|node|perl|ruby|osascript)[0-9.]*(?![\w.-])", readings(cmd, "")))
hands_over = languages and re.search(
    "system|subprocess|popen|exec(?!ut)|spawn|shell ?script"
    + ("|`|qx|%x|open" if languages & {"perl", "ruby"} else ""), readings(cmd, ""), re.I)
WHY = "it runs through another command (eval, sh -c, xargs, a variable, an alias or similar)"

checked, work = set(), 0  # work: about how much text the checks have read
def check(prog, here, top, depth=0, wrapped=False):
    # wrapped: another command runs prog as text, so a merge in it is refused, not checked.
    if depth > 8:
        return emit(hidden="it is nested too deeply")
    if (prog, here, top, wrapped) in checked:
        return
    checked.add((prog, here, top, wrapped))
    spend(500 + len(prog) if depth else 0)
    try:
        bare = clean(prog, docs=False, redirects=False, lines=True)
        toks = split(bare)
    except ValueError:
        if top:
            emit(error="unparsable")
        elif PR_MERGE.search(re.sub(r"['\"\\]", "", prog)) or wrapped and "merge" in re.sub(r"['\"\\]", "", prog):
            emit(hidden="the hook cannot parse the part it is in")
        return
    look(toks, here, prog, depth, wrapped)
    full = clean(prog, redirects=False, lines=True)
    if top and full != bare:
        # A heredoc body can be a script that runs later in the command: read it as commands too.
        try:
            look(split(full), here, prog, depth, wrapped)
        except ValueError:  # text with an apostrophe: only a line that starts with a merge counts
            for kind, a, b, _ in walk(prog):
                if kind in ("heredoc", "rawdoc") and MERGE_LINE.search(prog[a:b]):
                    emit(hidden="it is in a script the hook cannot parse")
    for p in inner(prog):
        check(p, None, False, depth + 1, wrapped)

def spend(n):
    global work
    work += n
    if work > 2000000:  # Claude Code runs a call anyway when a hook takes too long
        emit(hidden="it has too many strings to check in time")
        sys.exit(0)

def look(toks, here, prog, depth, wrapped):
    text, i = [], 0  # text: every word but those of the merges the hook can read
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
            text.append(";")
            continue
        if os.path.basename(toks[i]) == "gh":
            j = i + 1
            while j < len(toks) and not is_op(toks[j]):
                j += 1
            words = toks[i + 1:j]
            spend(10 * len(words))
            at = path_at(words, ["pr", "merge"])
            if at:
                s = i
                while s > 0 and not is_op(toks[s - 1]):
                    s -= 1
                if any(os.path.basename(x) in ("xargs", "parallel") for x in toks[s:i]):
                    emit(hidden=WHY)
                m = merge_args([x for k, x in enumerate(words) if k not in at])
                if m and wrapped:
                    emit(hidden=WHY)
                elif m:
                    if m["repo"] and not m["sel"]:
                        emit(hidden="-R needs a PR number, and there is none in the command")
                    emit(dir=here, **m)
                i = j
                continue
            if words:
                emit(call=words)
            sub = [x for x in words if not x.startswith("-")][:2]
            if any(c in x for x in (sub[:1] if sub[:1] != ["pr"] else sub) for c in "$`") and re.search(r"(?<![\w-])merge(?![\w-])", prog):
                emit(hidden="a variable holds part of the gh command")
        text.append(toks[i])
        i += 1
    docs = [prog[a:b] for kind, a, b, _ in walk(prog) if kind in ("heredoc", "rawdoc")]
    cmds = list(commands(toks))
    if hands_over and any(PR_MERGE.search(readings(d.replace(",", " "), " ")) for d in docs + toks):
        emit(hidden=WHY)
    ran = [(n, a) for n, a in cmds if runs_string(n, a)]
    if not ran:
        return
    joined = " ; ".join([" ".join(";" if is_op(t) else t for t in text)] + docs)
    if PR_MERGE.search(re.sub(r"['\"\\]", "", joined)):
        emit(hidden=WHY)
    # Any word can be the program: an argument, or text that another command feeds to a shell.
    for t in dict.fromkeys([t for t in toks if re.search(r"\s", t)] + docs + [" ".join(a) for n, a in ran if a]):
        if "gh" in re.sub(r"['\"\\]", "", t):
            check(t, None, False, depth + 1, True)

check(cmd, session, True)
if "${" in cmd:
    other_reading(True)
    checked.clear()
    check(cmd, session, False)
PY

# Which saved aliases can merge. argv: the gh calls (JSON lines), the output of
# `gh alias list` (YAML), and for a command that can run text as a program, that
# command and whether it holds `xargs gh`. Prints "<name>\t<expansion>" for the first.
read -r -d '' ALIASCHECK <<'PY'
calls = [json.loads(l) for l in sys.argv[1].splitlines() if l.strip()]
wrapped, xargs_gh = sys.argv[3], sys.argv[4] == "1"

def unquote(s):
    if s[:1] == '"':
        try:
            return json.loads(s)
        except ValueError:
            return s.strip('"')
    return s[1:-1].replace("''", "'") if s[:1] == "'" else s
saved, last = {}, None
for l in sys.argv[2].splitlines():
    if l[:1].isspace() or not l.strip():
        if last and l.strip():
            saved[last] = None  # more than one line: the hook does not read it
        continue
    m = re.match(r"""("(?:[^"\\]|\\.)*"|'(?:[^']|'')*'|.+?):(?:\s+(.*))?$""", l)
    if not m:
        continue
    last, v = unquote(m.group(1)), (m.group(2) or "").strip()
    saved[last] = None if not v or v[0] in "|>" else unquote(v)

def merges(words, depth=0):
    # Do these gh words merge, once saved aliases are expanded?
    if path_at(words, ["pr", "merge"]):
        return True
    if depth > 5:
        return True
    for name, exp in saved.items():
        at = path_at(words, name.split())
        if not at:
            continue
        if exp is None or exp.startswith("!"):
            return True  # runs a shell, or cannot be read
        rest = [x for k, x in enumerate(words) if k not in at]
        used = set()
        def arg(m):
            n = int(m.group(1)) - 1
            used.add(n)
            return shlex.quote(rest[n]) if 0 <= n < len(rest) else ""
        try:
            new = shlex.split(re.sub(r"\$(\d)", arg, exp)) + [x for n, x in enumerate(rest) if n not in used]
        except ValueError:
            return True
        if "api" in [x for x in new if not x.startswith("-")][:1] or merges(new, depth + 1):
            return True
    return False
def report(name):
    print(name + "\t" + (saved.get(name) or "a shell or multi-line alias"))
    sys.exit(0)

for c in calls:
    for name in saved:
        if path_at(c["call"], name.split()) and merges(c["call"]):
            report(name)
if wrapped:
    for name, exp in saved.items():
        # A bare `pr` alias counts: the words after it can make it `pr merge`.
        prefix = exp is not None and re.match(r"pr(\s+-.*)?$", exp.strip())
        if (merges(name.split()) or prefix) and (
                xargs_gh or re.search(r"(?<![\w-])" + re.escape(name) + r"(?![\w-])", wrapped)):
            report(name)
PY

session_cwd=""
if [ -n "$cwd" ] && [ -d "$cwd" ]; then
  session_cwd=$cwd
fi

found=$(python3 -I -c "$COMMON
$PARSE" "$cmd" "$session_cwd") || block "could not parse the command; not merging."
hidden=$(printf '%s\n' "$found" | jq -r 'select(.hidden) | .hidden' | head -1)
[ -z "$hidden" ] || block "refusing a 'pr merge' the hook cannot check: $hidden. Run 'gh pr merge <n> -R <owner/repo>' as a plain command."
calls=$(printf '%s\n' "$found" | jq -c 'select(.call)')
merges=$(printf '%s\n' "$found" | jq -c 'select((.call or .hidden) | not)')

# A gh alias stays in gh's config, so `gh m 7` alone, in a later call, can be
# `gh pr merge 7` (or a `!` shell alias that runs anything). `bash -c 'gh m 7'`,
# `eval 'gh p merge 7'` and `g${h} m 7` hide it from the parser, so when the
# command can run a string as a program (eval, source, xargs, `.`, a shell name, or a
# glob/brace word that can build one), every saved alias that can merge and is
# one of its words counts. A variable or backtick counts only when the command
# can reach gh: a `gh` in it, or a command name built from one (`$cmd 7`), not
# `echo $HOME`. Quotes and backslashes are dropped first: ba''sh -c runs bash.
unq=$(printf '%s' "$cmd" | tr -d "'\"\\\\")
wrapped=""
if matches "$unq" -E "$RUNS_STRING" ||
  { matches "$cmd" -E '[$`]' &&
    { matches "$cmd" 'gh' || matches "$cmd" -E '(^|[;&|(]|[[:space:]]do|[[:space:]]then)[[:space:]]*[^[:space:];&|]*[$`]'; }; }; then
  wrapped=$cmd
fi
if [ -n "$calls$wrapped" ] && command -v gh >/dev/null 2>&1; then
  list=$(gh alias list 2>/dev/null) || block "could not read 'gh alias list' to check this gh command for a merge; not running it."
  # `xargs gh` / `xargs -a file gh` takes the alias name from stdin or a file: any merging alias counts.
  xargs_gh=0
  ! matches "$unq" -E '(^|[^[:alnum:]_.-])xargs([[:space:]]+[^[:space:];&|]+)*[[:space:]]+([^[:space:]]*/)?gh([[:space:];&|)]|$)' || xargs_gh=1
  bad=$(python3 -I -c "$COMMON
$ALIASCHECK" "$calls" "$list" "$wrapped" "$xargs_gh") || block "could not check the saved gh aliases for a merge; not running it."
  [ -z "$bad" ] || block "refusing a command that uses the gh alias '${bad%%$'\t'*}' ('${bad#*$'\t'}'): it can merge, and the hook cannot check a merge behind an alias. Run 'gh pr merge <n> -R <owner/repo>' as a plain command."
fi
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
  | map(select(. as $l | $want | index($l)));
([.labels[]?.name | ascii_downcase]) as $labels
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
