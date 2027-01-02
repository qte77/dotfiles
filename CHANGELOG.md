# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

**Types of changes**: `Added`, `Changed`, `Deprecated`, `Removed`, `Fixed`, `Security`

## [Unreleased]

### Added

- `.github/workflows/contact-data.yml`: CI fails when a new commit holds an email address or
  phone number, in its author, message or added lines
- `.config/workspaces/settings.json`: VS Code settings for a window opened on `/workspaces`, with
  file-watcher and search excludes for generated trees and session data. `install.sh` copies them to
  `/workspaces/.vscode/settings.json` only if no file is there. See README "VS Code settings for
  `/workspaces`"
- `.github/workflows/tests.yml`: runs `shellcheck scripts/*.sh` and pytest over `tests/` (pinned
  pytest in a throwaway venv) on pull requests and pushes to main, read-only token, SHA-pinned
  checkout, on `ubuntu-26.04` (pinned, so an image move cannot turn main red unnoticed;
  `.github/actionlint.yaml` declares the label, which actionlint 1.7.12 predates). It is the
  first CI job that runs the tests; until now they ran only locally
- `.claude/hooks/due-check.py` (SessionStart: `startup`, `resume`, `clear`, `fork`): reminds about
  recurring tasks from `~/.claude/due-check.json` (name, project dir, interval in days, message of
  at most 500 characters), only in the matching project, using date stamps under
  `~/.claude/dotfiles-state/due-check/`; the reminder says to create that directory, and the output
  is cut below Claude Code's 10,000-character hook string cap. It replaces per-task copies of the
  same script. See README "SessionStart due-check"
- `scripts/install-agent-sdk.sh`, run by `install.sh`: installs a pinned `claude-agent-sdk`
  (0.2.189) into the user site of uv's managed Python 3.13 with `uv pip install --target`, so the
  security-guidance hooks can import it without building their own venv. Skips with a reason
  without uv, a managed 3.13 that is the `python3.13` on `PATH`, or an enabled user site, and when
  the pinned version already imports; replaces another installed version with the pin, reinstalls a
  pinned install that no longer imports, and ignores uv config files (`--no-config`); never touches
  the system Python; a failure only warns. Tests with stubbed `uv` and `python3.13`, and the SDK
  probe on a real interpreter, in `tests/test_install_agent_sdk.py`
- `.github/dependabot.yml`: monthly Dependabot version updates for GitHub Actions (one grouped PR)
  with a 7-day cooldown. The `qte77/.github` `lint-md-links.yml` pin is listed in `cooldown.exclude`
  so a new qte77/.github Release does not hold that bump back
- `.claude/hooks/rm-guard.py` (PreToolUse, Bash, fails closed): `rm`/`rmdir` run without a prompt only inside the scratch roots `/tmp`, `/home/vscode/wt` and `/home/vscode/cdpb`, `mkdir` also inside `/workspaces`, `rm -rf` of tool caches inside those roots and `/workspaces`; a relative `rm`, `rmdir` or `mv` target is denied, everything else asks. Policy in `.claude/hooks/rm-guard.md`, regression matrix `bash .claude/hooks/rm-guard-test.sh`; matching allow rules and a `Bash(mv:*)` ask rule in `.claude/settings.json`.
- CodeQL workflow (`.github/workflows/codeql.yaml`) scanning `python`, `actions` on every
  push, weekly and on demand; actions pinned to full commit SHAs.
- `.github/workflows/lint-actions.yml`: adopt the shared `qte77/.github` reusable
  `lint-actions` gate (actionlint + yamllint + zizmor) on push/PR/dispatch to `main`.
- `scripts/disk-cleanup.sh archive`: packs the subagent transcripts of every Claude session idle
  for 24h into one private `.tar.zst` per session under `$ARCHIVE_DIR` (default
  `$WORKSPACES/.claude-archive`), checks it against the originals (content, file count, idle
  again) and only then deletes them. Lossless; subagent JSONL compresses about 5x. `--dry-run`
  previews.
- `scripts/disk-cleanup.sh archive --transcripts`: also compresses the main transcript of each
  session idle for 24h whose Claude process has exited, to a private `.jsonl.zst` under `$ARCHIVE_DIR/transcripts/<project>/`, deleting the
  original only after the archive decompresses byte-identical to it and the file is unchanged.
  Opt-in, because Claude Code cannot list or resume such a session until it is restored
  (`zstd -d <archive> -o <projects>/<project>/<id>.jsonl`).
- `scripts/disk-cleanup.sh 1`: accepted as an explicit Tier 1 run (it was rejected as an unknown
  argument; Tier 1 is still the default).
- `scripts/disk-cleanup.sh home`: read-only list of directories of 100MB or more under HOME, three
  levels deep, with their last write, so unused tool installs show up. Claude's dirs and the
  scanned tree are left out.
- `scripts/disk-cleanup.sh`: tracked the `/workspaces` overlay-relief tool in git — it previously
  lived only at `/workspaces/disk-cleanup.sh`, outside any repo, at risk of being lost entirely on
  a full codespace rebuild (not just a resume).
- `scripts/disk-cleanup.sh`: Tier 1 now also runs `pnpm store prune`, removes superseded Claude
  CLI binaries (`~/.local/share/claude/versions/*` except the current one, plus
  `.claude-files/downloads/`) and abandoned git `tmp_pack_*` files; Tier 2 adds Codex CLI downloads
  and a pnpm store no longer in use; Tier 3 adds `.next` / `.turbo`.
- `scripts/disk-cleanup.sh`: live-session guard — Tiers 3/4 skip any repo a running process works
  in or whose artifact / git index changed in the last 24h; pnpm is left alone while pnpm runs;
  `.claude/worktrees` is never scanned.
- `scripts/disk-cleanup.sh top`: read-only list of the 20 largest dirs, 3 levels deep.
- `scripts/disk-cleanup.sh sessions [N]`: read-only list of the N (default 10) most recently used
  Claude session transcripts, with date, size and project.
- `scripts/disk-cleanup.sh` Tier 2: strips base64 screenshots from Claude session transcripts
  under `.claude-files/projects` via the new `scripts/strip-session-images.py`. Text, reasoning
  and tool calls are kept; each image becomes a one-line placeholder and is not recoverable.
  Transcripts modified in the last 2h are skipped, as a live session may still be appending.
- `scripts/disk-cleanup.sh` Tier 3: removes leftover Claude agent worktrees under
  `<repo>/.claude/worktrees/` when nothing can be lost: no live process inside, not locked, no git
  operation running, index unchanged for 24h, no uncommitted or untracked changes, only build
  artifacts among ignored files, and HEAD on a branch or remote ref. Its branch is kept.
- `scripts/disk-cleanup.sh data`: read-only list of `results`/`runs`/`snapshots`/`output(s)`/`logs`
  dirs of 10MB or more, with size, last write and whether git tracks them.
- `scripts/disk-cleanup.sh`: `purge` and `status` say whether the temp dir shares storage with the
  scanned tree, i.e. whether clearing it frees any space there.
- `tests/test_strip_session_images.py`: first tests in this repo, for the screenshot strip
  (`uv run --no-project --with pytest pytest tests`).

### Changed

- `scripts/disk-cleanup.sh archive` packs only sessions idle for `SESSION_IDLE_H` hours (default
  168, 7 days; set the variable to change it), not the 24 h `ACTIVE_AGE_H` that marks repos and
  artifacts in use, so a session paused for a few days keeps its subagent transcripts in place.
  `archive` rejects a value that is not a whole number; other modes ignore the variable
- `.claude/settings.json`: the blanket `Bash(mv:*)` ask rule is gone. The rm-guard hook already
  checks both `mv` operands: it asks for a target outside `/tmp`, `/home/vscode/wt` and
  `/home/vscode/cdpb` (and for every target in a repo), and denies a relative target. An `mv` the
  hook passes now follows the normal permission flow (permission mode; there is no allow rule for
  `mv`) instead of always asking. The hook now also asks for an `mv` after an `ln` or `cp -s`, and
  for any `rm`, `rmdir` or `mv` after an `mv`, in the same command: the link or moved path is not in
  place yet when the hook resolves the target (so `mv /tmp/a /tmp/b && mv /tmp/b /tmp/c` asks)
- `.claude/hooks/rm-guard.py`: a relative `rm`, `rmdir` or `mv` target is now denied, whatever the
  working directory, with the reason "use an absolute path for '<target>' (relative targets are
  denied)", so Claude retries with an absolute path. The cwd and `cd` resolution for these targets
  is gone. A relative tool-cache path (`node_modules`, `__pycache__` and the others) still passes,
  and `~`, `$VAR`, backticks and globs still prompt. A relative target the parser cannot place
  (as the last word before a closing `)`, after `env -u X` or `xargs`, an `rm` or `rmdir` after
  `ln` or `cp -s`, or in an unparseable command) still prompts instead of being denied. The hook still never allows.
- `.claude/hooks/rm-guard-test.sh` pins those prompting relative forms, the split-name forms next to
  a stand-in character (`r''m`, `m\v`, each after a `mkdir`; a split name alone is not seen) and the known false denials (a stand-in plus a mere mention
  of `rm` or `mv`). The redundant "never allow" line is dropped: `check` already fails on any allow.
  The unreachable stand-in test in `segments()` is removed; `main()` handles stand-ins first.
- Re-pinned the qte77/.github reusable workflow `lint-actions.yml` from v0.1.2 to the v0.1.3 tag commit: the called workflow is unchanged; the re-pin keeps every caller on one tag
- `.claude/settings.json` sets `CLAUDE_CODE_AUTO_COMPACT_WINDOW` to `200000` instead of `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` `50`: the percentage applies to the auto-compact window, so with a 200K window set at user level the pair compacted at about 100K ([env vars](https://code.claude.com/docs/en/env-vars)).
- Claude Code `.claude/settings.json` sets `BASH_MAX_OUTPUT_LENGTH` to `15000`
  ([env vars](https://code.claude.com/docs/en/env-vars));
  `.claude/scripts/statusline.sh` is refreshed from claude-code-plugins 60388b9e: it shows context
  used and the autocompact point, and guards non-numeric input
- `scripts/disk-cleanup.sh` Tier 2: stripping screenshots from Claude session transcripts is now
  opt-in with `--strip-images` (`all` does not include it), since it is the one step that loses
  session data. Without the flag Tier 2 says what it skipped.
- VS Code settings: the integrated terminal scrolls 3x faster with the mouse wheel and renders
  without GPU acceleration.
- `scripts/disk-cleanup.sh --help`: now a ~40-line summary of commands, tiers and flags (was the
  88-line header with design notes). `--defer` now says space frees after the script exits.
  "Stage" is renamed "command" (`STAGE` → `CMD`); behaviour is unchanged.
- `scripts/disk-cleanup.sh`: tiers re-ordered by risk. Tier 3 no longer deletes `.venv`; Tier 4 is
  now "Python envs" (every `.venv` + `~/.local/share/uv`, moved from Tier 2). Git garbage moved
  from Tier 4 to Tier 1, found by a 1–3-level glob (~30s) instead of a whole-tree `find` (~3min).
  `./disk-cleanup.sh 4` now deletes venvs, not git garbage.
- `scripts/disk-cleanup.sh top`: also covers HOME and stays on one filesystem (`du -x`).

### Fixed

- `install.sh`: when the Claude `settings.json` already exists and differs from `.claude/settings.json`,
  it prints a warning with a `diff -u` command to review the difference. The local file stays as it
  is. Before, later repository changes such as deny rules never reached a machine that had the file,
  and nothing said so. Covers both paths: `~/.claude/settings.json`, and in Codespaces
  `/workspaces/.claude-files/settings.json` (now under `$WORKSPACES_DIR`, default `/workspaces`)
  (#80)
- `.claude/settings.json` names the plugin marketplace `qte77-claude-code-plugins`, the `name` in
  qte77/claude-code-plugins' `marketplace.json`, and adds it under `extraKnownMarketplaces`. The old
  name `qte77-claude-code-utils` no longer resolves on a fresh machine, so its 5 plugins did not
  install
- `.claude/settings.json`: the `rm-guard.py` and `due-check.py` hook commands use
  `"$HOME/.claude/hooks/..."` instead of `/home/vscode/.claude/hooks/...`, so they run for any user.
  If `rm-guard.py` is missing, `python3` exits 2, which still blocks the tool call
- `scripts/disk-cleanup.sh --help` lists `SESSION_IDLE_H` and `CLAUDE_CONFIG_DIR` with the other
  environment variables
- `scripts/disk-cleanup.sh` Tier 1 no longer deletes `~/.cache/codeburn`, also not while codeburn runs
- `scripts/disk-cleanup.sh`: the build artifact and venv scan of Tiers 3 and 4 skips Claude Code's
  config dir (`$CLAUDE_CONFIG_DIR` or `~/.claude`, links resolved) when it lies inside the scanned
  tree, so `node_modules`, `.venv` and caches in session data and backups stay. Venvs there still
  keep the uv interpreters they use. Tier 3's removal of leftover agent worktrees is unchanged, also
  for a repo inside that dir
- `scripts/disk-cleanup.sh archive`: a session that is still open in a running Claude process keeps
  its subagent transcripts, however long it has been idle, and one resumed while it is being packed
  keeps them too. Only `--transcripts` checked for a running process before
- `scripts/disk-cleanup.sh archive`, also with `--transcripts`: an empty or truncated session record
  of a running process no longer hides its session. Nothing is packed while there is one, and the
  output names the file
- `scripts/disk-cleanup.sh` Tier 4's check for users of `~/.local/share/uv/python`: a dry run of
  Tiers 3 and 4 now skips the venvs of agent worktrees Tier 3 would remove, so it reports what a
  real run does; the venv scan follows `WORKSPACES` or `HOME` when either is a symlink (`find -H`).
  Documented as not checked: processes whose `/proc/PID/exe` cannot be read. A test pins that a
  failed venv removal ends the run before the check
- `scripts/disk-cleanup.sh` Tier 4 no longer deletes `~/.local/share/uv/python` while something
  left after the run still resolves into it: a venv Tier 4 keeps, an agent worktree's `.venv`
  (in a repo 1-3 levels deep), a uv tool, a link in `~/.local/bin`, any venv whose `pyvenv.cfg`
  `home` points into it (up to 8 levels under WORKSPACES and HOME, so also venvs not named
  `.venv`, which Tier 4 does not delete), or a running process. Venvs deeper than that, outside
  both trees, or on another filesystem mounted inside them are not checked. When a check fails (an unreadable dir, a path that cannot be
  resolved), the interpreters stay and the run says "check failed"
- `scripts/disk-cleanup.sh` Tier 3 reports how many pnpm-linked `node_modules` it removes, also
  inside removed agent worktrees, then runs `pnpm store prune`: their files are hardlinks into the store, so deleting them freed
  nothing on its own. Skipped while pnpm runs; with `--defer` it says to prune once the deletes
  finish
- `.claude/hooks/rm-guard-test.sh` (review of #52, tracked in #51): run by a relative path, the cases after a `pushd`
  or `cd` ran a different hook or crashed; the hook path is now absolute. Two runs at once removed each other's
  fixture; each run now uses its own `mktemp -d /tmp/rmg-test.XXXXXX`. A crash now prints the hook's last stderr
  lines, and a non-numeric exit status fails the case instead of passing it.
- `.claude/hooks/rm-guard-test.sh`: a hook that crashed (non-zero exit, no output) was read as a pass, so a
  broken hook still passed every `check pass` case. The exit status is now read and any non-zero exit
  fails the case as `crash(exit N)`; a stub that exits 1 or 2 fails all cases.
- `scripts/disk-cleanup.sh` Tier 1: an installed Claude CLI version still in use is no longer
  deleted. The running check matched the version's path against command lines, which only read
  `claude`, `claude --resume` or `claude --continue`; it now reads each process's executable.
- `scripts/disk-cleanup.sh`: Claude paths (session transcripts, CLI downloads) now come from
  Claude Code's own config dir, `$CLAUDE_CONFIG_DIR` or `~/.claude`, instead of a fixed path
  under the scanned tree. The `sessions` title now reads `last N Claude sessions (<dir>)`.
- `scripts/disk-cleanup.sh` Tier 4: deletes only `~/.local/share/uv/python`, not all of
  `~/.local/share/uv`, which also held uv's stored credentials and installed tools.
- `scripts/disk-cleanup.sh`: the low-space hint no longer lists a directory that can be a link
  into one already counted.
- `scripts/strip-session-images.py` (Tier 2 screenshot strip) looked stuck and could fail on a
  full disk. It printed nothing until exit (one summary line, buffered through a pipe),
  JSON-parsed every line of every transcript, held whole files in memory, and wrote each
  rewritten copy next to the original, which fails with too little free space. Now:
  - one progress line per file with images, largest files first, run unbuffered (`python3 -u`)
  - lines without image data are passed through without parsing
  - stripped copies are streamed to `--stage-dir` (default `$TMPDIR`, i.e. `/tmp`, another
    disk), checked there, then written back over the original in place, so the full disk
    needs no extra room
  - a file that changed during processing is left untouched
  - one failing file no longer stops the run (exit 1 at the end)
- `scripts/disk-cleanup.sh` Tier 1: no longer deletes a Claude CLI download in
  `.claude-files/downloads/` that is less than 30 min old, since the updater may still be
  writing it.
- `scripts/disk-cleanup.sh --defer`: queued trees were never deleted — `trash_for` ran in a
  `$(...)` subshell, so the trash dir it registered was lost and `flush_trash` never removed it.
- `scripts/disk-cleanup.sh --defer`: no longer prints a "Reclaimed" figure or the low-space hint
  while background deletes are still pending — that before/after `df` measured concurrent writers,
  not the run, and could come out negative. It now says to re-check `df` later.
- `scripts/disk-cleanup.sh`: Tier 3 no longer descends into `site-packages`, so a venv not named
  `.venv` keeps its `__pycache__` dirs (Tier 3 is "except venvs").
- `scripts/disk-cleanup.sh`: a busy repo is reported once ("active session, all artifacts")
  instead of one `keep` line per artifact; an artifact kept only for its own recent change says so.

- `install.sh`: symlinks `scripts/disk-cleanup.sh` to `/workspaces/disk-cleanup.sh` (tracked copy
  is now the source of truth) and appends its `repair` hook to `~/.bashrc` / `~/.zshrc`
  idempotently. The script offloads 11 cache dirs to `/tmp/devcache/...` via symlinks that go
  dangling every time the codespace stops (`/tmp` is wiped); the fix was already documented in the
  script's own header comment but was never actually wired into shell startup, so every session
  had to rediscover and re-run `repair` by hand.

- `install.sh` (non-Codespaces branch): stop individually symlinking `~/.claude/.claude.json` and
  `~/.claude/settings.json`. Claude Code rewrites config via temp+rename, which replaces a file
  symlink with a regular file and silently breaks the link on first write (see
  qte77/claude-code-plugins#199 failure mode 1). Now seeded once via no-clobber copy instead;
  `~/.claude/hooks` stays a symlink since directories aren't affected by this failure mode.

### Security

- `.claude/hooks/rm-guard.py` (#61, from the review of #60). Each case below has a test row in `rm-guard-test.sh`:
  - A redirect before the command word (`2>/tmp/e rm -rf /workspaces/q`, `< f mv ...`, `>|f rm ...`, `&>f rm ...`,
    `{fd}>f rm ...`, `2> f rm ...`) hid the command, which bash still runs, so it passed; the command after it is
    now checked, also for `trap` and `eval` after such a redirect. Only plain forms are skipped this way (review of
    #62): after any other redirect, such as `>&f`, `N>&$X`, `>\|`, `<<<''` or a target holding `$( )`, the hook does
    not guess the command word and asks when a later word is `rm`, `rmdir`, `mv`, `mkdir`, `trap` or `eval`.
    Round 2 of that review: only a target that is one plain literal word is skipped, a redirect inside an
    assignment word (`A=1>$(x) rm ...`) is not, a later word is matched with `$` removed (`$'rm'`), and after a
    skipped redirect the command word is read as in the bare form. Round 3: a bare `{` or `(` in a redirect
    target no longer counts as nesting, so `echo hi >/tmp/x/{ ; rm -rf /workspaces/q` checks the `rm`; a blank or
    operator inside an expansion, backticks or the array value of an assignment word stays in that word
    (`A=(a b)>f rm ...`, `A=$(true; echo 1) rm ...`, ``A=`echo a b` rm ...``); the stand-ins for those blanks widen the reserved range to U+E006.
  - A long run of redirects before the command word is read in linear time (40,000 repeats of "> e" in under 6
    seconds).
  - The `${ }` scans in `expand` and the `${!x:=}` check are linear; a long run of unclosed `${` took 23 to 92
    seconds at 240,000 to 300,000 characters.
  - `UID`, `EUID`, `PPID`, `BASHOPTS`, `SHELLOPTS` and `BASH_VERSINFO` (read-only, so bash refuses the
    assignment), `GROUPS` (bash ignores it) and `COPROC_PID` (bash sets it when a coproc starts) are never trusted.
  - `rm-guard.md` now lists the known gaps from #61 that this change leaves open, with pass rows that mark them.
  - In a command that names a shell, a here-string passes only when a listed command receives it (review of #62,
    round 2): a filter (`grep`, `sed` without `e`/`w`/`-i`, `wc`, `head`, `tail`, `sort` without `-o`, `uniq`
    without an output file, `cut`, `tr`, `jq`, `base64`) or a top-level `while read [-r] NAME; do ...; done` loop
    of those plus `echo`, `printf` and `:`, with no `>`, pipe or `&` after it, and no wrapper, `tee`, `dd`,
    `alias`, `hash`, `PATH` write or process substitution in the command. Before, any shell named in the command
    made it ask (`grep x <<< "$s"; bash run.sh` now passes; `read -r c <<< "$s"; bash -c "$c"` asks). Round 3:
    `sed` is no longer listed; each receiver word is literal or a plain `$NAME` (`sort` and `uniq` take no `$` or
    glob), `printf` needs a literal format, `declare`, `typeset`, `local`, `BASH_CMDS` and `BASH_ALIASES` make it
    ask, and only whole `/dev/null` and 1-to-2 dup redirects are dropped (`>/dev/null.sh` is a file).
  - `mkdir` asks only when its target is known to land outside the scratch roots and `/workspaces` (owner request,
    review of #62). A resolved target is judged after normalising `..` (`mkdir -p /tmp/x/../y` passes,
    `/tmp/../etc/x` asks). A target with an expansion the hook cannot resolve (`$(dirname "$f")`, a loop variable,
    an untracked or forgotten name, `${ }`, a glob) is judged by the literal part before it: an absolute one outside
    asks (`mkdir /etc/$x`), anything else passes, although the expansion may hold `..`. A relative literal part that
    climbs with `..` still asks, and a leading `~` is read as the home directory (`~/wt/x` passes, `~/x` asks).
    A brace list is judged per word it expands to (`mkdir {/etc/a,/tmp/x/a}` asks), more than 64 words ask.
    Round 3: an alternative may hold a `$` (`mkdir {/etc/a,$HOME}` asks), a list the hook cannot split (a nested
    brace, a backtick) asks, and the limit counts the final words (six `{a,b}` pass, seven ask).
  - A target under `/proc` or `/dev` is never inside a root (review of #62, round 3): realpath read
    `/proc/self/cwd` as the hook's own directory, so `rm -rf /proc/self/cwd/x` passed when the hook ran inside a
    scratch root. A `cd` into `/proc` or `/dev` leaves the directory unknown.
- `.claude/hooks/rm-guard.py` (#57, items 3, 4, 6 to 9 and 11): writes to a tracked variable that the segment walk
  did not see. Each case below has a test row in `rm-guard-test.sh`, and each ask row was run in bash:
  - A `trap` for any condition but `EXIT` (it may run between segments), `${!x:=}`, and `eval` spelled `$'eval'` or
    held in a variable the command assigns now turn off variable tracking.
  - A write inside code bash evaluates now untrusts the name: `$( )`, backticks, `<( )`, `${ }` and `NAME=( )`
    bodies, arithmetic (`((D++))`, `$((D=7))`, `$[D=5]`, `${a[D=5]}`, `let D++`, `for ((...))`) and a descriptor
    stored in it (`exec {D}>f`). So does a name after an attached option or before a redirect (`printf -vD`,
    `read -aD`, `unset D</dev/null`) and a name built by brace expansion (`declare {D,E}=...`).
  - Names bash sets itself (`PWD`, `_`, `REPLY`, `BASH_REMATCH` and others) are never trusted.
  - `mkdir` with a `${ }` form other than `${D}` of a name the command assigns (`${D:-q}`, `${D%x}`, `${D[0]}`,
    `${D@Q}`), an indirect `${!x}`, or a `${ }` holding `..` now asks; a loop variable keeps the literal-prefix rule.
- `.claude/hooks/rm-guard.py` (#57, items 1, 2, 5 and 10). Each case below has a test row in `rm-guard-test.sh`:
  - A comment ending in a backslash was joined to the next line, which bash runs (`echo hi # c \`, newline,
    `rm -rf /workspaces/q`). Comments are now stripped before continuations are joined, and a `#` after a
    backslash-newline that follows a blank starts a comment (a backslash that ends a comment stays comment text).
  - An assignment in a heredoc fed to a shell (`bash <<'EOF'`, `D=/tmp/x`, `EOF`) was trusted in the outer
    command, and an outer value was trusted inside the body. Each fed body is now also checked on its own, with no
    outer value; a command whose heredoc line names a shell (`bash <<'EOF'`) trusts no variable and is also checked
    with every body dropped, so quotes in a kept body cannot hide a command outside it.
  - A shell fed in forms other than a shell name before the `<<` on its line (`(bash)`, `{ bash; }`, `<<EOF bash`,
    `cat <<EOF | bash`, `{ cat <<EOF`...`} | bash`, `exec <<EOF`...`bash`, a fifo, quoted or split names, `ksh`,
    `. /dev/stdin`, `source /dev/stdin`) had its body dropped as data. Bodies now count as fed, and are checked as
    commands, when a shell name stands anywhere in the command outside the bodies. A script written with a heredoc
    and run in the same command now asks.
  - A newline inside a multi-line `a=( )` while a heredoc is pending now asks.
  - Review fixes (#59): a backslash after another backslash, or at the end of a comment, no longer joins the next
    line when looking for a shell name or a guarded command; only bodies whose own line names a shell stay in the
    command, so a quote in a data body cannot hide one; a symlink made in one part of a fed command makes an `rm`
    in another part ask; an unquoted body asks for any variable and for a quote after a backslash, an expansion or
    a bracket; more shells and source forms count as feeds (`rbash`, `zsh5`, `bash-static`, `pwsh`, `su`, `eval`,
    `sudo -s`, `$SHELL`, `${BASH}`, `$( )` or backticks as a command word, a redirect or assignment before `.`);
    a here-string in a fed command asks; a deny from a body fed only through a shell named elsewhere becomes an
    ask; and each distinct text is checked once per command (10 nested heredocs took about 190 s). Fix round 2
    (CodeQL): the redirect part of the source-word pattern no longer backtracks exponentially (24 repeats of `<<!`
    and a blank took about 19 s), and text outside the bodies longer than 4096 characters counts as feeding them.
- `.claude/hooks/rm-guard.py` (#55, review follow-ups of #54). Each case below has a test row in `rm-guard-test.sh`:
  - Text that only looked like a heredoc (`<<<EOF`, `"<<EOF"`, `$((1<<EOF))`, `$[ ]`, `${ }`, a comment) hid
    the lines after it, which bash runs. One linear scan now finds heredocs only where bash starts one, reads
    several on one line in order, and ends an empty body at its own closing line. Where it could disagree with
    bash on a body's start or end (a quote left open, `<<` in `a=( )`, a delimiter that is not a plain word, a
    closing line with extra blanks, a heredoc in backticks or `$( )` closed on its line, a newline in a `$( )`
    opened after the `<<`, a closing line that backslash-newline joining forms or breaks, `<<` in an array
    subscript), the command asks.
  - A `#` inside a word (`$(true)#`, `\ #`, `a\`-newline-`#`) was taken for a comment, which hid the rest of its
    line. A comment now starts only at the start of a word, as in bash. Where the comment's end is unclear (after
    a `)`, with a backtick in it, or after a `$( )` or backticks inside double quotes), the comment is dropped and
    the command asks.
  - An assignment that may not run (`false && D=/tmp/x; rm -rf $D/...`, after `||`, before `&` or `|`, or in a
    loop, conditional, group, subshell or `coproc` body) was trusted. It now counts only when bash surely runs
    it; behind `&&` it counts for the commands joined to it by `&&`.
  - `coproc NAME (rm ...)` now asks.
  - `printf -v $Y`, `read $Y` and `export $Y=...` can set any name, so they turn off variable tracking.
  - A 100,000-character word took minutes (the old heredoc pattern backtracked); it now takes about 0.4 s.
  - Malformed input exited 1 with a traceback. The hook now answers "ask" ("rm-guard: internal error") and
    exits 0, so it fails closed without `"onFailure": "block"`.
  - `rm-guard.md` now names `eval`, `sh -c`/`bash -c`, `env -S`, aliases and a heredoc piped to a shell as
    outside the check.

- `.claude/hooks/rm-guard.py` (#51): seven forms ran an `rm` the hook never saw, so it passed with no
  prompt. Each now asks, with a case in `rm-guard-test.sh`:
  - `$( )`, backticks, `<( )` and `>( )`, quoted or not and in an assignment value. Each body is checked
    as a command of its own, with the working directory unknown; an unquoted heredoc body (`<<EOF`) is
    checked for them too.
  - a function body. From the definition on, every `rm`, `rmdir` or `mv` asks, and so does a `mkdir`
    hidden behind the header.
  - a `case` arm. From the `case` on, every `rm`, `rmdir` or `mv` asks.
  - `exec` and `coproc`, which now count as wrappers.
  - a variable whose value holds whitespace.
  - a variable that something else in the command may change: `export`, `declare`, `read`, `for`,
    `unset`, `printf -v`, `+=`, `NAME[i]=`, `${NAME:=}`, or a second assignment inside a loop. Any
    other word that names it counts too, so this errs towards asking.
  - `eval`, `source`, `.`, a nameref (`declare -n`) or an `IFS` write, which turn off variable tracking
    for the whole command.

  A target that uses such an untracked name asks, `mkdir` included, so a value holding `..` cannot
  pass on the `mkdir` literal-prefix rule (`D=../../etc; export D; mkdir -p /tmp/x/$D`). The review of
  #54 found that the first version of this change passed those commands where main asked.

  Replayed against main over 46,962 distinct past commands: 16 now ask that passed before, and none got
  a weaker verdict in that corpus. A replay only covers commands that were run; hand-written probes
  found the `mkdir` case above, which is now a test row.

- `.claude/hooks/rm-guard.py`: a quoted `;`, `&&`, `|` or newline, a backslash-escaped `;`, `&` or
  `|`, or an empty operand (`""`), no longer ends the command for the parser. Before, a command such as
  `rm -rf /tmp/x ";" /workspaces/q` was checked only up to that operand and passed with no prompt.
  Such operands are now denied: the check stops there and the whole command is denied. A command that already
  contains one of the parser's stand-in characters (U+E000 to U+E003) is denied when it names `rm`,
  `rmdir` or `mv`, and asks otherwise. Cases added to `rm-guard-test.sh`.
- `.claude/hooks/rm-guard.py`: a relative tool-cache target (`rm -rf node_modules`) passed whatever directory it
  landed in. It now passes only when the hook takes that directory as known and it is inside the roots or
  `/workspaces`, after `realpath`. The directory counts as unknown, and the target asks, for the `cd`, `pushd`,
  `popd`, `source`, `env -C` and multi-line forms listed in `rm-guard.md`, also when the word is split by quoting
  or by a `$` before a quote (`c$'d'`);
  the tracking is a best effort with known gaps listed there. A relative glob (`rm -rf wt/ab*`) now always asks;
  before, it could pass depending on the hook's own working directory. A command name split by quoting, a
  backslash or a line continuation, or written as `$'rm'` (`r\m -rf /workspaces/q`, `m''v a b`, also behind
  `timeout` or `xargs`) passed the hook unseen; it is now checked as `rm`, `rmdir`, `mkdir` or `mv`. A command the
  parser cannot split now asks whenever it names one of them, not only when it starts with one. A `cwd` holding a
  NUL made the hook crash; it now counts as unknown. Cases added to `rm-guard-test.sh`; further gaps in #51.

### Removed

- `.claude/settings.json`: the PreToolUse entry that runs `rtk-rewrite.sh`. In our sessions, while
  the hook rewrote a command, auto mode could refuse other tool calls in the same response. rtk stays
  installed; type `rtk <command>` to use it. `install.sh` never overwrites an existing `settings.json`,
  so remove the entry by hand where it was installed before. The script stays in `.claude/hooks/`,
  because such installs still call it.
