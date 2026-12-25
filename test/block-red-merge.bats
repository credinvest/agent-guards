#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
load helpers

H=block-red-merge.sh
GREEN='{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}'
RED='{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}'
PENDING='{"__typename":"CheckRun","name":"ci","status":"IN_PROGRESS"}'
no() { expect block "$H" "$(bash_call "$1" "$BATS_TEST_TMPDIR")"; }
ok() { expect allow "$H" "$(bash_call "$1" "$BATS_TEST_TMPDIR")"; }

# A stand-in gh that answers `gh pr view` and `gh alias list` from files, so no test reaches GitHub.
setup() {
  unset AGENT_GUARDS_HOLD_LABELS AGENT_GUARDS_CLEAR_LABELS
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  export PR_JSON="$BATS_TEST_TMPDIR/pr.json"
  export ALIASES="$BATS_TEST_TMPDIR/aliases.txt"
  printf 'co: pr checkout\na: api\nm: pr merge\np: pr\n' > "$ALIASES"
  cat > "$BATS_TEST_TMPDIR/bin/gh" <<'SH'
#!/usr/bin/env bash
if [ "$1 $2" = "alias list" ]; then cat "$ALIASES"; exit; fi
case "${RED_REPO:+$*}" in
  "" | *"$RED_REPO "*) cat "$PR_JSON" ;;
  *) echo '{"labels":[],"statusCheckRollup":[]}' ;;
esac
SH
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

@test "a branch merge and a merge queue entry through the API are blocked" {
  pr "$GREEN"
  no "gh api repos/o/r/merges -f base=main -f head=feat"
  no "gh api graphql -f query='mutation { mergeBranch(input: {base: \"main\", head: \"f\"}) { clientMutationId } }'"
  no "gh api graphql -f query='mutation { enqueuePullRequest(input: {pullRequestId: \"P\"}) { clientMutationId } }'"
  ok "gh api repos/o/r/pulls/7 --jq .mergeBranchName"
}

@test "a REST read whose endpoint is a variable set in the same command passes" {
  pr "$GREEN"
  ok 'ep=repos/o/r/runs; gh api "$ep"'
  ok 'for d in one two; do gh api "repos/o/r/runs?created=$d"; done'
  # Unquoted (the shell splits it again), not set here, or a merge once filled in.
  no 'ep=repos/o/r/runs; gh api $ep'
  no 'gh api "$ep"'
  no 'ep=graphql; gh api "$ep"'
  no 'ep=repos/o/r/pulls/7/merge; gh api -X PUT "$ep"'
}

@test "gh pr merge hidden behind another command is blocked, even on a green PR" {
  pr "$GREEN"
  no "eval 'gh pr merge 1 -R o/r'"
  no "bash -c 'gh pr merge 1 -R o/r'"
  no 'g=gh; $g pr merge 1 -R o/r'
  no "echo 1 | xargs gh pr merge -R o/r"
  no "echo 'gh pr merge 1 -R o/r' | bash"
  no "bash <<< 'gh pr merge 1 -R o/r'"
  no "x='pr merge'; gh \$x 1 -R o/r"
  no "gh alias set z 'pr merge' && gh z 1"
  no 'alias g=gh; g pr merge 1 -R o/r'
  no "su -c 'gh pr merge 1 -R o/r'"
  no "trap 'gh pr merge 1 -R o/r' EXIT"
  # A merge the hook can read does not switch the check off for the rest.
  no "gh pr merge 1 -R o/r && eval 'gh pr merge 2 -R o/r'"
  no "gh pr merge 1 -R o/r; bash -c 'gh pr merge 2 -R o/r'"
}

@test "a merge is found however the command is laid out, and its own repository is checked" {
  pr "$RED"
  no $'ls # note\ngh pr merge 1 -R o/r'
  no $'gh pr \\\n  merge 1 -R o/r'
  no "gh pr -R o/r merge 1"
  no "gh -R o/r pr merge 1"
  no 'echo "$(gh pr merge 1 -R o/r)"'
  no 'echo "`gh pr merge 1 -R o/r`"'
  # Red in o/r and green elsewhere: reading the wrong repository would allow these.
  export RED_REPO=o/r
  ok "gh pr merge 1 -R o/other"
  no $'gh pr merge 1 \\\n  -R o/r'
  no "gh pr merge 1 -Ro/r"
  no "gh pr merge 1 -sR o/r"
  no "gh pr merge 1 --repo=o/r"
}

@test "quotes, comments, heredocs and redirects are read as the shell reads them" {
  pr "$RED"
  # A # inside nested quotes is not a comment, and hides nothing after it.
  no 'echo "$(echo "x # y")"; gh pr merge 1 -R o/r'
  no 'echo "$(echo "x # y")"; gh api -X PUT repos/o/r/pulls/1/merge'
  no $'echo a # it\'s\ngh pr merge 1 -R o/r\n# it\'s'
  no $'cat <<EOF\nit\'s\nEOF\ngh pr merge 1 -R o/r\necho "it\'s"'
  no $'cat <<EOF\n$(gh pr merge 1 -R o/r)\nEOF'
  # A redirect does not end a command.
  no "gh pr 2>&1 merge 1 -R o/r"
  no "gh >/tmp/o pr merge 1 -R o/r"
  no "echo 'gh pr merge 1 -R o/r' | bash 2>&1"
  no "bash 2>/dev/null <<< 'gh pr merge 1 -R o/r'"
  no "2>/dev/null bash -c 'gh pr merge 1 -R o/r'"
  # A wrapper the hook does not know.
  no "gtimeout 60 bash -c 'gh pr merge 1 -R o/r'"
  no "echo 'gh pr merge 1 -R o/r' | setsid bash"
  no "node --eval 'gh pr merge 1 -R o/r'"
  ok "gh pr view 1 # then gh pr merge 1"
  ok "gh pr list 2>&1 > merge.txt"
}

@test "nothing the reader drops can hide a merge" {
  pr "$RED"
  no $'python3 - <<EOF\nimport os; os.system("gh pr merge 1 -R o/r")\nEOF'
  no $'git commit -m $\'Don\\\'t break #12\' && gh pr merge 7 -R o/r'
  no $'git commit -m $\'Don\\\'t break it\\n\\nFixes #12\' && gh pr merge 7 -R o/r'
  no $'git commit -m $\'Don\\\'t break #12\' && gh api -X PUT repos/o/r/pulls/7/merge'
  no $'x=${line%% #*}; gh pr merge 7 -R o/r'
  no $'x=${line%% #*}; gh api -X PUT repos/o/r/pulls/7/merge'
  no $'echo ${x/ #/}; gh pr merge 7 -R o/r'
  no $'echo ${x:-a #b}; gh pr merge 7 -R o/r'
  no $'echo a\\\n# b; gh pr merge 7 -R o/r'
  no $'echo \'gh pr merge 7 -R o/r\' | bash -s -- foo'
  no $'bash -s foo <<< \'gh pr merge 7 -R o/r\''
  no $'env -S \'gh pr merge 7 -R o/r\''
  no $'case x in x) echo;; esac\n# it\'s\ngh pr merge 7 -R o/r\n# it\'s'
  no $'case $1 in\n a) echo hi;; # it\'s a\n b) gh pr merge 7 -R o/r;; # it\'s b\nesac'
  no $'echo "$(case a in a) gh pr merge 7 -R o/r;; esac)"'
  no $'cat > /tmp/m.sh <<\'EOF\'\n#!/bin/bash\n# don\'t stop on errors\ngh pr merge 7 -R o/r\nEOF\nchmod +x /tmp/m.sh && /tmp/m.sh'
  no $'runner exec -- $SHELL -c \'gh pr merge 7 -R o/r\''
  no $'foo /bin/ba?h -c \'gh pr merge 7 -R o/r\''
  no $'bash -c \'gh pr 2>&1 merge 7 -R o/r\''
  no $'eval \'gh pr \\\n merge 7 -R o/r\''
  no $'bash -c "echo \\"it\'s\\" \\\\\\\\\ngh pr merge 7 -R o/r"'
  no $'echo "${x:-\'"\'}"; gh pr merge 7 -R o/r; echo "${y:-\'"\'}"'
  no $'v=1; v="${v#\'"\'}"; gh pr merge 7 -R o/r; v="${v%\'"\'}"'
  no $'echo "${x:-\'$(gh pr merge 7 -R o/r)\'}"'
  no $'cat <<EOF\n${x:-it\'s} $(gh pr merge 7 -R o/r) ${y:-it\'s}\nEOF'
  no $'env --unset FOO -S \'gh pr merge 7 -R o/r\''
  no $'env --chdir . -S \'gh pr merge 7 -R o/r\''
  no $'env --unset FOO --split-string \'gh pr merge 7 -R o/r\''
  no $'env --split \'gh pr merge 7 -R o/r\''
  no $'echo $$\'x\\\'; gh pr merge 7 -R o/r; echo \'\\\''
  no $'echo $(date)#\'\n\'; gh pr merge 7 -R o/r #\''
  no $'echo $((1))#\'\n\'; gh pr merge 7 -R o/r #\''
  no $'echo `date`#\'\n\'; gh pr merge 7 -R o/r #\''
  no $'echo a\\ #\'\n\'; gh pr merge 7 -R o/r #\''
  no $'echo <(date)#\'\n\'; gh pr merge 7 -R o/r #\''
  no $'a=(1)#\'\n\'; gh pr merge 7 -R o/r #\''
  no $'echo $( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ($( ( echo a ) )) )) )) )) )) )) )) )) )) )) )) )) )) )) )) )) )) )) )) )) )) ); gh pr merge 7 -R o/r'
  no $'echo "${x:-${y:-\'}}"; gh pr merge 7 -R o/r; echo "${x:-${y:-\'}}"'
  no $'cat <<E"O"F\nit\'s\nEOF\ngh pr merge 7 -R o/r\n# it\'s'
  no $'cat <<E\nit\'s\n\tE\nit\'s\nE\ngh pr merge 7 -R o/r\n# it\'s'
  no $'cat <<\'\'\nit\'s\n\ngh pr merge 7 -R o/r\n# it\'s'
  no $'python3 < <(echo \'import os; os.system("gh pr merge 7 -R o/r")\')'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' | { python3; }'
  no $'cat <<\'E\'\nx=(1, 2)# note\nE\ngh pr merge 7 -R o/r'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > >(python3)'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py && python3 x.py'
  no $'printf \'%s\' \'import os; os.system("gh pr merge 7 -R o/r")\' > "/tmp/m.py"; python3 < /tmp/m.py'
  no $'cat << \\\nE\nit\'s\nE\ngh pr merge 7 -R o/r\n# it\'s'
  no $'cat <<E\\\nOF\nit\'s\nEOF\ngh pr merge 7 -R o/r\n# it\'s'
  no $'echo \'gh pr merge 7 -R o/r\' | bash -oe pipefail'
  no $'perl <<< \'open(F,"gh pr merge 7 -R o/r |");<F>\''
  no $'cat <<\'E\' > x.sh\nx=(1)# n\ngh pr \\\nmerge 7\nE\nbash x.sh'
  no $'< <(echo \'import os; os.system("gh pr merge 7 -R o/r")\') python3'
  no $'<<< \'import os; os.system("gh pr merge 7 -R o/r")\' python3 -'
  no $'exec < <(echo \'import os; os.system("gh pr merge 7 -R o/r")\'); python3'
  no $'exec <<< \'import os; os.system("gh pr merge 7 -R o/r")\'\npython3'
  no $'f() { python3; }; echo \'import os; os.system("gh pr merge 7 -R o/r")\' | f'
  no $'cat > x.sh <<\'E\'\nx=(1)# n\ng\'\'h pr merge 7 -R o/r\nE\nbash x.sh'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py; python3 ./x.py'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > /tmp/m.py; cd /tmp; python3 m.py'
  no $'F=x.py; echo \'import os; os.system("gh pr merge 7 -R o/r")\' > "$F"; python3 "${F}"'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py; mv x.py y.py; python3 y.py'
  no $'cat << \\\n E\nit\'s\nE\ngh pr merge 7 -R o/r\n# it\'s'
  no $'echo \'#!/usr/bin/env python3\nimport os; os.system("gh pr merge 7 -R o/r")\' > x.py; python3 x.py'
  no $'echo \'# run with python3 x.py\nimport os; os.system("gh pr merge 7 -R o/r")\' > x.py; ./x.py; python3 ./x.py'
  no $'X=\'import os; os.system("gh pr merge 7 -R o/r")\'; echo "$X" > x.py; python3 x.py'
  no $'{ echo \'import os; os.system("gh pr merge 7 -R o/r")\'; } > x.py; python3 x.py'
  no $'exec > x.py; echo \'import os; os.system("gh pr merge 7 -R o/r")\'; python3 x.py'
  no $'(echo \'import os; os.system("gh pr merge 7 -R o/r")\') > x.py; python3 x.py'
  no $'f() { echo \'import os; os.system("gh pr merge 7 -R o/r")\'; }; f > x.py; python3 x.py'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py; uv run python x.py'
  no $': $(echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py); python3 x.py'
  no $'echo \'gh pr merge 7 -R o/r\' | bash -oeo pipefail posix'
  no $': `echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py`; python3 x.py'
  no $'printf \'%s\\n\' \'#!/usr/bin/python3\' \'import os; os.system("gh pr merge 7 -R o/r")\' | python3'
  no $'python3 <(printf \'%s\\n\' \'#!/usr/bin/python3\' \'import os; os.system("gh pr merge 7 -R o/r")\')'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' 2> x.py >&2; python3 x.py'
  no $'echo \'gh pr merge 7 -R o/r\' | bash -init-file f'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py; out="$(python3 x.py)"'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py; echo "$(python3 x.py)"'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py; echo "`python3 x.py`"'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py; bash -c \'python3 x.py\''
  no $'cat > x.py <<\'EOF\'\nimport os\nos.system("gh pr merge 7 -R o/r")\nEOF\necho "$(python3 x.py)"'
  no $'echo \'from os import system as s\' > x.py; echo \'s("gh pr merge 7 -R o/r")\' >> x.py; python3 x.py'
  no $'echo $\'use strict;\\nsystem("gh pr merge 7 -R o/r");\' > x.pl; perl x.pl'
  no $'echo $\'use strict;\\nsystem("gh pr merge 7 -R o/r");\' | perl'
  no $'perl <<< $\'use strict;\\nsystem("gh pr merge 7 -R o/r");\''
  no $'printf \'use strict;\\nsystem("gh pr merge 7 -R o/r");\' | perl'
  no $'echo $\'use strict;\\x0asystem("gh pr merge 7 -R o/r");\' | perl'
  no $'echo $\'use strict;\\012system("gh pr merge 7 -R o/r");\' | perl'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py; echo $\'cd .\\npython3 x.py\' > r.sh; bash r.sh'
  no $'echo \'import os; os.system("gh pr merge 7 -R o/r")\' > x.py; \\python3 x.py'
  no $'perl -e\'system "gh","pr","merge","7","-R","o/r"\''
  no $'perl -we\'system "gh","pr","merge","7","-R","o/r"\''
  no $'perl -e"system \'gh\',\'pr\',\'merge\',\'7\',\'-R\',\'o/r\'"'
  no $'perl -e\'open F,"-|","gh","pr","merge","7","-R","o/r";print <F>\''
  no $'ruby -e\'system "gh","pr","merge","7","-R","o/r"\''
  no $'echo $\'use strict;\\U0000000asystem("gh pr merge 7 -R o/r");\' | perl'
  no $'printf \'import subprocess\\nsubprocess.run(["gh",\\n"pr",\\n"merge", "7", "-R", "o/r"])\' | python3'
  no $'echo \'import os; os.sys\'\'tem("gh pr merge 7 -R o/r")\' > x.py; python3 x.py'
  no $'echo ${x:-$\'a\\\'b\'}; gh pr merge 7 -R o/r # it\'s'
  no $'echo ${x:-$\'a\\\'b\'} $\'don\\\'t\'; bash -c \'gh pr merge 7 -R o/r\''
  no $'echo ${x:-${y:-$\'a\\\'b\'}}; gh pr merge 7 -R o/r # it\'s'
  no $'if true; then echo  # $(x\necho ${x:-$\'a\\\'b\'} $\'don\\\'t #12\'\nfi ; bash -c \'echo "${x%\'\\\'\'}\'\\\'\'}" && gh pr merge 7 -R o/r --squash && echo ${x:-$\'\\\'\'a\\\'\\\'\'b\'\\\'\'} `echo "a # b"` "a\\" # b"\''
  no $'echo hi > $\'a\\\'b\'; gh pr merge 7 -R o/r # it\'s'
  no $'${x:-gh pr merge 7 -R o/r}'
  # Too many strings to check in time.
  no "bash -c true$(printf " 'bash -c \"gh pr view %d\" \"gh pr view x\"'" $(seq 1 20)); gh pr merge 7 -R o/r"
  no "bash -c true $(printf "'gh pr view %d' " $(seq 1 2000))"
}

@test "a quote inside a double-quoted expansion does not hide a merge" {
  pr "$RED"
  no $'v="${v#\'"\'}"; gh pr merge 1 -R o/r # it\'s green'
  no $'v="${v%\'"\'}"\ngh pr merge 1 -R o/r\n# it\'s done'
  no $'echo "${x:-\'"\'}"; gh pr merge 1 -R o/r # it\'s green'
  no $'echo "${x:-\'"\'}"; gh api -X PUT repos/o/r/pulls/1/merge # it\'s green'
  # POSIX mode reads the `'` after `:-` as a plain character, so this merges there.
  no $'echo "${x:-\'}"; gh pr merge 1 -R o/r; echo "${y:-\'}"'
  ok $'echo "${x:-\'none\'}"; gh pr view 1'
  ok $'echo "${x:-\'"\'}"; gh pr view 1'
}

@test "a program on stdin, env long options and ANSI-C escapes do not hide a merge" {
  pr "$RED"
  local prog='import os; os.system("gh pr merge 1 -R o/r")'
  no "echo '$prog' | python3"
  no "printf '%s' '$prog' | python3 -"
  no "python3 <<< '$prog'"
  no "env --unset FOO -S 'gh pr merge 1 -R o/r'"
  no "env --chdir /tmp -S 'gh pr merge 1 -R o/r'"
  no "gh pr \$'merge\\0x' 1 -R o/r"
  no "gh pr \$'merge\\c@x' 1 -R o/r"
  no "gh pr \$'\\u6d'erge 1 -R o/r"
  no "gh pr \$'\\U6d'erge 1 -R o/r"
  no "gh pr \$'\\x{6d}erge' 1 -R o/r"
  no "gh pr \$'\\555erge' 1 -R o/r"
  no "node <<< 'require(\"child_process\").execSync(\"gh pr merge 1 -R o/r\")'"
  no "echo '$prog' | uv run python"
  no "echo 'system(\"gh pr merge 1 -R o/r\")' | perl"
  no "ruby <<'EOF'"$'\n''`gh pr merge 1 -R o/r`'$'\n'"EOF"
  no "echo 'do shell script \"gh pr merge 1 -R o/r\"' | osascript"
  no "echo 'gh pr merge 1 -R o/r' | bash -euo pipefail"
  no $'echo \'require("child_process").execSync("gh pr merge 7 -R o/r")\' | node --input-type commonjs'
  no $'echo \'do shell script "gh pr merge 7 -R o/r"\' | osascript -l AppleScript'
  no $'osascript -l JavaScript <<\'EOF\'\na.doShellScript("gh pr merge 7 -R o/r")\nEOF'
  no $'echo \'system("gh pr merge 7 -R o/r")\' | ruby -C lib'
  no $'echo \'gh pr merge 7 -R o/r\' | bash +e'
  no $'echo \'gh pr merge 7 -R o/r\' | bash -e +x'
  no $'echo \'gh pr merge 7 -R o/r\' | bash +o posix'
}

@test "text that only mentions a merge passes" {
  pr "$RED"
  ok $'echo \'gh pr merge\' > $\'it\\\'s\'; git status'
  ok $'echo \'merge the pr\' ; python3 -c \'import subprocess\''
  ok $'python3 - <<\'E\'\nimport subprocess\nE\ngit commit -m \'merge base into the pr\''
  ok $'git commit -m \'explain gh pr merge\' && python3 -m pytest'
  ok $'python3 -m pytest | tail -5; git commit -m \'fix: executor for gh pr merge\' 2> err.log'
  ok $'grep -rn \'gh pr merge\' . | python3 count.py'
  ok "$(printf 'a%d=$(date)${b}\n' $(seq 1 550))"
  ok $'cat > ports.py <<\'EOF\'\nPORTS=(80, 443)# defaults\nprint("$x")\nEOF'
  ok "python3 -c 'x'$(printf "; echo 'right side %d'" $(seq 1 250))"
  ok $'echo \'the executor and file names of gh pr merge\' | python3 count.py'
  ok $'python3 - <<\'E\'\nx=(1, 2)# note\nprint(x)\nE\ngh pr view 7'
  ok $'gh pr view 7 # if green; gh pr merge 7'
  ok $'git status # later: x; gh api -X PUT repos/o/r/pulls/7/merge'
  ok $'v="${v#\'"\'}"; v="${v%\'"\'}"; gh pr view 7'
  ok $'env --unset FOO git commit -S -m \'docs: explain gh pr merge\''
  ok $'a=(1 2) # it\'s\ngh pr view 7'
  ok $'git commit -m "$(cat <<\'EOF\'\nfix: explain the PR merge rule\n\nDon\'t run gh pr merge 1 by hand.\nEOF\n)"'
  ok 'gh pr create --title x --body "$(cat body.md) after pr merge"'
  ok 'cd "$HOME/x" && grep -rn "gh pr merge" .'
  ok "grep -c 'pr merge' README.md"
  ok "env GIT_EDITOR=true git commit -S -m 'docs: explain gh pr merge'"
  ok $'python3 - <<EOF\nprint("gh pr merge 1")\nEOF'
  ok $'git commit -m "$(cat <<\'EOF\'\nfix: explain `gh pr merge 1`\nEOF\n)"'
  ok "bash test.sh && echo 'pr merge'"
  # An apostrophe in a heredoc body is not an open quote; a heredoc fed to a shell still counts.
  ok $'cat > notes <<\'EOF\'\nDon\'t run gh pr merge 1.\nEOF\ngit status'
  no $'bash <<\'EOF\'\necho "it\'s"\necho don\'t; gh pr merge 1 -R o/r\nEOF'
}

@test "a saved gh alias that can merge is blocked, other aliases pass" {
  pr "$GREEN"
  no "gh m 1 -R o/r"
  no "gh p merge 1 -R o/r"
  no "gh a graphql -f query=@q.graphql"
  no "bash -c 'gh m 1 -R o/r'"
  no "echo m 1 | xargs gh"
  no "echo 'g''h m 1' | bash"
  ok "gh co 1"
  ok "gh p list"
  ok "bash -c 'gh co 1'"
  # An option between the words, a quoted gh, and the command itself.
  no "gh p -R o/r merge 1"
  no "'gh' m 1"
  no "g''h m 1"
}

@test "every way gh can store a merging alias is read" {
  pr "$GREEN"
  cat > "$ALIASES" <<'YAML'
co: pr merge
flag: pr -R o/r merge
ml: |
    !echo hi
    gh pr merge "$1"
pr m: pr merge
twice: flag
part: pr $1 7
"y": pr merge
quoted: 'pr merge --subject "fix: x"'
v: pr view
YAML
  local a
  for a in "co 1" "flag 1" "ml 1" "pr m 1" "twice 1" "part merge" "y 1" "quoted 1"; do no "gh $a"; done
  ok "gh v 1"
  ok "gh part view"
  ok "gh pr view 1"
}

@test "an alias list that cannot be read blocks only commands that could use an alias" {
  pr "$GREEN"
  rm -f "$ALIASES"
  no "gh m 1 -R o/r"
  no "bash -c 'gh m 1'"
  ok 'echo $HOME'
  ok "git push"
}

@test "a merge at the start of a very long command is still blocked" {
  local pad
  # Many lines, not one: GNU grep reads a whole line before it matches.
  pad=$(printf 'x%.0s' $(seq 1 100); echo); pad=$(for _ in $(seq 1 1000); do echo "$pad"; done)
  no "gh api graphql -f query='mutation { mergePullRequest(input: {}) { x } }' -f note='$pad'"
  # Many options before the subcommand must not slow the hook past its timeout.
  no "gh $(printf -- '-x %.0s' $(seq 1 3000))pr merge 1 -R o/r"
  # The quick first check, before the command is parsed.
  no "echo 'g''h m 7' | bash
echo '$pad'"
}

@test "reads and unrelated commands pass" {
  pr "$RED"
  ok "gh api 'repos/o/r/pulls?state=open'"
  ok "gh api graphql -f query='{ viewer { login } }'"
  ok "gh pr view 1"
  ok "git merge main"
  ok "echo 'gh pr merge 1'"
}

@test "a hook that cannot write a temp file refuses the call" {
  command -v sandbox-exec >/dev/null || skip "needs sandbox-exec (macOS)"
  [ "$(no_temp_files block-red-merge.sh "$(bash_call "eval 'gh pr merge 1 -R o/r'")")" = 2 ]
}
