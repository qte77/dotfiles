#!/usr/bin/env bash
#
# disk-cleanup.sh - disk relief for a near-full dev-container disk
#
# Usage: disk-cleanup.sh [COMMAND] [TIER...] [FLAG...]
#
# Commands (default: purge)
#   purge     delete regenerable data, by tier (below)
#   top       20 largest dirs under the scanned tree and HOME, 3 levels deep
#             (read-only, slow)
#   data      results/runs/snapshots/output/logs dirs: size, last write, and
#             whether git tracks them (read-only; deleting them is your call)
#   home      dirs of 100MB or more under HOME with their last write, so unused
#             tool installs show up (read-only; deleting them is your call)
#   archive   pack the subagent transcripts of sessions idle for SESSION_IDLE_H
#             and not open in a running Claude process into one .tar.zst each,
#             verify, then delete the originals (lossless). While a running
#             process has an unreadable session record, nothing is packed.
#             Restore one: tar -C <session dir> -I zstd -xf <archive>
#             With --transcripts it also compresses idle main transcripts.
#             Restore one: zstd -d <archive> -o <projects>/<project>/<id>.jsonl
#             (no -f: never overwrite a transcript that exists again)
#   sessions  last N Claude sessions, newest first, from ~/.claude/projects
#             (read-only); `sessions 30` for N=30, default 10
#   git       survey repo pack sizes; --gc repacks (keeps 2 weeks of
#             unreachable objects), --aggressive DISCARDS them now
#   offload   move caches to /tmp and leave symlinks (one-time)
#   repair    re-point offload links after /tmp is wiped
#   restore   move offloaded caches back
#   status    show which caches are linked, local or dangling
#
# Tiers (purge) - every number adds to Tier 1: `3` = Tiers 1+3
#   1    always, also on its own as `1`: caches, old Claude CLI binaries,
#        abandoned git packs (zero risk)
#   2    tool data, models, stale pnpm store; with --strip-images also the
#        screenshots inside Claude session transcripts (text kept; the images
#        are gone for good)
#   3    node_modules, .next/.turbo, Rust target, Python caches, and leftover
#        Claude agent worktrees with nothing uncommitted (rebuild needed)
#   4    every .venv plus uv interpreters (needs `uv sync` per project);
#        the interpreters stay while a kept venv, another venv, a uv tool or a
#        process uses them, or when that check fails
#   all  2 3 4
#   Repos in use (live process, or changed within ACTIVE_AGE_H) are skipped.
#   Build artifacts and venvs inside Claude Code's config dir also stay,
#   backups included; a leftover agent worktree of a repo in there can still go.
#
# Flags
#   -n, --dry-run  show what would go, change nothing (sizes each path)
#   --defer        move deletions into a trash dir and rm it in the background.
#                  Returns fast, but space frees AFTER the script exits, so
#                  the final df is not final - re-check `df -h` in a few
#                  minutes. Trash left by a killed run is swept next run.
#   --sizes        du each path before deleting (slow on a full disk)
#   --no-sizes     skip sizing, e.g. to speed up --dry-run
#   --strip-images Tier 2 also strips screenshots from session transcripts.
#                  Off by default, `all` included: it is the one lossy step
#                  on session data
#   --transcripts  archive also compresses each idle main transcript to a
#                  .jsonl.zst (lossless, about 5-10x). Claude Code cannot list
#                  or resume that session until it is restored
#   -h, --help     this help
#
# Examples
#   disk-cleanup.sh --dry-run 2 3     preview Tiers 1-3
#   disk-cleanup.sh --defer 2 3       usual relief run, venvs kept
#
# Env: WORKSPACES=<dir> tree to scan (default /workspaces; HOME paths are still
#      purged), OFFLOAD_ROOT=<dir> offload target (default /tmp/devcache),
#      ARCHIVE_DIR=<dir> archive target (default $WORKSPACES/.claude-archive),
#      SESSION_IDLE_H=<hours> archive only sessions idle this long (whole
#      number, default 168), CLAUDE_CONFIG_DIR=<dir> Claude Code's config dir
#      (default ~/.claude)
#
# /tmp is wiped when the codespace stops and a dangling link makes writes fail,
# so add to ~/.bashrc:  /workspaces/disk-cleanup.sh repair >/dev/null 2>&1 || true
# ==============================================================================
#
# Design notes (not shown by --help)
#
# In a typical codespace one overlay device backs both / and $WORKSPACES, so
# freeing space anywhere on it - including ~/.cache - relieves the same device.
#
# purge deletes regenerable data: idempotent, leaves no state, the emergency
# path - keep it fast. offload MOVES caches to /tmp (a different physical disk)
# and leaves symlinks: a one-time change with lasting state, needing `repair`
# on every codespace start. They are separate commands on purpose - bundling them
# meant an urgent purge sat behind a slow cache copy. Run `offload` BEFORE
# `purge` to keep a cache's contents (they get moved); AFTER to discard them.
#
# Pruning unreachable git objects is deliberately NOT a tier: it is the only
# thing here that can destroy unrecoverable work, so it sits behind
# `git --gc`, outside `all`. pnpm is left alone while a pnpm process runs.
#
# WHY THE ORIGINAL VERSION APPEARED TO HANG
# -----------------------------------------
# On a near-full loop-backed filesystem, metadata reads crawl and block in
# uninterruptible (D) state, so the process ignores Ctrl-C for seconds at a
# time. A single whole-tree `find` or `du` can take minutes of wall time while
# using almost no CPU (nearly all iowait). The original multiplied that:
#   * purge_path ran `du -sh` before every delete - a full walk to print a
#     number, then a second full walk to unlink. Tier 1 (the DEFAULT) paid this
#     on every cache path and emitted nothing for minutes.
#   * Tier 3 ran a separate whole-tree find per artifact name.
#   * find had no -xdev, so it also walked $WORKSPACES/.codespaces - a mount on
#     a different device (the VS Code server), where deleting frees nothing on
#     the device being relieved.
# Sizing is now opt-in, the per-name traversals are one, the traversal stays
# on-device, and every phase prints an elapsed-time heartbeat.
#
# Git repos are found by globbing 1-3 levels deep instead of a whole-tree
# find - far faster, and repos rarely sit deeper. That is what lets git
# garbage sit in the default Tier 1. Tiers 3 and 4 still
# need the whole-tree scan, and share a single pass when both run.

set -euo pipefail

HOME_DIR="${HOME:-/home/vscode}"
WORKSPACES="${WORKSPACES:-/workspaces}"   # overridable so the tree scans are testable
OFFLOAD_ROOT="${OFFLOAD_ROOT:-/tmp/devcache}"
# Claude Code's own config dir, resolved the way Claude Code resolves it.
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-${HOME_DIR}/.claude}"
ARCHIVE_DIR="${ARCHIVE_DIR:-${WORKSPACES}/.claude-archive}"

CMD=purge
DRY_RUN=0
STRIP_IMAGES=0
TRANSCRIPTS=0
RUN_T2=0
RUN_T3=0
RUN_T4=0
GIT_GC=0
GIT_AGGRESSIVE=0
DEFER=0
GIT_TMP_AGE_H=24  # leave tmp packs younger than this alone; a git op may own them
ACTIVE_AGE_H=24   # a repo committed/staged or an artifact rebuilt this recently is in use
SESSION_IDLE_H=${SESSION_IDLE_H:-168}  # archive only Claude sessions idle this long (7 days)
SIZES=-1          # -1 = auto (on for --dry-run, off otherwise)
TOOL_TIMEOUT=600  # seconds before a cache-clean subcommand is given up on

# Print the header's help block: comment lines up to the ==== divider.
usage() {
  awk 'NR==1 {next} /^# ====/ {exit} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "$0"
  exit 0
}

if [[ $# -gt 0 ]]; then
  case "$1" in
    purge|offload|repair|restore|status|git|top|data|home|archive|sessions) CMD="$1"; shift ;;
  esac
fi

# Reason: a bare number would otherwise parse as a purge tier (2/3/4).
SESSIONS_N=10
if [[ "$CMD" == sessions && "${1:-}" =~ ^[1-9][0-9]*$ ]]; then
  SESSIONS_N="$1"; shift
fi

for arg in "$@"; do
  case "$arg" in
    -h|--help)     usage ;;
    -n|--dry-run)  DRY_RUN=1 ;;
    --defer)       DEFER=1 ;;
    --gc)          GIT_GC=1 ;;
    --aggressive)  GIT_GC=1; GIT_AGGRESSIVE=1 ;;
    --sizes)       SIZES=1 ;;
    --no-sizes)    SIZES=0 ;;
    --strip-images) STRIP_IMAGES=1 ;;
    --transcripts) TRANSCRIPTS=1 ;;
    1|tier1|--tier1) ;;   # Tier 1 always runs; accepted so `1` is not an error
    2|tier2|--tier2) RUN_T2=1 ;;
    3|tier3|--tier3) RUN_T3=1 ;;
    4|tier4|--tier4) RUN_T4=1 ;;
    all|--all)     RUN_T2=1; RUN_T3=1; RUN_T4=1 ;;
    *) printf 'Unknown argument: %s (try --help)\n' "$arg" >&2; exit 2 ;;
  esac
done

(( SIZES == -1 )) && SIZES=$DRY_RUN

T0=$SECONDS
log() { printf '[%4ds] %s\n' "$(( SECONDS - T0 ))" "$*"; }

avail_bytes() {
  local v=''
  v=$(df -B1 --output=avail "$1" 2>/dev/null | tail -1 | tr -d ' ') || v=''
  [[ "$v" =~ ^[0-9]+$ ]] || v=0
  printf '%s' "$v"
}

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || printf '%s bytes' "$1"; }

# Says whether the temp dir draws on the same storage as $WORKSPACES, since
# clearing temp files only relieves this disk when it does. A device-ID
# mismatch alone is not proof: an overlay root and the volume beneath it have
# different IDs yet report the same size and free space, so matching df
# figures also count as shared.
tmp_note() {
  local t="${TMPDIR:-/tmp}" s1='' a1=0 s2='' a2=0 diff
  [[ -d "$t" ]] || return 0
  read -r s1 a1 s2 a2 <<<"$(df -B1 --output=size,avail "$WORKSPACES" "$t" 2>/dev/null \
    | tail -n +2 | tr '\n' ' ')"
  [[ -n "$s2" ]] || return 0
  diff=$(( a1 - a2 )); (( diff < 0 )) && diff=$(( -diff ))
  if [[ "$(stat -c %d -- "$WORKSPACES" 2>/dev/null)" == "$(stat -c %d -- "$t" 2>/dev/null)" ]] \
     || { [[ "$s1" == "$s2" ]] && (( diff < 64 * 1024 * 1024 )); }; then
    log "${t} shares this storage: clearing it frees space here too"
  else
    log "${t} is separate storage ($(human "$a2") free): clearing it frees nothing here"
  fi
}

# True when $1 is a symlink this script planted into the offload root.
is_offload_link() {
  [[ -L "$1" ]] || return 1
  [[ "$(readlink -- "$1")" == "$OFFLOAD_ROOT"/* ]]
}

# ---- caches eligible for /tmp ---------------------------------------------
# Not every cache is safe to move. uv, pnpm and bun populate .venv/node_modules
# with HARDLINKS into their store, and a hardlink cannot cross a filesystem
# boundary. Move those stores to /tmp and every install silently downgrades to
# a full copy - consuming MORE space on the near-full device, not less. So these
# deliberately stay put: ~/.cache/uv, ~/.local/share/pnpm/store,
# /workspaces/.pnpm-store, ~/.bun. The purge tiers shrink uv and pnpm instead
# (Tier 1 `uv cache clean` / `pnpm store prune`, Tier 2 a superseded pnpm store).
#
# One list, not two: offload_path moves a directory that exists and plants a
# forward-looking symlink for one that does not, so the same entry covers both
# "carry my cache over" and "send future downloads to /tmp".
OFFLOAD_PATHS=(
  "${HOME_DIR}/.npm"
  "${HOME_DIR}/.cargo/registry"
  "${HOME_DIR}/.cache/gh"
  "${HOME_DIR}/.cache/huggingface"
  "${HOME_DIR}/.cache/ms-playwright"
  "${HOME_DIR}/.cache/pip"
  "${HOME_DIR}/.cache/puppeteer"
  "${HOME_DIR}/.cache/go-build"
  "${HOME_DIR}/.cache/typescript"
  "${HOME_DIR}/.cache/node-gyp"
  "${HOME_DIR}/.cache/mesa_shader_cache"
)

# ---- deferred deletion ----------------------------------------------------
# rm -rf on this disk is the slow part. With --defer we instead rename the tree
# into a trash dir ON THE SAME DEVICE (a rename is O(1)) and unlink it in a
# detached background process, so the script returns immediately. Space is
# reclaimed shortly after the script exits, not before it.
declare -A TRASH_BY_DEV=()

# Sets TRASH rather than echoing it: called as $(trash_for), the TRASH_BY_DEV
# update died with the subshell, so flush_trash never saw the dir and queued
# trees were never deleted.
TRASH=''
trash_for() { # $1=path -> sets TRASH to a trash dir on the same device, or fails
  local p="$1" dev root t
  dev=$(stat -c %d -- "$p" 2>/dev/null) || return 1
  if [[ -n "${TRASH_BY_DEV[$dev]:-}" ]]; then
    TRASH="${TRASH_BY_DEV[$dev]}"; return 0
  fi
  for root in "$WORKSPACES" "$HOME_DIR" "$(dirname -- "$p")"; do
    [[ -d "$root" ]] || continue
    [[ "$(stat -c %d -- "$root" 2>/dev/null)" == "$dev" ]] || continue
    t="${root}/.disk-cleanup-trash.$$"
    mkdir -p "$t" 2>/dev/null || continue
    TRASH_BY_DEV[$dev]="$t"
    TRASH="$t"; return 0
  done
  return 1
}

# A --defer run killed before flush_trash leaves its trash dir behind forever
# (the tier-3 find prunes it, so nothing else would ever notice). Sweep any
# that are not ours on startup.
sweep_stale_trash() {
  local d
  for d in "${WORKSPACES}"/.disk-cleanup-trash.* "${HOME_DIR}"/.disk-cleanup-trash.*; do
    [[ -d "$d" ]] || continue
    [[ "$d" == *".$$" ]] && continue
    if (( DRY_RUN )); then
      printf '  [dry-run] would sweep stale trash %s\n' "$d"
    else
      log "sweeping stale trash $d (background)"
      setsid rm -rf -- "$d" </dev/null >/dev/null 2>&1 &
      disown 2>/dev/null || true
    fi
  done
}

flush_trash() {
  local t
  for t in ${TRASH_BY_DEV[@]+"${TRASH_BY_DEV[@]}"}; do
    log "background rm started for $t (space frees after this script exits)"
    setsid rm -rf -- "$t" </dev/null >/dev/null 2>&1 &
    disown 2>/dev/null || true
  done
}

# Remove a path (file or directory). Sizing is opt-in because `du` costs a full
# extra tree walk on this device.
purge_path() {
  local p="$1" sz='' t
  # Never delete an offload symlink: rm removes the LINK, orphaning the copy on
  # /tmp and silently undoing the offload. Purging it would free /tmp anyway,
  # not the device we are trying to relieve.
  if is_offload_link "$p"; then
    printf '  keep    %-54s (offload link)\n' "$p"
    return 0
  fi
  if [[ ! -e "$p" && ! -L "$p" ]]; then
    (( DRY_RUN )) && printf '  absent  %s\n' "$p"
    return 0
  fi
  if (( SIZES )); then
    sz=$(du -sh -- "$p" 2>/dev/null | cut -f1) || sz='?'
    [[ -n "$sz" ]] || sz='?'
  fi
  if (( DRY_RUN )); then
    printf '  [dry-run] would remove %-52s %s\n' "$p" "$sz"
  elif (( DEFER )) && trash_for "$p"; then
    if mv -- "$p" "$TRASH/$(basename -- "$p").$RANDOM" 2>/dev/null; then
      printf '  queued  %-54s %s\n' "$p" "$sz"
    else
      rm -rf -- "$p"
      printf '  removed %-54s %s\n' "$p" "$sz"
    fi
  else
    rm -rf -- "$p"
    printf '  removed %-54s %s\n' "$p" "$sz"
  fi
}

# Run a tool's own cache-clean command, skipping if the tool is absent.
# stdin is closed and a timeout applied: the original discarded stdout and
# stderr, so a tool that prompted or wedged hung the script with zero output.
purge_cmd() {
  local label="$1" guard="$2"; shift 2
  if is_offload_link "$guard"; then
    printf '  keep    %-54s (offload link, skip %s)\n' "$guard" "$label"
    return 0
  fi
  if ! command -v "$1" >/dev/null 2>&1; then
    printf '  skip %-20s (%s not on PATH)\n' "$label" "$1"
    return 0
  fi
  if (( DRY_RUN )); then
    printf '  [dry-run] would run: %s\n' "$*"
    return 0
  fi
  local rc=0
  timeout -k 10 "$TOOL_TIMEOUT" "$@" </dev/null >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0)   printf '  cleaned %s (%s)\n' "$label" "$*" ;;
    124) printf '  warn: %s timed out after %ss (%s)\n' "$label" "$TOOL_TIMEOUT" "$*" ;;
    *)   printf '  warn: %s failed rc=%s (%s)\n' "$label" "$rc" "$*" ;;
  esac
}

# Superseded Claude CLI binaries (a few hundred MB each): the updater's
# download staging and every installed version except the current one. They
# can outweigh every other Tier 1 cache combined. Only downloads/ is touched
# in the Claude dir - the rest is session history. A version some process is still
# running is skipped: its space would not free until that process exits.
# Reason: running is read from each process's executable, not its command line,
# which shows only `claude`, `claude --resume` or `claude --continue`.
purge_old_claude() {
  local cur v now p running=''
  now=$(date +%s)
  for p in /proc/[0-9]*/exe; do running+=$'\n'"$(readlink -- "$p" 2>/dev/null || true)"; done
  running+=$'\n'
  for v in "${CLAUDE_DIR}"/downloads/*; do
    [[ -e "$v" || -L "$v" ]] || continue
    # Reason: the updater writes here; a file this new may still be downloading.
    if (( now - $(mtime "$v") < 1800 )); then
      printf '  keep    %-54s (downloaded < 30 min ago)\n' "$v"
      continue
    fi
    purge_path "$v"
  done
  cur=$(readlink -f "$(command -v claude 2>/dev/null)" 2>/dev/null) || cur=''
  if [[ "$cur" != "${HOME_DIR}/.local/share/claude/versions/"* ]]; then
    printf '  skip    old claude versions (current version unknown)\n'
    return 0
  fi
  for v in "${HOME_DIR}"/.local/share/claude/versions/*; do
    [[ -e "$v" && "$v" != "$cur" ]] || continue
    # Reason: a pattern match, not grep on a here-string: that needs a temp
    # file, which a full disk can refuse, and would then miss a running version.
    if [[ "$running" == *$'\n'"$v"$'\n'* ]]; then
      printf '  keep    %-54s (running)\n' "$v"
      continue
    fi
    purge_path "$v"
  done
}

# Session transcripts embed every image a session read as base64, which can
# dwarf the text. The helper swaps each image for a one-line placeholder and
# skips transcripts touched recently, since a live session may still append.
# It stages each stripped copy on TMPDIR (/tmp: a different disk) and writes it
# back in place, so it works even when this disk is nearly full; -u streams its
# per-file progress instead of holding it until exit.
strip_session_images() {
  local py dir="${CLAUDE_DIR}/projects"
  py="$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/strip-session-images.py"
  [[ -d "$dir" ]] || { (( DRY_RUN )) && printf '  absent  %s\n' "$dir"; return 0; }
  [[ -f "$py" ]] || { printf '  skip    session images (%s missing)\n' "$py"; return 0; }
  local args=( --stage-dir "${TMPDIR:-/tmp}" "$dir" )
  (( DRY_RUN )) || args=( --apply "${args[@]}" )
  python3 -u -I "$py" "${args[@]}" 2>&1 | sed -u 's/^/  /' \
    || printf '  warn: some transcripts were skipped or failed (see above)\n'
}

# ---- live-session guards ---------------------------------------------------
# /workspaces is shared by concurrent agent sessions; never pull packages or
# build output out from under one. Two cheap signals mark a repo as in use:
#   * a live process whose working directory is inside it (a Claude session,
#     a dev server, an install)
#   * recent activity: the artifact itself or the repo's git index changed
#     within ACTIVE_AGE_H (an install rewrites node_modules, a commit/stage the
#     index)
# in_use sets IN_USE_ROOT when the whole repo is busy (cwd or index), so the
# caller can report it once instead of once per artifact; it stays empty when
# only that one artifact was rebuilt recently.
ACTIVE_CWDS=()
IN_USE_ROOT=''
collect_active() {
  local p c
  for p in /proc/[0-9]*; do
    c=$(readlink -- "$p/cwd" 2>/dev/null) || continue
    [[ "$c" == "$WORKSPACES"/* ]] && ACTIVE_CWDS+=( "$c" )
  done
  return 0
}

mtime() { stat -c %Y -- "$1" 2>/dev/null || printf 0; }

in_use() {
  local p="$1" root idx c cutoff
  IN_USE_ROOT=''
  cutoff=$(( $(date +%s) - ACTIVE_AGE_H * 3600 ))
  root=$(git -C "$(dirname -- "$p")" rev-parse --show-toplevel 2>/dev/null) \
    || root=$(dirname -- "$p")
  for c in ${ACTIVE_CWDS[@]+"${ACTIVE_CWDS[@]}"}; do
    [[ "$c" == "$root" || "$c" == "$root"/* ]] && { IN_USE_ROOT="$root"; return 0; }
  done
  idx=$(git -C "$root" rev-parse --path-format=absolute --git-path index 2>/dev/null) \
    && (( $(mtime "$idx") > cutoff )) && { IN_USE_ROOT="$root"; return 0; }
  (( $(mtime "$p") > cutoff ))
}

# A running pnpm (often `node .../pnpm.cjs install`) may be linking from the
# store right now; pruning under it breaks that install.
pnpm_busy() { pgrep -f '(^|/)pnpm(\.c?js)?( |$)' >/dev/null 2>&1; }

# A store `pnpm store path` no longer points at is dead weight. Packages
# already installed from it are hardlinks and keep their data.
purge_stale_pnpm_store() {
  local cur old="${HOME_DIR}/.local/share/pnpm/store"
  cur=$(timeout 30 pnpm store path </dev/null 2>/dev/null) || cur=''
  if [[ -z "$cur" ]]; then
    printf '  skip    %-54s (pnpm store path unknown)\n' "$old"
    return 0
  fi
  [[ "$cur" == "$old"* ]] && return 0
  purge_path "$old"
}

# ---- offload / repair / restore / status ----------------------------------
offload_path() {
  local src="$1" dest parent t
  dest="${OFFLOAD_ROOT}${src}"

  if [[ -L "$src" ]]; then
    if is_offload_link "$src"; then
      if [[ -d "$dest" ]]; then
        printf '  ok      %-52s -> %s\n' "$src" "$dest"
      elif (( DRY_RUN )); then
        printf '  [dry-run] would re-create wiped target %s\n' "$dest"
      else
        mkdir -p "$dest" && printf '  relinked %-51s (target was wiped)\n' "$src"
      fi
    else
      printf '  skip    %-52s (symlink elsewhere)\n' "$src"
    fi
    return 0
  fi

  if [[ ! -e "$src" ]]; then
    if (( DRY_RUN )); then
      printf '  [dry-run] would pre-create %s -> %s\n' "$src" "$dest"
    else
      parent=$(dirname -- "$src")
      mkdir -p "$dest" "$parent" && ln -sfn "$dest" "$src" \
        && printf '  created %-52s -> %s\n' "$src" "$dest"
    fi
    return 0
  fi

  [[ -d "$src" ]] || { printf '  skip    %-52s (not a directory)\n' "$src"; return 0; }

  if (( DRY_RUN )); then
    printf '  [dry-run] would move %-46s -> %s\n' "$src" "$dest"
    return 0
  fi

  # copy first, swap second: an interrupted move must never lose the cache
  log "  copying $src -> $dest (copies in full; may take minutes)"
  mkdir -p "$(dirname -- "$dest")"
  rm -rf -- "${dest}.partial"
  if ! cp -a -- "$src" "${dest}.partial" 2>/dev/null; then
    rm -rf -- "${dest}.partial"
    printf '  warn: copy failed, left in place: %s\n' "$src"
    return 0
  fi
  rm -rf -- "$dest"
  if ! mv -- "${dest}.partial" "$dest" 2>/dev/null; then
    printf '  warn: swap failed, left in place: %s\n' "$src"
    return 0
  fi
  # The source must be gone before ln -sfn, so remove it directly rather than
  # through purge_path (which now refuses to touch offload paths).
  if (( DEFER )) && trash_for "$src"; then
    mv -- "$src" "$TRASH/$(basename -- "$src").$RANDOM" 2>/dev/null || rm -rf -- "$src"
  else
    rm -rf -- "$src"
  fi
  ln -sfn "$dest" "$src"
  printf '  offloaded %-50s -> %s\n' "$src" "$dest"
}

# Repair only re-points existing links; it never moves a real directory. That
# is what makes it safe to run unattended from a shell rc file.
repair_path() {
  local p="$1" t
  is_offload_link "$p" || return 0
  t=$(readlink -- "$p")
  [[ -d "$t" ]] && return 0
  if (( DRY_RUN )); then
    printf '  [dry-run] would re-create wiped target %s\n' "$t"
    return 0
  fi
  mkdir -p "$t" && printf '  relinked %-51s -> %s\n' "$p" "$t"
}

restore_path() {
  local src="$1" dest
  is_offload_link "$src" || { printf '  skip    %-52s (not offloaded)\n' "$src"; return 0; }
  dest=$(readlink -- "$src")
  if (( DRY_RUN )); then
    printf '  [dry-run] would restore %-45s <- %s\n' "$src" "$dest"
    return 0
  fi
  if [[ ! -d "$dest" ]]; then
    rm -f -- "$src"
    printf '  cleared %-52s (target wiped; dangling link removed)\n' "$src"
    return 0
  fi
  log "  copying back $dest -> $src"
  rm -rf -- "${src}.restore"
  if ! cp -a -- "$dest" "${src}.restore" 2>/dev/null; then
    rm -rf -- "${src}.restore"
    printf '  warn: restore failed (out of space?), link left intact: %s\n' "$src"
    return 0
  fi
  rm -f -- "$src"
  mv -- "${src}.restore" "$src"
  rm -rf -- "$dest"
  printf '  restored %-51s\n' "$src"
}

status_path() {
  local p="$1" t
  if [[ -L "$p" ]]; then
    t=$(readlink -- "$p")
    if [[ "$t" != "$OFFLOAD_ROOT"/* ]]; then
      printf '  %-46s symlink elsewhere -> %s\n' "$p" "$t"
    elif [[ -d "$t" ]]; then
      printf '  %-46s offloaded\n' "$p"
    else
      printf '  %-46s DANGLING (run: %s repair)\n' "$p" "$0"
    fi
  elif [[ -d "$p" ]]; then
    printf '  %-46s local\n' "$p"
  else
    printf '  %-46s absent\n' "$p"
  fi
}

# ---- tier 3/4 traversal ----------------------------------------------------
# One traversal for all artifact names instead of one each. -xdev keeps it on
# the device being relieved, and .codespaces / .git / stale trash / worktrees / site-packages
# are pruned outright: .codespaces/shared is the VS Code server on another
# device, .git holds no build artifacts but plenty of inodes to stat, and
# .claude/worktrees is other live agent sessions' state - a worktree can appear
# or vanish between two runs of this script, so its contents are never purged
# piecemeal; purge_agent_worktrees judges each worktree as a whole. site-packages is the inside of a venv: one not named .venv
# would otherwise have its __pycache__ dirs picked by Tier 3, which keeps venvs.
ARTIFACT_NAMES=(node_modules .venv __pycache__ .pytest_cache .mypy_cache .ruff_cache target .next .turbo)

# Claude Code's config dir holds session data and backups, not builds to redo, so
# the artifact scan skips it when it lies inside the scanned tree. Both paths are
# resolved to compare them, then the result is spelled the way find prints it.
# Prints nothing when the dir is elsewhere.
claude_dir_in_tree() {
  local c w
  c=$(readlink -f -- "$CLAUDE_DIR") && w=$(readlink -f -- "$WORKSPACES") || return 0
  [[ "$c" == "$w"/* ]] && printf '%s%s' "${WORKSPACES%/}" "${c#"$w"}"
  return 0
}

find_artifacts() {
  local name_expr=() skip=() claude n
  claude=$(claude_dir_in_tree)
  # -path takes a glob: escape its special characters (the backslash first) so
  # the name matches literally.
  for n in "\\" '*' '?' '['; do claude=${claude//"$n"/"\\$n"}; done
  [[ -n "$claude" ]] && skip=( -o -path "$claude" )
  for n in "${ARTIFACT_NAMES[@]}"; do name_expr+=( -o -name "$n" ); done
  name_expr=( "${name_expr[@]:1}" )   # drop the leading -o
  find "$WORKSPACES" -xdev \
    \( -path "${WORKSPACES}/.codespaces" -o -name .git -o -name '.disk-cleanup-trash.*' \
       -o -path '*/.claude/worktrees' -o -name site-packages \
       ${skip[@]+"${skip[@]}"} \) -prune -o \
    -type d \( "${name_expr[@]}" \) -prune -print0 2>/dev/null
}

# Scan once, even when both Tier 3 and Tier 4 run.
ARTIFACTS=()
ARTIFACTS_SCANNED=0
scan_artifacts() {
  local dir
  (( ARTIFACTS_SCANNED )) && return 0
  log "scanning ${WORKSPACES} for build artifacts (single pass; slow on a full disk)"
  collect_active
  while IFS= read -r -d '' dir; do
    # Build-output names only count with the manifest that produces them beside
    # them: target needs Cargo.toml, .next/.turbo need package.json.
    case "$(basename -- "$dir")" in
      target)       [[ -f "$(dirname -- "$dir")/Cargo.toml" ]]   || continue ;;
      .next|.turbo) [[ -f "$(dirname -- "$dir")/package.json" ]] || continue ;;
    esac
    ARTIFACTS+=( "$dir" )
  done < <(find_artifacts)
  ARTIFACTS_SCANNED=1
  log "scan complete, ${#ARTIFACTS[@]} artifact directories"
}

# $1 = venv | other: purge the scanned artifacts of that kind.
# Records the venvs it keeps in KEPT_VENVS and the ones it removes in
# PURGED_VENVS. PNPM_REMOVED counts the pnpm-linked node_modules that Tier 3
# removes, here and with agent worktrees. DRY_GONE_WORKTREES lists the agent
# worktrees a dry run reports as removed: a real run has deleted them, venvs
# included, before Tier 4 checks who still uses the uv interpreters.
KEPT_VENVS=()
declare -A PURGED_VENVS=()
DRY_GONE_WORKTREES=()
PNPM_REMOVED=0
purge_artifacts() {
  local dir kind
  local -A kept=()
  for dir in ${ARTIFACTS[@]+"${ARTIFACTS[@]}"}; do
    kind=other
    [[ "$(basename -- "$dir")" == .venv ]] && kind=venv
    [[ "$kind" == "$1" ]] || continue
    if in_use "$dir"; then
      [[ "$kind" == venv ]] && KEPT_VENVS+=( "$dir" )
      if [[ -z "$IN_USE_ROOT" ]]; then
        printf '  keep    %-54s (changed < %sh ago)\n' "$dir" "$ACTIVE_AGE_H"
      elif [[ -z "${kept[$IN_USE_ROOT]:-}" ]]; then
        printf '  keep    %-54s (active session, all artifacts)\n' "$IN_USE_ROOT/"
        kept[$IN_USE_ROOT]=1
      fi
      continue
    fi
    is_pnpm_linked "$dir" && PNPM_REMOVED=$(( PNPM_REMOVED + 1 ))
    [[ "$kind" == venv ]] && PURGED_VENVS[$dir]=1
    purge_path "$dir"
  done
  return 0
}

# pnpm writes .modules.yaml (and, in its default layout, .pnpm/) into every
# node_modules it installs. Their files are hardlinks into the pnpm store, so
# deleting the dir frees nothing until `pnpm store prune` drops the packages.
is_pnpm_linked() {
  [[ "$(basename -- "$1")" == node_modules ]] \
    && [[ -e "$1/.modules.yaml" || -d "$1/.pnpm" ]]
}

# True when $1 lies inside an agent worktree that this dry run reports as removed.
dry_gone() {
  local w
  for w in ${DRY_GONE_WORKTREES[@]+"${DRY_GONE_WORKTREES[@]}"}; do
    [[ "$1" == "$w"/* ]] && return 0
  done
  return 1
}

# True when path $2 (as written, or resolved) is the uv interpreter dir $1 or
# lies inside it; $3 is $1 resolved.
in_uv_python() {
  local t
  [[ "$2" == "$1" || "$2" == "$1"/* || "$2" == "$3" || "$2" == "$3"/* ]] && return 0
  t=$(readlink -f -- "$2" 2>/dev/null) || return 1
  [[ "$t" == "$3" || "$t" == "$3"/* ]]
}

# Print why the uv interpreter dir $1 must stay, and fail only when nothing
# uses it. Checked: the venvs Tier 4 keeps, .venv dirs of agent worktrees in
# repos 1-3 levels deep, as find_git_repos finds them (the scan skips them), uv
# tools, links in ~/.local/bin (a python3.X installed with `uv python install
# --default`), running processes, and every venv whose pyvenv.cfg `home`
# points into $1 (up to 8 levels under WORKSPACES and HOME, either followed
# when it is a symlink, skipping .git, node_modules, site-packages, ~/.cache,
# the venvs this run removes and, in a dry run, the agent worktrees Tier 3
# would remove). Not checked: venvs deeper than that, outside both trees, or
# on another filesystem mounted inside them (the scan stays on one device), and
# processes whose /proc/PID/exe cannot be read (another user's), which count
# as not using it. Fails closed: when a check cannot run, it prints "check
# failed" and the dir stays.
uv_python_user() {
  local uvpy p t c h line rc=''
  [[ -e "$1" || -L "$1" ]] || return 1   # nothing there to delete
  uvpy=$(readlink -f -- "$1" 2>/dev/null) \
    || { printf 'check failed: cannot resolve %s' "$1"; return 0; }
  local -a cands=() roots=()
  for p in ${KEPT_VENVS[@]+"${KEPT_VENVS[@]}"}; do cands+=( "$p/bin/python" ); done
  for p in "$WORKSPACES"/{*/,*/*/,*/*/*/}.claude/worktrees/*/.venv \
           "${HOME_DIR}"/.local/share/uv/tools/*; do
    cands+=( "$p/bin/python" )
  done
  for p in "${HOME_DIR}"/.local/bin/*; do cands+=( "$p" ); done
  for p in "${cands[@]}"; do
    dry_gone "$p" && continue
    t=$(readlink -f -- "$p" 2>/dev/null) || continue
    [[ "$t" == "$uvpy"/* ]] && { printf 'used by %s' "${p%/bin/python}"; return 0; }
  done
  for p in /proc/[0-9]*/exe; do
    t=$(readlink -- "$p" 2>/dev/null) || continue
    [[ "$t" == "$uvpy"/* ]] && { printf 'used by running pid %s' "$(basename -- "$(dirname -- "$p")")"; return 0; }
  done
  for p in "$WORKSPACES" "$HOME_DIR"; do [[ -d "$p" ]] && roots+=( "$p" ); done
  # Reason: the trailing rc= entry tells a finished scan from a failed one
  # (an unreadable dir), which must keep the interpreters, not free them.
  while IFS= read -r -d '' c; do
    case "$c" in rc=*) rc="${c#rc=}"; continue ;; esac
    [[ -n "${PURGED_VENVS[$(dirname -- "$c")]:-}" ]] && continue
    dry_gone "$c" && continue
    [[ -r "$c" ]] || { printf 'check failed: cannot read %s' "$c"; return 0; }
    h=''
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" =~ ^[[:space:]]*home[[:space:]]*=[[:space:]]*(.*[^[:space:]])[[:space:]]*$ ]]; then
        h="${BASH_REMATCH[1]}"; break
      fi
    done < "$c"
    [[ -n "$h" ]] && in_uv_python "$1" "$h" "$uvpy" \
      && { printf 'used by %s' "$(dirname -- "$c")"; return 0; }
  done < <(find -H "${roots[@]}" -xdev -maxdepth 8 \
             \( -name .git -o -name node_modules -o -name site-packages \
                -o -name '.disk-cleanup-trash.*' -o -path "${HOME_DIR}/.cache" -o -path "$1" \) -prune \
             -o -name pyvenv.cfg -type f -print0 2>/dev/null
           printf 'rc=%s\0' "$?")
  [[ "$rc" == 0 ]] || { printf 'check failed: venv scan exited %s' "${rc:-?}"; return 0; }
  return 1
}

# ---- leftover agent worktrees ----------------------------------------------
# Claude Code checks agent worktrees out under <repo>/.claude/worktrees/, each a
# full copy of the repo, often with its own node_modules. Tier 3 removes a
# whole worktree, but only when nothing can be lost or interrupted:
#   * no live process inside it, no git operation running, not locked, and its
#     index unchanged for ACTIVE_AGE_H
#   * no uncommitted or untracked changes, and every ignored file is a
#     regenerable build artifact (an ignored .env is a reason to keep it)
#   * HEAD is on some branch or remote ref, so a detached HEAD's commits do not
#     become unreachable
# The branch it had checked out is kept, so its commits survive the removal.
WORKTREE_DISPOSABLE=( "${ARTIFACT_NAMES[@]}" dist build coverage .wrangler '*.tsbuildinfo' )

is_disposable() {
  local n
  for n in "${WORKTREE_DISPOSABLE[@]}"; do
    # shellcheck disable=SC2053  # $n is a glob pattern on purpose
    [[ "$1" == $n ]] && return 0
  done
  return 1
}

# $1=worktree -> echoes why it must stay; echoes nothing when it can go
worktree_keep_reason() {
  local wt="$1" gd c e rc='' cutoff
  cutoff=$(( $(date +%s) - ACTIVE_AGE_H * 3600 ))
  for c in ${ACTIVE_CWDS[@]+"${ACTIVE_CWDS[@]}"}; do
    [[ "$c" == "$wt" || "$c" == "$wt"/* ]] && { printf 'active session'; return 0; }
  done
  gd=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) \
    || { printf 'not a git worktree'; return 0; }
  [[ -e "$gd/locked" ]] && { printf 'locked'; return 0; }
  [[ -e "$gd/index.lock" || -d "$gd/rebase-merge" || -d "$gd/rebase-apply" ]] \
    && { printf 'git operation in progress'; return 0; }
  (( $(mtime "$gd/index") > cutoff )) && { printf 'changed < %sh ago' "$ACTIVE_AGE_H"; return 0; }
  # Reason: the trailing rc= entry tells a clean tree from a failed git status,
  # which would otherwise also print nothing. --no-optional-locks stops status
  # from refreshing the index: that write bumps its mtime, so the age check
  # above would see the worktree as active on every later run.
  while IFS= read -r -d '' e; do
    case "$e" in
      rc=*)   rc="${e#rc=}" ;;
      '!! '*) e="${e#!! }"; e="${e%/}"
              is_disposable "$(basename -- "$e")" \
                || { printf 'ignored file %s' "$e"; return 0; } ;;
      *)      printf 'uncommitted changes'; return 0 ;;
    esac
  done < <(git --no-optional-locks -C "$wt" status --porcelain -z --ignored 2>/dev/null
           printf 'rc=%s\0' "$?")
  [[ "$rc" == 0 ]] || { printf 'git status failed'; return 0; }
  [[ -n "$(git -C "$wt" for-each-ref --count=1 --contains HEAD 2>/dev/null)" ]] \
    || printf 'commits on no branch'
  return 0
}

purge_agent_worktrees() {
  local repo="$1" wt why n=0
  for wt in "$repo"/.claude/worktrees/*/; do
    wt="${wt%/}"
    [[ -f "$wt/.git" ]] || continue   # a linked worktree's .git is a file
    why=$(worktree_keep_reason "$wt")
    if [[ -n "$why" ]]; then
      printf '  keep    %-54s (%s)\n' "$wt" "$why"
      continue
    fi
    is_pnpm_linked "$wt/node_modules" && PNPM_REMOVED=$(( PNPM_REMOVED + 1 ))
    (( DRY_RUN )) && ! is_offload_link "$wt" && DRY_GONE_WORKTREES+=( "$wt" )
    purge_path "$wt"
    n=$(( n + 1 ))
  done
  # Drops the admin entries of worktrees whose directory is now gone.
  if (( n && ! DRY_RUN )); then git -C "$repo" worktree prune 2>/dev/null || true; fi
  return 0
}

# ---- data survey -----------------------------------------------------------
# Run output, results and snapshots are often the largest thing in a repo, and
# no tier touches them: only their owner knows whether they can go. The `data`
# command lists them so that call is quick to make. It never deletes.
DATA_NAMES=(results runs snapshots output outputs logs)
DATA_MIN_KIB=$(( 10 * 1024 ))

# Same pruning as find_artifacts, and build artifacts are skipped too: a logs/
# inside node_modules is not anyone's data.
find_data_dirs() {
  local skip=() want=() n
  for n in "${ARTIFACT_NAMES[@]}"; do skip+=( -o -name "$n" ); done
  for n in "${DATA_NAMES[@]}"; do want+=( -o -name "$n" ); done
  find "$WORKSPACES" -xdev \
    \( -path "${WORKSPACES}/.codespaces" -o -name .git -o -name '.disk-cleanup-trash.*' \
       -o -name site-packages "${skip[@]}" \) -prune -o \
    -type d \( "${want[@]:1}" \) -prune -print0 2>/dev/null
}

# $1=dir -> tracked | untracked | no repo. A .gitkeep or .gitignore alone does
# not count as tracked: deleting the dir loses everything else in it for good.
data_git_state() {
  local n
  if ! git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    printf 'no repo'; return 0
  fi
  n=$(git -C "$1" ls-files 2>/dev/null | awk '!/(^|\/)\.git(keep|ignore)$/ {c++} END {print c+0}')
  if (( n )); then printf 'tracked'; else printf 'untracked'; fi
}

# ---- subagent archive ------------------------------------------------------
# Session data is kept for later analysis, so this is the lossless relief for
# it: subagent transcripts are plain JSONL and compress about 5x. Each idle
# session's subagents/ folder becomes one .tar.zst; the originals are deleted
# only after the archive is checked against them. Resuming such a session
# works, but without its subagent history until the archive is extracted back.
# Transcripts can hold secrets and the archive may sit in a shared tree, so it
# is private (700 dirs, 600 files), set explicitly: umask is not reliable in
# every environment.

# $1=session dir -> true when nothing in it or its transcript changed lately.
# Reason: recursive on purpose - an append to a nested agent-*.jsonl does not
# touch any directory's mtime.
session_idle() {
  [[ -z "$(find "$1" "$1.jsonl" -newermt "${SESSION_IDLE_H} hours ago" -print -quit 2>/dev/null)" ]]
}

archive_session() {
  local sess="$1" proj id dest kib need avail n_disk n_tar
  proj=$(basename -- "$(dirname -- "$sess")"); id=$(basename -- "$sess")
  kib=$(du -sk -- "$sess/subagents" | cut -f1)
  if (( DRY_RUN )); then
    printf '  [dry-run] would archive %8dKB  %s/%s\n' "$kib" "$proj" "$id"
    return 0
  fi
  # Room for the archive (~a third of the input, with margin) on its own disk.
  need=$(( kib * 1024 / 3 + 64 * 1024 * 1024 ))
  avail=$(avail_bytes "$ARCHIVE_DIR")
  if (( avail < need )); then
    printf '  STOP    only %s free in %s, need %s\n' "$(human "$avail")" "$ARCHIVE_DIR" "$(human "$need")"
    return 2
  fi
  # Timestamped, so a session archived, resumed and archived again keeps both.
  dest="$ARCHIVE_DIR/subagents/$proj/$id.$(date +%Y%m%d%H%M%S).tar.zst"
  mkdir -p -- "$ARCHIVE_DIR/subagents/$proj"
  chmod 700 -- "$ARCHIVE_DIR" "$ARCHIVE_DIR/subagents" "$ARCHIVE_DIR/subagents/$proj"
  n_disk=$(find "$sess/subagents" -type f | wc -l)
  (( n_disk )) || return 3   # empty folder: nothing to gain
  # Reason: tar -d only checks what is IN the archive; the file counts (taken
  # again just before rm) and the second idle and live checks catch a session
  # resumed after packing, whose new files would otherwise be deleted unarchived.
  # Mode set before any data is written; tar keeps it when it truncates the file.
  if install -m 600 /dev/null "$dest.part" \
     && tar -C "$sess" -I 'zstd -10 -T0 -q' -cf "$dest.part" subagents \
     && tar -C "$sess" -I 'zstd -q' -df "$dest.part" \
     && n_tar=$(tar -I 'zstd -q' -tf "$dest.part" | grep -cv '/$') \
     && (( n_tar == n_disk )) \
     && [[ $(find "$sess/subagents" -type f | wc -l) == "$n_disk" ]] \
     && session_idle "$sess" && ! session_live "$id" \
     && mv -- "$dest.part" "$dest"; then
    rm -rf -- "$sess/subagents"
    printf '  archived %7dKB -> %6dKB  %s/%s\n' "$kib" $(( $(stat -c %s -- "$dest") / 1024 )) "$proj" "$id"
  else
    rm -f -- "$dest.part"
    printf '  FAIL    %s/%s (originals kept)\n' "$proj" "$id"
    return 1
  fi
}

# Reason: idle alone is not enough. A session left open for days writes nothing,
# yet its next turn still needs its subagent history, and would start a new main
# transcript holding only that turn.
# Prints one session id per line, or "?<file>" for a record without a readable
# pid and session id whose process, named by the file, is running.
live_session_ids() {
  local f j pid sid
  for f in "${CLAUDE_DIR}"/sessions/*.json; do
    [[ -f "$f" ]] || continue
    j=$(<"$f") || j=''
    if [[ "$j" =~ \"pid\":[[:space:]]*([0-9]+) ]] && pid="${BASH_REMATCH[1]}" \
       && [[ "$j" =~ \"sessionId\":[[:space:]]*\"([^\"]+)\" ]]; then
      sid="${BASH_REMATCH[1]}"
    else
      pid="${f##*/}"; pid="${pid%.json}"; sid="?$f"
      [[ "$pid" =~ ^[0-9]+$ ]] || continue
    fi
    [[ -d "/proc/$pid" ]] && printf '%s\n' "$sid"
  done
  return 0
}

# $1=output of live_session_ids, $2=session id -> true when that session may be
# open. Reason: a write that failed, likely on a full disk, leaves a record that
# does not say which session its process has open, so it could be any of them.
listed_live() {
  [[ $'\n'"$1" == *$'\n?'* || $'\n'"$1"$'\n' == *$'\n'"$2"$'\n'* ]]
}

# $1=session id -> true when a running Claude process may have it open right now.
session_live() { listed_live "$(live_session_ids)" "$1"; }

# $1=output of live_session_ids
report_broken_records() {
  local l
  while IFS= read -r l; do
    [[ "$l" == '?'* ]] || continue
    printf '  keep    %s is unreadable and its process is running: every session is kept\n' "${l#?}"
  done <<< "$1"
}

archive_subagents() {
  local sa sess live n_done=0 n_kept=0 n_failed=0 rc
  live=$(live_session_ids)
  report_broken_records "$live"
  # Reason: the free-space check runs df on this dir, which fails until it exists.
  (( DRY_RUN )) || mkdir -p -- "$ARCHIVE_DIR"
  for sa in "${CLAUDE_DIR}"/projects/*/*/subagents; do
    [[ -d "$sa" ]] || continue
    sess=$(dirname -- "$sa")
    if listed_live "$live" "${sess##*/}" || ! session_idle "$sess"; then
      n_kept=$(( n_kept + 1 )); continue
    fi
    rc=0; archive_session "$sess" || rc=$?
    case "$rc" in
      0) n_done=$(( n_done + 1 )) ;;
      2) break ;;
      3) ;;
      *) n_failed=$(( n_failed + 1 )) ;;
    esac
  done
  log "archive: ${n_done} sessions $( (( DRY_RUN )) && echo 'to archive' || echo archived), ${n_kept} active kept, ${n_failed} failed"
  log "archives: ${ARCHIVE_DIR}/subagents"
}

# Main transcripts (<project>/<session>.jsonl) hold most of a session's bytes,
# a large share of them logged API requests, so they compress 5-10x. Opt-in
# (--transcripts) because Claude Code cannot list or resume a compressed
# session until it is restored. A transcript goes only when its session is idle,
# its Claude process has exited and no process holds it open. It is first
# renamed aside, so a resumed session writes a new file instead of appending to
# the one being archived; it is deleted only after the archive decompresses
# byte-identical to it.
archive_transcripts() {
  local t aside sess sid proj dest size mt a avail open_files live p
  local n_done=0 n_kept=0 n_failed=0 in_b=0 out_b=0
  open_files=$'\n'$(for p in /proc/[0-9]*/fd/*; do readlink -- "$p" 2>/dev/null || true; done)$'\n'
  live=$(live_session_ids)
  report_broken_records "$live"
  (( DRY_RUN )) || mkdir -p -- "$ARCHIVE_DIR"
  for t in "${CLAUDE_DIR}"/projects/*/*.jsonl; do
    [[ -f "$t" ]] || continue
    sess="${t%.jsonl}"; sid=$(basename -- "$sess")
    # fd links are resolved paths; CLAUDE_DIR may reach the file through a link.
    if ! session_idle "$sess" || listed_live "$live" "$sid" \
       || [[ "$open_files" == *$'\n'"$(readlink -f -- "$t")"$'\n'* ]]; then
      n_kept=$(( n_kept + 1 )); continue
    fi
    proj=$(basename -- "$(dirname -- "$t")")
    size=$(stat -c %s -- "$t" 2>/dev/null) || continue
    mt=$(mtime "$t")
    if (( DRY_RUN )); then
      printf '  [dry-run] would compress %8dKB  %s/%s\n' $(( size / 1024 )) "$proj" "${t##*/}"
      n_done=$(( n_done + 1 )); in_b=$(( in_b + size )); continue
    fi
    avail=$(avail_bytes "$ARCHIVE_DIR")
    if (( avail < size / 3 + 64 * 1024 * 1024 )); then
      printf '  STOP    only %s free in %s\n' "$(human "$avail")" "$ARCHIVE_DIR"; break
    fi
    mkdir -p -- "$ARCHIVE_DIR/transcripts/$proj"
    chmod 700 -- "$ARCHIVE_DIR" "$ARCHIVE_DIR/transcripts" "$ARCHIVE_DIR/transcripts/$proj"
    dest="$ARCHIVE_DIR/transcripts/$proj/$sid.$(date +%Y%m%d%H%M%S).jsonl.zst"
    aside="$t.archiving.$$"
    mv -- "$t" "$aside" || { n_failed=$(( n_failed + 1 )); continue; }
    # Reason: the byte compare proves the archive; the size and mtime check
    # catches a write through a descriptor opened before the rename.
    if install -m 600 /dev/null "$dest.part" \
       && zstd -q -10 -T0 -f -c -- "$aside" > "$dest.part" \
       && zstd -q -dc -- "$dest.part" | cmp -s - "$aside" \
       && [[ $(stat -c %s -- "$aside") == "$size" && $(mtime "$aside") == "$mt" ]] \
       && sync -- "$dest.part" && mv -- "$dest.part" "$dest"; then
      rm -f -- "$aside"
      a=$(stat -c %s -- "$dest")
      n_done=$(( n_done + 1 )); in_b=$(( in_b + size )); out_b=$(( out_b + a ))
      printf '  compressed %7dKB -> %6dKB  %s/%s\n' $(( size / 1024 )) $(( a / 1024 )) "$proj" "${t##*/}"
    else
      rm -f -- "$dest.part"
      n_failed=$(( n_failed + 1 ))
      if [[ -e "$t" ]]; then
        printf '  FAIL    %s/%s (original kept as %s)\n' "$proj" "${t##*/}" "${aside##*/}"
      else
        mv -- "$aside" "$t"
        printf '  FAIL    %s/%s (original kept)\n' "$proj" "${t##*/}"
      fi
    fi
  done
  if (( DRY_RUN )); then
    log "transcripts: ${n_done} to compress ($(human "$in_b")), ${n_kept} active kept"
  else
    log "transcripts: ${n_done} compressed, $(human "$in_b") -> $(human "$out_b"), ${n_kept} active kept, ${n_failed} failed"
  fi
  log "archives: ${ARCHIVE_DIR}/transcripts"
}

# ---- git repositories ------------------------------------------------------
# Repo bloat is invisible to the purge tiers: Tier 3 prunes .git outright (it
# holds no build artifacts, only inodes to stat). Yet a repo's .git can grow to
# many times its real size - bigger than every cache combined.
#
# That excess is usually two different things, and they belong in different
# places:
#
#   abandoned tmp_pack_*   git's own `count-objects` calls this "garbage". It
#                          is a half-written pack from a clone/fetch/gc that
#                          died (often BECAUSE the disk filled - a failure that
#                          feeds itself). Nothing references it. Zero risk, so
#                          Tier 1 removes it.
#
#   unreachable objects    reachable from no ref, but possibly a bad `reset
#                          --hard`, a dropped stash, or an interrupted rebase.
#                          Plain `git gc` keeps these for two weeks on purpose.
#                          NOT a tier: this is the only operation in the script
#                          that can destroy work you cannot regenerate, so it
#                          lives in the opt-in `git` command behind --gc.
#
# Repos are globbed 1-3 levels deep rather than found by a whole-tree walk (see
# header). Hidden top-level dirs (.codespaces, trash) never match `*`, and a
# worktree's .git is a file, so -d skips it.
find_git_repos() {
  local g
  for g in "$WORKSPACES"/*/.git "$WORKSPACES"/*/*/.git "$WORKSPACES"/*/*/*/.git; do
    [[ -d "$g" ]] && printf '%s\0' "$g"
  done
  return 0
}

# Never touch a repo mid-operation: gc during a rebase, or racing a running
# git, is how you turn a space problem into a data problem.
git_repo_busy() {
  local g="$1/.git"
  [[ -e "$g/index.lock" ]] && return 0
  [[ -d "$g/rebase-merge" || -d "$g/rebase-apply" ]] && return 0
  [[ -e "$g/MERGE_HEAD" || -e "$g/BISECT_LOG" || -e "$g/CHERRY_PICK_HEAD" ]] && return 0
  return 1
}

# echoes "<pack_kib> <garbage_kib> <loose_kib>"; KiB, as count-objects reports
git_sizes() {
  local out
  out=$(git -C "$1" count-objects -v 2>/dev/null) || return 1
  awk '/^size:/{l=$2} /^size-pack:/{p=$2} /^size-garbage:/{g=$2}
       END{printf "%d %d %d", p+0, g+0, l+0}' <<<"$out"
}

# Tier 1: delete only what git itself classifies as garbage - stale tmp_pack_*
# / tmp_idx_* left by a dead process. The age guard keeps us off a pack that a
# currently-running git is still writing.
drop_git_garbage() {
  local repo="$1" f n=0
  if git_repo_busy "$repo"; then
    printf '  skip    %-52s (git operation in progress)\n' "$repo"
    return 0
  fi
  while IFS= read -r -d '' f; do
    purge_path "$f"
    n=$((n+1))
  done < <(find "$repo/.git/objects/pack" -maxdepth 1 -type f \
             \( -name 'tmp_pack_*' -o -name 'tmp_idx_*' \) \
             -mmin "+$(( GIT_TMP_AGE_H * 60 ))" -print0 2>/dev/null)
  return 0
}

# ---- status is read-only, so handle it before any of the reporting ---------
if [[ "$CMD" == status ]]; then
  printf '== disk-cleanup status ==  offload root: %s\n\n' "$OFFLOAD_ROOT"
  for p in "${OFFLOAD_PATHS[@]}"; do status_path "$p"; done
  printf '\n'
  df -h "$WORKSPACES" /tmp 2>/dev/null | tail -n +1
  tmp_note
  exit 0
fi

# Reason: head closes the pipe early, so sort dies of SIGPIPE; under pipefail
# that non-zero status would abort the script after printing.
# HOME is included because tool installs and caches there fill the same disk
# in most setups; -x keeps du off other mounts, where nothing frees space here.
if [[ "$CMD" == top ]]; then
  roots=( "$WORKSPACES" )
  [[ "$HOME_DIR" == "$WORKSPACES" || "$HOME_DIR" == "$WORKSPACES"/* ]] || roots+=( "$HOME_DIR" )
  printf '== disk-cleanup top: 20 largest dirs under %s (depth 3) ==\n' "${roots[*]}"
  du -xh --max-depth=3 "${roots[@]}" 2>/dev/null | sort -rh | head -20 || true
  exit 0
fi

if [[ "$CMD" == data ]]; then
  printf '== disk-cleanup data: %s dirs of %s or more under %s (read-only) ==\n' \
    "${DATA_NAMES[*]}" "$(human $(( DATA_MIN_KIB * 1024 )))" "$WORKSPACES"
  log 'scanning (single pass; slow on a full disk)'
  rows=()
  while IFS= read -r -d '' d; do
    # du --time reports the newest write anywhere inside, in the same walk.
    IFS=$'\t' read -r kib ts _ < <(du -xs --time --time-style=+%s -- "$d" 2>/dev/null) || continue
    (( kib >= DATA_MIN_KIB )) || continue
    rows+=( "$(printf '%012d\t%s\t%s\t%s' "$kib" "$ts" "$(data_git_state "$d")" "$d")" )
  done < <(find_data_dirs)
  log "scan complete, ${#rows[@]} dirs"
  printf '\n  %7s  %-16s  %-9s  %s\n' SIZE 'LAST WRITE' GIT PATH
  while IFS=$'\t' read -r kib ts st d; do
    [[ -n "$d" ]] || continue
    printf '  %7s  %-16s  %-9s  %s\n' "$(human $(( 10#$kib * 1024 )))" \
      "$(date -d "@$ts" '+%Y-%m-%d %H:%M')" "$st" "$d"
  done < <(printf '%s\n' ${rows[@]+"${rows[@]}"} | sort -rn)
  printf '\n  tracked: git restore brings the tracked files back after a delete.\n'
  printf '  untracked / no repo: a delete is permanent.\n'
  exit 0
fi

# Tool installs (toolchains, SDKs, models) are written once and then only read,
# so LAST WRITE is roughly the install date, not proof of use. Claude's dirs
# (~/.claude*, kept as session data) and anything under the scanned tree are
# left out: `sessions`, `archive`, `data` and the tiers cover those.
if [[ "$CMD" == home ]]; then
  printf '== disk-cleanup home: dirs of 100MB or more under %s, depth 3 (read-only) ==\n' "$HOME_DIR"
  log 'scanning (slow on a full disk)'
  printf '\n  %7s  %-10s  %s\n' SIZE 'LAST WRITE' PATH
  du -x --time --time-style=+%Y-%m-%d -t 100M --max-depth=3 -h "$HOME_DIR" 2>/dev/null \
    | awk -F'\t' -v c="$(readlink -f -- "$CLAUDE_DIR")" -v w="$WORKSPACES" -v h="$HOME_DIR" '
        $3 == h || index($3, c) == 1 || index($3, w"/") == 1 || index($3, h"/.claude") == 1 {next}
        {printf "  %7s  %-10s  %s\n", $1, $2, $3}' \
    | sort -k1,1 -rh || true
  printf '\n  Deleting a tool dir is your call: check nothing uses it first.\n'
  exit 0
fi

# Main transcripts only (<project>/<session>.jsonl); subagent transcripts live
# one level deeper and would crowd out the sessions themselves.
if [[ "$CMD" == sessions ]]; then
  printf '== last %s Claude sessions (%s) ==\n' "$SESSIONS_N" "${CLAUDE_DIR}/projects"
  find "${CLAUDE_DIR}/projects/" -mindepth 2 -maxdepth 2 -name '*.jsonl' \
      -printf '%T@ %TY-%Tm-%Td %TH:%TM %s %P\n' 2>/dev/null \
    | sort -rn | head -n "$SESSIONS_N" | cut -d' ' -f2- \
    | numfmt --field=3 --to=iec --suffix=B --padding=7 || true
  exit 0
fi

# ---- run -------------------------------------------------------------------
START_AVAIL=$(avail_bytes "$WORKSPACES")
printf '== disk-cleanup: %s ==  dry-run=%s defer=%s sizes=%s\n' \
  "$CMD" "$DRY_RUN" "$DEFER" "$SIZES"
df -h "$WORKSPACES" | tail -1
tmp_note
if (( SIZES )); then log 'note: --sizes runs du per path; expect minutes on this disk'; fi
printf '\n'

case "$CMD" in

purge)
  sweep_stale_trash
  log 'Tier 1: caches (zero risk)'
  purge_cmd "uv cache"  "${HOME_DIR}/.cache/uv" uv cache clean
  purge_cmd "npm cache" "${HOME_DIR}/.npm"      npm cache clean --force
  if pnpm_busy; then
    printf '  keep    %-54s (pnpm running)\n' "pnpm store + ${HOME_DIR}/.cache/pnpm"
  else
    # prune drops only packages no project's node_modules links to any more
    purge_cmd "pnpm store" "" pnpm store prune
    purge_path "${HOME_DIR}/.cache/pnpm"
  fi
  purge_path "${HOME_DIR}/.cache/ms-playwright"
  purge_path "${HOME_DIR}/.cache/pip"
  purge_path "${HOME_DIR}/.cache/pip-audit"
  purge_path "${HOME_DIR}/.cache/node-gyp"
  purge_path "${HOME_DIR}/.cache/typescript"
  purge_path "${HOME_DIR}/.cache/puppeteer"
  purge_path "${HOME_DIR}/.cache/yarn"
  purge_path "${HOME_DIR}/.cache/go-build"
  purge_old_claude
  grepos=()
  while IFS= read -r -d '' g; do grepos+=( "$(dirname -- "$g")" ); done < <(find_git_repos)
  log "abandoned git pack files: ${#grepos[@]} repositories to check"
  for r in ${grepos[@]+"${grepos[@]}"}; do drop_git_garbage "$r"; done
  log 'Tier 1 done'
  printf '\n'

  if (( RUN_T2 )); then
    log 'Tier 2: tool data and downloaded models (re-download cost)'
    purge_path "${HOME_DIR}/.local/share/kokoro-models"
    purge_path "${HOME_DIR}/.local/share/piper-models"
    purge_path "${HOME_DIR}/.local/share/powershell"
    purge_path "${HOME_DIR}/.cache/powershell"
    # Codex CLI downloads; config, auth and session history alongside are kept.
    purge_path "${HOME_DIR}/.codex/packages"
    purge_path "${HOME_DIR}/.codex/.tmp"
    purge_path "${HOME_DIR}/.codex/cache"
    if pnpm_busy; then
      printf '  keep    %-54s (pnpm running)\n' "${HOME_DIR}/.local/share/pnpm/store"
    else
      purge_stale_pnpm_store
    fi
    if (( STRIP_IMAGES )); then
      log 'Tier 2: screenshots embedded in Claude session transcripts'
      strip_session_images
    else
      printf '  skip    session screenshots (lossy; add --strip-images to strip them)\n'
    fi
    # NOTE: ~/.local/share/claude beyond versions/ (see purge_old_claude) is
    # intentionally NOT touched - it may hold wanted session history.
    log 'Tier 2 done'
    printf '\n'
  fi

  if (( RUN_T3 )); then
    log 'Tier 3: build artifacts except venvs (rebuild needed)'
    scan_artifacts
    purge_artifacts other
    log 'Tier 3: leftover agent worktrees'
    for r in ${grepos[@]+"${grepos[@]}"}; do purge_agent_worktrees "$r"; done
    if (( PNPM_REMOVED )); then
      log "${PNPM_REMOVED} pnpm-linked node_modules: their space frees only when pnpm store prune drops the packages"
      if pnpm_busy; then
        printf '  keep    %-54s (pnpm running)\n' "pnpm store"
      elif (( DEFER )); then
        log '  deletes are deferred: run pnpm store prune once they finish'
      else
        purge_cmd "pnpm store" "" pnpm store prune
      fi
    fi
    log 'Tier 3 done'
    printf '\n'
  fi

  if (( RUN_T4 )); then
    log 'Tier 4: Python envs (every .venv breaks until re-synced)'
    scan_artifacts
    purge_artifacts venv
    # uv-managed interpreters: the venvs above symlink into these. Only python/
    # goes: the rest of the uv dir holds stored credentials and installed tools,
    # which no `uv sync` brings back. It stays while anything left still
    # resolves into it, or the kept venvs and tools would break.
    uvpy="${HOME_DIR}/.local/share/uv/python"
    if why=$(uv_python_user "$uvpy"); then
      printf '  keep    %-54s (%s)\n' "$uvpy" "$why"
    else
      purge_path "$uvpy"
    fi
    log 'Tier 4 done'
    printf '\n'
  fi

  if (( DEFER )); then flush_trash; fi
  ;;

git)
  log "Scanning ${WORKSPACES} for git repositories (1-3 levels deep)"
  grepos=()
  while IFS= read -r -d '' g; do grepos+=( "$(dirname -- "$g")" ); done < <(find_git_repos)
  log "found ${#grepos[@]} repositories"
  printf '\n'
  printf '  %9s %9s %9s  %s\n' PACK GARBAGE LOOSE REPOSITORY
  rows=(); tot_g=0; tot_p=0
  for r in ${grepos[@]+"${grepos[@]}"}; do
    s=$(git_sizes "$r") || continue
    read -r pk gb ls <<<"$s"
    tot_g=$(( tot_g + gb )); tot_p=$(( tot_p + pk ))
    rows+=( "$(printf '%012d %s %s %s %s' "$(( pk + gb ))" "$pk" "$gb" "$ls" "$r")" )
  done
  while read -r _ pk gb ls r; do
    printf '  %9s %9s %9s  %s\n' "$(human $(( pk * 1024 )))" \
      "$(human $(( gb * 1024 )))" "$(human $(( ls * 1024 )))" "$r"
  done < <(printf '%s\n' ${rows[@]+"${rows[@]}"} | sort -rn)
  printf '\n'
  log "total packed $(human $(( tot_p * 1024 ))), of which garbage $(human $(( tot_g * 1024 )))"

  if (( ! GIT_GC )); then
    log 'survey only. --gc repacks (keeps 2 weeks of unreachable objects);'
    log '--aggressive adds --prune=now, which DISCARDS them immediately.'
  else
    printf '\n'
    if (( GIT_AGGRESSIVE )); then
      log 'WARNING: --prune=now discards unreachable objects with no grace period.'
      log 'A bad reset --hard, a dropped stash or an aborted rebase is lost.'
    fi
    for r in ${grepos[@]+"${grepos[@]}"}; do
      if git_repo_busy "$r"; then
        printf '  skip    %-52s (git operation in progress)\n' "$r"; continue
      fi
      if (( DRY_RUN )); then
        printf '  [dry-run] would gc %s\n' "$r"; continue
      fi
      before=$(git_sizes "$r") || continue; read -r bp bg _ <<<"$before"
      if (( GIT_AGGRESSIVE )); then
        git -C "$r" gc --prune=now --quiet 2>/dev/null || { printf '  warn: gc failed %s\n' "$r"; continue; }
      else
        git -C "$r" gc --quiet 2>/dev/null || { printf '  warn: gc failed %s\n' "$r"; continue; }
      fi
      after=$(git_sizes "$r") || continue; read -r ap ag _ <<<"$after"
      printf '  gc      %-52s %s -> %s\n' "$r" \
        "$(human $(( (bp + bg) * 1024 )))" "$(human $(( (ap + ag) * 1024 )))"
    done
  fi
  ;;

offload)
  log "Offload: /tmp has $(human "$(avail_bytes /tmp)") free; target ${OFFLOAD_ROOT}"
  for p in "${OFFLOAD_PATHS[@]}"; do offload_path "$p"; done
  printf '\n'
  log '/tmp is wiped on codespace stop, and a dangling link makes writes FAIL'
  log '("File exists"). Add to ~/.bashrc:'
  log "  ${BASH_SOURCE[0]} repair >/dev/null 2>&1 || true"
  if (( DEFER )); then flush_trash; fi
  ;;

repair)
  log "Repair: re-pointing offload links under ${OFFLOAD_ROOT}"
  for p in "${OFFLOAD_PATHS[@]}"; do repair_path "$p"; done
  log 'Repair done'
  ;;

restore)
  log "Restore: moving caches back off ${OFFLOAD_ROOT} onto $(df -h "$HOME_DIR" | tail -1 | awk '{print $1}')"
  log "note: this CONSUMES space on the near-full device ($(human "$(avail_bytes "$WORKSPACES")") free)"
  for p in "${OFFLOAD_PATHS[@]}"; do restore_path "$p"; done
  log 'Restore done'
  ;;

archive)
  # Reason: find -newermt with a non-number fails silently, and every session
  # would then count as idle.
  [[ "$SESSION_IDLE_H" =~ ^[0-9]+$ ]] \
    || { printf 'SESSION_IDLE_H must be a whole number of hours, got: %s\n' "$SESSION_IDLE_H" >&2; exit 2; }
  log "Archive: subagent transcripts of sessions idle for ${SESSION_IDLE_H}h -> ${ARCHIVE_DIR}"
  # Reason: transcripts first. Archiving a session's subagents removes a dir
  # inside it, which makes the session look active again for SESSION_IDLE_H.
  if (( TRANSCRIPTS )); then
    log "Archive: main transcripts of idle, closed sessions"
    archive_transcripts
  fi
  archive_subagents
  ;;

esac

printf '\n'

# ---- Summary --------------------------------------------------------------
END_AVAIL=$(avail_bytes "$WORKSPACES")
# Reason: with --defer the deletes only start as this script exits, so a
# before/after df here measures concurrent writers, not this run - it can
# even come out negative.
PENDING=$(( DEFER && ${#TRASH_BY_DEV[@]} ))
df -h "$WORKSPACES" | tail -1
if (( DRY_RUN )); then
  log 'Dry run: nothing was changed.'
elif [[ "$CMD" == git ]] && (( ! GIT_GC )); then
  log 'Survey only: nothing was changed.'
elif (( PENDING )); then
  log 'Deletes are still running in the background; free space above is not final.'
  log "Re-check in a few minutes: df -h ${WORKSPACES}"
else
  freed=$(( END_AVAIL - START_AVAIL ))
  log "Reclaimed: $(human "$freed")"
fi
if (( ! PENDING && END_AVAIL < 2 * 1024 * 1024 * 1024 )); then
  log 'Still under 2G free. What no tier touches, by design (owner call):'
  log "  repo run/results data (survey it: $0 data), tool installs in HOME"
  log "  ($0 home), Claude session data (compress it losslessly: $0 archive),"
  log '  deleted files still held open by live sessions, and likely container'
  log '  image-layer overhead (only a Rebuild Container frees that).'
fi
