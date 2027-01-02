# dotfiles

Dev environment configs for Codespaces and devcontainers.

## What's managed

| File | Target | Method |
|------|--------|--------|
| `.claude/` | `~/.claude/` | Codespace: copy to `/workspaces/.claude-files/`, symlink `~/.claude` → there. Otherwise: copy `.claude.json`/`settings.json` as defaults (no-clobber), symlink `hooks/`. |
| `.config/Code/User/settings.json` | VS Code user settings | symlink |
| `.config/Code/User/keybindings.json` | VS Code keybindings | symlink |
| `.config/workspaces/settings.json` | `/workspaces/.vscode/settings.json` | copy, only if no file is there; see below |
| `.config/rtk/config.toml` | RTK CLI config | symlink |
| `.config/editorconfig` | `~/.editorconfig` | symlink |
| `.config/gitmessage` | `~/.gitmessage` | symlink |
| `.config/wakatime.cfg` | `~/.wakatime.cfg` | copy (extension mutates it) |
| `scripts/disk-cleanup.sh` | `/workspaces/disk-cleanup.sh` | symlink; also appends its `repair` hook to `~/.bashrc`/`~/.zshrc` (idempotent) |
| `scripts/install-agent-sdk.sh` | user site of the uv-managed `python3.13` | runs it: pinned `claude-agent-sdk` install, see below |

### Claude Code in Codespaces

`~/.claude` is symlinked to `/workspaces/.claude-files/` for rebuild persistence. On install, existing content is merged with no-clobber priority:

1. **Existing `.claude-files/`** — preserved (previous rebuild state)
2. **`~/.claude/` real dir** — merged in (Claude Code may have initialized first)
3. **Dotfiles defaults** — layered last, never overwrites runtime files

This means Claude Code can run before or after dotfiles — credentials, sessions, and hooks are preserved either way.

### Claude Code outside Codespaces

`.claude.json` and `settings.json` are seeded via no-clobber copy, not symlinked — Claude Code rewrites both via temp+rename, which replaces a file symlink with a regular file and silently breaks it on first write (see [qte77/claude-code-plugins#199](https://github.com/qte77/claude-code-plugins/issues/199) failure mode 1). `hooks/` stays a symlink since directories aren't affected by that failure mode.

### Claude settings that differ from the repository

On both paths `settings.json` is seeded once and never overwritten, so later changes to `.claude/settings.json` don't reach a machine that already has the file. When the two files differ, `install.sh` prints a warning with a `diff -u` command to review them, and leaves the local file as it is. Copy the wanted changes by hand.

### Claude Agent SDK for security-guidance

The security-guidance plugin's hooks run on the first `python3.13` on `PATH` and build their own
SDK venv only when that interpreter cannot import `claude_agent_sdk`. `install.sh` therefore runs
`scripts/install-agent-sdk.sh`, which installs one pinned `claude-agent-sdk` version (`SDK_VERSION`
in the script) into the user site of uv's managed Python 3.13 with `uv pip install --target`.

- It skips, with a one-line reason, when uv is missing, when uv has no managed Python 3.13, when
  the `python3.13` on `PATH` is a different interpreter, when the user site is disabled, or when
  the pinned version already imports. It never installs a Python and never touches the system
  Python.
- A failed install prints a warning; the rest of `install.sh` still runs.
- The SDK and its dependencies take several hundred MiB (the plugin's own SDK venv was about
  440 MiB on a Codespace); `--no-cache` keeps uv from storing a second copy.
- Another installed SDK version is replaced by the pin, so a pin bump upgrades on the next
  `install.sh` run. A pinned install whose metadata is present but that no longer imports (for
  example after an interrupted install) is installed again with `--reinstall`.
- uv config files are ignored (`--no-config`), both in the directory `install.sh` runs in and
  your own (`~/.config/uv/uv.toml`), so the install always uses uv's defaults (PyPI). Only the SDK itself is pinned; its dependencies resolve to their newest
  matching versions at install time.
- If uv or its managed Python 3.13 only arrives after dotfiles ran, run `install.sh` again. In a
  polyforge Codespace that is `make setup_dotfiles` after the first attach.
- Unverified: which setup step creates the `python3.13` link in `~/.local/bin` on a fresh
  Codespace (none in polyforge does), and that the plugin then skips its own venv. The hook
  behaviour above was read from plugin version 2.0.21; the first Codespace rebuild with these
  dotfiles is the live check.

### VS Code settings for `/workspaces`

A VS Code window opened on `/workspaces` sees every repo at once. The settings keep it from watching
or searching generated trees (`node_modules`, virtual environments, caches, `.git/objects`, `.next`,
`.turbo`, `target`), `.codespaces` and Claude data (`.claude-files`, `.claude-archive`,
`.claude/worktrees`). Less disk load is the expected benefit; it has not been measured.

- Search in that window skips the excluded folders and does not follow symlinks.
- That includes `.claude-files`, which also holds your own Claude settings, rules and hooks: search
  does not find them there.
- `target` matches every folder with that name, not only Rust build output.
- The Explorer may not refresh on its own when files in an unwatched folder change.
- npm scripts are no longer detected as tasks.
- They apply only to a window opened on `/workspaces` itself, not on a single repo.
- An existing file is kept, so a later change here does not reach it; delete the file and run
  `install.sh` again to get the new version.

### SessionStart due-check

`.claude/hooks/due-check.py` reminds about recurring tasks at session start, only in the project a
task belongs to. `.claude/settings.json` wires it for `startup`, `resume`, `clear` and `fork` (a
session forked or branched from another, which may start days later, like a resumed one), not for
`compact`. It reads the tasks from `~/.claude/due-check.json` and nowhere else, so a cloned repo
cannot add reminders. Without that file it prints nothing.

```json
{"checks": [{"name": "weekly-report", "project_dir": "/workspaces/example",
             "every_days": 7, "message": "The weekly report is due."}]}
```

- `name`: lowercase letters, digits and hyphens; it names the stamp file
  `~/.claude/dotfiles-state/due-check/<name>`.
- `project_dir`: absolute path, compared with the session's `CLAUDE_PROJECT_DIR` (or the `cwd` on
  stdin) after resolving symlinks.
- `every_days`: whole number, at least 1.
- `message`: the reminder text, at most 500 characters.

A task is due when its stamp date is `every_days` or more days old, or when the stamp is missing,
not `YYYY-MM-DD`, or in the future. Due tasks print as SessionStart JSON (shown to you and added to
Claude's context), with the stamp path to write today's date to when done. The hook writes nothing,
so the stamp directory does not exist until the first stamp; the reminder says to create it
(`mkdir -p ~/.claude/dotfiles-state/due-check`). The list is cut to 9,000 characters, with a count
of the tasks left out, because Claude Code caps each hook output string at 10,000 characters. The
stamp's own text is never printed. A broken config prints one warning line; the hook always exits 0. In a Codespace,
`~/.claude` lives under `/workspaces`, so stamps survive a rebuild.

Existing machines keep their own `settings.json` (copied no-clobber), so the wiring above reaches
only new installs; add the `SessionStart` entry by hand elsewhere.

Tests: `uv run --no-project --with pytest pytest tests`. CI (`.github/workflows/tests.yml`) runs
them, plus `shellcheck scripts/*.sh`, on pull requests into main and on pushes to main.

### Project scaffolding

These files are not deployed to `~/` — they exist as templates for copying into new projects (manually or via CC workspace plugins):

| File | Purpose |
|------|---------|
| `.gitmessage` | Conventional commits template (`git config commit.template`) |
| `.github/ISSUE_TEMPLATE/` | Bug report, question, feature request |
| `.github/PULL_REQUEST_TEMPLATE.md` | PR checklist with conventional commit types |
| `CONTRIBUTING.md` | Generic dev workflow and code standards |
| `CHANGELOG.md` | Keep a Changelog scaffold |

Agent governance files (`AGENTS.md`, `AGENT_LEARNINGS.md`, `AGENT_REQUESTS.md`) are **not** managed here — they belong in the [CC plugins](https://github.com/qte77/claude-code-plugins) repo and are deployed by its workspace plugins.

### Codespaces dotfiles behavior

Per [GitHub docs](https://docs.github.com/codespaces/setting-your-user-preferences/personalizing-github-codespaces-for-your-account#dotfiles): Codespaces clones the configured dotfiles repo and auto-detects `install.sh` (highest priority). If no install script is found, files starting with `.` are symlinked to `~/` automatically. Since this repo has `install.sh`, the fallback never triggers — all deployment is explicit.

Changes only apply to **new** codespaces, not existing ones.

## Setup

**Codespaces** — [Settings > Codespaces > Dotfiles](https://github.com/settings/codespaces): set repo to `qte77/dotfiles`.

**Devcontainers** — add to VS Code user settings:

```json
"dotfiles.repository": "qte77/dotfiles",
"dotfiles.installCommand": "install.sh",
"dotfiles.targetPath": "~/dotfiles"
```

**Manual** — `git clone https://github.com/qte77/dotfiles ~/dotfiles && ~/dotfiles/install.sh`

## Notes

`.wakatime.cfg` is copied, not symlinked — the WakaTime extension writes `api_key` directly to the file. Set `WAKATIME_API_KEY` as a Codespaces secret instead.
