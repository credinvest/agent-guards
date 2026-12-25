# agent-guards

Three [Claude Code hooks](https://docs.claude.com/en/docs/claude-code/hooks) that stop a coding agent from doing things a prompt can't reliably prevent.

| Hook | What it stops |
|---|---|
| [`block-secret-leaks.sh`](hooks/block-secret-leaks.sh) | Commands that would print a secret into the transcript: a bare `gcloud secrets versions access`, `op read` or `vault kv get`, a captured value echoed later, `gcloud run describe` with env values, request headers from a browser tool, and any read of a folder you name. |
| [`block-red-merge.sh`](hooks/block-red-merge.sh) | `gh pr merge` while checks are failing or pending, and merges through the GitHub API or a `gh` alias that would skip that test. |
| [`block-prod-flag-write.sh`](hooks/block-prod-flag-write.sh) | Changes to PostHog feature flags, experiments and early access features in production, by HTTP or MCP. |

We wrote these at [CRED](https://www.credplatform.com) because telling agents "never print secrets" or "never merge on red" in a prompt did not always work. A hook checks the call itself, before it runs. When it refuses, the agent sees why and can choose a safe way to do the same thing.

## Install

You need `bash`, `jq` and `python3`, plus the [GitHub CLI](https://cli.github.com) for the merge hook. The hooks run on macOS and Linux.

```sh
git clone https://github.com/credinvest/agent-guards.git ~/.agent-guards
```

Add the hooks you want to `~/.claude/settings.json`. If you already have a `hooks` or `env` block, merge these entries into it.

```json
{
  "env": {
    "AGENT_GUARDS_PROTECTED_DIR": "~/.config/myapp",
    "AGENT_GUARDS_PROD_POSTHOG_PROJECT": "12345"
  },
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash|mcp__.*",
        "hooks": [
          { "type": "command", "command": "~/.agent-guards/hooks/block-secret-leaks.sh", "timeout": 30 },
          { "type": "command", "command": "~/.agent-guards/hooks/block-prod-flag-write.sh", "timeout": 30 }
        ]
      },
      {
        "matcher": "Bash",
        "hooks": [
          { "type": "command", "command": "~/.agent-guards/hooks/block-red-merge.sh", "timeout": 30 }
        ]
      }
    ]
  }
}
```

Check that it works without touching a real secret:

```sh
echo '{"tool_name":"Bash","tool_input":{"command":"op read op://vault/item/password"}}' \
  | ~/.agent-guards/hooks/block-secret-leaks.sh; echo "exit $?"
```

It should print the reason and `exit 2`, which is how a hook refuses a call.

## Settings

All are environment variables.

| Variable | Used by | Meaning |
|---|---|---|
| `AGENT_GUARDS_PROTECTED_DIR` | secrets | A folder inside your home folder that holds credentials. Only `ls` without `-R`, `test` and `mkdir` may name it. Unset: no folder is protected. |
| `AGENT_GUARDS_AUTH_ORIGINS` | secrets | A regular expression of URLs whose request headers are secret. Unset: all of them. |
| `AGENT_GUARDS_HOLD_LABELS` | merge | Comma-separated labels that always stop a merge. Default: `do-not-merge,hold`. |
| `AGENT_GUARDS_CLEAR_LABELS` | merge | Comma-separated labels that allow a merge whatever the checks say. Default: none. |
| `AGENT_GUARDS_PROD_POSTHOG_PROJECT` | flags | The numeric id of your production project. Unset: writes to every project are refused. |

## What these do not do

These hooks catch an agent's mistakes. They are not a security boundary against someone trying to get past them.

- They read the text of a command, so a script that fetches a secret or merges a pull request from inside is not seen. A program in another language is only searched for `gh pr merge` when the command itself holds the program: inline, piped in or in a heredoc.
- Claude Code runs the call anyway if a hook times out.
- A tree walk that starts above your home folder (`find / -exec cat`) is not matched to the protected folder.
- They refuse every call they check while the temp folder cannot be written, because they cannot read the command then.
- They sometimes refuse a safe command. For example, a commit message with `gh pr merge` in it is refused when the same command names Python, Node, Perl, Ruby or osascript and also has `exec`, `system` or similar anywhere in it, even inside a word such as `filesystem`. The message says what to do instead.

Keep the real controls on: branch protection, least-privilege credentials, and separate production access.

## Tests

```sh
bats test
```

Every test uses made-up secrets and projects, and none uses the network. If you find a command that gets past a hook, open an issue with the command (and no real secret), or a pull request that adds it as a test.

## Licence

[MIT](LICENSE)
