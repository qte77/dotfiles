#!/usr/bin/env bash
# Regression matrix for rm-guard.py. Usage: bash ~/.claude/hooks/rm-guard-test.sh  (exit 1 on any mismatch)
set -uo pipefail
hook="$(dirname "$0")/rm-guard.py"
fail=0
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
  [ "$4" -ne 0 ] && got="crash(exit $4)"
  if [ "$got" != "$1" ]; then fail=1; printf 'FAIL want=%s got=%s: %s\n' "$1" "$got" "$(printf '%s' "$2" | tr '\n' '~')"; fi
}
check() {  # check <pass|ask|deny> <command> [cwd]
  local out rc
  out=$(run "$2" "${3:-}" 2>/dev/null); rc=$?
  verdict "$1" "$2" "$out" "$rc"
}
check_raw() {  # check_raw <pass|ask|deny> <hook input JSON>: for input a bash string cannot hold (NUL)
  local out rc
  out=$(printf '%s' "$2" | python3 -I "$hook" 2>/dev/null); rc=$?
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
check ask "mkdir \$X"
check ask "mkdir -p \$X/sub"
check ask "mkdir -p /\$X/sub"
check ask "mkdir -p /etc/\$r"
check ask "mkdir -p /workspaces/a/../\$r"
check ask "mkdir -p ~/\$r"
check pass "for s in a b; do r=\${s%%:*}; mkdir -p /workspaces/temp/t/\$r-src; done"
check pass "mkdir -p /tmp/x/\${r}/y"
check ask "mv /tmp/a /workspaces/qte77/x"
check ask "mv -t /workspaces /tmp/a"
check ask "rm -rf /workspaces/q 'unterminated"
# --- relative rm/rmdir/mv targets are denied whatever the cwd or a preceding cd (dirs exist to prove it)
mkdir -p /tmp/rmg-test/work
check deny "rm -f work/PWNED" /tmp/rmg-test
check deny "cd work; rm -f x; cd ..; rm -f work/y" /tmp/rmg-test
check deny "rm -f work/PWNED" /workspaces/qte77
check deny "rm -f work/PWNED"
check deny "cd /workspaces/qte77 && rm -f x" /tmp/rmg-test
check deny "cd /tmp/rmg-test/missing; rm -f x" /workspaces/qte77
check deny "(cd /tmp/rmg-test); rm -f x" /workspaces/qte77
check deny "( true; cd /tmp/rmg-test ); rm -f x" /workspaces/qte77
check deny "cd \$D && rm x" /tmp/rmg-test
check deny "cd -; rm x" /tmp/rmg-test
check deny "pushd /tmp/rmg-test; rm x" /workspaces/qte77
check deny "rm -f ../x" /tmp/rmg-test/work
check deny "cd; rm -f x" /tmp/rmg-test
check deny "D=/tmp/rmg-test; cd \$D; rm -f work/a" /workspaces/qte77
# --- a relative cache target is judged in the directory it lands in, and asks when that is not known
check pass "rm -rf node_modules" /tmp/rmg-test
check pass "cd /tmp/rmg-test && rm -rf node_modules" /workspaces/qte77
check ask "rm -rf node_modules" /home/vscode
check ask "cd /etc; rm -rf node_modules" /workspaces/qte77
check ask "cd \$D; rm -rf node_modules" /workspaces/qte77
check ask "pushd /etc; rm -rf node_modules" /workspaces/qte77
check ask "popd; rm -rf __pycache__" /workspaces/qte77
check ask "(rm -rf node_modules)" /workspaces/qte77
check ask "( cd /tmp/rmg-test; rm -rf node_modules )" /workspaces/qte77
check ask "cd /tmp/rmg-test | true; rm -rf node_modules" /etc
check ask "true | cd /tmp/rmg-test; rm -rf node_modules" /etc
check ask "cd /tmp/rmg-test & rm -rf node_modules" /etc
check pass "cd /tmp/rmg-test && rm -rf node_modules || true" /etc
check ask "false && cd /tmp/rmg-test; rm -rf node_modules" /etc
check ask "builtin cd /tmp/rmg-test; rm -rf node_modules" /etc
check ask "if true; then cd /etc; fi; rm -rf node_modules" /workspaces/qte77
check ask "{ cd /etc; rm -rf node_modules; }" /workspaces/qte77
# a cd on its own line may sit after an operator or inside a keyword, function or heredoc: unknown (F2)
check ask "false &&${nl}cd /tmp/rmg-test${nl}rm -rf node_modules" /home/vscode
check ask "true |${nl}cd /tmp/rmg-test${nl}rm -rf node_modules" /home/vscode
check ask "if false${nl}then${nl}cd /tmp/rmg-test${nl}fi${nl}rm -rf node_modules" /home/vscode
check ask "f() {${nl}cd /tmp/rmg-test${nl}}${nl}rm -rf node_modules" /home/vscode
check ask "bash <<EOF${nl}cd /tmp/rmg-test${nl}EOF${nl}rm -rf node_modules" /home/vscode
check ask "cd /tmp/rmg-test || rm -rf node_modules" /home/vscode
check pass "rm -rf node_modules${nl}echo done" /tmp/rmg-test
# a split cd, pushd or popd, and a wrapper that changes directory, leave it unknown too (F3)
check ask "builtin c\\d /etc; rm -rf node_modules" /tmp/rmg-test
check ask "eval c\\d /etc; rm -rf node_modules" /tmp/rmg-test
check ask "false && c\\d /tmp/rmg-test; rm -rf node_modules" /home/vscode
check ask "true | c''d /tmp/rmg-test; rm -rf node_modules" /home/vscode
check ask "p\\ushd /etc; rm -rf node_modules" /tmp/rmg-test
check ask "p''opd; rm -rf node_modules" /tmp/rmg-test
check ask "env --chdir=/etc rm -rf node_modules" /tmp/rmg-test
check ask "env -C/etc rm -rf node_modules" /tmp/rmg-test
check ask "sudo --chdir=/etc rm -rf node_modules" /tmp/rmg-test
check pass "c\\d /tmp/rmg-test && rm -rf node_modules" /home/vscode
# where bash lands can differ from a literal reading: CDPATH, a variable, a sourced script (F4)
check ask "CDPATH=/etc; cd work; rm -rf node_modules" /tmp/rmg-test
check pass "cd ./work && rm -rf node_modules" /tmp/rmg-test
check ask "D=/tmp/rmg-test; export D=/etc; cd \$D; rm -rf node_modules" /home/vscode
check ask "D=/tmp/rmg-test; unset D; cd \$D; rm -rf node_modules" /home/vscode
check ask "source ./x.sh; rm -rf node_modules" /tmp/rmg-test
check ask ". ./x.sh; rm -rf node_modules" /tmp/rmg-test
# a cd name split with a $ before a quote is a cd to bash; a $cd word may be a variable: unknown either way
check ask "c\$'d' /etc; rm -rf node_modules" /tmp/rmg-test
check ask "c\$\"d\" /etc; rm -rf node_modules" /tmp/rmg-test
check ask "c\$'d' /etc && rm -rf node_modules" /tmp/rmg-test
check ask "\$'c'd /etc; rm -rf node_modules" /tmp/rmg-test
check ask "c\$''d /etc; rm -rf node_modules" /tmp/rmg-test
check ask "c\$\"\"d /etc && rm -rf node_modules" /tmp/rmg-test
check ask "\$cd /tmp/rmg-test; rm -rf node_modules" /etc
check ask "rm -rf node_modules"
ln -sfn /etc /tmp/rmg-test/link
check ask "rm -rf link/node_modules" /tmp/rmg-test
rm -f /tmp/rmg-test/link
rmdir /tmp/rmg-test/work /tmp/rmg-test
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
mkdir -p /tmp/rmg-sym && ln -sfn /workspaces /tmp/rmg-sym/node_modules
check ask 'rm -rf node_modules/' /tmp/rmg-sym
rm -f /tmp/rmg-sym/node_modules && rmdir /tmp/rmg-sym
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
# --- a stand-in character (U+E000 to U+E003) in the input: deny with rm/rmdir/mv, ask otherwise (review B1)
check deny $'rm -rf /tmp/x \uE000 /workspaces/q'
check deny $'timeout 30 rm -rf /tmp/x /workspaces/q \uE000'
check deny $'echo \uE000; timeout 30 rm -rf /tmp/x /workspaces/q'
check deny $'echo \'\uE000\' && nice -n 5 rm -rf /workspaces/q'
check deny $'env -u X rm -rf /tmp/x/\uE001 /workspaces/q'
check deny $'timeout 30 mv /tmp/a/b /workspaces/q \uE003'
check deny $'rmdir /tmp/x/y \uE002'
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
# --- a cwd field the hook cannot use (NUL, lone surrogate) leaves the directory unknown: ask (review of dotfiles#50)
check_raw ask '{"tool_name":"Bash","tool_input":{"command":"rm -rf node_modules"},"cwd":"/tmp/\u0000"}'
check_raw ask '{"tool_name":"Bash","tool_input":{"command":"rm -rf node_modules"},"cwd":"/tmp/\ud800"}'
[ "$fail" -eq 0 ] && echo "rm-guard: all cases OK"
exit "$fail"
