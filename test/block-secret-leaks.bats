#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
load helpers

H=block-secret-leaks.sh
FETCH='gcloud secrets versions access latest --secret=x'
no() { expect block "$H" "$(bash_call "$@")"; }
ok() { expect allow "$H" "$(bash_call "$@")"; }

setup() {
  unset AGENT_GUARDS_PROTECTED_DIR AGENT_GUARDS_AUTH_ORIGINS
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME/.config/acme/sessions" "$HOME/.config/git" "$HOME/repo/src"
  touch "$HOME/.config/acme/sessions/state.json" "$HOME/.config/acme/api.env" "$HOME/.config/git/config"
}
protect() { export AGENT_GUARDS_PROTECTED_DIR="$HOME/.config/acme"; }

@test "a fetch run by an interpreter that reads its program from stdin is blocked" {
  no "$FETCH | python3 -"
  no "$FETCH | python3 /dev/fd/0 arg"
  no "security find-generic-password -s api -w | bash -s"
  no "gcloud --project p secrets versions access latest --secret=x | python3 -"
  no "python3 -u - <<'EOF'
import subprocess
print(subprocess.check_output(['gcloud','secrets','versions','access','latest','--secret=x']))
EOF"
}

@test "a fetch that prints the value is blocked" {
  no "$FETCH"
  no "cd /tmp && $FETCH 2>&1"
  no "aws secretsmanager get-secret-value --secret-id x; echo done"
  no "op read op://vault/item/password"
  no "op item get x --fields password --reveal"
  no "vault kv get secret/x"
  no "security find-generic-password -s x -g"
  no "echo \$($FETCH)"
  no "echo \"\$($FETCH)\" > /dev/stderr"
  no "$FETCH > /proc/self/fd/2"
  no "$FETCH | tee /tmp/k"
  no "$FETCH | (cat)"
  no "$FETCH | grep -e -q"
  no "cat <($FETCH)"
  no "true > /tmp/a & $FETCH"
  no "cat > notes <<'EOF'
hello
EOF
$FETCH"
  no "echo \"x <<EOF\"
$FETCH"
}

@test "a captured or saved value that is printed later is blocked" {
  no "X=\$($FETCH); echo \$X"
  no "X=\$($FETCH); Y=\$X; printf %s \"\$Y\""
  no "$FETCH > /tmp/s && cat /tmp/s"
  no "$FETCH --out-file=/tmp/s; python3 -m json.tool < /tmp/s"
}

@test "a value that is captured, saved or piped to a tool that keeps it passes" {
  ok "TOKEN=\$($FETCH) && gh api user"
  ok "$FETCH | wc -c"
  ok "$FETCH | grep -q foo"
  ok "$FETCH | gh auth login --with-token"
  ok "$FETCH | docker login -u u --password-stdin"
  ok "$FETCH > /tmp/k 2>/dev/null"
  ok "$FETCH --out-file=/tmp/k"
  ok "curl -sf -H \"Authorization: Bearer \$($FETCH)\" https://example.invalid"
  ok "gcloud secrets versions list --secret=x"
  ok "git commit -m 'docs: the container runs gcloud secrets versions access'"
  ok "cat > notes.md <<'EOF'
run: $FETCH
EOF"
}

@test "gcloud run output that can include env values is blocked" {
  no "gcloud run services describe api --region us-central1"
  no "gcloud run jobs describe x --format=yaml"
  no "gcloud run services describe x --format='value(spec.template.spec.containers)'"
  no "gcloud run services describe x --format='value(status.url)'; gcloud run services describe y"
  no "gcloud run services list --format='value(name)' --format=yaml"
  no "gcloud run revisions describe r1 --format='value(name)' --log-http"
  ok "gcloud run services describe x --format='value(status.url)'"
  ok "gcloud run services list --region us-central1"
}

@test "browser request headers are blocked, everywhere or only on the origins you list" {
  local t=mcp__playwright__browser_network_requests
  expect block "$H" "$(mcp_call $t '{"includeHeaders":true}')"
  expect block "$H" "$(mcp_call $t '{"url":"https://other.invalid/x","headers":true}')"
  expect allow "$H" "$(mcp_call $t '{}')"
  export AGENT_GUARDS_AUTH_ORIGINS='app\.example\.com|localhost'
  expect block "$H" "$(mcp_call $t '{"url":"https://app.example.com/x","headers":true}')"
  expect block "$H" "$(mcp_call $t '{"filter":"graphql","includeHeaders":true}')"
  expect allow "$H" "$(mcp_call $t '{"url":"https://other.invalid/x","headers":true}')"
}

@test "protected folder: every spelling of a read is blocked" {
  protect
  ln -s "$HOME/.config/acme/sessions" "$HOME/link"
  no 'cat ~/.config/acme/sessions/state.json'
  no 'cat "$HOME"/.config/acme/api.env'
  no 'cd ~/.config && cat acme/api.env'
  no 'D=~/.config/acme; cat $D/api.env'
  no 'cat ~/.c*/a*/s*/*'
  no 'cat ~/.{config,x}/acm?/*'
  no 'cat ~/.CONFIG/ACME/api.env'
  no 'cat ~/.c""onfig/ac""me/api.env'
  no 'echo "$(< ~/.config/acme/api.env)"'
  no "cat $HOME/link/state.json"
  no 'cat */s*' "$HOME/.config/acme"
  no 'ls -R ~/.config/acme'
  no "python3 - <<'EOF'
import subprocess
subprocess.run(['cat','~/.config/acme/api.env'])
EOF"
  no 'ls ~/.config/acme
cat ~/.config/acme/api.env'
}

@test "protected folder: a tree walk that starts above it is blocked" {
  protect
  no 'find ~ -name "*.env" -exec cat {} +'
  no 'tar cf - ~/.c* | base64'
  no 'grep -r token ~/.config'
  no 'cd && tar cf - . | base64'
  no "cd $BATS_TEST_TMPDIR && grep -r token home"
}

@test "protected folder: listing it, other folders and repo work pass" {
  protect
  ok 'ls -la ~/.config/acme'
  ok 'test -f "$HOME/.config/acme/api.env"'
  ok 'mkdir -p ~/.config/acme'
  ok 'cat ~/.config/git/config'
  ok 'cat ~/.c*/git/config'
  ok 'cat README.md' "$HOME/repo"
  ok 'cd src && grep -rn foo .' "$HOME/repo"
  ok 'tar cf - src | base64' "$HOME/repo"
  ok 'grep -rn acme docs/' "$HOME/repo"
}

@test "protected folder: ~ works in the setting, a folder outside home is refused, unset checks nothing" {
  ok 'cat ~/.config/acme/api.txt'
  AGENT_GUARDS_PROTECTED_DIR='~/.config/acme/' no 'cat ~/.config/acme/api.env'
  AGENT_GUARDS_PROTECTED_DIR=/etc no 'git status'
}

@test "a long heredoc is checked well inside the hook timeout" {
  protect
  local body start
  body=$(for i in $(seq 1 1500); do printf 'word%d alpha beta.gamma src/file%d.ts the a of to in is ok\n' "$i" "$i"; done)
  start=$SECONDS
  no "cat <<EOF > out.txt
$body
EOF
cat ~/.c*/a*/s*/*" "$HOME/repo"
  [ $((SECONDS - start)) -lt 10 ]
}

@test "a hook that cannot write a temp file refuses the call" {
  command -v sandbox-exec >/dev/null || skip "needs sandbox-exec (macOS)"
  [ "$(no_temp_files block-secret-leaks.sh "$(bash_call "gcloud secrets versions access latest --secret=x")")" = 2 ]
}
