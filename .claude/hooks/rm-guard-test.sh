#!/usr/bin/env bash
# Regression matrix for rm-guard.py. Usage: bash ~/.claude/hooks/rm-guard-test.sh  (exit 1 on any mismatch)
set -uo pipefail
# Reason: absolute, so the cases that change directory (pushd/cd below) still run this copy of the hook.
hook="$(cd "$(dirname "$0")" && pwd)/rm-guard.py"
fail=0
# Reason: a private fixture per run, so two runs at once cannot remove each other's directories; it sits under /tmp
# (a scratch root) whatever TMPDIR says, because the pass cases need it there.
tmp=$(mktemp -d /tmp/rmg-test.XXXXXX) || exit 1
trap 'rm -rf "$tmp"' EXIT
fx="$tmp/fx" err="$tmp/stderr"
run() {  # run <command> [cwd]: print the hook's JSON output (empty when it passes)
  jq -cn --arg c "$1" --arg d "${2:-}" '{tool_name:"Bash",tool_input:{command:$c}} + (if $d == "" then {} else {cwd:$d} end)' | python3 -I "$hook"
}
# No case wants allow, so an allow on any case fails as a mismatch: the hook must never return allow.
# A non-zero exit is a crash, never a pass: the hook only answers through its JSON output.
verdict() {  # verdict <want> <label> <hook output> <hook exit status>: record a mismatch
  local got
  got=$(printf '%s' "$3" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null)
  [ -n "$3" ] && [ -z "$got" ] && got=malformed
  [ -z "$got" ] && got=pass
  # Reason (dotfiles#55): the hook answers "ask" when it fails inside; only a case that wants that may pass on it.
  printf '%s' "$3" | jq -e '.hookSpecificOutput.permissionDecisionReason // ""
    | startswith("rm-guard: internal error")' >/dev/null 2>&1 && got=error
  [ "$4" = 0 ] || got="crash(exit $4)"
  if [ "$got" != "$1" ]; then
    fail=1; printf 'FAIL want=%s got=%s: %s\n' "$1" "$got" "$(printf '%s' "$2" | tr '\n' '~')"
    [ "$4" = 0 ] || tail -n 5 "$err" | sed 's/^/  stderr: /'
  fi
}
check() {  # check <pass|ask|deny> <command> [cwd]
  local out rc
  out=$(run "$2" "${3:-}" 2>"$err"); rc=$?
  verdict "$1" "$2" "$out" "$rc"
}
check_raw() {  # check_raw <pass|ask|deny> <hook input JSON>: for input a bash string cannot hold (NUL)
  local out rc
  out=$(printf '%s' "$2" | python3 -I "$hook" 2>"$err"); rc=$?
  verdict "$1" "$2" "$out" "$rc"
}
nl=$'\n'
# --- scratch roots: free
check pass "rm -rf /tmp/claude-1000/proj/sess/scratchpad/x"
check pass "rm -f /home/vscode/cdpb/a /home/vscode/cdpb/b"
check pass "rm -rf /home/vscode/wt/old-worktree"
check pass "rm -rf /tmp/x 2>/dev/null"
check pass "rm -rf /tmp/x # cleanup"
check pass "rmdir /tmp/claude-1000/proj/sess/scratchpad/empty"
check pass "mv /tmp/a/b /tmp/a/c"
# --- mkdir: free in scratch roots and repos (creation only)
check pass "mkdir -p /home/vscode/wt/new"
check pass "mkdir -p .github/workflows"
check pass "mkdir -p src/new && touch-free-echo"
check pass "mkdir -p /workspaces/qte77/x/y"
# --- text that only mentions the commands
check pass "git commit -m \"fix; don't rm the thing\""
check pass 'grep -n "rm -rf" file'
check pass "git rm --cached a.pyc"
check pass "cat > /tmp/x.sh <<'EOF'${nl}mkdir -p out${nl}it's done${nl}EOF"
check pass "python3 - f <<'EOF'${nl}s='rm -rf /x'${nl}print(\"it's\")${nl}EOF"
# --- literal variables set earlier in the same command
check pass "D=/tmp/claude-1000/p/s/scratchpad/proj; mkdir -p \$D; ls \$D"
check pass "D=/home/vscode/cdpb/x && rm -rf \"\$D\"/old"
check pass "B=/tmp/claude-1000/p/s; D=\$B/scratchpad/y; rm -rf \${D}"
# --- regenerable caches, anywhere under /workspaces or scratch
check pass "rm -rf tests/fixtures/__pycache__ && python3 -c 1" /workspaces/qte77
check pass "rm -rf .pytest_cache .ruff_cache .mypy_cache" /workspaces/qte77
check pass "rm -rf /workspaces/qte77/x/node_modules"
# --- globs inside a folder strictly below a scratch root (not the shared session tree)
check pass "S=/tmp/claude-1000/-ws/4fca/scratchpad; rm \$S/*.md; ls \$S"
check pass "rm -f /home/vscode/cdpb/briefs/*.bak"
check pass "rm -rf /home/vscode/wt/old/*"
check ask "rm -rf /home/vscode/wt/*"
check ask "rm -rf /tmp/x/.*"
check ask "rm -rf /tmp/x/.?/y"
check ask "rm -rf /tmp/x/../*"
check ask "rm -rf /tmp/claude-1000/*/scratchpad"
check ask "rm -rf /workspaces/qte77/x/*.md"
check ask "mv /tmp/a/* /tmp/b/"
# --- must ask or deny
check deny "rm -rf tests/fixtures/__pycache__ src"
check deny "rm -rf ../other/__pycache__"
check ask "rm -rf /etc/__pycache__"
check ask "rm -rf */__pycache__"
check ask "D=/workspaces/qte77; rm -rf \$D/x"
check ask "D=\$(pwd); rm -rf \$D"
check ask "rm -rf \$UNSET/x"
check ask "D=/tmp; rm -rf \$D"
check ask "rm -rf /tmp"
check ask "rm -rf /tmp/*"
check ask "rm -rf /tmp/claude-1000"
check ask "rm -rf /tmp/claude-1000/*"
check deny "rm foo.txt"
check ask "rm -rf /workspaces/qte77/x"
check ask "rm -rf /tmp/a /workspaces/q"
check ask "rm -rf /tmp/../workspaces/q"
check ask "timeout 30 rm -rf /tmp/../workspaces/q"
check ask "nice -n 5 rm -rf /workspaces/q"
check ask "stdbuf -o0 rm -rf /workspaces/q"
check ask "find /tmp/x | xargs rm -rf"
check ask "(rm -rf /workspaces/q)"
check ask "if true; then rm -rf /workspaces/q; fi"
check ask "rm -rf \$HOME/x"
check ask "rm -rf ~/x"
check ask "/bin/rm -rf /workspaces/q"
check ask "x=1 rm -rf /workspaces/q"
check ask "cd /tmp${nl}rm -rf /workspaces/b"
check deny "rm -- -foo /tmp/x"
check ask "bash <<'EOF'${nl}rm -rf /workspaces/q${nl}EOF"
check ask "mkdir -p ../outside"
check ask "mkdir -p /etc/x"
check pass "mkdir -p /home/vscode/.claude/x"   # ~/.claude is a symlink into /workspaces/.claude-files; creation only
check pass "cd /home/vscode/wt 2>/dev/null || mkdir -p /home/vscode/wt && cd /home/vscode/wt"
check pass "mkdir -p /home/vscode/cdpb"
check ask "mkdir -p /home/vscode"
check ask "rmdir /home/vscode/wt"
# mkdir asks only when the target is known to land outside the roots (owner, review of dotfiles#62): a target the
# hook cannot resolve is judged by the literal part before the expansion
check pass "mkdir \$X"
check pass "mkdir -p \$X/sub"
check ask "mkdir -p /\$X/sub"
check ask "mkdir -p /etc/\$r"
check ask "mkdir -p /tmp\$r"
check pass "mkdir -p /workspaces/a/../\$r"
check ask "mkdir -p ~/\$r"
check pass "mkdir -p ~/wt/\$r"
check ask "mkdir -p /etc/{a,b}"
check pass "mkdir -p /tmp/x/{a,b}"
check pass "mkdir -p results/run/x/backup/\$(dirname \"\$f\")" /workspaces/qte77
check pass "for d in a b; do mkdir -p \$d; done" /workspaces/qte77
check pass "for d in a b; do mkdir -p \"\$d/scripts\"; done" /workspaces/qte77
check pass "D=~/x; mkdir \$D" /workspaces/qte77
check pass "d=\$(mktemp -d); mkdir \$d/x" /workspaces/qte77
# a resolved target is judged after normalising '..'; a relative literal part that climbs with '..' still asks
check pass "mkdir -p /tmp/x/../y"
check pass "mkdir -p a/../b" /workspaces/qte77
check ask "mkdir -p /tmp/../etc/x"
check ask "mkdir -p ../../etc/\$r" /workspaces/qte77
check ask "mkdir -p ~/x"
check pass "mkdir -p ~/wt/x"
check pass "for s in a b; do r=\${s%%:*}; mkdir -p /workspaces/temp/t/\$r-src; done"
check pass "mkdir -p /tmp/x/\${r}/y"
check ask "mv /tmp/a /workspaces/qte77/x"
check ask "mv -t /workspaces /tmp/a"
check ask "rm -rf /workspaces/q 'unterminated"
# --- relative rm/rmdir/mv targets are denied whatever the cwd or a preceding cd (dirs exist to prove it)
mkdir -p "$fx/work"
check deny "rm -f work/PWNED" "$fx"
check deny "cd work; rm -f x; cd ..; rm -f work/y" "$fx"
check deny "rm -f work/PWNED" /workspaces/qte77
check deny "rm -f work/PWNED"
check deny "cd /workspaces/qte77 && rm -f x" "$fx"
check deny "cd $fx/missing; rm -f x" /workspaces/qte77
check deny "(cd $fx); rm -f x" /workspaces/qte77
check deny "( true; cd $fx ); rm -f x" /workspaces/qte77
check deny "cd \$D && rm x" "$fx"
check deny "cd -; rm x" "$fx"
check deny "pushd $fx; rm x" /workspaces/qte77
check deny "rm -f ../x" "$fx/work"
check deny "cd; rm -f x" "$fx"
check deny "D=$fx; cd \$D; rm -f work/a" /workspaces/qte77
# --- a relative cache target is judged in the directory it lands in, and asks when that is not known
check pass "rm -rf node_modules" "$fx"
check pass "cd $fx && rm -rf node_modules" /workspaces/qte77
check ask "rm -rf node_modules" /home/vscode
check ask "cd /etc; rm -rf node_modules" /workspaces/qte77
check ask "cd \$D; rm -rf node_modules" /workspaces/qte77
check ask "pushd /etc; rm -rf node_modules" /workspaces/qte77
check ask "popd; rm -rf __pycache__" /workspaces/qte77
check ask "(rm -rf node_modules)" /workspaces/qte77
check ask "( cd $fx; rm -rf node_modules )" /workspaces/qte77
check ask "cd $fx | true; rm -rf node_modules" /etc
check ask "true | cd $fx; rm -rf node_modules" /etc
check ask "cd $fx & rm -rf node_modules" /etc
check pass "cd $fx && rm -rf node_modules || true" /etc
check ask "false && cd $fx; rm -rf node_modules" /etc
check ask "builtin cd $fx; rm -rf node_modules" /etc
check ask "if true; then cd /etc; fi; rm -rf node_modules" /workspaces/qte77
check ask "{ cd /etc; rm -rf node_modules; }" /workspaces/qte77
# a cd on its own line may sit after an operator or inside a keyword, function or heredoc: unknown (F2)
check ask "false &&${nl}cd $fx${nl}rm -rf node_modules" /home/vscode
check ask "true |${nl}cd $fx${nl}rm -rf node_modules" /home/vscode
check ask "if false${nl}then${nl}cd $fx${nl}fi${nl}rm -rf node_modules" /home/vscode
check ask "f() {${nl}cd $fx${nl}}${nl}rm -rf node_modules" /home/vscode
check ask "bash <<EOF${nl}cd $fx${nl}EOF${nl}rm -rf node_modules" /home/vscode
check ask "cd $fx || rm -rf node_modules" /home/vscode
check pass "rm -rf node_modules${nl}echo done" "$fx"
# a split cd, pushd or popd, and a wrapper that changes directory, leave it unknown too (F3)
check ask "builtin c\\d /etc; rm -rf node_modules" "$fx"
check ask "eval c\\d /etc; rm -rf node_modules" "$fx"
check ask "false && c\\d $fx; rm -rf node_modules" /home/vscode
check ask "true | c''d $fx; rm -rf node_modules" /home/vscode
check ask "p\\ushd /etc; rm -rf node_modules" "$fx"
check ask "p''opd; rm -rf node_modules" "$fx"
check ask "env --chdir=/etc rm -rf node_modules" "$fx"
check ask "env -C/etc rm -rf node_modules" "$fx"
check ask "sudo --chdir=/etc rm -rf node_modules" "$fx"
check pass "c\\d $fx && rm -rf node_modules" /home/vscode
# where bash lands can differ from a literal reading: CDPATH, a variable, a sourced script (F4)
check ask "CDPATH=/etc; cd work; rm -rf node_modules" "$fx"
check pass "cd ./work && rm -rf node_modules" "$fx"
check ask "D=$fx; export D=/etc; cd \$D; rm -rf node_modules" /home/vscode
check ask "D=$fx; unset D; cd \$D; rm -rf node_modules" /home/vscode
check ask "source ./x.sh; rm -rf node_modules" "$fx"
check ask ". ./x.sh; rm -rf node_modules" "$fx"
# a cd name split with a $ before a quote is a cd to bash; a $cd word may be a variable: unknown either way
check ask "c\$'d' /etc; rm -rf node_modules" "$fx"
check ask "c\$\"d\" /etc; rm -rf node_modules" "$fx"
check ask "c\$'d' /etc && rm -rf node_modules" "$fx"
check ask "\$'c'd /etc; rm -rf node_modules" "$fx"
check ask "c\$''d /etc; rm -rf node_modules" "$fx"
check ask "c\$\"\"d /etc && rm -rf node_modules" "$fx"
check ask "\$cd $fx; rm -rf node_modules" /etc
check ask "rm -rf node_modules"
ln -sfn /etc "$fx/link"
check ask "rm -rf link/node_modules" "$fx"
rm -f "$fx/link"
rmdir "$fx/work" "$fx"
# --- a relative glob never passes, whatever the hook process cwd
pushd /tmp >/dev/null || exit 1
check ask "rm -rf ab*"
check ask "rm -rf ab*" /tmp
cd /home/vscode || exit 1
check ask "rm -rf wt/ab*"
popd >/dev/null || exit 1
# --- a command name split by quoting or a backslash is still parsed as that command
check ask 'r\m -rf /workspaces/q'
check ask "m''v /workspaces/q /tmp/x/y"
check ask 'timeout 30 r\m -rf /workspaces/q'
check ask "r\\m -rf /workspaces/q 'unterminated"
check deny 'r\m notes.md'
check deny "r\"\"m -rf work"
check pass 'r\m -rf /tmp/x/y'
check deny $'r\\m -rf /workspaces/q \uE000'
check deny $'m\'\'v /workspaces/q /tmp/x/y \uE000'
# a name split by backslash-newline: bash joins the continuation first (review of dotfiles#50, F1)
check ask "r\\${nl}m -rf /workspaces/q"
check ask "m\\${nl}v /workspaces/q /tmp/x/y"
check deny $'r\\\nm -rf /workspaces/q \uE000'
check ask "r\\${nl}m -rf /workspaces/q 'unterminated"
# ANSI-C and locale quoting of the name ($'rm', $"rm") is still that command (F6)
check ask "\$'rm' -rf /workspaces/q"
check ask "\$\"rm\" -rf /workspaces/q"
check ask "r\$'m' -rf /workspaces/q"
check ask "timeout 30 \$'rm' -rf /workspaces/q"
# a command that passes the name gate but cannot be parsed asks, whatever comes before the name (F5)
ansi="echo \$'\\''"
check ask "$ansi; timeout 30 r\\m -rf /workspaces/q"
check ask "$ansi; timeout 30 rm -rf /workspaces/q"
check ask "$ansi; env -u X rm -rf /workspaces/q"
check ask "$ansi; if true; then rm -rf /workspaces/q; fi"
check ask "$ansi; { rm -rf /workspaces/q; }"
check ask "$ansi; ! rm -rf /workspaces/q"
check ask "$ansi; X='a b' rm -rf /workspaces/q"
# --- parser hardening (2026-11-22 security review findings)
check deny 'rm -rf /tmp/x "#" /workspaces/q'
check deny "rm -rf /tmp/x '#' /workspaces/q"
check ask 'rm -rf /tmp/a#b /workspaces/q'
check pass 'rm -rf /tmp/x # /workspaces/q is only a comment'
check pass 'echo "a # b"; rm -rf /tmp/x'
check ask "rm -rf /tmp/x # c${nl}rm -rf /workspaces/q"
check ask "rm -rf /tmp/x \\${nl}/workspaces/q" /tmp
check ask 'timeout -s KILL 5 rm -rf /workspaces/q'
check ask 'timeout -k 5 10 rm -rf /workspaces/q'
check ask 'env -u FOO rm -rf /workspaces/q'
check ask 'env -C /tmp rm -rf /workspaces/q'
check ask 'ln -s /workspaces/q /tmp/l; rm -rf /tmp/l/'
check ask 'ln -s /workspaces/q /tmp/x/l && rm -rf /tmp/x/l/*'
check ask 'cp -s /workspaces/q /tmp/l; rm -rf /tmp/l'
# dotfiles#63 review B1: an mv through a link made, or a directory renamed, earlier in the same command asks
check ask 'ln -s /workspaces/qte77/dotfiles /tmp/fx/newl && mv /tmp/fx/newl/README.md /tmp/fx/b'
check ask 'mv /tmp/fx/dir2 /tmp/fx/dir3 && rm -rf /tmp/fx/dir3/link/docs'
check ask 'mv /tmp/fx/dir2 /tmp/fx/dir3 && mv /tmp/fx/dir3/link/a /tmp/fx/b'
check ask 'mv /tmp/a /tmp/b && mv /tmp/b /tmp/c'
check pass 'mv /tmp/a /tmp/b'
check ask "bash <<'EOF'${nl}ln -s /workspaces /tmp/x/l${nl}EOF${nl}mv /tmp/x/l/q /tmp/x/b" /tmp
# ... and a relative target still denies, after an ln or an mv
check deny 'ln -s /workspaces/q /tmp/x/l && mv a b'
check deny 'mv /tmp/a /tmp/b && rm -rf c'
check deny 'mv /tmp/a /tmp/b && mv c /tmp/d'
mkdir -p "$tmp/sym" && ln -sfn /workspaces "$tmp/sym/node_modules"
check ask 'rm -rf node_modules/' "$tmp/sym"
rm -f "$tmp/sym/node_modules" && rmdir "$tmp/sym"
check pass 'timeout 30 rm -rf /tmp/x/y'
# --- mktemp results are never trusted (empty on failure, rebinding): they ask
check ask 't(){ d=$(mktemp -d /home/vscode/wt/mdcase.XXXX); (cd $d; true); rm -rf $d; }; t'
check ask 'd=$(mktemp -d); rm -rf $d/*'
check ask 'd=$(mktemp -d /home/vscode/wt/x.XXXX); export d=/workspaces/q; rm -rf $d'
# --- fd redirects are not targets
check pass 'cd /workspaces/qte77; rm -r x/__pycache__ 2>&1 | head -2'
check pass 'rm -rf /tmp/x/y 2>&1 >/dev/null'
check pass 'rm -rf /tmp/x/y &>/dev/null'
check pass 'rm -rf /tmp/x/y 2>/dev/null; echo done'
check ask 'rm -rf /tmp/x/y 2>&1 /workspaces/q'
check ask 'rm -rf /tmp/x 2>/dev/null /workspaces/q'
check ask 'rm -rf /tmp/x >/workspaces/q'
# --- globs directly in a root need a literal name stem (never the shared claude-* tree)
check pass 'rm -rf /tmp/mdcase.*'
check pass 'rm -f /tmp/bats3*.out'
check pass 'rm -rf /home/vscode/wt/mdcase.*'
check pass 'rm -rf /home/vscode/cdpb/loop-*.log'
check ask 'rm -rf /tmp/*'
check ask 'rm -rf /tmp/c*'
check ask 'rm -rf /tmp/claude*'
check ask 'rm -rf /tmp/.X*'
check ask 'rm -rf /tmp/x*/../../workspaces'
check ask 'rm -rf /home/vscode/wt/*'
# --- relative targets (owner 2026-11-30): rm, rmdir and mv deny; caches, mkdir and expansions keep their rule
check deny "rmdir emptydir"
check deny "mv a b"
check deny "mv /tmp/a/b c"
check deny "mv node_modules /tmp/x/nm"
check deny "rm -rf ./build"
check deny "rm -rf /workspaces/qte77/x; rm -f notes.md"
check pass "rm -rf node_modules .ruff_cache" /workspaces/qte77
check pass "rm -rf /tmp/claude-1000/proj/sess/scratchpad/x /home/vscode/cdpb/y"
check ask "rm -rf /workspaces/qte77/x"
check ask "rm -rf ~/x"
check ask "rm -rf \$UNSET/x"
check ask "rm -rf \`pwd\`/x"
check ask "rm -f *.md"
check deny "rm -rf \$UNSET foo"
# relative targets the parser cannot place still ask, not deny (review of dotfiles#42, N2)
check ask "(rm foo)"
check ask "env -u X rm foo"
check ask "xargs rm foo"
check ask "ln -s a b; rm foo"
check ask "rm foo 'unterminated"
check pass "mkdir -p build/out"
want="rm-guard: use an absolute path for 'notes.md' (relative targets are denied)"
got=$(run "rm -f notes.md" | jq -r '.hookSpecificOutput.permissionDecisionReason')
[ "$got" = "$want" ] || { fail=1; printf 'FAIL reason: %s\n' "$got"; }
# --- a quoted or escaped operator, or an empty operand, is an operand, never a separator (review M1, 2026-11-30)
check deny 'rm -rf /tmp/x "" /workspaces/q'
check deny "rm -rf /tmp/x '' /workspaces/q"
check deny 'rm -rf /tmp/x ";" /workspaces/q'
check deny "rm -rf /tmp/x ';' /workspaces/q"
check deny "rm -rf /tmp/x '&&' /workspaces/q"
check deny 'rm -rf /tmp/x "|" /workspaces/q'
check deny "rm -rf /tmp/x '|' /workspaces/q"
check deny 'rm -rf /tmp/x \; /workspaces/q'
check deny "rm -rf /tmp/x \"${nl}\" /workspaces/q"
check deny 'rm "" foo'
check deny 'rm "&&" foo'
check deny 'rm -rf "" /tmp/x'
check deny 'rm -rf /tmp/x ""'
check deny 'mv /tmp/a/b "" /workspaces/q'
check ask "rm -rf /tmp/x \$'\\n' /workspaces/q"
check ask "rm -rf /tmp/x \$';' /workspaces/q"
# --- a stand-in character (U+E000 to U+E006) in the input: deny with rm/rmdir/mv, ask otherwise (review B1)
check deny $'rm -rf /tmp/x \uE000 /workspaces/q'
check deny $'timeout 30 rm -rf /tmp/x /workspaces/q \uE000'
check deny $'echo \uE000; timeout 30 rm -rf /tmp/x /workspaces/q'
check deny $'echo \'\uE000\' && nice -n 5 rm -rf /workspaces/q'
check deny $'env -u X rm -rf /tmp/x/\uE001 /workspaces/q'
check deny $'timeout 30 mv /tmp/a/b /workspaces/q \uE003'
check deny $'rm -rf /tmp/x/y \uE004'
check deny $'rmdir /tmp/x/y \uE002'
check deny $'rm -rf /tmp/x/y \uE005'
check ask $'mkdir -p /tmp/x/\uE006'
check ask $'mkdir -p /tmp/x/\uE000'
check deny $'mkdir -p /tmp/x; r\\m notes.md \uE000'
check deny $'mkdir -p /tmp/x \uE000; m\'\'v a b'
check deny $'r\\m -rf /tmp/x /workspaces/q \uE000 && mkdir /tmp/x'
check deny $'mkdir -p /tmp/x; rmd\\ir /tmp/x/y \uE001'
check deny $'rm -rf /tmp/x \'\uE000'
check deny $'mkdir -p /tmp/x; r\'\'m notes.md \uE000'
check deny $'mkdir -p /tmp/x; r""m notes.md \uE000'
check deny $'mkdir -p /tmp/x; m\\v a b \uE000'
# known false denials (review of dotfiles#43): a stand-in plus a mere mention of rm or mv is denied, mkdir asks
check deny $'git commit -m "rm old \uE000"'
check deny $'grep -r \'mv\' . \uE000'
check ask $'echo \uE000 && mkdir -p /tmp/x'
check pass $'rm -rf /tmp/x/y # \uE000'
check pass 'git commit -m "a; b && c | d" && rm -rf /tmp/x/y'
check pass 'rm -rf "/tmp/x/a;b"'
check pass "find /tmp/x -name '*.pyc' -exec rm -f {} \;"
check ask 'echo "a|b"; rm -rf /workspaces/q'
# --- dotfiles#51: forms where bash runs a different target or command than a literal reading shows
# a variable whose value holds whitespace splits into several targets
check ask "D=\"/tmp/x /workspaces/q\"; rm -rf \$D" /tmp
check ask "D='/tmp/x /workspaces/q'; rm -rf \$D" /tmp
# any other write to a tracked name (anywhere in the command) leaves its value unknown
check ask "D=/tmp/x; export D=/workspaces/q; rm -rf \$D/a" /tmp
check ask "D=/tmp/x; declare D=/workspaces/q; rm -rf \$D/a" /tmp
check ask "D=/tmp/x; read D <<< /workspaces/q; rm -rf \$D/a" /tmp
check ask "D=/tmp/x; for D in /workspaces/q; do rm -rf \$D/a; done" /tmp
check ask "D=/tmp/x; unset D; rm -rf \$D/a" /tmp
check ask "D=/tmp/x; D+=/../../workspaces/q; rm -rf \$D" /tmp
check ask "D=/tmp/x; printf -v D /workspaces/q; rm -rf \$D/a" /tmp
check ask "D=/tmp/x; eval 'D=/workspaces/q'; rm -rf \$D/a" /tmp
check ask "D=/tmp/x/a; for i in 1 2; do rm -rf \$D; D=/workspaces/q; done" /tmp
check ask "D=/tmp/x:/workspaces/q; IFS=:; rm -rf \$D" /tmp
check ask "D=/tmp/x; declare -n R=D; R=/workspaces/q; rm -rf \$D/a" /tmp
check ask "D=/tmp/x; . ./env.sh; rm -rf \$D/a" /tmp
# a forgotten name is a value the hook does not know: mkdir judges the literal part before it, so these pass although
# the value may hold '..' (owner, review of dotfiles#62; they asked after the review of dotfiles#54, finding 1)
check pass "D=../../etc; export D; mkdir -p /tmp/x/\$D" /tmp
check pass "D=../../etc; echo D; mkdir -p /tmp/x/\$D" /tmp
check pass "D=../../etc; eval :; mkdir -p /tmp/x/\$D" /tmp
check pass "D='../../etc y'; mkdir -p /tmp/x/\$D" /tmp
check pass "D=../.ssh; export D; mkdir -p /home/vscode/wt/\$D/x" /tmp
check pass "D=../../etc; export D; E=\$D/x; mkdir -p /tmp/x/\$E" /tmp
check pass "D='../../etc\$'; mkdir -p /tmp/x/\$D" /tmp
check pass "D='../../e*'; mkdir -p /tmp/x/\$D" /tmp
check ask "D=../../etc; export D; mkdir -p /etc/x/\$D" /tmp
# a value the hook resolves is judged in full, '..' included
check ask "D=../../etc; mkdir -p /tmp/x/\$D" /tmp
# exec and coproc run the command after them
check ask "exec rm -rf /workspaces/q" /tmp
check ask "exec -a x rm -rf /workspaces/q" /tmp
check ask "coproc rm -rf /workspaces/q" /tmp
# a function body runs later, with values and a directory not tracked here: every rm, rmdir or mv in or after it asks
check ask "f() { rm -rf /workspaces/q; }; f" /tmp
check ask "f(){ rm -rf /workspaces/q; }; f" /tmp
check ask "f () { rm -rf /workspaces/q; }; f" /tmp
check ask "function f { rm -rf /workspaces/q; }; f" /tmp
check ask "D=/tmp/x; f() { true; rm -rf \$D; }; D=/workspaces/q; f" /tmp
check ask "f() { rm -rf /tmp/x/y; }; f" /tmp
# a command substitution is checked as a command of its own, quoted or not
check ask "echo \$(rm -rf /workspaces/q)" /tmp
check ask "echo \"\$(rm -rf /workspaces/q)\"" /tmp
check ask "x=\"\$(rm -rf /workspaces/q)\"" /tmp
check ask "x=\$(rm -rf /workspaces/q)" /tmp
check ask "echo \`rm -rf /workspaces/q\`" /tmp
check ask "cat <(rm -rf /workspaces/q)" /tmp
check ask "echo \$(echo \$(rm -rf /workspaces/q))" /tmp
check ask "echo \"\$(rm -rf /workspaces/q 'unterminated)\"" /tmp
check deny "echo \$(rm notes.md)" /tmp
# a case arm: the command word follows the pattern; every rm, rmdir or mv in or after a case asks
check ask "case x in x) rm -rf /workspaces/q ;; esac" /tmp
check ask "case x in y) true ;; x) rm -rf /workspaces/q ;; esac" /tmp
check ask "case x in a|x) rm -rf /workspaces/q ;; esac" /tmp
check ask "case x in (x) rm -rf /workspaces/q ;; esac" /tmp
check ask "case x in x)rm -rf /workspaces/q;; esac" /tmp
check ask "f()(rm -rf /workspaces/q); f" /tmp
check ask "f() { mkdir -p /etc/x; }; f" /tmp
check ask "D=; : \${D:=/workspaces/q}; rm -rf \$D/tmp/x/y" /tmp
check ask "echo \"\$(case x in x) rm -rf /workspaces/q;; esac)\"" /tmp
check ask "x=\$'\\'' \"\$(rm -rf /workspaces/q)\"" /tmp
check ask "$(printf 'cat <<EOF\n$(rm -rf /workspaces/q)\nEOF')" /tmp
check ask "echo $(printf '$(%.0s' $(seq 40))rm -rf /tmp/x/y$(printf ')%.0s' $(seq 40))" /tmp
check deny "f() { true; rm notes.md; }; f" /tmp
# intended non-prompts next to these rules
check pass "f() { true; }; mkdir -p /tmp/x/y" /tmp
check pass "$(printf "cat <<'EOF'\n\$(rm -rf /workspaces/q)\nEOF")" /tmp
check pass "git commit -m \"\$(printf 'fix rm-guard\n')\"; rm -rf /tmp/x/y" /tmp
check pass "rm -rf /tmp/x/y; echo \"\$(date)\"" /tmp
check pass "rm -rf /tmp/x/y; echo \`date\`" /tmp
check pass "echo \$(rm -rf /tmp/x/y)" /tmp
check pass "echo '\$(rm -rf /workspaces/q)'; rm -rf /tmp/x/y" /tmp
check pass "D=/tmp/x; export PATH=/usr/bin; rm -rf \$D/a" /tmp
check pass "D=/tmp/x; rm -rf \$D/a; echo \$D" /tmp
check pass "D=/tmp/x; rm -rf \"\$D\"/a; D=/tmp/y; rm -rf \$D/b" /tmp
check pass "exec rm -rf /tmp/x/y" /tmp
# --- a cwd field the hook cannot use (NUL, lone surrogate) leaves the directory unknown: ask (review of dotfiles#50)
check_raw ask '{"tool_name":"Bash","tool_input":{"command":"rm -rf node_modules"},"cwd":"/tmp/\u0000"}'
check_raw ask '{"tool_name":"Bash","tool_input":{"command":"rm -rf node_modules"},"cwd":"/tmp/\ud800"}'
# --- review follow-ups of dotfiles#54 (dotfiles#55)
# text that only looks like a heredoc (here-string, quotes, arithmetic, ${ }, a comment) starts no body
check ask "cat <<<EOF${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "cat <<<true${nl}rm -rf /tmp/x/../../workspaces/q${nl}true" /tmp
check ask "echo \"<<EOF\"${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "echo \$((1<<EOF))${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "echo \$[1<<EOF]${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "echo \${x/<<EOF/}${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "# cat <<EOF${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "echo \"\$(echo \")<<EOF\")\"${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "echo \"\${x:-\"<<EOF\"}\"${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "a=(x <<EOF${nl}rm -rf /workspaces/q${nl}EOF${nl})" /tmp
# where the scan and bash could disagree on a body's start or end, ask: a heredoc whose backticks or $( ) close on
# its line, << in an array, a delimiter that is not a plain word, a closing line with blanks, a quote left open
check ask "echo \`cat <<EOF\`${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "echo \$(cat <<EOF)${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "echo \$(cat <<EOF)${nl}cat <<X${nl}EOF${nl}rm -rf /workspaces/q${nl}X" /tmp
check ask "a=(x <<EOF${nl}cat <<A${nl})${nl}cat <<B${nl}A${nl}rm -rf /workspaces/q${nl}B" /tmp
check ask "cat <<EOF-1${nl}EOF${nl}cat <<X${nl}EOF-1${nl}rm -rf /workspaces/q${nl}X" /tmp
check ask "cat <<\\E${nl}E${nl}cat <<X${nl}E${nl}rm -rf /workspaces/q${nl}X" /tmp
check ask "cat <<EOF${nl} EOF${nl}cat <<X${nl}EOF${nl}rm -rf /workspaces/q${nl}X" /tmp
check ask "echo \"\${x:-it's}\"; cat <<EOF${nl}'${nl}EOF${nl}rm -rf /workspaces/q${nl}: '" /tmp
check pass "cat <<-EOF${nl}"$'\t'"rm -rf /workspaces/q${nl}"$'\t'"EOF${nl}rm -rf /tmp/x/y" /tmp
# a real heredoc still hides its body: two on one line, one inside a substitution, quotes in the body
check pass "cat <<A <<'B'${nl}rm -rf /workspaces/q${nl}A${nl}rm x${nl}B${nl}rm -rf /tmp/x/y" /tmp
check pass "x=\$(cat <<'EOF'${nl}rm -rf /workspaces/q${nl}EOF${nl}); rm -rf /tmp/x/y" /tmp
check pass "cat > /tmp/x.md <<'EOF'${nl}don't rm -rf /workspaces/q << \"ok${nl}EOF${nl}rm -rf /tmp/x/y" /tmp
check pass "cat <<EOF; echo \"q${nl}x\"${nl}rm -rf /workspaces/q${nl}EOF${nl}rm -rf /tmp/x/y" /tmp
# a '#' starts a comment only at the start of a word, and a comment in backticks ends at the backtick (#56 review)
check ask "echo \$(true)#<<A${nl}cat <<B${nl}A${nl}rm -rf /workspaces/q${nl}B" /tmp
check ask "echo \\ #<<A${nl}cat <<B${nl}A${nl}rm -rf /workspaces/q${nl}B" /tmp
check ask "echo a\\${nl}#<<A${nl}cat <<B${nl}A${nl}rm -rf /workspaces/q${nl}B" /tmp
check ask "echo \`echo # x\` <<A${nl}\` cat <<B${nl}A${nl}rm -rf /workspaces/q${nl}B" /tmp
check ask "echo \$(true)#; rm -rf /workspaces/q" /tmp
check ask "echo \\ #; rm -rf /workspaces/q" /tmp
check ask "echo \`echo # x\`; rm -rf /workspaces/q" /tmp
check ask "true # <<A${nl}rm -rf /workspaces/q" /tmp
# a newline inside a \$( ) opened after <<EOF on the same line does not start the body
check ask "cat <<EOF \$(echo${nl}rm -rf /workspaces/q${nl}EOF${nl})${nl}echo after${nl}EOF" /tmp
# where the comment pass cannot tell where a comment ends, it asks and still drops the comment (#56 review 2)
check ask "echo hi # \` '${nl}rm -rf /workspaces/q${nl}# ' \`" /tmp
check deny "echo hi # \` '${nl}rm -rf x${nl}# ' \`" /tmp
check ask "(true)# '${nl}rm -rf /workspaces/q${nl}# '" /tmp
check ask "echo \"\$(echo a # \"${nl})\"; rm -rf /workspaces/q #\" #\")\" \`\`" /tmp
# a closing line joined from backslash-newline, and << inside an array subscript (#56 review 2)
check ask "cat <<EOF${nl}E\\${nl}OF${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check pass "cat <<EOF${nl}rm -rf /workspaces/q \\${nl}b${nl}EOF${nl}rm -rf /tmp/x/y" /tmp
check ask "a[1<<2 ]=x${nl}rm -rf /workspaces/q${nl}2" /tmp
check pass "a[1]=x; cat <<EOF${nl}rm -rf /workspaces/q${nl}EOF${nl}rm -rf /tmp/x/y" /tmp
# an assignment that may not run, or runs in a subshell or a body, is not trusted
check ask "false && D=/tmp/x; rm -rf \$D/workspaces/q" /tmp
check ask "[ -d /nope ] && HOME=/tmp/x; rm -rf \$HOME/.ssh" /tmp
check ask "true || D=/tmp/x; rm -rf \$D/workspaces/q" /tmp
check ask "false &&${nl}D=/tmp/x${nl}rm -rf \$D/workspaces/q" /tmp
check ask "D=/tmp/x & rm -rf \$D/etc" /tmp
check ask "D=/tmp/x && true & rm -rf \$D/etc" /tmp
check ask "D=/tmp/x | true; rm -rf \$D/etc" /tmp
check ask "{ false && D=/tmp/x; }; rm -rf \$D/etc" /tmp
check ask "while false; do${nl}D=/tmp/x${nl}done${nl}rm -rf \$D/workspaces/q" /tmp
check ask "if false; then${nl}D=/tmp/x${nl}fi${nl}rm -rf \$D/workspaces/q" /tmp
check ask "(${nl}D=/tmp/x${nl})${nl}rm -rf \$D/workspaces/q" /tmp
check ask "coproc {${nl}D=/tmp/x${nl}}${nl}rm -rf \$D/workspaces/q" /tmp
check ask "true || D=/tmp/x && rm -rf \$D/workspaces/q" /tmp
check ask "true && D=/tmp/x || rm -rf \$D/workspaces/q" /tmp
check ask "cd /tmp && D=/tmp/x && true; rm -rf \$D/workspaces/q" /tmp
check pass "true; D=/tmp/x${nl}rm -rf \$D/a" /tmp
check pass "sleep 1 & D=/tmp/x; rm -rf \$D/a && ls \$D" /tmp
# behind && it holds for the commands joined to it by &&, which run only if it ran
check pass "cd /tmp && D=/tmp/x && mkdir -p \$D/a && rm -rf \$D/a" /tmp
# an empty heredoc body ends at its own closing line, not at a later one
check deny "cat > /tmp/x/f <<'EOF'${nl}EOF${nl}rm x${nl}EOF" /tmp
# coproc NAME ( ... ) runs its subshell
check ask "coproc NAME (rm -rf /workspaces/q)" /tmp
# a name reached through another variable can be any name
check ask "X=/tmp/x; Y=X; printf -v \$Y /etc; rm -rf \$X/a" /tmp
check ask "X=/tmp/x; Y=X; read \$Y <<< /etc; rm -rf \$X/a" /tmp
check ask "X=/tmp/x; Y=X; export \$Y=/etc; rm -rf \$X/a" /tmp
check pass "X=/tmp/x; printf '%s' \"\$X\"; rm -rf \$X/a" /tmp
# --- dotfiles#57: forms bash runs differently from the parse (each ask row run in bash 5.2.21 with echo standing in
# for rm, except ksh, which is not installed here; item 5's rm line is heredoc text in bash, so that row asks only
# because the scan does not guess)
# 1: a comment ends at its newline even after a backslash, so the next line runs
check ask "echo hi # c \\${nl}rm -rf /workspaces/q" /tmp
check ask "echo a \\${nl}# <<EOF${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check pass "echo a \\${nl}b; rm -rf /tmp/x/a" /tmp
# a backslash that ends a comment is comment text: the newline after it still ends the comment
check ask "echo hi # c\\${nl}# <<EOF${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "echo hi # c\\${nl}# it's${nl}rm -rf /workspaces/q${nl}echo \\'" /tmp
# 2: an assignment in a body fed to a shell is made in that shell, not in this one
check ask "bash <<'EOF'${nl}D=/tmp/x${nl}EOF${nl}rm -rf \$D/workspaces/q" /tmp
check deny "bash <<'EOF'${nl}rm -rf x${nl}EOF" /tmp
check ask "bash <<EOF${nl}D=/tmp/x${nl}rm -rf \$D/y${nl}EOF" /tmp
check ask "D=/tmp/x; bash <<'EOF'${nl}rm -rf \$D/y${nl}EOF" /tmp
# a relative target set inside the body is still denied: the body is also checked on its own
check deny "bash <<'EOF'${nl}D=x${nl}rm -rf \$D/y${nl}EOF" /tmp
# quotes in a kept body cannot pair with quotes outside it, or across bodies, to hide a command
check ask "cat > /tmp/x/a <<EOF && bash /tmp/x/a${nl}it's${nl}EOF${nl}rm -rf /workspaces/q${nl}cat > /tmp/x/b <<EOF && bash /tmp/x/b${nl}it's${nl}EOF" /tmp
check ask "bash <<'EOF'${nl}echo '${nl}EOF${nl}rm -rf /workspaces/q${nl}echo \\'" /tmp
check ask "bash <<'EOF'${nl}echo '${nl}EOF${nl}bash <<'EOF'${nl}rm -rf /workspaces/q${nl}echo '${nl}EOF" /tmp
# 5: a newline inside an array assignment while a heredoc is pending
check ask "cat <<EOF; a=(1${nl}EOF${nl}2)${nl}rm -rf /workspaces/q${nl}EOF" /tmp
# 10: a heredoc fed to a shell in forms other than a plain shell name before the <<
for feed in "(bash) <<EOF" "{ bash; } <<EOF" "<<EOF bash" "\"bash\" <<EOF" ". /dev/stdin <<EOF" "bash \\${nl}<<EOF" \
    "'bash' <<EOF" "b''ash <<EOF" "\$'bash' <<EOF" "ksh <<EOF" "source /dev/stdin <<EOF"; do
  check ask "$feed${nl}rm -rf /workspaces/q${nl}EOF" /tmp
done
check pass "cat > /tmp/x/f <<EOF${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check pass "find . -name f; cat > /tmp/x/f <<EOF${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "cat <<EOF | bash${nl}rm -rf /workspaces/q${nl}EOF" /tmp
check ask "cat <<EOF |${nl}rm -rf /workspaces/q${nl}EOF${nl}bash" /tmp
check ask "(${nl}bash${nl}) <<EOF${nl}rm -rf /workspaces/q${nl}EOF" /tmp
# a shell anywhere outside the bodies counts: rules for each shape kept missing the next one
q="rm -rf /workspaces/q"
for fed in "cat <<EOF |&${nl}$q${nl}EOF${nl}bash" "cat <<EOF |${nl}$q${nl}EOF${nl}# c${nl}bash" \
    "cat <<EOF \\${nl}|${nl}$q${nl}EOF${nl}bash" "cat <<EOF |${nl}$q${nl}EOF${nl}${nl}bash" \
    "(${nl}bash${nl}true) <<EOF${nl}$q${nl}EOF" "for i in 1; do bash${nl}true; done <<EOF${nl}$q${nl}EOF" \
    "cat <<EOF | {${nl}$q${nl}EOF${nl}bash${nl}}" "{ cat <<EOF${nl}$q${nl}EOF${nl}} | bash" \
    "exec <<EOF${nl}$q${nl}EOF${nl}bash" "cat <<EOF | while read l; do${nl}$q${nl}EOF${nl}bash -c \"\$l\"; done" \
    "mkfifo /tmp/x/p; bash < /tmp/x/p &${nl}cat > /tmp/x/p <<EOF${nl}$q${nl}EOF${nl}wait"; do
  check ask "$fed" /tmp
done
# the cost: a script written and run in one command asks; written and run in two commands it passes
check ask "cat > /tmp/x/f <<EOF${nl}$q${nl}EOF${nl}bash /tmp/x/f" /tmp
# --- #59 review: a backslash that ends a comment, or follows another backslash, does not join the next line
for fed in "# clean up\\${nl}bash <<'EOF'" "echo hi # c\\${nl}bash <<EOF" "echo a\\\\${nl}bash <<EOF" \
    "echo hi # c\\${nl}. /dev/stdin <<EOF"; do
  check ask "$fed${nl}$q${nl}EOF" /tmp
done
check ask "cat <<EOF |${nl}$q${nl}EOF${nl}# then run\\${nl}bash" /tmp
check ask "echo a\\\\${nl}r\\m -rf /workspaces/q" /tmp
check ask "echo hi # c\\${nl}r\\m -rf /workspaces/q" /tmp
# a quote in a data body cannot blind the check, and a symlink made in one shell is seen by the other
check ask "ln -s /workspaces /tmp/x/l${nl}cat > /tmp/x/a <<'D'${nl}it's${nl}D${nl}bash <<'EOF'${nl}rm -rf /tmp/x/l/q${nl}EOF${nl}cat > /tmp/x/b <<'D'${nl}it's${nl}D" /tmp
check ask "cat > /tmp/x/a <<'D'${nl}it's${nl}D${nl}bash <<'EOF'${nl}ln -s /workspaces /tmp/x/l${nl}EOF${nl}echo \\'${nl}rm -rf /tmp/x/l/q" /tmp
check ask "bash <<'EOF'${nl}ln -s /workspaces /tmp/x/l${nl}echo '${nl}EOF${nl}rm -rf /tmp/x/l/q${nl}echo \\'" /tmp
# an unquoted delimiter: this shell expands the body first, so no assignment in it is trusted, and a quote after a
# backslash or an expansion may not be the quote the other shell reads
check ask "cat > /tmp/x/a <<'E1'${nl}it's${nl}E1${nl}bash <<EOF${nl}D=/tmp/x${nl}rm -rf \$D/y${nl}EOF${nl}echo \\'" /tmp
check ask "(bash) <<EOF${nl}D=/tmp/x${nl}rm -rf \$D/y${nl}EOF" /tmp
check ask "bash <<EOF${nl}echo \\\\\" ; $q ; echo \\\\\"${nl}EOF" /tmp
check ask "A=\\\\; bash <<EOF${nl}echo \$A' ; $q ; echo \$A'${nl}EOF" /tmp
# more ways to name a shell or a source command
for feed in "<<EOF . /dev/stdin" "X=1 . /dev/stdin <<EOF" "2>/dev/null . /dev/stdin <<EOF" "eval . /dev/stdin <<EOF" \
    "rbash <<EOF" "rzsh <<EOF" "zsh5 <<EOF" "pwsh -NoProfile -Command - <<EOF" "sudo -n -s <<EOF" "su <<EOF" \
    "\$SHELL <<EOF" "\${BASH} <<EOF" "\`which bash\` <<EOF" "{bash,} <<EOF" "bash-static <<EOF"; do
  check ask "$feed${nl}$q${nl}EOF" /tmp
done
check ask "if . /dev/stdin <<EOF${nl}$q${nl}EOF${nl}then :; fi" /tmp
check ask "while . /dev/stdin <<EOF${nl}$q${nl}EOF${nl}do break; done" /tmp
check ask "eval \"\$(cat <<EOF${nl}$q${nl}EOF${nl})\"" /tmp
# a substitution in command position runs its output as a command
check ask "\$(cat <<EOF${nl}$q${nl}EOF${nl})" /tmp
check ask "\`cat <<EOF${nl}$q${nl}EOF${nl}\`" /tmp
# values a body can set in this shell (source, eval, read) stay untrusted; a data body does not untrust the rest
check ask "D=/tmp/x; . /dev/stdin <<'EOF'${nl}D=/workspaces${nl}EOF${nl}rm -rf \$D/q" /tmp
check ask "exec <<'EOF'${nl}/workspaces${nl}EOF${nl}read D; rm -rf \$D/q" /tmp
check pass "D=/tmp/x; mkdir -p \$D/a; cat > /tmp/x/t.sh <<'EOF'${nl}echo hi${nl}EOF${nl}bash /tmp/x/t.sh" /tmp
# a symlink made by the other shell asks, and a relative target still denies
check deny "bash <<'EOF'${nl}ln -s /workspaces /tmp/x/l${nl}EOF${nl}rm -rf r131" /tmp
for feed in "bash <<< '$q'" "cat <<< '$q' | bash" ". /dev/stdin <<< '$q'"; do
  check ask "$feed" /tmp
done
# review of #62 item 6 and round 2: with a shell named in the command, a here-string passes only when a listed
# filter or a plain `while read` loop receives it and its output stays on the screen; everything else asks
for feed in "{ bash; } <<< '$q'" "(bash) <<< '$q'" "while :; do bash; done <<< '$q'" "exec <<< '$q'; bash" \
    "f() { bash; }; f <<< '$q'" "setsid bash <<< '$q'" "tee >(bash) <<< '$q'" "sudo -s <<< '$q'" \
    "env bash <<< '$q'" "\$C <<< '$q'; bash /tmp/x/t.sh" "source /dev/stdin <<< '$q'" "eval \"\$(cat <<< '$q')\"" \
    "cat <<< '$q' |& bash" "x=\$(cat <<< '$q'); bash -c \"\$x\"" "cat <<< '$q' > /tmp/x/f; bash /tmp/x/f" \
    ">&/tmp/x/e <<< '$q' ./t.sh; bash /tmp/x/t.sh" "\$'bash' <<< '$q'" "/bin/ba? <<< '$q'; bash /tmp/x/t.sh"; do
  check ask "$feed" /tmp
done
check pass "grep -c rm <<< '$q'; bash /tmp/x/t.sh" /tmp
check pass "grep x <<< \"\$s\"; bash /tmp/x/t.sh; mkdir -p /tmp/x/y" /tmp
check pass "while read l; do echo \"\$l\"; done <<< '$q'; sh /tmp/x/t.sh" /tmp
# a here-string inside a group, loop, subshell or substitution: its output leaves by a way the segments do not show
for feed in "(bash; cat /dev/null) <<< '$q'" "(bash; cat ) <<< '$q'" "{ cat <<< '$q'; } | bash" \
    "(cat <<< '$q'; true) | bash" "for i in 1; do cat <<< '$q'; done | sh" \
    "{ cat <<< '$q'; } > /tmp/x/f; bash /tmp/x/f" "x=\$(echo; cat <<< '$q'); bash -c \"\$x\"" \
    "bash <(true; cat <<< '$q')" "{ while read l; do echo \"\$l\"; done <<< '$q'; } | bash" \
    "echo \`cat <<< '$q'\` | bash"; do
  check ask "$feed" /tmp
done
check pass "if true; then :; fi; grep -c rm <<< '$q'; bash /tmp/x/t.sh" /tmp
# review of #62 round 2 (B2, N3): any other receiver, a pipe or output redirect leaving the receiver, a process
# substitution, or exec, coproc, tee, dd, a wrapper, alias, hash or PATH anywhere in the command asks
for feed in "cat <<< '$q' | { true; bash; }" "cat <<< '$q' | ( true; bash )" \
    "cat <<< '$q' | while read -r l; do bash -c \"\$l\"; done" "cat <<< '$q' | if true; then bash; fi" \
    "cat <<< '$q' | cat | { cat; } | { true; sh; }" "cat <<< '$q' |& { true; bash; }" \
    "cat <<<'$q'>/tmp/x/f4; bash /tmp/x/f4" "cat <<< '$q' >&/tmp/x/f5; bash /tmp/x/f5" \
    "cat <<< '$q' 1<>/tmp/x/f6; bash /tmp/x/f6" "exec 3>/tmp/x/f11; cat <<< '$q' >&3; bash /tmp/x/f11" \
    "tee <<< '$q' >(true; bash)" "exec -a foo <<< '$q'; bash" \
    "exec 3> >(bash); cat <<< '$q' >&3; exec 3>&-; sleep 0.3" \
    "coproc bash; cat <<< '$q' >&\${COPROC[1]}; sleep 0.3" \
    "tee /tmp/x/f3 <<< '$q'; bash /tmp/x/f3" "dd of=/tmp/x/f7 <<< '$q'; bash /tmp/x/f7" \
    "B=/bin/bash; setsid \$B <<< '$q'" "setsid \$'bash' <<< '$q'" "setsid b\$'as'h <<< '$q'" \
    "setsid -w /bin/ba?h <<< '$q'; bash --version" "hash -p /bin/bash b; b <<< '$q'" \
    "cp /bin/bash /tmp/x/b; /tmp/x/b <<< '$q'" "alias b=/bin/bash${nl}b <<< '$q'" \
    "read -r c <<< '$q'; bash -c \"\$c\"" "read x <<< '$q'; eval \"\$x\"" \
    "mapfile -t a <<< '$q'; bash -c \"\${a[0]}\"" \
    "python3 - <<< 'print(1)'; bash /tmp/x/t.sh; mkdir -p /tmp/x/y" "cat <<< '$q' && bash /tmp/x/t.sh" \
    "grep x <<< '$q' > /tmp/x/f; bash /tmp/x/f" "grep x <<< '$q' | bash" \
    "grep x <<< '$q' 2>/tmp/x/e; bash /tmp/x/t.sh" "grep x <<< '$q' >&3; bash /tmp/x/t.sh" \
    "sed e <<< '$q'; bash /tmp/x/t.sh" "sed 's/x/y/w /tmp/x/f' <<< '$q'; bash /tmp/x/f" \
    "sed -i s/a/b/ /tmp/x/f <<< '$q'; bash /tmp/x/f" \
    "sort -o /tmp/x/f <<< '$q'; bash /tmp/x/f" "uniq - /tmp/x/f <<< '$q'; bash /tmp/x/f" \
    "hash -p /bin/bash grep; grep x <<< '$q'" "alias grep=/bin/bash${nl}grep x <<< '$q'" \
    "PATH=/tmp/x grep x <<< '$q'; bash /tmp/x/t.sh" "/tmp/x/grep x <<< '$q'; bash /tmp/x/t.sh" \
    "grep x <(cat) <<< '$q'; bash /tmp/x/t.sh" "env grep x <<< '$q'; bash /tmp/x/t.sh" \
    "while read l; do cp /dev/stdin /tmp/x/f; done <<< '$q'; bash /tmp/x/f" \
    "while read l; do \$l; done <<< '$q'; bash /tmp/x/t.sh" \
    "while read l; do echo \"\$l\" > /tmp/x/f; done <<< '$q'; bash /tmp/x/f" \
    "while read l; do echo \"\$l\"; done <<< '$q' | bash" "while read l; do eval \"\$l\"; done <<< '$q'" \
    "while read l; do echo \"\$l\" | bash; done <<< '$q'" "while read \$v; do echo; done <<< '$q'; bash /tmp/x/t.sh"; do
  check ask "$feed" /tmp
done
# review of #62 round 3: sed is not a listed filter; a filter or loop word that is not literal or a plain \$NAME (it may
# run or re-read the value, or turn into an option); a name that redefines a command (BASH_CMDS, a nameref)
for feed in "sed 's/a/b/' <<< '$q'; bash /tmp/x/t.sh" "v=e; sed \"\$v\" <<< '$q'; bash /tmp/x/t.sh" \
    "sed \$'\\x65' <<< '$q'; bash /tmp/x/t.sh" "o=-o/tmp/x/f; sort \$o <<< '$q'; bash /tmp/x/f" \
    "sort * <<< '$q'; bash /tmp/x/t.sh" "uniq * <<< '$q'; bash /tmp/x/t.sh" \
    "while read l; do echo \$(\$l); done <<< '$q'; bash /tmp/x/t.sh" \
    "while read l; do : \${c:=\$l}; done <<< '$q'; \$c; bash /tmp/x/t.sh" \
    "while read -r l; do echo \"\${l@P}\"; done <<< '$q'; bash /tmp/x/t.sh" \
    "while read -r l; do echo \"\$((l))\"; done <<< '$q'; bash /tmp/x/t.sh" \
    "while read -r a b; do printf \$a \$b; done <<< '$q'; bash /tmp/x/t.sh" \
    "grep \`echo x\` <<< '$q'; bash /tmp/x/t.sh" "BASH_CMDS[grep]=/bin/bash; grep -s <<< '$q'" \
    "BASH_ALIASES[grep]=bash${nl}grep x <<< '$q'; bash /tmp/x/t.sh" "declare -n P=PATH; P=/tmp/x; grep x <<< '$q'; bash /tmp/x/t.sh" \
    "grep x <<< '$q' >/dev/null.sh; bash /dev/null.sh"; do
  check ask "$feed" /tmp
done
for feed in "grep x <<< \"\$s\"; bash /tmp/x/t.sh; mkdir -p /tmp/x/y" \
    "while read l; do echo \"\$l\"; done <<< \"\$list\"; sh /tmp/x/x.sh; mkdir -p /tmp/x/y" \
    "while IFS= read -r l; do printf '%s\n' \"\$l\"; done <<< '$q'; bash /tmp/x/t.sh" \
    "grep -c \"\$p\" <<< '$q'; bash /tmp/x/t.sh" "while read -r a b; do echo \"\$a\" \"\${b}\"; done <<< '$q'; bash x.sh" \
    "jq -r .a <<< '{}'; bash /tmp/x/t.sh; mkdir -p /tmp/x/y" "tr a-z A-Z <<< '$q'; bash /tmp/x/t.sh" \
    "wc -l <<< '$q' 2>/dev/null; bash /tmp/x/t.sh" "sort -u <<< '$q'; bash /tmp/x/t.sh" \
    "head -n 1 <<< '$q' 2>&1; bash /tmp/x/t.sh" "echo a | grep -c rm <<< '$q'; bash /tmp/x/t.sh"; do
  check pass "$feed" /tmp
done
# known gap: a here-string is only checked when a shell, `.`, `source` or `eval` is named somewhere in the command
check pass "C=bash; \$C <<< '$q'" /tmp
# a body only the broad rule keeps (no shell on its own line) may be data, so its denies ask
check ask "python3 - <<'EOF'${nl}rm -rf ';'${nl}EOF${nl}bash /tmp/x/t.sh" /tmp
check ask $'python3 - <<\'EOF\'\nrm -rf /tmp/x \nEOF\nbash /tmp/x/t.sh' /tmp
# --- dotfiles#57 part 2 (items 3, 4, 6 to 9, 11): writes to a tracked name that the walk did not see (each ask row
# run in bash 5.2.21 with echo standing in for rm and mkdir)
# 3: a trap that runs before each command (DEBUG, RETURN, ERR, a signal) can change any name
check ask "trap ':;D=/workspaces/q' DEBUG; D=/tmp/x; rm -rf \$D/y" /tmp
check pass "D=/tmp/x; trap 'echo done' EXIT; rm -rf \$D/y" /tmp
# a trap list that names EXIT and also a per-command condition still runs before each command
check ask "trap ':;D=/workspaces/q' EXIT DEBUG; D=/tmp/x; rm -rf \$D/y" /tmp
# 4: \${!x:=...} assigns through a name held in another variable
check ask "D=; x=D; : \${!x:=/workspaces/q}; rm -rf /tmp/zz\$D" /tmp
# 6: an assignment inside \$( ), backticks, a=( ) or \${ } is not made by this shell's command list
check ask "D=/workspaces/q; echo \$(true; D=/tmp/x; true); rm -rf \$D/y" /tmp
check ask "echo \`true; D=/tmp/x; true\`; rm -rf \$D/y" /tmp
check ask "a=(${nl}D=/tmp/x${nl}); rm -rf \$D/y" /tmp
check ask "echo \${Z:-${nl}D=/tmp/x${nl}}; rm -rf \$D/y" /tmp
# 7: writes through brace expansion, an attached option or redirect, \$'..' quoting or a variable command word
check ask "D=/tmp/x; declare {D,E}=/workspaces/q; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; printf -vD %s /workspaces/q; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; read -aD <<< /workspaces/q; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; \$'export' \$'D'=/workspaces/q; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; \$'eval' D\$'=/workspaces/q'; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; unset D</dev/null; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; read -r D</tmp/f; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; C=export; \$C D=/workspaces/q; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; C=eval; \$C ': \$((D=7))'; rm -rf \$D/y" /tmp
check pass "D=/tmp/x; export PATH=/usr/bin; rm -rf \$D/y" /tmp
# 8: names the shell sets by itself
check ask "REPLY=/tmp/x; read <<< /workspaces/q; rm -rf \$REPLY/y" /tmp
check ask "_=/tmp/x; true /workspaces/q; rm -rf \$_/y" /tmp
check ask "BASH_REMATCH=/tmp/x; [[ /workspaces/q =~ .* ]]; rm -rf \$BASH_REMATCH/y" /tmp
check ask "PWD=/tmp/x; cd /workspaces; rm -rf \$PWD/y" /tmp
# 9: mkdir with a \${ } form other than \${D}: not resolved, so judged by the literal part before it (owner, review
# of dotfiles#62); rm still asks
check pass "D=../../home/vscode/zz; mkdir -p /tmp/x/\${D:-q}" /tmp
check pass "D=../../home/vscode/zz; mkdir -p /tmp/x/\${D%x}" /tmp
check pass "D=../../home/vscode/zz; mkdir -p /tmp/x/\${D[0]}" /tmp
check pass "D=../../home/vscode/zz; mkdir -p /tmp/x/\${D@Q}" /tmp
check pass "mkdir -p /tmp/x/\${E:-..}/y" /tmp
check pass "D=zz; mkdir -p /tmp/x/\${D}/y" /tmp
check pass "x=D; mkdir -p /tmp/x/\${!x}/y" /tmp
check ask "D=../../home/vscode/zz; mkdir -p /etc/\${D:-q}" /tmp
check ask "D=zz; rm -rf /tmp/x/\${D:-q}" /tmp
# review of #62 round 2, N1: each alternative of a brace list is judged as a word of its own
check ask "mkdir {/home/vscode/zz/a,/home/vscode/zz/b}" /tmp
check ask "mkdir {/home/vscode/zz,/tmp/x/a}" /tmp
check ask "mkdir -p /tmp/x/{a,../../../home/vscode/zz}" /tmp
check ask "mkdir -p {a,../b}" /tmp
check ask "mkdir -p /tmp/x/{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}" /tmp
check pass "mkdir -p /tmp/x/{a,b}/{c,d}" /tmp
check pass "mkdir -p {/tmp/x/a,/home/vscode/wt/b}" /tmp
# review of #62 round 3: bash expands braces before the \$ in an alternative; a list the hook cannot split asks; the
# limit counts the words the target expands to (64 pass, 128 ask)
for cmd in "mkdir {/etc/a,\$HOME}" "mkdir {\$a,/etc/zz}" "mkdir -p {/home/vscode/zz,/tmp/x/\$x}" \
    "mkdir {/etc/zz,x{}}" "mkdir {/etc/zz,\${x}}" "mkdir {/home/vscode/zz,{1..2}}" "mkdir {{1..2},/etc/zz}" \
    "mkdir {/home/vscode/zz,\`true\`}" "mkdir {/etc/{a,\$x},c}" "mkdir -p /tmp/x/{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}"; do
  check ask "$cmd" /tmp
done
check pass "mkdir -p /tmp/x/{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}" /tmp
check pass "mkdir -p /tmp/x/{a,b,c}/{1,2,3}/{x,y,z}/{p,q}" /tmp
check pass "mkdir -p /tmp/x/{a,\$x}" /tmp
# accepted and owner-visible (rm-guard.md): $HOME, an exported name and a literal '..' after an expansion pass
check pass "mkdir \$HOME/zz" /tmp
check pass "export D=/home/vscode/zz; mkdir -p \$D" /tmp
check pass "D=/home/vscode/zz; export D; mkdir \$D/a" /tmp
check pass "mkdir /tmp/x/\$x/../../../home/vscode/zz" /tmp
# review of #62 round 3: /proc/self and /dev/fd name the hook's own process, so they are never inside a root, whatever
# the hook process cwd
pushd /tmp >/dev/null || exit 1
check ask "mkdir /proc/self/cwd/../zz" /home/vscode
check ask "mkdir -p /proc/self/cwd/x" /tmp
check ask "mkdir /proc/thread-self/cwd/../\$x" /tmp
check ask "mkdir //proc/self/cwd/x" /tmp
check ask "rm -rf /proc/self/cwd/x" /tmp
check ask "rmdir /proc/self/cwd/x" /tmp
check ask "mv /tmp/x/a /proc/self/cwd/b" /tmp
# a cd into /proc or /dev leaves the working directory unknown
check ask "cd /proc/self/cwd && rm -rf node_modules" /home/vscode
check ask "cd /proc/self/cwd/ && rmdir __pycache__" /home/vscode
popd >/dev/null || exit 1
# a loop variable the command never assigns keeps the literal-prefix rule
check pass "for l in a:b c:d; do mkdir -p /tmp/x/\${l%%:*}-src; done" /tmp
# 6 (extra): an assignment inside a process substitution runs in a subshell
check ask "cat <(true; D=/tmp/x; true); rm -rf \$D/y" /tmp
# 11: numeric writes (an fd number, arithmetic, a subscript)
check ask "D=/tmp/x; exec {D}>/dev/null; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; : \$((D=7)); rm -rf \$D/y" /tmp
check ask "D=/tmp/x; x=\${a[D=5]}; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; let D=7; rm -rf \$D/y" /tmp
check pass "D=/tmp/x; N=1; : \$((E=N+1)); rm -rf \$D/y" /tmp
# 11, more forms: an arithmetic command, let, $[ ] and a C-style for
check ask "D=0; ((D++)); rm -rf /tmp/x/\$D" /tmp
check ask "D=0; let D++; rm -rf /tmp/x/\$D" /tmp
check ask "D=/tmp/x; : \$[D=5]; rm -rf \$D/y" /tmp
check ask "D=0; for ((i=0; i<1; D++, i++)); do :; done; rm -rf /tmp/x/\$D" /tmp
# 3: a signal trap may run between any two commands; this errs towards asking
check ask "trap -- ':;D=/workspaces/q' INT; D=/tmp/x; rm -rf \$D/y" /tmp
# plain arguments are not shell code: an assignment or (( )) in them writes nothing
check pass "D=/tmp/x; python3 -c 'import sys;D=1'; rm -rf \$D/y" /tmp
check pass "D=/tmp/x; sed -i 's/(a) <= 8/((a) ?? 0) <= 8/' f; rm -rf \$D/y" /tmp
# --- dotfiles#61 (the #60 review): P1 a redirect before the command word, more rows for #57, known gaps
# P1: bash takes a redirect anywhere in a simple command, also before the command name
check ask "2>/tmp/x/err rm -rf /workspaces/q" /tmp
check ask "2> /tmp/x/err rm -rf /workspaces/q" /tmp
check ask "</etc/hostname rm -rf /workspaces/q" /tmp
check ask "< /dev/null rm -rf /workspaces/q" /tmp
check ask ">/tmp/x/o mv /workspaces/a /tmp/b" /tmp
check ask "2>>/tmp/x/o mv /workspaces/q /tmp/x/q" /tmp
check ask "&>/tmp/x/o rm -rf /workspaces/q" /tmp
check ask ">|/tmp/x/o rm -rf /workspaces/q" /tmp
check ask "3<>/tmp/x/o rm -rf /workspaces/q" /tmp
check ask "{fd}>/tmp/x/o rm -rf /workspaces/q" /tmp
check ask "<<<x rm -rf /workspaces/q" /tmp
check ask "D=/tmp/x >/tmp/x/o rm -rf /workspaces/q" /tmp
check ask "nohup >/tmp/x/o rm -rf /workspaces/q" /tmp
check ask "</etc/hostname trap ':;D=/workspaces/q' DEBUG; D=/tmp/x; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; N=D; 2>/tmp/x/e eval \${N}=/workspaces/q; rm -rf \$D/y" /tmp
check deny "2>/tmp/x/err rm -rf r131" /tmp
check pass "2>/tmp/x/err rm -rf /tmp/x/y" /tmp
check pass ">/tmp/x/o echo hi" /tmp
check ask "<<EOF rm -rf /workspaces/q${nl}x${nl}EOF" /tmp
check ask "<<-EOF rm -rf /workspaces/q${nl}x${nl}EOF" /tmp
check ask "<<'EOF' rm -rf /workspaces/q${nl}x${nl}EOF" /tmp
check pass "<<EOF rm -rf /tmp/x/y${nl}x${nl}EOF" /tmp
check ask "&>>/tmp/x/o rm -rf /workspaces/q" /tmp
check ask "{fd}> /tmp/x/o rm -rf /workspaces/q" /tmp
check ask "<<< w rm -rf /workspaces/q" /tmp
check ask "< /tmp/x/f mv /workspaces/q /tmp/x/q" /tmp
check ask "2> /tmp/x/e trap ':;D=/workspaces/q' DEBUG; D=/tmp/x; rm -rf \$D/y" /tmp
# a process substitution is a word, not a redirect: bash runs /dev/fd/N as the command
check pass "<(echo a) rm -rf /workspaces/q" /tmp
# #62 review B1, B3: any other redirect before the command word (an & dup; a quoted, escaped or empty target; an
# expansion or process substitution) is not read past: the segment asks when a later word is rm, rmdir, mv, mkdir,
# trap or eval, and no name in the command is trusted
check ask ">&/tmp/x/e rm -rf /workspaces/q" /tmp
check ask ">& /tmp/x/e rm -rf /workspaces/q" /tmp
check ask ">&/tmp/x/e mv /workspaces/q /tmp/x/q" /tmp
check ask ">&/tmp/x/e mkdir -p /home/vscode/zz/q" /tmp
check ask "X=1; 2>&\$X rm -rf /workspaces/q" /tmp
check ask "{fd}>&2 rm -rf /workspaces/q" /tmp
check ask ">&/tmp/x/e trap ':;D=/workspaces/q' DEBUG; D=/tmp/x; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; N=D; >&/tmp/x/e eval \${N}=/workspaces/q; rm -rf \$D/y" /tmp
check ask "env >&/tmp/x/e rm -rf /workspaces/q" /tmp
check ask "timeout 5 >&/tmp/x/e rm -rf /workspaces/q" /tmp
check ask ">\$(echo /tmp/x/a) rm -rf /workspaces/q" /tmp
check ask "> \$(echo /tmp/x/a) rm -rf /workspaces/q" /tmp
check ask ">\`echo /tmp/x/a\` rm -rf /workspaces/q" /tmp
check ask "> \${x:- /tmp/x/a } rm -rf /workspaces/q" /tmp
check ask "> /tmp/x/\$(( 1 + 1 )) rm -rf /workspaces/q" /tmp
check ask "<<<\$(echo a b) rm -rf /workspaces/q" /tmp
check ask "< <(echo a b) rm -rf /workspaces/q" /tmp
check ask "2> >(cat >&2) rm -rf /workspaces/q" /tmp
check ask ">\$(echo /tmp/x/a) trap ':;D=/workspaces/q' DEBUG; D=/tmp/x; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; N=D; >\$(echo /tmp/x/a) eval \${N}=/workspaces/q; rm -rf \$D/y" /tmp
check ask "<<<'' rm -rf /workspaces/q" /tmp
check ask '<<<"" rm -rf /workspaces/q' /tmp
check ask '>\| rm -rf /workspaces/q' /tmp
check ask ">'|' rm -rf /workspaces/q" /tmp
check ask '>\> rm -rf /workspaces/q' /tmp
check ask '>\& rm -rf /workspaces/q' /tmp
check ask "2>'>' mv /workspaces/q /tmp/x/q" /tmp
check ask "<<<'' trap ':;D=/workspaces/q' DEBUG; D=/tmp/x; rm -rf \$D/y" /tmp
check ask ">\\| trap ':;D=/workspaces/q' DEBUG; D=/tmp/x; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; N=D; >\\| eval \${N}=/workspaces/q; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; N=D; <<<'' printf -v \$N %s /workspaces/q; rm -rf \$D/y" /tmp
check ask "</bin/rm >&/tmp/x/o rmdir /workspaces/q" /tmp
check ask "</bin/rm < <(echo a b) rm -rf /workspaces/q" /tmp
check ask "</usr/bin/mv >\$(echo /tmp/x/o) rm -rf /workspaces/q" /tmp
check ask "2>/tmp/x/rm >&/tmp/x/o rm -rf /workspaces/q" /tmp
check ask ">| env >\$(echo /tmp/x/o) rm -rf /workspaces/q" /tmp
check pass "<<<'' echo hi; >\$(echo /tmp/x/o) ls" /tmp
check pass "ls >&/tmp/x/e; rm -rf /tmp/x/y" /tmp
# 7, more forms: clustered options, source and trap held in a variable, a wrapper before it, a quoted -v name
check pass "G='gh api'; D=/tmp/x; \$G repos; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; read -raD <<< /workspaces/q; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; C=source; \$C /tmp/x/f; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; C=trap; \$C ':;D=/workspaces/q' DEBUG; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; C=eval; command \$C D=/workspaces/q; rm -rf \$D/y" /tmp
check ask "D=/tmp/x; printf -v\"D\" %s /workspaces/q; rm -rf \$D/y" /tmp
# 4, 11 and 3, more forms
check ask "D=; x=(D); : \${!x[0]:=/workspaces/q}; rm -rf /tmp/zz\$D" /tmp
check ask "D=1; ((--D)); rm -rf /tmp/x/\$D" /tmp
check ask "trap ':;D=/workspaces/q' debug; D=/tmp/x; rm -rf \$D/y" /tmp
check pass "D=/tmp/x; trap -p DEBUG; rm -rf \$D/y" /tmp
# 8: more names the shell sets, and names whose assignment bash ignores or refuses
check ask "OLDPWD=/tmp/x; cd /tmp; rm -rf \$OLDPWD/y" /tmp
check ask "MAPFILE=/tmp/x; mapfile <<< /workspaces/q; rm -rf \$MAPFILE/y" /tmp
check ask "OPTARG=/tmp/x; getopts a: o -a /workspaces/q; rm -rf \$OPTARG/y" /tmp
check ask "GROUPS=/tmp/x; rm -rf \$GROUPS/y" /tmp
check ask "UID=/tmp/x; rm -rf \$UID/y" /tmp
check ask "PPID=/tmp/x; rm -rf \$PPID/y" /tmp
check ask "EUID=/tmp/x; rm -rf \$EUID/y" /tmp
check ask "BASHOPTS=/tmp/x; rm -rf \$BASHOPTS/y" /tmp
check ask "SHELLOPTS=/tmp/x; rm -rf \$SHELLOPTS/y" /tmp
check ask "BASH_VERSINFO=/tmp/x; rm -rf \$BASH_VERSINFO/y" /tmp
check ask "COPROC_PID=/tmp/x; coproc true; rm -rf /tmp/x/\$COPROC_PID" /tmp
check pass "echo a \\>|rm -rf /tmp/x/y" /tmp
check ask "echo a \\>|rm -rf /workspaces/q" /tmp
# known gaps (#61 N1 to N6, listed in rm-guard.md): these pass today although bash runs a target other than the one
# checked; a fix turns each row to ask (or deny)
check pass "echo \${x:-\\}; D=/tmp/x; }; rm -rf \$D/y" /tmp
check pass "D=/tmp/x; N=D; C=true; C=export; \$C \${N}=/workspaces/q; rm -rf \$D/y" /tmp
check pass "D=/tmp/x; wait -npD; rm -rf \$D/workspaces/q" /tmp
check pass "D=x; a[D=1000]=1; rm -rf /tmp/claude-\$D" /tmp
check pass "D=/tmp/x; (( ((1))+(D=1) )); rm -rf \$D/workspaces/q" /tmp
check pass "D=/tmp/x; a=(1); unset 'a[(D=1)]'; rm -rf \$D/workspaces/q" /tmp
# not gaps since the review of dotfiles#62: mkdir judges an unresolved target by the literal part before it
check pass "read D <<< ..; mkdir -p /tmp/x/\${D%x}/q" /tmp
check pass "mkdir -p /tmp/x/.\${E:-.}/q" /tmp
# eval is not seen (rm-guard.md, How it is built); a plain redirect before it is skipped exactly (#62 review B3)
check pass "</bin/rm eval rm -rf /workspaces/q" /tmp
# the same holds behind every plain redirect form: the verdict is the bare form's, for eval and for a trap body
for pre in "" "<f " "2>f " ">>f " "{fd}>f "; do
  check pass "${pre}eval rm -rf /workspaces/q" /tmp
  check pass "${pre}trap 'rm -rf /workspaces/q' INT" /tmp
  check ask "D=/tmp/x; ${pre}eval D=/workspaces; rm -rf \$D/q" /tmp
done
for pre in "" "<f " "2>f "; do
  check pass "${pre}trap 'rm -rf /workspaces/q' EXIT" /tmp
done
check ask "<<<w eval rm -rf /workspaces/q" /tmp
check pass "<<<w trap 'rm -rf /workspaces/q' INT" /tmp
check ask "D=/tmp/x; <<<w eval D=/workspaces; rm -rf \$D/q" /tmp
check ask "D=/tmp/x; </bin/rm eval D=/workspaces; rm -rf \$D/q" /tmp
# review of #62 round 2, B1: a redirect target that holds an operator, a redirect glued to an assignment, and a
# $'..' command word behind an unread redirect: the command word is not read, and the guarded word asks
for cmd in ">\$(true; echo /tmp/x/a) rm -rf /workspaces/q" "> \$(true && echo /tmp/x/a) rm -rf /workspaces/q" \
    ">\$(echo /tmp/x/a | cat) rm -rf /workspaces/q" "2> >(cat | cat) rm -rf /workspaces/q" \
    "< <(true; echo a) rm -rf /workspaces/q" "> /tmp/x/\$(( 1 | 2 )) rm -rf /workspaces/q" \
    "> \${x:-/tmp/x/a;b} rm -rf /workspaces/q" ">\$(true${nl}echo /tmp/x/a) rm -rf /workspaces/q" \
    ">\`true; echo /tmp/x/a\` rm -rf /workspaces/q" ">\$(case a in a) true;; esac) rm -rf /workspaces/q" \
    "A=1>\$(echo /tmp/x/a) rm -rf /workspaces/q" "A=>\$(echo /tmp/x/a) rm -rf /workspaces/q" \
    "A=''>\$(echo /tmp/x/a) rm -rf /workspaces/q" "A=1>&/tmp/x/e rm -rf /workspaces/q" \
    "A=1>/tmp/x/e rm -rf /workspaces/q" ">&/tmp/x/e \$'rm' -rf /workspaces/q" \
    ">\$(echo /tmp/x/a) r\$'m' -rf /workspaces/q" ">\$(true; echo /tmp/x/a) mkdir /etc/zz"; do
  check ask "$cmd" /tmp
done
# review of #62 round 3: a bare { or ( in a redirect target is a plain character, so the target ends at the next blank
# or operator; a blank or operator inside an array value or \$( ) of an assignment does not end that word
for cmd in ">{;rm -rf /workspaces/q" "echo hi >/tmp/x/{ ; rm -rf /workspaces/q" \
    "echo hi >/tmp/x/a{ && rm -rf /workspaces/q" "echo hi >/tmp/x/{a ; rm -rf /workspaces/q ; echo }" \
    "echo hi >/tmp/x/{${nl}rm -rf /workspaces/q" "A=1>{;rm -rf /workspaces/q" "<<<{;rm -rf /workspaces/q" \
    "cat x >>\$LOG{ || rm -rf /workspaces/q" ">{;mkdir /etc/zz" "true >/tmp/x/{ ; mv /workspaces/q /tmp/x/q" \
    "A={>\$(true; echo /tmp/x/f) rm -rf /workspaces/q" "A=(a b)>/tmp/x/f rm -rf /workspaces/q" "A=(a b) rm -rf /workspaces/q" \
    "A=\$(true; echo 1) rm -rf /workspaces/q" "A=(a b c) mv /workspaces/q /tmp/x/q" \
    "A=\`echo a b\` rm -rf /workspaces/q" "A=\${x:-a b} rm -rf /workspaces/q" "A=\$((1 + 2)) rm -rf /workspaces/q" \
    "A=(a b c)>\$(true; echo /tmp/x/f) rm -rf /workspaces/q" "A=\$(echo 1)>/tmp/x/e rm -rf /workspaces/q"; do
  check ask "$cmd" /tmp
done
check pass "echo hi >/tmp/x/{a ; rm -rf /tmp/x/y" /tmp
check pass "echo \$((1+2)) >/tmp/x/\$((1+2)).log; rm -rf /tmp/x/y" /tmp
check pass "A=(a b) rm -rf /tmp/x/y" /tmp
check pass ">\$(echo /tmp/x/a) echo hi; rm -rf /tmp/x/y" /tmp
check pass ">\$(true; echo /tmp/x/a) echo hi; rm -rf /tmp/x/y" /tmp
check pass "A=1>/tmp/x/o echo hi; rm -rf /tmp/x/y" /tmp
check pass "D=; : <<EOF${nl}\${D:=/../workspaces/q}${nl}EOF${nl}rm -rf /tmp/x\$D" /tmp
# nested fed heredocs stay fast: each distinct text is checked once per command
nest="$q"
for d in 9 8 7 6 5 4 3 2 1 0; do nest="bash <<E$d${nl}\$($nest${nl})${nl}E$d"; done
t0=$SECONDS
check ask "$nest" /tmp
[ $((SECONDS - t0)) -le 10 ] || { fail=1; echo "FAIL slow: 10 nested fed heredocs took $((SECONDS - t0)) s"; }
# a long word stays fast (the hook timeout is 30 s)
long=$(head -c 100000 /dev/zero | tr '\0' a)
t0=$SECONDS
check ask "echo $long; rm -rf /workspaces/q" /tmp
check ask "echo ${long}<<<x; rm -rf /workspaces/q" /tmp
# past SCAN_MAX the here-string rule is not applied and asks (here it is the only reason)
check ask "echo ${long:0:5000}; grep -c rm <<< '$q'; bash /tmp/x/t.sh" /tmp
[ $((SECONDS - t0)) -le 10 ] || { fail=1; echo "FAIL slow: two 100,000-character words took $((SECONDS - t0)) s"; }
# repeated redirect prefixes stay fast: the 3 CodeQL ReDoS strings on SOURCE_WORD (#59), 40 repeats, each under 1 s
for pr in '|<<! ' '<<|-! <<' '<|&! <'; do
  s=${pr%%|*}
  for _ in $(seq 40); do s+=${pr#*|}; done
  t0=$(date +%s%N)
  check ask "bash <<EOF${nl}rm -rf /workspaces/q${nl}EOF${nl}${s}x" /tmp
  ms=$((($(date +%s%N) - t0) / 1000000))
  [ "$ms" -lt 1000 ] || { fail=1; echo "FAIL slow: 40 repeats of '${pr#*|}' took $ms ms"; }
done
# the ${ } scans (#61 N7) and the redirect skip (#62 review B4) stay linear: a shape repeated to 160,000 to 300,000
# characters (count|prefix|repeat|suffix); the command goes through a file because one argument is capped near
# 131,000 characters
for shape in "60000|rm -rf /workspaces/q '|\${a |'" "60000|mkdir /tmp/x/'|\${a-|'" \
    "60000|rm -rf /workspaces/q; : '|\${!a[|'" "40000||> e |rm -rf /workspaces/q"; do
  IFS='|' read -r count s rep suffix <<<"$shape"
  want=ask; [ "$s" = "mkdir /tmp/x/'" ] && want=pass
  for _ in $(seq "$count"); do s+=$rep; done
  s+=$suffix
  printf '%s' "$s" >"$tmp/long"
  t0=$(date +%s%N)
  out=$(jq -cn --rawfile c "$tmp/long" '{tool_name:"Bash",tool_input:{command:$c},cwd:"/tmp"}' \
    | python3 -I "$hook" 2>"$err"); rc=$?
  ms=$((($(date +%s%N) - t0) / 1000000))
  verdict "$want" "'$rep' x $count" "$out" "$rc"
  [ "$ms" -lt 6000 ] || { fail=1; echo "FAIL slow: ${#s} characters of '$rep' took $ms ms"; }
done
# input of the wrong shape answers "ask" through the internal-error path instead of crashing
check_raw error ''
check_raw error 'not json'
check_raw error '[1, 2]'
check_raw error '{"tool_name":"Bash","tool_input":"rm -rf /"}'
check_raw error '{"tool_name":"Bash","tool_input":null}'
check_raw error '{"tool_name":"Bash","tool_input":{"command":["rm","-rf","/"]}}'
check_raw pass '{"tool_name":"Bash","tool_input":{}}'
[ "$fail" -eq 0 ] && echo "rm-guard: all cases OK"
exit "$fail"
