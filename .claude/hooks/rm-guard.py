#!/usr/bin/env python3
"""PreToolUse guard for Bash rm, rmdir, mkdir and mv: force a prompt unless every target sits inside a root.

Relative rm, rmdir and mv targets are denied outright (tool caches excepted), so the model retries with an
absolute path that can be judged without guessing the working directory.

Pairs with the user-level allow rules for rm/rmdir/mkdir under the same roots. Text-matching allow rules
can be fooled by `..`, wrappers, extra operands or variables; this hook resolves each target with realpath
and asks whenever any target is outside the roots or cannot be resolved statically. It never allows on its
own, and it is not a boundary (find -delete, git clean, python3 -c and redirects bypass it); it restores the
prompt that the removed blanket ask rules used to give. Policy and design: rm-guard.md next to this file.
"""

import itertools
import json
import os
import re
import shlex
import sys

# Policy (documented in rm-guard.md next to this file):
# - SCRATCH roots: rm, rmdir, mkdir (and mv, still behind its ask rule) run without a prompt.
# - CREATE roots: mkdir only (creation cannot destroy data), relative paths included;
#   plus rm/rmdir of regenerable tool caches (CACHE_NAMES).
# - Anything else, and every rm/rmdir/mv in a repo: ask.
# - A relative rm/rmdir/mv target (no expansion or glob in it): deny, except a relative tool-cache path.
ROOTS = ("/tmp", "/home/vscode/wt", "/home/vscode/cdpb")  # nosec B108 - policy roots, not temp-file creation
CREATE_ROOTS = ROOTS + ("/workspaces",)
# Regenerable tool caches: rm/rmdir of these is allowed anywhere under CREATE_ROOTS, relative paths included.
CACHE_NAMES = {"__pycache__", ".pytest_cache", ".ruff_cache", ".mypy_cache", "node_modules", "htmlcov", ".coverage"}
COMMANDS = {"rm", "rmdir", "mkdir", "mv"}
# Reason: Claude Code strips most of these before matching allow rules, and bash runs the word after exec or coproc
# as the command, so the guard must look past them too.
WRAPPERS = {"command", "builtin", "nice", "nohup", "time", "timeout", "stdbuf", "noglob", "sudo", "env", "xargs",
            "exec", "coproc"}
KEYWORDS = {"if", "then", "else", "elif", "do", "while", "until", "!"}
WRAPPER_ARG = re.compile(r"^[+-]?\d+(\.\d+)?[smhd]?$")
FD_REDIRECT = re.compile(r"(?<![\w/&|>])(?:\d*>>?&\d+-?|&>>?\s*/dev/null|\d*>>?\s*/dev/null)(?![\w/])")
NULL_REDIRECT = re.compile(r"^\d*>>?(/dev/null|&\d)$")
UNSAFE = re.compile(r"[$`~{}()<>*?\[\]]")
GLOB_ONLY = re.compile(r"[*?\[\]]")
# Reason: the session scratch tree is shared by every live session; only paths below a session dir pass.
SHARED = re.compile(r"^/tmp/claude-\d+(/[^/]+){0,2}$")
GUARDED = re.compile(r"\b(rm|rmdir|mkdir|mv)\b")
CD_WORD = re.compile(r"(?<![\w/.-])cd(?![\w/.-])")
# Reason: env -C/--chdir and sudo -D/--chdir run the command in another directory, like a cd.
CHDIR_OPTION = re.compile(r"\b(?:env|sudo)\s(?:[^;&|\n]*\s)?(?:-[A-Za-z]*[CD]|--chdir)")
OPERATORS = {"&&", "||", ";", "|", "|&", "&", ";;", "\n"}
LOOPS = {"for", "while", "until", "select"}
# Reason: a cap on nested command substitutions, so a crafted command cannot exhaust Python's recursion limit.
MAX_DEPTH = 16


class Deny(str):
    """A reason that denies the call instead of asking (Claude sees it and retries with an absolute path)."""


def deny_relative(target: str) -> Deny:
    return Deny(f"use an absolute path for '{target}' (relative targets are denied)")


def inside_roots(path: str, roots: tuple[str, ...] = ROOTS) -> bool:
    """True only for paths strictly below a root, so a root itself is never touched without a prompt."""
    real = os.path.realpath(path)
    return any(real.startswith(root + "/") for root in roots)


HEREDOC = re.compile(r"(\S*)[ \t]*<<-?[ \t]*(['\"]?)(\w+)\2[^\n]*\n(.*?)\n[ \t]*\3[ \t]*(?=\n|$)", re.S)
SHELLS = {"bash", "sh", "zsh", "dash"}


def unquote(command: str) -> str:
    """The words as bash joins them: continuations joined, then `$` before a quote, quotes and backslashes dropped.

    Reason: quoting can split a name (`r\\m`, `m''v`, `r\\<newline>m`, `$'rm'`) and bash still runs it as that name.
    """
    return re.sub(r"['\"\\]", "", re.sub(r"\$(?=['\"])", "", command.replace("\\\n", "")))


def usable_dir(cwd: object) -> str | None:
    """The harness cwd when it is an absolute path the OS accepts; None (unknown) for anything else."""
    if not isinstance(cwd, str) or not os.path.isabs(cwd) or "\0" in cwd:
        return None
    try:
        os.fsencode(cwd)
    except UnicodeEncodeError:
        return None
    return cwd


def strip_heredocs(command: str) -> str:
    """Drop heredoc bodies (data, often with stray quotes), except bodies fed to a shell, which are commands."""
    def keep_or_drop(match: re.Match) -> str:
        line_start = command.rfind("\n", 0, match.start()) + 1
        line = command[line_start:match.start()] + match.group(1)
        fed_to_shell = any(os.path.basename(w) in SHELLS for w in line.split())
        head = match.group(0).split("\n", 1)[0]
        return match.group(0) if fed_to_shell else head + "\n"
    return HEREDOC.sub(keep_or_drop, command)


def strip_comments(command: str) -> str:
    """Drop shell comments: an unquoted '#' at the start of a word up to the newline (bash semantics).

    Reason: shlex cannot tell a quoted "#" operand from a comment, and a quoted '#' must stay an operand.
    """
    out, quote, i, n = [], "", 0, len(command)
    while i < n:
        ch = command[i]
        if quote:
            if ch == "\\" and quote == '"' and i + 1 < n:
                out.append(command[i:i + 2])
                i += 2
                continue
            out.append(ch)
            if ch == quote:
                quote = ""
        elif ch == "\\" and i + 1 < n:
            out.append(command[i:i + 2])
            i += 2
            continue
        elif ch in "'\"":
            quote = ch
            out.append(ch)
        elif ch == "#" and (i == 0 or command[i - 1] in " \t\n;&|()"):
            while i < n and command[i] != "\n":
                i += 1
            continue
        else:
            out.append(ch)
        i += 1
    return "".join(out)


# Reason: shlex returns a quoted ";" or "&&" (and an escaped \;) as the same text as a real operator. Operator
# characters inside quotes or after a backslash are swapped for private-use stand-ins before lexing and swapped
# back afterwards, so only an unquoted operator can end a segment.
PROTECT = {c: chr(0xE000 + i) for i, c in enumerate(";&|\n")}
RESTORE = {v: k for k, v in PROTECT.items()}


def protect_operators(command: str) -> str:
    """Swap ;&| and newline inside quotes or after a backslash for stand-ins (same quote rules as strip_comments)."""
    out, quote, i, n = [], "", 0, len(command)
    while i < n:
        ch = command[i]
        if ch == "\\" and quote != "'" and i + 1 < n:
            out.append(ch + PROTECT.get(command[i + 1], command[i + 1]))
            i += 2
            continue
        if quote:
            if ch == quote:
                quote = ""
                out.append(ch)
            else:
                out.append(PROTECT.get(ch, ch))
        else:
            if ch in "'\"":
                quote = ch
            out.append(ch)
        i += 1
    return "".join(out)


def segments(command: str) -> list[list[str]] | None:
    """Split into command word lists on unquoted shell operators; None when unparseable.

    The caller must reject input that already holds a stand-in (main() does), or it is read as an operator.
    """
    assert not any(c in RESTORE for c in command), "stand-in in input: the caller must reject it first"
    lexer = shlex.shlex(protect_operators(command), posix=True, punctuation_chars=";&|\n")
    lexer.whitespace = " \t\r"
    lexer.whitespace_split = True
    lexer.commenters = ""
    try:
        tokens = list(lexer)
    except ValueError:
        return None
    out: list[list[str]] = [[]]
    for token in tokens:
        # Reason: an empty token ("" or '') is an operand; set("") <= anything would make it a separator.
        if token in OPERATORS or token and set(token) <= set(";&|\n"):
            out.append([])
        else:
            out[-1].append("".join(RESTORE.get(c, c) for c in token))
    return [words for words in out if words]


def closing(text: str, i: int, char: str, escapes: bool) -> int:
    """Index of the next `char` at or after i (a backslash skips one character when escapes); ValueError if none."""
    while i < len(text) and text[i] != char:
        i += 2 if escapes and text[i] == "\\" else 1
    if i >= len(text):
        raise ValueError(f"unterminated {char}")
    return i


def opens_substitution(text: str, i: int, dq: bool, literal: bool) -> bool:
    """True when $( starts at i, or <( or >( outside quotes (process substitution is literal inside double quotes)."""
    return text.startswith("$(", i) or (not (dq or literal) and text[i] in "<>" and text.startswith("(", i + 1))


def quote_step(text: str, i: int, dq: bool, literal: bool) -> tuple[int, bool]:
    """At a quote character: toggle double quotes, or return the index of a single-quoted string's closing quote."""
    if literal or text[i] not in "'\"":
        return i, dq
    if text[i] == '"':
        return i, not dq
    # Reason: inside $'...' a backslash escapes a quote; inside '...' nothing does.
    return (i, dq) if dq else (closing(text, i + 1, "'", escapes=text[i - 1:i] == "$"), dq)


def scan(text: str, i: int, level: int, literal: bool, bodies: list[tuple[int, str]]) -> int:
    """Collect (level, body) for each substitution from i; inside a $( ) (level > 0) return the index after its ')'."""
    if level > MAX_DEPTH:
        raise ValueError("nested too deeply")
    dq, depth, n = False, 0, len(text)
    while i < n:
        c = text[i]
        if c == "\\":
            i += 2
            continue
        if c == "`":
            j = closing(text, i + 1, "`", escapes=True)
            bodies.append((level, re.sub(r"\\([\\`$])", r"\1", text[i + 1:j])))
            i = j + 1
            continue
        if opens_substitution(text, i, dq, literal):
            end = scan(text, i + 2, level + 1, False, bodies)
            bodies.append((level, text[i + 2:end - 1]))
            i = end
            continue
        i, dq = quote_step(text, i, dq, literal)
        inner = level > 0 and not dq
        if inner and c == ")" and not depth:
            return i + 1
        if inner:
            depth += {"(": 1, ")": -1}.get(c, 0)
        i += 1
    if level or dq:
        raise ValueError("unterminated substitution or quote")
    return n


def substitutions(text: str, literal: bool = False) -> list[str] | None:
    """The bodies of the outermost $( ), backtick, <( ) and >( ) substitutions in text; None when one is unterminated.

    Reason: bash runs these bodies as commands even inside double quotes or an assignment value, where the segment
    walk only sees one data word. literal: quotes are plain characters (an unquoted heredoc body). Nested bodies are
    left to the caller, which checks each outer body again as a command.
    """
    bodies: list[tuple[int, str]] = []
    try:
        scan(text, 0, 0, literal, bodies)
    except ValueError:
        return None
    return [body for level, body in bodies if not level]


VAR_REF = re.compile(r"\$(?:\{(\w+)\}|(\w+))")
ASSIGN = re.compile(r"^([A-Za-z_]\w*)=(.*)$", re.S)
# Stands in for the value of a name this command may change before it is used; bash values cannot hold NUL.
FORGOTTEN = "\x00"


def expand(target: str, env: dict[str, str]) -> str:
    """Substitute $NAME / ${NAME} set literally earlier in the same command; unknown names stay and later ask."""
    return VAR_REF.sub(lambda m: env.get(m.group(1) or m.group(2), m.group(0)), target)


def plain_assignment(words: list[str]) -> bool:
    """True for a segment made only of NAME=value words."""
    return bool(words) and all(ASSIGN.match(w) for w in words)


def unknown_names(parsed: list[list[str]], command: str) -> set[str] | None:
    """Names set by a plain assignment that something else in the command may also change; None when no name can be
    trusted at all.

    Reason (dotfiles#51): export, declare, read, for, unset, printf -v, NAME+=, NAME[i]=, ${NAME:=} or a second
    assignment inside a loop changes a value the segment walk would otherwise take from the plain assignment; eval,
    source, a nameref or an IFS write can change any name or how its value splits. Any word that names the variable
    counts, wherever it stands, so this errs towards asking.
    """
    counts: dict[str, int] = {}
    tokens: list[str] = []
    loop = False
    for words in parsed:
        if plain_assignment(words):
            for word in words:
                name = ASSIGN.match(word).group(1)
                counts[name] = counts.get(name, 0) + 1
            continue
        cmd, operands, _, _ = command_word(words)
        if cmd in ("eval", "source", ".") or (cmd in ("declare", "typeset", "local") and any(
                re.match(r"^-[a-zA-Z]*n", w) for w in operands)):
            return None
        loop = loop or words[0].lstrip("({") in LOOPS
        tokens += [t.lstrip("({") for w in words for t in w.split()]
    if "IFS" in counts or any(t == "IFS" or t.startswith(("IFS=", "IFS+=", "IFS[")) for t in tokens):
        return None
    return {name for name, count in counts.items()
            if (loop and count > 1) or re.search(r"\$\{" + name + r":?=", command)
            or any(t == name or t.startswith((name + "=", name + "+=", name + "[")) for t in tokens)}


def record_assignments(words: list[str], env: dict[str, str], unknown: set[str] | None) -> bool:
    """For a segment made only of NAME=value words, remember literal values; return True if it was such a segment.

    A name in unknown (or every name, when unknown is None) is forgotten instead, and so is a value with whitespace,
    which an unquoted $NAME splits into several targets, or with an expansion or a glob, which is not resolved here.
    """
    if not plain_assignment(words):
        return False
    for word in words:
        name, value = ASSIGN.match(word).groups()
        value = expand(value, env)
        # Reason (review of dotfiles#54): a forgotten name is replaced by a marker, not left as $NAME, so that a
        # literal mkdir prefix ("mkdir -p /tmp/x/$D" with D=../../etc) cannot pass on a value that may hold '..'.
        if unknown is None or name in unknown or re.search(r"\s", value) or UNSAFE.search(value):
            env[name] = FORGOTTEN
        else:
            env[name] = value
    return True


def track_cd(words: list[str], cwd: str | None) -> str | None:
    """Return the working directory after a literal `cd`; None (unknown) for anything not statically certain."""
    if len(words) == 1:
        return os.path.expanduser("~")
    dest = words[1]
    # Reason: a variable can be changed in ways not tracked here (export, declare, for, read, unset, +=), and bash
    # looks a bare relative name up in CDPATH first; only an absolute path or one starting with . or .. is literal.
    if not (os.path.isabs(dest) or dest in (".", "..") or dest.startswith(("./", "../"))):
        return None
    if len(words) > 2 or UNSAFE.search(dest) or cwd is None and not os.path.isabs(dest):
        return None
    dest = os.path.realpath(os.path.join(cwd or "/", dest))
    # Reason: "cd /missing; rm x" would run rm in the old directory; only trust a cd that will succeed.
    return dest if os.path.isdir(dest) else None


def command_word(words: list[str]) -> tuple[str, list[str], bool, bool]:
    """Skip wrappers, keywords, assignments and wrapper arguments; return (cmd, operands, via_xargs, saw_wrapper)."""
    words = list(words)
    via_xargs = saw_wrapper = False
    while words:
        word = words[0].lstrip("({")
        if word and not (word in WRAPPERS or word in KEYWORDS or "=" in word
                         or word.startswith("-") or WRAPPER_ARG.match(word)):
            words[0] = word
            break
        via_xargs = via_xargs or word == "xargs"
        saw_wrapper = saw_wrapper or word in WRAPPERS
        words.pop(0)
    cmd = os.path.basename(words[0]) if words else ""
    return cmd, words[1:], via_xargs, saw_wrapper


def collect_targets(cmd: str, operands: list[str], env: dict[str, str]) -> tuple[list[str], str | None]:
    """Return the expanded non-option operands, or a reason when an operand cannot be judged."""
    targets, options_done = [], False
    for word in operands:
        # Reason: an empty or operator-only operand is never a real file name; it is how a crafted command hides
        # the operands after it from a parser, so deny it outright.
        if word == "" or set(word) <= set(";&|\n"):
            return [], Deny(f"{cmd} operand '{word}' is empty or a quoted shell operator")
        if any(ord(c) < 32 for c in word):
            return [], f"{cmd} operand contains a control character"
        if NULL_REDIRECT.match(word):
            continue
        if not options_done and word == "--":
            options_done = True
            continue
        if not options_done and word.startswith("-"):
            # Reason: mv -t/--target-directory names a destination inside an option, where operand checks miss it.
            if cmd == "mv" and re.match(r"^(-[a-zA-Z]*t|--t)", word):
                return [], f"mv option '{word}' names a target directory"
            continue
        targets.append(expand(word, env))
    return targets, None


def check_mkdir(target: str) -> str | None:
    """Creating a directory cannot destroy data; relative paths land in the session's repo or scratch dir."""
    if ".." in target.split("/"):
        return f"mkdir target '{target}' contains '..'"
    if UNSAFE.search(target):
        # Reason: loop variables ("for r in ...; mkdir -p /workspaces/x/$r-src") cannot be resolved statically;
        # creation is harmless when the literal part before the first expansion already sits inside a root.
        prefix = os.path.dirname(target[:UNSAFE.search(target).start()])
        if not (os.path.isabs(prefix) and inside_roots(prefix + "/x", CREATE_ROOTS) and "~" not in target):
            return f"mkdir target '{target}' uses expansion or a glob outside a literal root prefix"
        return None
    # Reason: "mkdir -p /home/vscode/wt" (the root itself) is harmless; only rm/rmdir must stay strictly below.
    if os.path.isabs(target) and not (inside_roots(target, CREATE_ROOTS) or os.path.realpath(target) in CREATE_ROOTS):
        return f"mkdir target '{target}' is outside {', '.join(CREATE_ROOTS)}"
    return None


def check_cache(cmd: str, target: str, cwd: str | None) -> str | None:
    """Tool caches are regenerated by the next run; deleting one cannot lose work."""
    if UNSAFE.search(target) or ".." in target.split("/"):
        return f"{cmd} cache target '{target}' uses expansion, a glob or '..'"
    # Reason: a relative cache path is only as safe as the directory it lands in; when pushd, popd, a subshell
    # or an unresolved cd leaves that directory unknown, ask instead of guessing.
    if not os.path.isabs(target) and cwd is None:
        return f"{cmd} cache target '{target}' is relative and the working directory is not known"
    path = os.path.join(cwd or "/", target)
    if not inside_roots(path, CREATE_ROOTS):
        return f"{cmd} cache target '{target}' is outside {', '.join(CREATE_ROOTS)}"
    # Reason: "rm -rf node_modules/" through a symlink deletes the link's target tree.
    if os.path.islink(path.rstrip("/")):
        return f"{cmd} cache target '{target}' is a symlink"
    return None


def check_glob(cmd: str, target: str) -> str | None:
    """A glob cannot climb above its literal prefix: pass when that prefix sits strictly below a scratch root.

    Reason: "rm $S/*.md" in a session scratchpad is routine. The prefix must be outside the shared tree, and no
    glob part may start with '.' (which could match '..' where globskipdots is off).
    """
    literal = target[:GLOB_ONLY.search(target).start()]
    prefix = os.path.dirname(literal) if not literal.endswith("/") else literal.rstrip("/")
    rest = target[len(prefix):]
    safe_parts = ".." not in target.split("/") and not any(
        part.startswith(".") and GLOB_ONLY.search(part) for part in rest.split("/"))
    if (os.path.isabs(prefix) and safe_parts and inside_roots(prefix)
            and not SHARED.match(os.path.realpath(prefix))):
        return None
    # Reason: "rm -rf /tmp/mdcase.*" names its own files; a glob directly in a root passes only with a literal
    # name stem of 2+ characters that cannot reach the shared session tree (claude-*) or other dot entries.
    stem = literal[len(prefix) + 1:] if literal.startswith(prefix + "/") else ""
    if (os.path.isabs(prefix) and os.path.realpath(prefix) in ROOTS and safe_parts and "/" not in stem
            and len(stem) >= 2 and not stem.startswith((".", "claude"))):
        return None
    return f"{cmd} target '{target}' uses a glob outside a session or scratch folder"


def check_plain(cmd: str, target: str) -> str | None:
    """A plain rm/rmdir/mv target must resolve strictly below a scratch root, outside the shared tree."""
    if UNSAFE.search(target):
        return f"{cmd} target '{target}' uses shell expansion or a glob"
    if ".." in target.split("/"):
        return f"{cmd} target '{target}' contains '..'"
    if not inside_roots(target):
        return f"{cmd} target '{target}' resolves outside {', '.join(ROOTS)}"
    if SHARED.match(os.path.realpath(target)):
        return f"{cmd} target '{target}' is a shared session scratch directory"
    return None


def check_target(cmd: str, target: str, cwd: str | None) -> str | None:
    """Route one target to the rule for its kind."""
    if FORGOTTEN in target:
        return f"{cmd} target uses a variable whose value this command may change before it runs"
    if cmd == "mkdir":
        return check_mkdir(target)
    cache = cmd in ("rm", "rmdir") and os.path.basename(target.rstrip("/")) in CACHE_NAMES
    # Reason: owner policy 2026-11-30. A relative target is judged without guessing the cwd: deny it, so the
    # retry names an absolute path. Expansions, globs and '~' keep asking; a relative cache path still passes.
    if not os.path.isabs(target) and not UNSAFE.search(target) and not (cache and ".." not in target.split("/")):
        return deny_relative(target)
    if cache:
        return check_cache(cmd, target, cwd)
    if GLOB_ONLY.search(target) and not re.search(r"[$`~{}()<>]", target) and cmd != "mv":
        return check_glob(cmd, target)
    return check_plain(cmd, target)


def outside_target(words: list[str], env: dict[str, str] | None = None, cwd: str | None = None) -> str | None:
    """Return a reason when this rm/rmdir/mkdir/mv touches something outside ROOTS, else None."""
    cmd, operands, via_xargs, saw_wrapper = command_word(words)
    if cmd not in COMMANDS:
        # Reason: ANSI-C or locale quoting (`$'rm'`, `r$'m'`, `$"rm"`) reaches shlex as `$rm`; bash runs rm.
        if cmd.replace("$", "") in COMMANDS:
            return f"command word '{cmd}' may run {cmd.replace('$', '')}"
        # Reason: wrapper options that take a value ("timeout -s KILL rm", "env -u X rm") shift the command word;
        # if a guarded name still follows a wrapper, the parse is not certain, so ask.
        if saw_wrapper and any(os.path.basename(w) in COMMANDS for w in words):
            return "a wrapper with options precedes a guarded command and could not be parsed with certainty"
        return None
    if via_xargs:
        return f"{cmd} takes its targets from xargs input"
    targets, reason = collect_targets(cmd, operands, env or {})
    if reason:
        return reason
    reasons = [r for r in (check_target(cmd, target, cwd) for target in targets) if r]
    return first(reasons)


def first(reasons: list[str]) -> str | None:
    """The first deny reason if any (deny is the stronger answer), else the first ask reason."""
    return next((r for r in reasons if isinstance(r, Deny)), reasons[0] if reasons else None)


def makes_symlink(words: list[str]) -> bool:
    """True for ln, or cp with -s/--symbolic-link."""
    names = {os.path.basename(w) for w in words}
    if "ln" in names:
        return True
    return "cp" in names and any(w in ("-s", "--symbolic-link") or re.match(r"^-[a-zA-Z]*s", w) for w in words)


def cd_untracked(text: str) -> bool:
    """True for a cd that may not run (after && or ||, or before ||), may run in a subshell (in a pipeline or
    before a single &; zsh runs the last pipe element in the current shell) or is not its segment's first word
    (`then cd`, `{ cd`, `builtin cd`, `eval "cd ..."`)."""
    parts = ["", *re.split(r"(&&|\|\||\|&|[;|&\n])", protect_operators(text)), ""]
    return any(CD_WORD.search(parts[i]) and (
        not re.match(r"[\s(]*cd(?![\w/.-])", parts[i]) or parts[i - 1] in ("&&", "||") or parts[i + 1] == "||"
        or {parts[i - 1], parts[i + 1]} & {"|", "|&", "&"}) for i in range(1, len(parts) - 1, 2))


def defines_function(words: list[str]) -> bool:
    """True for a segment that starts a function definition: `f() {`, `f(){`, `f () {`, `f ( ) {` or `function f`."""
    lead = [w.lstrip("({") for w in words]
    while lead and (lead[0] in KEYWORDS or not lead[0]):
        lead.pop(0)
    return bool((lead and lead[0] == "function") or any(re.match(r"^[^\s=]*\(\)", w) for w in words)
                or any(a == "(" and b == ")" for a, b in itertools.pairwise(words)))


def names_command(words: list[str], names: set[str]) -> bool:
    """True when any word, split at ( ) { }, is one of names (`x)rm` in a case arm, `f()(rm` in a function body)."""
    return any(os.path.basename(part) in names for w in words for part in re.split(r"[(){}]", w))


FUNCTION_DEFINED = "a function is defined in this command; its body runs later with values not tracked here"
CASE_ARMS = "a case statement runs its arms by pattern, which is not tracked here"


def deferral(words: list[str]) -> str | None:
    """The reason that starts deferred asking at this segment: a function definition or a case statement."""
    if defines_function(words):
        return FUNCTION_DEFINED
    return CASE_ARMS if command_word(words)[0] == "case" else None


def deferred_asks(words: list[str]) -> bool:
    """Under a deferral, rm, rmdir and mv always ask.

    Reason: mkdir only creates, so a plain mkdir is still checked as usual; one hidden behind a header or pattern
    word (`f() { mkdir`, `x) mkdir`) is not parsed, so it asks.
    """
    hidden_mkdir = names_command(words, {"mkdir"}) and command_word(words)[0] != "mkdir"
    return names_command(words, COMMANDS - {"mkdir"}) or hidden_mkdir


def deferred_reasons(words: list[str], deferred: str | None) -> list[str]:
    """The deferral reason when this segment runs rm, rmdir or mv, or a mkdir hidden behind a header or pattern."""
    return [deferred] if deferred and deferred_asks(words) else []


def untracked_directory(parsed: list[list[str]], command: str) -> bool:
    """True when the command may change directory in a way segment_reasons cannot follow."""
    # Reason: the detectors also run on the unquoted text, so a split name (`c\\d`, `p''opd`) is still seen.
    texts = (command, unquote(command))
    # Reason: a subshell, pushd, popd, a sourced script or a wrapper option that changes directory moves the
    # directory in ways not tracked here.
    return bool(any(w.startswith("(") for words in parsed for w in words)
                or any(command_word(words)[0] in (".", "source") for words in parsed)
                or any(re.search(r"\b(pushd|popd)\b", t) or CHDIR_OPTION.search(t) for t in texts)
                # Reason: a cd on its own line can follow an operator, keyword, function or heredoc on an
                # earlier line, which the per-line check below cannot see.
                or "\n" in command.strip() and any(CD_WORD.search(t) for t in texts)
                or any(cd_untracked(t) for t in texts)
                # Reason: shlex keeps the $ of a $-quote (`c$'d'` gives `c$d`), so a cd split that way is
                # missed above; a `$cd` word may be a variable instead, so the directory is unknown either way.
                or any(w != "cd" and w.replace("$", "") == "cd" for w in (ws[0].lstrip("({") for ws in parsed)))


def segment_reasons(parsed: list[list[str]], command: str, cwd: str | None) -> list[str]:
    """Walk the segments in order, tracking literal assignments, cd and symlink creation; collect ask reasons."""
    env: dict[str, str] = {}
    unknown = unknown_names(parsed, command)
    reasons = []
    # Reason (dotfiles#51): a function body runs later, with values and a directory not tracked here, and a case arm
    # runs by pattern with its command after the pattern word; from either on, every guarded command asks.
    deferred = None
    untracked = untracked_directory(parsed, command)
    symlinked = False
    if untracked:
        cwd = None
    for words in parsed:
        # Reason: "D=/tmp/x; mkdir -p $D" is a common agent idiom; literal assignments are resolved, not guessed.
        if record_assignments(words, env, unknown):
            continue
        if (deferred := deferred or deferral(words)) == FUNCTION_DEFINED:
            untracked, cwd = True, None
        # Reason: the usual check still runs, so a relative target keeps its deny.
        reasons += deferred_reasons(words, deferred)
        if words[0].lstrip("({") == "cd":
            cwd = None if untracked else track_cd([w.lstrip("({") for w in words], cwd)
            continue
        # Reason: a symlink made earlier in the same command does not exist yet when realpath runs.
        if makes_symlink(words):
            symlinked = True
        elif symlinked and any(os.path.basename(w) in ("rm", "rmdir") for w in words):
            reasons.append("a symlink is created earlier in the same command")
            continue
        reason = outside_target(words, env, cwd)
        if reason:
            reasons.append(reason)
    return reasons


def analyze(command: str, cwd: str | None, depth: int = 0) -> list[str]:
    """Collect ask and deny reasons for one command text; each command substitution in it is checked as a command of
    its own, with the working directory unknown."""
    # Reason: quoting or a backslash can split the name (`r\m`, `m''v`) and bash still runs it, so the gate also
    # tests the command with quotes and backslashes removed.
    if not GUARDED.search(command + "\n" + unquote(command)):
        return []
    if depth > MAX_DEPTH:
        return ["command substitutions are nested too deeply to check"]
    # Reason: an unquoted heredoc delimiter (<<EOF) leaves $( ) and backticks in the body active; the body is data
    # otherwise, so only its substitutions are checked.
    active_bodies = [m.group(4) for m in HEREDOC.finditer(command) if not m.group(2)]
    command = strip_heredocs(command)
    # Reason: bash joins backslash-newline continuations before splitting words; do the same.
    command = strip_comments(command.replace("\\\n", ""))
    # Reason: shlex splits "2>&1" on '&' into a fake operator and operand; fd duplications and /dev/null
    # redirects never name a target, so remove them before lexing.
    command = FD_REDIRECT.sub(" ", command)
    if any(c in RESTORE for c in command):
        # Reason: a stand-in already in the input cannot be told from a protected operator, so the command is not
        # split at all: a guarded name anywhere in it denies (rm, rmdir, mv) or asks (mkdir).
        reason = "command contains a reserved character (U+E000 to U+E003); remove it"
        return [Deny(reason) if re.search(r"\b(rm|rmdir|mv)\b", unquote(command)) else reason]
    if (parsed := segments(command)) is None:
        # Reason: a guarded name can hide behind any prefix (`timeout 30`, `if true; then`, `{`) in text shlex
        # cannot split, so an unparseable command that names one always asks.
        reasons = ["command could not be parsed"]
    else:
        reasons = segment_reasons(parsed, command, cwd)
    for text, literal in [(command, False), *((body, True) for body in active_bodies)]:
        reasons += substitution_reasons(text, literal, depth)
    return reasons


def substitution_reasons(text: str, literal: bool, depth: int) -> list[str]:
    """Check each command substitution in text as a command of its own, with the working directory unknown."""
    bodies = substitutions(text, literal)
    if bodies is None:
        return ["a command substitution could not be parsed"]
    reasons = []
    # Reason: the scanner closes $( ) at a case pattern's ')', so the rest of that case is not seen as a body.
    if any(re.search(r"\bcase\b", body) for body in bodies):
        reasons.append("a case statement inside a command substitution could not be parsed with certainty")
    for body in bodies:
        reasons += analyze(body, None, depth + 1)
    return reasons


def main() -> None:
    data = json.load(sys.stdin)
    command = (data.get("tool_input") or {}).get("command", "")
    reason = first(analyze(command, usable_dir(data.get("cwd"))))
    if reason:
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny" if isinstance(reason, Deny) else "ask",
            "permissionDecisionReason": f"rm-guard: {reason}",
        }}))


if __name__ == "__main__":
    main()
