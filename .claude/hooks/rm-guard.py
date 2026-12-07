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
import traceback

# Policy (documented in rm-guard.md next to this file):
# - SCRATCH roots: rm, rmdir, mkdir and mv run without a hook prompt.
# - CREATE roots: mkdir only (creation cannot destroy data), relative paths included; a mkdir target the hook cannot
#   resolve asks only when the literal part before the expansion is absolute and outside these roots;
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
# Reason (dotfiles#61 P1): bash takes a redirect anywhere in a simple command, also before the command name
# (`2>/tmp/e rm ...`, `< f trap ...`), so command_word() skips it; a bare operator (`2> f`) also takes the next word.
# A `<(` or `>(` is a process substitution, not a redirect.
REDIRECT_WORD = re.compile(r"(?:\d+|\{\w+\})?(?:<<<|<<-?|>>|<>|>\||&>>?|[<>]&?)(?!\()")
# Reason (#62 review B1, B3): that skip is exact only for a target that is one plain word, bare or attached; a heredoc
# delimiter may also be quoted. It is read before quote removal, since `<<<''` and `>\|` lex like a bare `<<<` and
# `>|`. Any other redirect word at a word start (an `&` dup, a quoted, escaped or empty target, an expansion, a
# process substitution) is marked, and command_word() does not guess the command word past it.
PLAIN_TARGET = re.compile(r"[ \t]*[\w./:@%+,=~-]+(?=[ \t\r\n;&|)]|$)")
PLAIN_DELIMITER = re.compile(r"[ \t]*(?:'[\w.-]+'|\"[\w.-]+\"|\\?[\w.-]+)(?=[ \t\r\n;&|)]|$)")
# Reason (#62 review B1): not after `}`, so `{fd}>&2` stays whole instead of leaving `{fd}` as the command word.
FD_REDIRECT = re.compile(r"(?<![\w/&|>}])(?:\d*>>?&\d+-?|&>>?\s*/dev/null|\d*>>?\s*/dev/null)(?![\w/])")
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


# Reason (review of dotfiles#62, round 3): /proc/self, /proc/thread-self and /dev/fd name the hook's own process when
# the hook resolves them, not the shell's: realpath reads `/proc/self/cwd/../zz` against the hook's directory.
OWN_PROCESS = re.compile(r"/*(?:proc|dev)(?:/|$)")


def inside_roots(path: str, roots: tuple[str, ...] = ROOTS) -> bool:
    """True only for paths strictly below a root, so a root itself is never touched without a prompt. A path under
    /proc or /dev is never inside (OWN_PROCESS)."""
    if os.path.isabs(path) and OWN_PROCESS.match(os.path.normpath(path)):
        return False
    real = os.path.realpath(path)
    return any(real.startswith(root + "/") for root in roots)


# A delimiter read here is a plain word, bare or in one pair of quotes, ending at a blank, an operator or the line end.
HEREDOC_START = re.compile(r"<<(-?)[ \t]*(['\"]?)(\w+)\2(?=[ \t\n;&|<>)]|$)")
SHELLS = {"bash", "sh", "zsh", "dash"}
# Reason (dotfiles#57, #59 review N4, N5): any shell, not only the ones the hook checks `-c` text for, runs a heredoc
# it is fed: restricted and versioned names (rbash, zsh5), pwsh, su, eval, and the shell held in $SHELL, $BASH or $0.
FEED_SHELL = re.compile(r"(?:r?(?:ba|z|k|mk|da|a|ya|po)?sh|fish|t?csh|pwsh)(?:[\d.]*|-static)|su|eval|\$(?:SHELL|BASH|0)")
# `sudo -s` and `sudo -i` run a shell that reads stdin.
SUDO_SHELL = re.compile(r"\bsudo\s(?:[^\n;&|]*\s)?-(?:[A-Za-z]*[si]|-shell|-login)\b")
# `.` or `source` as a command word: after an operator, a keyword, an assignment or a redirect (a heredoc too). A
# command substitution there counts too: its output is run as a command.
# Reason (#59 CodeQL, ReDoS): each redirect splits one way only. The operators exclude each other (`<<` never matches
# as `<` plus an operand), and an operand never starts with `<`, `>`, `&`, `|` or `;` unless it is `<(` or `>(` after a
# blank, so repeated `<<! ` or `<<-! ` no longer backtracks exponentially.
REDIRECT = r"\d*(?:<<<|<<-|<<(?![-<])|>>|<>|>\||[<>]&?)(?:\s*[^\s<>&|;]|\s+[<>]\()\S*"
SCAN_MAX = 4096  # longest text (outside heredoc bodies) fed_to_shell scans; longer counts as fed
SOURCE_WORD = re.compile(r"(?:^|[\n;&|({!`])\s*(?:(?:\w+=\S*|" + REDIRECT + r"|if|while|until|eval|then|do"
                         r"|else|elif|time|command|builtin|!)\s+)*(?:(?:\.|source)\s|\$\(|`)")
# Openers of quotes and expansions, longest first, with their closers and kinds. Only in "code" (the top level,
# $( ), ( ) and backticks) does `<<` start a heredoc and a newline end the line its bodies follow.
NESTED = (("$((", "))", "arith"), ("$(", ")", "code"), ("$[", "]", "arith"), ("${", "}", "param"),
          ("((", "))", "arith"), ("(", ")", "code"), ("`", "`", "code"), ('"', '"', "quote"))
TOP = ("", "code")
# (index of the <<, body start, body end, end of the closing line, delimiter quoted)
Heredoc = tuple[int, int, int, int, bool]


def unquote(command: str) -> str:
    """The words as bash joins them: continuations joined, then `$` before a quote, quotes and backslashes dropped.

    Reason: quoting can split a name (`r\\m`, `m''v`, `r\\<newline>m`, `$'rm'`) and bash still runs it as that name.
    """
    return dequote(command.replace("\\\n", ""))


def dequote(text: str) -> str:
    """text with `$` before a quote, quotes and backslashes dropped (no continuations joined)."""
    return re.sub(r"['\"\\]", "", re.sub(r"\$(?=['\"])", "", text))


def unquote_joined(command: str) -> str:
    """Like unquote(), but continuations joined as bash joins them and comments dropped (see strip_comments).

    Reason (#59 review B1): unquote() also joins a backslash that ends a comment (`# c\\`) or follows another
    backslash (`a\\\\`) to the next line, which glues a word to the next line's first word.
    """
    return dequote(strip_comments(command)[0])


def usable_dir(cwd: object) -> str | None:
    """The harness cwd when it is an absolute path the OS accepts; None (unknown) for anything else."""
    if not isinstance(cwd, str) or not os.path.isabs(cwd) or "\0" in cwd:
        return None
    try:
        os.fsencode(cwd)
    except UnicodeEncodeError:
        return None
    return cwd


Pending = tuple[int, str, bool, int, bool]  # (index of the <<, word, quoted, stack depth, <<- form)


def read_bodies(command: str, start: int, pending: list[Pending], found: list[Heredoc]) -> int | None:
    """Read the bodies of the heredocs opened on one line, from start; return the end of the last closing line, or
    None when a closing line is missing.

    Reason: bash ends a body only at a line that is the word alone (after leading tabs for <<-). A line that is the
    word with other blanks around it raises ValueError: a reading that differs from bash could take real commands
    for body text, so the caller asks.
    """
    end = start
    for op, word, quoted, _, dash in pending:
        line = start
        while True:
            newline = command.find("\n", line)
            end = len(command) if newline < 0 else newline
            text = command[line:end]
            if (text.lstrip("\t") if dash else text) == word:
                if not quoted and joined_close_differs(command[start:end], word, dash):
                    raise ValueError("closing line moved by backslash-newline")
                found.append((op, start, line, end, quoted))
                start = end + 1
                break
            if text.strip(" \t") == word:
                raise ValueError("closing line with blanks")
            if newline < 0:
                return None
            line = newline + 1
    return end


def joined_close_differs(text: str, word: str, dash: bool) -> bool:
    """Whether joining backslash-newline pairs, as bash does in an unquoted body, moves the closing line of text (a
    body through its raw closing line): an earlier joined line is the word, or the last line no longer is.

    Reason (#56 review 2): `E\\`, newline, `OF` closes the body in bash, so the lines after it run. Even runs of
    backslashes are joined too, which can only add asks.
    """
    if "\\\n" not in text:
        return False
    lines = [t.lstrip("\t") if dash else t for t in text.replace("\\\n", "").split("\n")]
    return lines[-1] != word or word in lines[:-1]


def nested_step(command: str, i: int, stack: list[tuple[str, str]]) -> int:
    """At i, pop the innermost quote or expansion when it closes there, or push one that opens there; return the
    index after it (i + 1 when nothing opens or closes at i)."""
    closer, kind = stack[-1] if stack else TOP
    if closer and command.startswith(closer, i):
        stack.pop()
        return i + len(closer)
    if kind == "param" and command[i] == "{":
        stack.append(("}", "param"))
        return i + 1
    # Reason: `<<` in an array assignment `a=(...)` is a syntax error that skips only its own line; bash runs the next,
    # so heredocs() asks for it.
    if kind == "code" and i > 0 and command.startswith("=(", i - 1):
        stack.append((")", "array"))
        return i + 1
    for opener, inner_closer, inner_kind in NESTED:
        if not command.startswith(opener, i):
            continue
        # Reason: in double quotes and ${ } a ( is a plain character; in arithmetic it groups, still arithmetic.
        if opener in ("(", "((") and kind in ("quote", "param"):
            return i + 1
        stack.append((inner_closer, "arith" if kind == "arith" and opener == "(" else inner_kind))
        return i + len(opener)
    return i + 1


def heredocs(command: str) -> tuple[list[Heredoc], bool]:
    """Each heredoc bash reads, in order, and whether every quote and expansion closes.

    Reason (dotfiles#55): `<<` in a here-string (`<<<`), quotes, a comment, `$(( ))`, `$[ ]` or `${ }` starts no
    body, and bash runs the lines after it. One pass with a stack of open quotes and expansions, so a long word
    cannot make it slow. A body without its closing line ends the search: bash reads it to the end, so nothing after
    it runs, and the rest is checked as commands. Where this scan and bash could disagree on where a body starts or
    ends, real commands could be taken for body text, so the result is "not closed" and the caller asks: a quote or
    expansion left open (bash reads a ' inside "${x:-...}" as a quote, shlex does not), `<<` in an array assignment,
    a delimiter that is not a plain word, a closing line with extra blanks, a heredoc whose `$( )`, `( )` or
    backticks close on its own line (bash ends it at a backtick, reads the next lines for `$( )`), a newline inside
    a `$( )`, `( )` or backticks opened after the `<<` on its line, a `#` right after a `)`, or a comment in
    backticks that holds a backtick.
    """
    found: list[Heredoc] = []
    pending: list[Pending] = []
    stack: list[tuple[str, str]] = []
    comments: list[int] = [-1]  # the newline that ended the last comment
    i, n = 0, len(command)
    while i < n:
        kind, ch = (stack[-1] if stack else TOP)[1], command[i]
        if ch == "\\":
            i += 2
            continue
        code = kind == "code"
        # Reason (dotfiles#57 item 5): bash's reading of a heredoc whose body starts inside a multi-line `a=( )` is
        # irregular, so the scan does not guess.
        if kind == "array" and ch == "\n" and pending:
            return found, False
        if code and ch == "\n" and pending:
            # Reason: bash reads a `$( )` opened after the `<<` to its end before it starts the body.
            if any(doc[3] < len(stack) for doc in pending):
                return found, False
            try:
                end = read_bodies(command, i + 1, pending, found)
            except ValueError:
                return found, False
            if end is None:
                break
            i, pending = end, []
            continue
        i = scan_step(command, i, kind, stack, pending, comments)
        if i < 0:
            return found, False
    return found, not stack


def scan_step(command: str, i: int, kind: str, stack: list[tuple[str, str]], pending: list[Pending],
              comments: list[int]) -> int:
    """For heredocs(): step over the quote, comment, `<<` or expansion at i, adding a heredoc that opens there to
    pending and noting where a comment ends in comments; return the index after it, or -1 where the scan and bash
    could disagree."""
    ch, code = command[i], kind == "code"
    if kind == "array" and command.startswith("<<", i):
        return -1
    if kind != "quote" and ch == "'":
        # Reason: inside $'...' a backslash escapes a quote; inside '...' nothing does.
        try:
            return closing(command, i + 1, "'", escapes=command[i - 1:i] == "$") + 1
        except ValueError:
            return -1
    if code and ch == "#" and (end := comment_end(command, i, stack, comments[-1])) is not None:
        comments.append(end)
        return end
    if code and command.startswith("<<", i):
        return open_heredoc(command, i, len(stack), pending)
    after = nested_step(command, i, stack)
    return -1 if any(doc[3] > len(stack) for doc in pending) else after


def line_end(text: str, i: int) -> int:
    """The index of the first newline at or after i, or the text's length."""
    newline = text.find("\n", i)
    return len(text) if newline < 0 else newline


def word_start(text: str, i: int, comment_newline: int = -1) -> bool | None:
    """Whether a word starts at i, so a '#' there starts a comment: at the start of the text, or after a metacharacter
    that no backslash escapes. None after a ')': it ends a word when it closes `( )`, not when it closes `$( )`.

    Reason (#56 review): `$(true)#`, `\\ #` and `a\\<newline>#` are each one word in bash, not a comment.
    Reason (dotfiles#57): bash joins a backslash-newline before it reads words, so the character before the pair
    decides: in `a \\<newline>#` the '#' starts a comment. A backslash that ends a comment is comment text, so the
    newline after it (comment_newline, the newline that ended the last comment) is a plain newline.
    """
    while i > 0:
        if i - 1 == comment_newline:
            return True
        j = i - 1
        while j > 0 and text[j - 1] == "\\":
            j -= 1
        escaped = (i - 1 - j) % 2
        if escaped and text[i - 1] == "\n":
            i -= 2
            continue
        if escaped or text[i - 1] not in " \t\n;&|()<>":
            return False
        return None if text[i - 1] == ")" else True
    return True


def comment_end(command: str, i: int, stack: list[tuple[str, str]], comment_newline: int) -> int | None:
    """For heredocs(): the end of the comment that starts at the '#' at i, None when it starts none, or -1 when the
    scan cannot tell (see word_start) or the comment is in backticks and holds a backtick (bash ends the backtick
    text there first)."""
    start = word_start(command, i, comment_newline)
    if start is False:
        return None
    end = line_end(command, i)
    in_backticks = any(closer == "`" for closer, _ in stack)
    return -1 if start is None or (in_backticks and "`" in command[i:end]) else end


def open_heredoc(command: str, i: int, depth: int, pending: list[Pending]) -> int:
    """At a `<<` in code, add the heredoc it opens to pending; return the index after its word, after a `<<<`, or -1
    when the delimiter is not a plain word."""
    if command.startswith("<<<", i):
        return i + 3
    # Reason (#56 review 2): in `a[1<<2 ]=x` the `<<` is in an array subscript, where bash starts no body.
    word = command[max(command.rfind(c, 0, i) for c in " \t\n;&|()<>") + 1:i]
    if word.rfind("[") > word.rfind("]") or not (match := HEREDOC_START.match(command, i)):
        return -1
    pending.append((i, match.group(3), bool(match.group(2)), depth, bool(match.group(1))))
    return match.end()


def fed_to_shell(outside: str) -> bool:
    """Whether the heredocs of a command may be fed to a shell, which runs their bodies as commands; outside is the
    command with every body dropped.

    Reason (dotfiles#57 item 10): bash attaches a heredoc to the whole command around it, and a shell can read it in
    many shapes: in a group, a subshell or a loop, after the `<<`, behind quotes (`"bash"`, `b''ash`, `$'bash'`), on
    a line joined by a backslash, at the end of a pipeline continued after the body, after `exec <<EOF`. Rules for
    each shape kept missing the next one, so a shell name anywhere outside the bodies counts, and so does `.` or
    `source` as a command word. This errs towards checking a body that is only data.
    Reason (#59 review B1): the text is read with continuations joined as bash joins them (see unquote_joined).
    Reason (#59 CodeQL): SOURCE_WORD and SUDO_SHELL retry from every start they can match at, so a line built
    from repeated operators or `sudo` words takes quadratic time; past SCAN_MAX characters the bodies count as fed
    (checked), never as data.
    """
    line = unquote_joined(outside)
    if len(line) > SCAN_MAX:
        return True
    return bool(SOURCE_WORD.search(line) or SUDO_SHELL.search(line)) or names_shell(line)


def names_shell(text: str) -> bool:
    """Whether a word of text, split at blanks, operators, braces, backticks and commas, names a shell."""
    text = re.sub(r"\$\{(\w+)\}", r"$\1", text)
    return any(FEED_SHELL.fullmatch(os.path.basename(t)) for t in re.split(r"[\s(){};&|<>`,]+", text))


def strip_heredocs(command: str, docs: list[Heredoc], keep: list[Heredoc]) -> str:
    """Drop heredoc bodies (data, often with stray quotes), except those in keep."""
    out, last = [], 0
    for doc in docs:
        if doc not in keep:
            out.append(command[last:doc[1]])
            last = doc[3]
    return "".join(out) + command[last:]


def strip_comments(command: str) -> tuple[str, bool]:
    """Drop shell comments: an unquoted '#' at the start of a word up to the newline (bash semantics). Also return
    whether a comment's extent could differ from bash's, so the caller asks.

    Reason: shlex cannot tell a quoted "#" operand from a comment, and a quoted '#' must stay an operand.
    Reason (#56 review 2): keeping unsure comment text let a quote in it hide later commands. An unsure comment is
    dropped all the same, and the command asks: after a ')' (see word_start), with a backtick in the comment (bash
    may end backtick text there first), and after a `$( )` or backticks opened inside double quotes (bash reads
    quotes and comments afresh in there, this pass does not).
    """
    out, quote, unsure, i, n = [], "", False, 0, len(command)
    nested = False  # a `$(` or backtick was seen inside double quotes
    comment_newline = -1  # the newline that ended the last comment
    while i < n:
        ch = command[i]
        # Reason (dotfiles#57 item 1): bash joins backslash-newline continuations before splitting words, but not
        # inside a comment: a comment ends at its newline even after a backslash, so the next line runs. Joining here,
        # where a comment is skipped whole, keeps that.
        if command.startswith("\\\n", i):
            i += 2
            continue
        if ch == "\\" and quote != "'" and i + 1 < n:
            out.append(command[i:i + 2])
            i += 2
            continue
        if ch == "#" and (nested or not quote) and (start := word_start(command, i, comment_newline)) is not False:
            end = line_end(command, i)
            unsure = unsure or nested or start is None or "`" in command[i:end]
            if not quote:
                i = comment_newline = end
                continue
        nested = nested or (quote == '"' and (ch == "`" or command.startswith("$(", i)))
        if ch in "'\"" and quote in ("", ch):
            quote = "" if quote else ch
        out.append(ch)
        i += 1
    return "".join(out), unsure


# Reason: shlex returns a quoted ";" or "&&" (and an escaped \;) as the same text as a real operator. Operator
# characters inside quotes or after a backslash are swapped for private-use stand-ins before lexing and swapped
# back afterwards, so only an unquoted operator can end a segment.
PROTECT = {c: chr(0xE000 + i) for i, c in enumerate(";&|\n")}
# Blanks inside an expansion or array value of an assignment word (`A=$(echo 1) rm`, `A=(a b) rm`), which bash keeps
# in that word.
BLANKS = {" ": chr(0xE005), "\t": chr(0xE006)}
RESTORE = {v: k for k, v in (PROTECT | BLANKS).items()}
# Marks a redirect word that is not plain; segments() drops it and returns the word as an UnreadRedirect.
MARK = chr(0xE004)
RESERVED = {*RESTORE, MARK}


class UnreadRedirect(str):
    """A redirect word whose target is not one plain word; command_word() does not guess the command word past it."""


# The command word after an UnreadRedirect: a segment asks when any later word is one of UNREAD_ASKS, and no name in
# the command is trusted, since that word may be a builtin that sets names (`printf -v`, `read`, `source`).
UNREAD_COMMAND = "<unread redirect>"
UNREAD_ASKS = COMMANDS | {"trap", "eval"}


def unread_redirect(command: str, i: int) -> int:
    """For a word starting at i: the index of the first < or > of a redirect there that is not plain, else -1."""
    m = REDIRECT_WORD.match(command, i)
    if not m:
        return -1
    op = m.group().lstrip("0123456789")
    target = PLAIN_DELIMITER if op in ("<<", "<<-") else PLAIN_TARGET
    if op.endswith("&") or not target.match(command, m.end()):
        return i + re.search(r"[<>]", m.group()).start()
    return -1


def opens(text: str, j: int) -> bool:
    """Whether the ( or { at j opens an expansion that bash keeps in the word it is in: `$(`, `$((`, `${`, `<(`, `>(`.

    Reason (review of dotfiles#62, round 3): a bare `{` or `(` is a plain character there, so counting it as nesting
    kept the operators after it inside the word (`echo hi >/tmp/x/{ ; rm -rf ...`)."""
    if text[j] == "{":
        return text[j - 1:j] == "$"
    return text[j] == "(" and (text[j - 1:j] in ("$", "<", ">") or text[max(j - 2, 0):j] == "$(")


TARGET_START = re.compile(r"[<>&|]*[ \t]*")


def target_start(command: str, i: int) -> int:
    """For a redirect operator starting at i: the index of its target word, past the operator run and blanks."""
    return TARGET_START.match(command, i).end()


def redirect_end(command: str, i: int) -> int:
    """For an unread redirect whose first < or > is at i: the index just past its target word, which ends at a blank,
    an operator or a `)` outside quotes, backticks and expansions (see opens)."""
    n = len(command)
    j = target_start(command, i)
    depth, quote = 0, ""
    while j < n:
        ch = command[j]
        if ch == "\\" and quote != "'":
            j += 2
            continue
        if quote:
            quote = "" if ch == quote else quote
        elif ch in "'\"`":
            quote = ch
        elif ch in "({" and opens(command, j):
            depth += 1
        elif ch in ")}" and depth:
            depth -= 1
        elif ch == ")" or not depth and ch in " \t\r;&|\n":
            break
        j += 1
    return j


# A word that starts like an assignment (`A=`, `a[1]+=`): a < or > later in it, outside an expansion or the ( ) of an
# array value, is a redirect.
ASSIGN_START = re.compile(r"[A-Za-z_]\w*(?:\[[^]\s;&|<>]*\])?\+?=")


def protect_operators(command: str) -> str:
    """Swap ;&| and newline inside quotes or after a backslash for stand-ins (same quote rules as strip_comments),
    keep `>|`, `>&` and `<&` in one word, and mark a redirect word that is not plain (see unread_redirect).

    Reason (#62 review round 2, B1): bash does not end a command at an operator inside a redirect target
    (`>$(true; echo f) rm`), so the target of a marked redirect is kept in one segment; and a < or > glued to an
    assignment (`A=1>$(f) rm`, `A=(a b)>f rm`) is a redirect too, which is marked, whatever its target.
    Reason (review of #62, round 3): a blank or an operator inside an expansion or array value of an assignment word
    stays in that word (`A=$(true; echo 1) rm`, `A=(a b c) rm`, ``A=`echo a b` rm``), so the command word after it
    is seen."""
    out, quote, i, n, mark = [], "", 0, len(command), -1
    # held: the end of a marked redirect's target; assigned: where the value of an assignment word starts (n when the
    # current word is no assignment); depth: unclosed expansions (see opens) and array values, in which a blank does
    # not start a word
    held, assigned, depth = 0, n, 0
    while i < n:
        ch = command[i]
        if ch == "\\" and quote != "'" and i + 1 < n:
            out.append(ch + PROTECT.get(command[i + 1], command[i + 1]))
            i += 2
            continue
        if quote:
            out.append(quoted_char(ch, quote))
            quote = "" if ch == quote else quote
        else:
            if i >= held and not depth and after_word_break(out):
                assigned = m.end() if (m := ASSIGN_START.match(command, i)) else n
                if mark < i:
                    mark = unread_redirect(command, i)
            if starts_quote(ch, i >= assigned and not depth):
                quote = ch
            elif i >= held and ch in "<>" and not depth and i >= assigned:
                mark = i
            depth = max(depth + nest_change(command, i, assigned), 0)
            if i == mark:
                out.append(MARK)
                held = redirect_end(command, i)
            out.append(unquoted_char(ch, out, i < held, bool(depth) and i >= assigned))
        i += 1
    return "".join(out)


def after_word_break(out: list[str]) -> bool:
    """Whether the next character protect_operators reads starts a word: nothing written yet, or a blank, an
    operator or a `(` written last."""
    return not out or out[-1] in " \t\r\n(;&|"


def quoted_char(ch: str, quote: str) -> str:
    """What protect_operators writes for ch inside quote: an operator becomes a stand-in, and inside backticks a blank
    too (such backticks are in an assignment value, see starts_quote); the closing quote stays."""
    if ch == quote:
        return ch
    return PROTECT.get(ch, BLANKS.get(ch, ch) if quote == "`" else ch)


def starts_quote(ch: str, value_top: bool) -> bool:
    """Whether an unquoted ch opens a quote for protect_operators: ' and " always; a backtick only at the top level of
    an assignment word's value (``A=`echo a b` rm``), so its blanks and operators stay in that word. Elsewhere a
    backtick stays a plain character, as before."""
    return ch in "'\"" or ch == "`" and value_top


def nest_change(command: str, i: int, assigned: int) -> int:
    """+1 when command[i] opens an expansion (see opens) or the ( ) of an array value starting at assigned, -1 when it
    is a `)` or `}` (the caller keeps the count at 0 or above), else 0."""
    ch = command[i]
    if ch in "({" and (opens(command, i) or ch == "(" and i == assigned):
        return 1
    return -1 if ch in ")}" else 0


def unquoted_char(ch: str, out: list[str], held: bool, in_value: bool) -> str:
    """What protect_operators writes for an unquoted ch: a stand-in for an operator inside a marked redirect target
    (held) or inside an expansion or array value of an assignment word (in_value), and for a blank in the latter."""
    if (held or in_value) and ch in PROTECT:
        return PROTECT[ch]
    if in_value and ch in BLANKS:
        return BLANKS[ch]
    # Reason (dotfiles#61 P1, #62 review B1): `>|` is the clobbering redirect, not a pipe, and `>&f` or `<&3` is one
    # redirect, not a background operator.
    return PROTECT[ch] if ch in "|&" and out and out[-1] in ("<", ">") else ch


def segments(command: str) -> tuple[list[list[str]], list[str]] | None:
    """Split into command word lists on unquoted shell operators, with the operator run after each list (a run like
    ";\\n" or "&&\\n" stays together; "" after the last); None when unparseable.

    The caller must reject input that already holds a stand-in (analyze() does), or it is read as an operator.
    """
    assert not any(c in RESERVED for c in command), "stand-in in input: the caller must reject it first"
    lexer = shlex.shlex(protect_operators(command), posix=True, punctuation_chars=";&|\n")
    lexer.whitespace = " \t\r"
    lexer.whitespace_split = True
    lexer.commenters = ""
    try:
        tokens = list(lexer)
    except ValueError:
        return None
    parsed: list[list[str]] = []
    ops: list[str] = []
    words: list[str] = []
    for token in tokens:
        # Reason: an empty token ("" or '') is an operand; set("") <= anything would make it a separator.
        if token in OPERATORS or token and set(token) <= set(";&|\n"):
            if words:
                parsed.append(words)
                ops.append("")
                words = []
            if ops:
                ops[-1] += token
        else:
            word = "".join(RESTORE.get(c, c) for c in token)
            words.append(UnreadRedirect(word.replace(MARK, "")) if MARK in word else word)
    if words:
        parsed.append(words)
        ops.append("")
    return parsed, ops


def operator_kind(run: str) -> str:
    """sep (; or a newline), bg (&), andor (&& or ||), pipe (| or |&), or other (;; and anything unusual)."""
    run = run.replace("\n", "")
    return {"": "sep", ";": "sep", "&": "bg", "&&": "andor", "||": "andor", "|": "pipe", "|&": "pipe"}.get(run, "other")


# A leading word that opens a compound command, whose body may run zero, one or many times, or in a subshell.
OPENERS = {"if", "then", "else", "elif", "while", "until", "do", "for", "select", "case", "coproc", "function", "{"}


def assignment_scopes(parsed: list[list[str]], ops: list[str]) -> list[int]:
    """For each segment, the index of the first later segment that may run without it having run in this shell:
    len(parsed) when it surely runs, k + 1 when it may not run at all.

    Reason (dotfiles#55): `false && D=x; rm $D`, `D=x &`, `D=x | ...` and an assignment in a loop, conditional,
    group or subshell body may not run, or not in this shell, so its value cannot be trusted. A segment counts when
    it starts a list (after ; & or a newline), is not piped, its and-or list does not end in & or an unusual
    operator, and no compound command opened at or before it (the rest of the command is not trusted after one).
    Behind `&&` (`cd /x && D=/tmp/y && rm $D`) it counts only for the segments joined to it by `&&`: they run only
    if it ran.
    """
    kinds = [operator_kind(run) for run in ops]
    joined = [run.replace("\n", "") == "&&" for run in ops]
    out, opened = [], False
    for k, words in enumerate(parsed):
        opened = opened or words[0] in OPENERS or any(w.startswith("(") for w in words)
        end = k
        while kinds[end] in ("andor", "pipe") and end + 1 < len(kinds):
            end += 1
        if opened or kinds[k] in ("pipe", "other") or kinds[end] != "sep":
            out.append(k + 1)
        elif k == 0 or kinds[k - 1] in ("sep", "bg"):
            out.append(len(parsed))
        elif joined[k - 1]:
            scope = k
            while joined[scope]:
                scope += 1
            out.append(scope + 1)
        else:
            out.append(k + 1)
    return out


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


BRACE_NAME = re.compile(r"\$\{(!?)#?(\w+)")


def expand(target: str, env: dict[str, str]) -> str:
    """Substitute $NAME / ${NAME} set literally earlier in the same command; unknown names stay and later ask."""
    target = VAR_REF.sub(lambda m: env.get(m.group(1) or m.group(2), m.group(0)), target)
    # Reason (dotfiles#57 item 9): another ${ } form (`${D:-q}`, `${D%x}`, `${D[0]}`, `${D@Q}`) of a name this command
    # assigns, or an indirect `${!x}`, is not resolved here, so it gets the marker for a forgotten value and is judged
    # as a value the hook does not know (check_target). A name the command never assigns stays as written.
    # Reason (dotfiles#61 N7): one left-to-right pass; a regex with [^}]* rescans to the end for each unclosed `${`.
    out, done = [], 0
    for m in BRACE_NAME.finditer(target):
        if m.start() < done:
            continue
        close = target.find("}", m.end())
        if close < 0:
            break
        out += [target[done:m.start()], FORGOTTEN if m.group(1) or m.group(2) in env else target[m.start():close + 1]]
        done = close + 1
    return "".join(out) + target[done:]


def indirect_default(command: str) -> bool:
    """True for `${!x:=...}`, `${!x=...}` or `${!x[0]:=...}`, which assign through the name another variable holds.

    Reason (dotfiles#61 N7): one pass; the first ] after a subscript is found once and reused, so a run of unclosed
    `${!a[` stays linear.
    """
    close = -1
    for m in re.finditer(r"\$\{!\w+(\[)?", command):
        end = m.end()
        if m.group(1):
            if close < end:
                close = command.find("]", end)
                close = len(command) if close < 0 else close
            if close == len(command):
                continue
            end = close + 1
        if command.startswith(("=", ":="), end):
            return True
    return False


def plain_assignment(words: list[str]) -> bool:
    """True for a segment made only of NAME=value words."""
    return bool(words) and all(ASSIGN.match(w) for w in words)


# Builtins whose operands name variables to set.
SETTERS = {"export", "declare", "typeset", "local", "readonly", "read", "mapfile", "readarray", "getopts", "unset"}


def indirect_write(cmd: str, operands: list[str]) -> bool:
    """True when a variable-setting builtin gets a name built from an expansion (`printf -v $Y`, `read $Y`,
    `export $Y=...`), which can be any name.

    Reason (dotfiles#55): the name is known only when the command runs, so no name can be trusted.
    """
    if cmd == "printf":
        names = [b for a, b in itertools.pairwise(operands) if a == "-v"]
        names += [w[2:] for w in operands if w.startswith("-v") and len(w) > 2]
    elif cmd in SETTERS:
        names = [w.split("=", 1)[0] for w in operands]
    else:
        return False
    # Reason (dotfiles#57 item 7): a brace expansion (`declare {D,E}=...`) also builds names.
    return any(c in name for name in names for c in "$`{")


def option_names(cmd: str, operands: list[str]) -> set[str]:
    """Names a variable-setting builtin may take from an option word: the name after `printf -v`, or any tail of a
    clustered option (`read -aD`, `read -raD`), since which letters take a value differs per builtin."""
    if cmd == "printf":
        return {w[2:] for w in operands if w.startswith("-v") and len(w) > 2}
    return {w[k:] for w in operands if w.startswith("-") and not w.startswith("--") for k in range(2, len(w))}


def per_command_trap(operands: list[str]) -> bool:
    """True for a trap whose action may run between this command's segments: any condition but EXIT (DEBUG, RETURN,
    ERR or a signal)."""
    words = [w for w in operands if w != "--"]
    if not words or words[0].startswith("-") and words[0] != "-":
        return False
    return any(w.upper().removeprefix("SIG") not in ("EXIT", "0") for w in words[1:])


# Reason (dotfiles#57 item 6): a ${ } or NAME=( ) body may span a `;` or a newline, where the segment split cuts out
# an assignment this shell never makes. Quotes are not followed, so a quoted `${` errs towards asking.
CONSTRUCT = re.compile(r"\$\{|[\w\]]\+?=\(")


def construct_bodies(command: str) -> list[str]:
    """The text inside each outermost ${ } and NAME=( ), up to its matching closer or the end of the command."""
    out, i, n = [], 0, len(command)
    while m := CONSTRUCT.search(command, i):
        opener = command[m.end() - 1]
        closer = "}" if opener == "{" else ")"
        depth, j = 1, m.end()
        while j < n and depth:
            depth += (command[j] == opener) - (command[j] == closer)
            j += 1
        out.append(command[m.end():j])
        i = j
    return out


# A name followed by an assignment operator (`D=7`, `D+=1`, `D[i]<<=2`), or by `++`/`--`, or after them. A subscript
# that holds another `[` counts as a write too, which keeps each match short: the scan stays linear.
WRITE = re.compile(r"(?<![\w$])([A-Za-z_]\w*)\s*(?:\[[^\[\]]*(?:\[|\]\s*(?:[-+*/%&|^]|<<|>>)?=(?!=))"
                   r"|(?:[-+*/%&|^]|<<|>>)?=(?!=)|\+\+|--)|(?:\+\+|--)\s*([A-Za-z_]\w*)")


def written_names(text: str) -> set[str]:
    """Names that text, shell code bash evaluates, may write: an assignment, a compound or arithmetic one
    (`D=7`, `D+=1`, `a[D=5]`), or `D++`/`--D`."""
    return {m.group(1) or m.group(2) for m in WRITE.finditer(text)}


def arithmetic(command: str) -> list[str]:
    """The text of each `((...))` (also `for ((...))`) and `$[...]`.

    Reason (dotfiles#57 item 11): arithmetic can assign. An unclosed `((` is not arithmetic (bash reads nested
    subshells, which the walk already untrusts), and once one has no closer after it no later one has either, so the
    scan stops there and stays linear.
    """
    out = []
    for opener, closer in (("((", "))"), ("$[", "]")):
        i = 0
        while (start := command.find(opener, i)) >= 0:
            if opener == "((" and start and command[start - 1] == "$":
                i = start + 2
                continue
            end = command.find(closer, start + 2)
            if end < 0:
                break
            out.append(command[start + 2:end])
            i = end + len(closer)
    return out


# Reason (dotfiles#57 item 8): bash sets these itself while the command runs (read, cd, [[ =~ ]], any command for
# `_`), so a value assigned earlier in the command cannot be trusted.
SHELL_SET = {"_", "PWD", "OLDPWD", "REPLY", "BASH_REMATCH", "MAPFILE", "OPTARG", "OPTIND", "COPROC", "RANDOM",
             "SRANDOM", "SECONDS", "LINENO", "PIPESTATUS", "BASH_COMMAND", "BASHPID", "BASH_SUBSHELL", "EPOCHSECONDS",
             "EPOCHREALTIME", "HISTCMD", "FUNCNAME", "BASH_SOURCE", "BASH_LINENO", "BASH_ARGC", "BASH_ARGV",
             "DIRSTACK", "COLUMNS", "LINES",
             # Reason (dotfiles#61 N6): bash refuses an assignment to the read-only ones (UID ... BASH_VERSINFO),
             # ignores one to GROUPS and sets COPROC_PID itself when a coproc starts, so a value set in the command
             # is not the value the next command sees.
             "GROUPS", "UID", "EUID", "PPID", "BASHOPTS", "SHELLOPTS", "BASH_VERSINFO", "COPROC_PID"}


def effective_command(cmd: str, heads: dict[str, set[str]]) -> str | None:
    """The command word as bash may run it; None when it may be a builtin that can change any name.

    Reason (dotfiles#57 item 7): a command word quoted as `$'eval'` is eval. One that is a variable the command assigns
    (`C=eval; $C ...`) counts as the first word of each value it gets; any other variable command word is taken as it
    stands, since treating every one as a possible eval asked for 32 past commands (`$G` holding a gh or git wrapper).
    """
    ref = re.fullmatch(r"\$\{?(\w+)\}?", cmd)
    if ref and ref.group(1) in heads:
        values = heads[ref.group(1)]
        if values & {"eval", "source", ".", "declare", "typeset", "local", "trap"}:
            return None
        cmd = next(iter(values)) if len(values) == 1 else ""
    return cmd.replace("$", "")


def untrusts_all(cmd: str, operands: list[str]) -> bool:
    """True for eval, source, a nameref, a setter given a built name, or a trap that may run between segments."""
    return cmd in ("eval", "source", ".") or (cmd in ("declare", "typeset", "local") and any(
        re.match(r"^-[a-zA-Z]*n", w) for w in operands)) or indirect_write(cmd, operands) or (
        cmd == "trap" and per_command_trap(operands))


def segment_names(words: list[str], heads: dict[str, set[str]]) -> tuple[set[str], list[str]] | None:
    """For a segment that is not a plain assignment: the names it may write and the code text it evaluates (`let`
    operands); None when it may change any name or how values split (an IFS write)."""
    cmd, operands, _, _ = command_word(words)
    cmd = None if cmd == UNREAD_COMMAND else effective_command(cmd, heads)
    tokens = [t.lstrip("({") for w in words for t in w.split()]
    if cmd is None or untrusts_all(cmd, operands) or any(
            t == "IFS" or t.startswith(("IFS=", "IFS+=", "IFS[")) for t in tokens):
        return None
    named = option_names(cmd, operands) if cmd in SETTERS or cmd == "printf" else set()
    # A word naming it (`D`, `D=`, `D+=`, `D[`, `D<`, `D>`) or a descriptor stored in it (`exec {D}>f`; FD_REDIRECT may
    # have cut `>/dev/null`, leaving `{D}`).
    named |= {m.group(1) for t in tokens if (m := re.match(r"(\w+)(?:$|\+?=|[\[<>])", t))}
    named |= {m.group(1) for w in words if (m := re.match(r"\{(\w+)\}(?:[<>]|$)", w))}
    return named, operands if cmd == "let" else []


def unknown_names(parsed: list[list[str]], command: str) -> set[str] | None:
    """Names set by a plain assignment that something else in the command may also change; None when no name can be
    trusted at all.

    Reason (dotfiles#51): export, declare, read, for, unset, printf -v, NAME+=, NAME[i]=, ${NAME:=} or a second
    assignment inside a loop changes a value the segment walk would otherwise take from the plain assignment; eval,
    source, a nameref or an IFS write can change any name or how its value splits. Any word that names the variable
    counts, wherever it stands, so this errs towards asking.
    Reason (dotfiles#57 items 3, 4, 6 to 8, 11): a trap that runs between segments, `${!x:=}`, and a command word
    built by quoting or a variable (`$'eval'`, `$C`) can also change any name; an assignment inside $( ), backticks,
    <( ), ${ } or NAME=( ), an option word (`printf -vD`), a redirect (`unset D</dev/null`) or an arithmetic or
    descriptor write changes this one; and bash changes the names in SHELL_SET itself.
    """
    bodies = substitutions(command)
    if bodies is None or indirect_default(command):
        return None
    # Only text bash evaluates as code is searched for writes, never plain arguments (`python3 -c "d=1"`).
    texts = bodies + construct_bodies(command) + arithmetic(command)
    counts: dict[str, int] = {}
    heads: dict[str, set[str]] = {}  # name -> first word of each value assigned to it
    named: set[str] = set()
    loop = False
    for words in parsed:
        if plain_assignment(words):
            for word in words:
                name, value = ASSIGN.match(word).groups()
                counts[name] = counts.get(name, 0) + 1
                heads.setdefault(name, set()).add((value.split() or [""])[0])
            continue
        found = segment_names(words, heads)
        if found is None:
            return None
        named |= found[0]
        texts += found[1]
        loop = loop or words[0].lstrip("({") in LOOPS
    if "IFS" in counts:
        return None
    named |= set(re.findall(r"\$\{(\w+):?=", command)) | SHELL_SET | written_names("\n".join(texts))
    return {name for name, count in counts.items() if name in named or (loop and count > 1)}


def record_assignments(words: list[str], env: dict[str, str], unknown: set[str] | None, trusted: bool) -> bool:
    """For a segment made only of NAME=value words, remember literal values; return True if it was such a segment.

    A name in unknown (or every name, when unknown is None, or the segment may not run: not trusted) is forgotten
    instead, and so is a value with whitespace, which an unquoted $NAME splits into several targets, or with an
    expansion or a glob, which is not resolved here.
    """
    if not plain_assignment(words):
        return False
    for word in words:
        name, value = ASSIGN.match(word).groups()
        value = expand(value, env)
        # Reason (review of dotfiles#54): a forgotten name is replaced by a marker, not left as $NAME, so a target that
        # uses it is judged as a value the hook does not know: rm, rmdir and mv ask, mkdir judges the literal before it.
        if not trusted or unknown is None or name in unknown or re.search(r"\s", value) or UNSAFE.search(value):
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
    dest = os.path.join(cwd or "/", dest)
    # Reason (review of dotfiles#62, round 3): realpath reads /proc/self as the hook's own process (OWN_PROCESS).
    if OWN_PROCESS.match(os.path.normpath(dest)):
        return None
    dest = os.path.realpath(dest)
    # Reason: "cd /missing; rm x" would run rm in the old directory; only trust a cd that will succeed.
    return dest if os.path.isdir(dest) else None


def command_word(words: list[str]) -> tuple[str, list[str], bool, bool]:
    """Skip wrappers, keywords, assignments, wrapper arguments and redirects; return (cmd, operands, via_xargs,
    saw_wrapper). cmd is UNREAD_COMMAND after a redirect word that is not plain, with the words after it as operands."""
    via_xargs = saw_wrapper = False
    # Reason (#62 review B4): one index, not a new list per skipped word, so a run of redirects stays linear.
    i = 0
    while i < len(words):
        if isinstance(words[i], UnreadRedirect):
            return UNREAD_COMMAND, words[i + 1:], via_xargs, saw_wrapper
        lead = words[i].lstrip("(")
        if redirect := REDIRECT_WORD.match(lead):
            i += 2 if redirect.end() == len(lead) else 1
            continue
        word = words[i].lstrip("({")
        if word and not (word in WRAPPERS or word in KEYWORDS or "=" in word
                         or word.startswith("-") or WRAPPER_ARG.match(word)):
            return os.path.basename(word), words[i + 1:], via_xargs, saw_wrapper
        via_xargs = via_xargs or word == "xargs"
        saw_wrapper = saw_wrapper or word in WRAPPERS
        i += 1
    return "", [], via_xargs, saw_wrapper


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


# Where a mkdir target stops being literal: an expansion, a glob, or a value this command may change (FORGOTTEN).
MKDIR_CUT = re.compile(r"[$`~{}()<>*?\[\]\x00]")


def check_mkdir(target: str) -> str | None:
    """Creating a directory cannot destroy data, so mkdir asks only when the target is known to land outside the roots.

    Reason (owner, review of dotfiles#62): a fully resolved target asks only when it is absolute and resolves outside
    CREATE_ROOTS. A target with an expansion the hook cannot resolve (an untrusted or forgotten name, `$( )`, `${ }`, a
    glob, a loop variable) is judged by the directory of the literal part before it: an absolute one outside
    CREATE_ROOTS asks, anything else passes, although the expansion may hold '..'. A relative literal part that climbs
    with '..' asks, since it is known to leave the working directory.
    """
    shown = target.replace(FORGOTTEN, "${?}")
    # Reason: a leading `~` or `~user` is a known home directory, not an unknown value (`~/x` is /home/vscode/x).
    if target.startswith("~"):
        target = os.path.expanduser(target)
    cut = MKDIR_CUT.search(target)
    literal = target if cut is None else os.path.dirname(target[:cut.start()])
    if not os.path.isabs(literal):
        if os.path.normpath(literal or ".").split("/")[0] == "..":
            return f"mkdir target '{shown}' climbs above the working directory with '..'"
        return None
    # Reason: "mkdir -p /home/vscode/wt" (the root itself) is harmless; only rm/rmdir must stay strictly below.
    if inside_roots(literal, CREATE_ROOTS) or (os.path.realpath(literal) in CREATE_ROOTS
                                              and not OWN_PROCESS.match(os.path.normpath(literal))):
        return None
    where = "is" if cut is None else "has a literal part"
    return f"mkdir target '{shown}' {where} outside {', '.join(CREATE_ROOTS)}"


# A brace list (`{a,b}`, also `{a,$x}`), innermost first; `${a,b}` is a parameter expansion. A `{` with a comma after
# it that BRACE_LIST could not split (a `${x}` or `{1..2}` in an alternative) is a list left whole.
BRACE_LIST = re.compile(r"(?<!\$)\{([^{}]*,[^{}]*)\}")
OPEN_BRACE = re.compile(r"(?<!\$)\{")
BRACE_MAX = 64


def check_mkdir_braces(target: str) -> str | None:
    """check_mkdir, and also for each word a brace list in target expands to (review of dotfiles#62, round 2): the
    literal part before a `{` hides an absolute alternative (`mkdir {/etc/a,/tmp/x}`). More than BRACE_MAX words, or a
    list that cannot be split, ask (round 3: bash expands braces before the `$` in an alternative)."""
    if reason := check_mkdir(target):
        return reason
    words, done = [target], 0
    while words:
        word = words.pop()
        if not (m := BRACE_LIST.search(word)):
            if (brace := OPEN_BRACE.search(word)) and "," in word[brace.end():]:
                return f"mkdir target '{target}' has a brace list that is not judged per word"
            if reason := check_mkdir(word):
                return reason
            done += 1
            continue
        alternatives = m.group(1).split(",")
        # Reason: each word on the stack expands to one word or more, so this is a lower bound of the words to come.
        if done + len(words) + len(alternatives) > BRACE_MAX:
            return f"mkdir target '{target}' expands to more than {BRACE_MAX} words"
        words += [word[:m.start()] + alt + word[m.end():] for alt in alternatives]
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
    if cmd == "mkdir":
        return check_mkdir_braces(target)
    if FORGOTTEN in target:
        return f"{cmd} target uses a variable whose value this command may change before it runs"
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
    if cmd == UNREAD_COMMAND:
        # Reason (#62 review round 2, B1): `$'rm'` and `r$'m'` reach here as `$rm` and `r$m`, as in the bare form.
        if names_command([word.replace("$", "") for word in operands], UNREAD_ASKS):
            return "a redirect before the command word is not read as bash reads it, and a guarded command follows"
        return None
    if cmd not in COMMANDS:
        # Reason: ANSI-C or locale quoting (`$'rm'`, `r$'m'`, `$"rm"`) reaches shlex as `$rm`; bash runs rm.
        if cmd.replace("$", "") in COMMANDS:
            return f"command word '{cmd}' may run {cmd.replace('$', '')}"
        # Reason: wrapper options that take a value ("timeout -s KILL rm", "env -u X rm") shift the command word;
        # if a guarded name still follows a wrapper, the parse is not certain, so ask.
        # Reason (dotfiles#55): `coproc NAME (rm ...)` puts the guarded name after a ( in the same word.
        if saw_wrapper and any(os.path.basename(w.lstrip("({")) in COMMANDS for w in words):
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
    texts = (command, unquote(command), dequote(command))
    # Reason: a subshell, pushd, popd, a sourced script or a wrapper option that changes directory moves the
    # directory in ways not tracked here.
    return bool(any(w.startswith("(") for words in parsed for w in words)
                or any(command_word(words)[0] in (".", "source", UNREAD_COMMAND) for words in parsed)
                or any(re.search(r"\b(pushd|popd)\b", t) or CHDIR_OPTION.search(t) for t in texts)
                # Reason: a cd on its own line can follow an operator, keyword, function or heredoc on an
                # earlier line, which the per-line check below cannot see.
                or "\n" in command.strip() and any(CD_WORD.search(t) for t in texts)
                or any(cd_untracked(t) for t in texts)
                # Reason: shlex keeps the $ of a $-quote (`c$'d'` gives `c$d`), so a cd split that way is
                # missed above; a `$cd` word may be a variable instead, so the directory is unknown either way.
                or any(w != "cd" and w.replace("$", "") == "cd" for w in (ws[0].lstrip("({") for ws in parsed)))


def link_reasons(names: set[str], symlinked: bool, moved: bool, linked: bool) -> tuple[list[str], bool]:
    """Ask reasons for a segment run after a symlink or a move earlier in the same command, and whether its target
    check can be skipped. names: the base names of the segment's words."""
    # Reason: a symlink made, or a path moved, earlier in the same command is not in place yet when realpath runs
    # (dotfiles#63 review B1: `mv d1 d2 && rm -rf d2/link/x` resolves d2/link inside the root).
    if names & {"rm", "rmdir", "mv"} and (moved or (symlinked or linked) and "mv" in names):
        # Reason: the target is still checked, so a relative target keeps its deny.
        return ["a path is moved earlier in the same command" if moved
                else "a symlink is created in the same command"], False
    if (symlinked or linked) and names & {"rm", "rmdir"}:
        # Reason (#59 review B2): a symlink from another part of the command (linked) adds the ask but still
        # checks the target, so a relative target in a data body keeps its deny.
        return ["a symlink is created in the same command"], symlinked
    return [], False


def segment_reasons(parsed: list[list[str]], ops: list[str], command: str, cwd: str | None,
                    fed: bool = False, linked: bool = False) -> list[str]:
    """Walk the segments in order, tracking literal assignments, cd and symlink creation; collect ask reasons.
    fed: a heredoc body fed to a shell is part of the text, so no variable is trusted (see strip_heredocs).
    linked: another part of the command, run by another shell, may create a symlink (see analyze)."""
    env: dict[str, str] = {}
    unknown = None if fed else unknown_names(parsed, command)
    scopes = assignment_scopes(parsed, ops)
    expiry: dict[str, int] = {}  # name -> index of the first segment where its recorded value no longer holds
    reasons = []
    # Reason (dotfiles#51): a function body runs later, with values and a directory not tracked here, and a case arm
    # runs by pattern with its command after the pattern word; from either on, every guarded command asks.
    deferred = None
    untracked = untracked_directory(parsed, command)
    symlinked = moved = False
    if untracked:
        cwd = None
    for k, words in enumerate(parsed):
        for name in [name for name, until in expiry.items() if until <= k]:
            env[name] = FORGOTTEN
            del expiry[name]
        # Reason: "D=/tmp/x; mkdir -p $D" is a common agent idiom; literal assignments are resolved, not guessed.
        if record_assignments(words, env, unknown, scopes[k] > k + 1):
            for word in words:
                name = ASSIGN.match(word).group(1)
                expiry.pop(name, None)
                if scopes[k] < len(parsed):
                    expiry[name] = scopes[k]
            continue
        if (deferred := deferred or deferral(words)) == FUNCTION_DEFINED:
            untracked, cwd = True, None
        # Reason: the usual check still runs, so a relative target keeps its deny.
        reasons += deferred_reasons(words, deferred)
        if words[0].lstrip("({") == "cd":
            cwd = None if untracked else track_cd([w.lstrip("({") for w in words], cwd)
            continue
        names = {os.path.basename(w) for w in words}
        if makes_symlink(words):
            symlinked = True
        else:
            found, skip = link_reasons(names, symlinked, moved, linked)
            reasons += found
            if skip:
                continue
        moved = moved or "mv" in names
        reason = outside_target(words, env, cwd)
        if reason:
            reasons.append(reason)
    return reasons


# Reason (#59 review N6): the walks below reach the same body or substitution more than once, at different depths,
# which made the time grow about 4 times per level of nesting. Each distinct check runs once per top-level call.
CHECKED: dict[tuple[str, str | None, bool, bool], list[str]] = {}


def analyze(command: str, cwd: str | None, depth: int = 0, trusted: bool = True, linked: bool = False) -> list[str]:
    """Collect ask and deny reasons for one command text; each command substitution in it is checked as a command of
    its own, with the working directory unknown. trusted: False when no variable may be trusted (a body this shell
    expands before another shell reads it); linked: another part of the command may create a symlink."""
    # Reason: quoting or a backslash can split the name (`r\m`, `m''v`) and bash still runs it, so the gate also
    # tests the command with quotes and backslashes removed.
    if not GUARDED.search("\n".join((command, unquote(command), unquote_joined(command)))):
        return []
    if depth == 0:
        CHECKED.clear()
    key = (command, cwd, trusted, linked)
    if key not in CHECKED:
        CHECKED[key] = check(command, cwd, depth, trusted, linked)
    return list(CHECKED[key])


UNREAD = "a quote, expansion, comment or heredoc could not be read as bash reads it; the command was not checked"
REWRITTEN = ("a heredoc with an unquoted delimiter is expanded by this shell before the other shell reads it, and a "
             "quote after a backslash or an expansion may then read differently; the body was not checked as it runs")
HERE_STRING = "a here-string may be fed to a shell, which runs it as commands; it is not checked here"
# Words that open or close a compound command where a command word stands; `(` and `)` are counted in any word.
OPEN_WORDS = {"if", "while", "until", "for", "select", "case", "{"}
CLOSE_WORD = re.compile(r"(?:done|fi|esac|\})(?![\w-])")


def nesting(words: list[str]) -> tuple[int, bool]:
    """The change in nesting over words (compound commands, subshells, `$( )`, `<( )`), and whether a word closes one.
    A `(` or `)` in quoted text counts too, which only makes the caller ask more."""
    depth, closes, lead = 0, False, True
    for word in words:
        bare = word.lstrip("(")
        step = word.count("(") - word.count(")")
        if lead and bare in OPEN_WORDS:
            step += 1
        if lead and CLOSE_WORD.match(word) or ")" in word:
            closes = True
            step -= bool(lead and CLOSE_WORD.match(word))
        depth += step
        lead = bare in OPEN_WORDS or bare in KEYWORDS or bare == "time"
    return depth, closes


# Reason (review of dotfiles#62, round 2): a here-string passes only where an allowlisted command receives it. A
# filter only prints what it reads; a `while read` loop body may also echo or printf. Each is named by its literal
# command word, which nothing in the command may redefine (HERE_STRING_BLOCKERS, REDEFINES). Reason (round 3): sed is
# not listed, since its script can run a command or write a file and may come from an expansion.
FILTERS = {"grep", "wc", "head", "tail", "sort", "uniq", "cut", "tr", "jq", "base64"}
LOOP_COMMANDS = FILTERS | {"echo", "printf", ":", "true", "false"}
# Commands that run, rename or copy what they are given, or redefine a command name or a name (`declare -n`): any of
# them in the command asks.
HERE_STRING_BLOCKERS = WRAPPERS | {"setsid", "tee", "dd", "alias", "hash", "enable", "flock", "chroot", "unshare",
                                   "nsenter", "ionice", "chrt", "taskset", "watch", "declare", "typeset", "local"}
# Names through which bash finds a command: PATH, and the hash table and aliases as arrays.
REDEFINES = re.compile(r"(?<!\w)(?:PATH|BASH_CMDS|BASH_ALIASES)(?!\w)")
# Redirects that leave standard output on the screen or drop it: removed before the receiver is checked.
KEPT_OUTPUT = re.compile(r"(?<![\w/&|>}])(?:[12]?>&[12]|&>>?\s*/dev/null|\d*>>?\s*/dev/null)(?=[\s;&|)]|$)")
# A reference to a name's value, which a filter, echo or printf prints as data: `$l`, `${l}`.
PLAIN_REF = re.compile(r"\$(?:\w+|\{\w+\})")


def here_string_fed(outside: str) -> bool:
    """Whether a here-string may reach something that runs it as commands; outside is the command with every heredoc
    body dropped, in which a shell, `.`, `source` or `eval` is named somewhere (fed_to_shell).

    Reason (owner, review of dotfiles#62 item 6): a shell named anywhere made every here-string ask, also one that
    only feeds `grep` (`grep x <<< "$s"; bash run.sh`). Reason (review of dotfiles#62, round 2): following the
    receiver's output (pipelines, compounds, files) kept missing shapes, so the receiver is now an allowlist (see
    safe_receiver), and anything that redefines or wraps a command, or a process substitution, asks. A command past
    SCAN_MAX, one that cannot be split, one with a backtick and one with a function or a case ask too.
    """
    if "<<<" not in outside:
        return False
    if len(unquote_joined(outside)) > SCAN_MAX:
        return True
    text = KEPT_OUTPUT.sub(" ", strip_comments(outside)[0])
    if "`" in text or re.search(r"[<>]\(", text) or any(c in RESERVED for c in text):
        return True
    if (split := segments(text)) is None:
        return True
    parsed, ops = split
    if any(deferral(words) or any(blocks_here_string(word) for word in words) for words in parsed):
        return True
    depth, opened = 0, []  # opened: the segment of each compound still open, innermost last
    for k, words in enumerate(parsed):
        at = next((i for i, word in enumerate(words) if "<<<" in word), None)
        if at is not None and not safe_receiver(parsed, ops, k, at, depth, opened):
            return True
        step = nesting(words)[0]
        opened = opened[:max(len(opened) + step, 0)] + [k] * step
        depth += step
    return False


def blocks_here_string(word: str) -> bool:
    """A word that wraps, redefines or copies a command (HERE_STRING_BLOCKERS), or names PATH, BASH_CMDS or
    BASH_ALIASES."""
    word = word.lstrip("({").replace("$", "")
    return os.path.basename(word) in HERE_STRING_BLOCKERS or bool(REDEFINES.search(word))


def safe_receiver(parsed: list[list[str]], ops: list[str], k: int, at: int, depth: int, opened: list[int]) -> bool:
    """Whether the here-string in segment k, word at, is received by a listed filter (`grep x <<< "$s"`) or closes a
    top-level `while read NAME; do ...; done` loop whose body runs only LOOP_COMMANDS, and whether what the receiver
    prints stays on the screen: no `>` in any of its words (a file, `>&3`, `1<>f`) and no pipe or `&` after it."""
    words = parsed[k]
    step, closes = nesting([*words[:at], words[at].split("<<<")[0]])
    if depth + step:
        return False
    if closes:
        if not (words[0] == "done" and depth == len(opened) == 1 and read_loop(parsed[opened[0]:k])):
            return False
        unit = range(opened[0], k + 1)
    elif not filter_only(words[:at] + words[at + 1 + words[at].endswith("<<<"):], FILTERS):
        return False
    else:
        unit = range(k, k + 1)
    return not any(">" in word for i in unit for word in parsed[i]) and all(
        operator_kind(ops[i]) in ("sep", "andor") for i in unit)


def read_loop(segs: list[list[str]]) -> bool:
    """Whether segs are `while [IFS=...] read [-r] [NAME...]` and a `do` body of LOOP_COMMANDS that names no shell.
    Reason: `read -d ''` would leave the whole here-string in NAME after the loop, so only -r is taken."""
    head, body = segs[0], segs[1:]
    rest = head[1:] if head[0] == "while" else []
    rest = rest[1:] if rest and rest[0].startswith("IFS=") else rest
    if not rest or rest[0] != "read" or not all(w == "-r" or w.isidentifier() for w in rest[1:]):
        return False
    if not body or body[0][0] != "do" or names_shell(" ".join(w for ws in body for w in ws)):
        return False
    return all(filter_only(ws[1:] if ws[0] == "do" else ws, LOOP_COMMANDS) for ws in body if ws != ["do"])


def filter_only(words: list[str], allowed: set[str]) -> bool:
    """Whether words are one allowed command whose arguments cannot run text, write a file or set a name: each one
    literal or a plain `$NAME` or `${NAME}`; sort and uniq with literal arguments only (no `$` or glob), sort without
    -o or a long option, uniq without an output file; printf with a literal format and without -v.

    Reason (review of dotfiles#62, round 3): `$( )`, a backtick, `$'..'`, a `${ }` operator and arithmetic run or
    re-read a value (`echo "${l@P}"`, `echo "$((l))"`), and an expansion or a glob can turn into an option."""
    if not words or words[0] not in allowed:
        return False
    args = words[1:]
    if any("`" in w or "$" in PLAIN_REF.sub("", w) for w in args):
        return False
    options = [w for w in args if w.startswith("-")]
    if words[0] in ("sort", "uniq") and any("$" in w or GLOB_ONLY.search(w) for w in args):
        return False
    if words[0] == "sort":
        return not any(w.startswith("--") or "o" in w for w in options)
    if words[0] == "uniq":
        return len(options) == len(args)
    if words[0] == "printf":
        return not any("v" in w for w in options) and not (args and "$" in args[0])
    return True


# A quote after a backslash, or after the end of a `$NAME`, `${ }`, `$( )` or backtick expansion.
QUOTE_AFTER_EXPANSION = re.compile(r"(?:\\|\$\w+|[})`])['\"]")


def check(command: str, cwd: str | None, depth: int, trusted: bool, linked: bool) -> list[str]:
    """For analyze(): the reasons for one command text, not memoised."""
    if depth > MAX_DEPTH:
        return ["command substitutions are nested too deeply to check"]
    # Reason: an unquoted heredoc delimiter (<<EOF) leaves $( ) and backticks in the body active; the body is data
    # otherwise, so only its substitutions are checked.
    docs, closed = heredocs(command)
    active_bodies = [command[start:end] for _, start, end, _, quoted in docs if not quoted]
    outside = strip_heredocs(command, docs, [])
    feeds = bool(docs or "<<<" in outside) and fed_to_shell(outside)
    fed = docs if feeds else []
    # Reason (#59 review B2): only a body with a shell on its heredoc's own line stays in the text (as before
    # dotfiles#57); a data body kept there let its quote pair with a later one and hide commands. Every fed body is
    # also checked on its own, and a symlink made anywhere in the command counts in every check, since the shells
    # share the file system.
    inline = [doc for doc in fed if names_shell(unquote(command[command.rfind("\n", 0, doc[0]) + 1:doc[0]]))]
    linked = linked or bool(fed) and any(makes_symlink(re.split(r"[\s;&|()<>{}`]+", text))
                                         for text in (unquote(command), unquote_joined(command)))
    # Reason (dotfiles#57 item 2): an inline body runs in another shell, so its assignments do not reach this one and
    # this shell's unexported values do not reach it; no variable is trusted in that walk.
    reasons = walk(strip_heredocs(command, docs, inline), cwd, depth, bool(inline) or not trusted, linked)
    if inline:
        # Reason (#57 review): an inline body's quotes can pair with quotes outside it and hide commands between
        # them, so the text is also walked with every body dropped.
        reasons += walk(outside, cwd, depth, not trusted, linked)
    for doc in fed:
        body = command[doc[1]:doc[2]]
        # Reason (#59 review N1): with an unquoted delimiter this shell expands the body's `$D` before the other
        # shell runs its `D=...`, so no assignment in it is trusted.
        body_reasons = analyze(body, None, depth + 1, doc[4], linked)
        # Reason (#59 review N2): this shell also turns `\\` into `\` and expands variables in such a body, so a
        # quote the hook reads may be an escaped one for the other shell, or the other way round.
        if not doc[4] and GUARDED.search(body + "\n" + unquote(body)) and QUOTE_AFTER_EXPANSION.search(body):
            body_reasons.append(REWRITTEN)
        # Reason (#59 review N7): a body without a shell on its own line may be data for another program, so a deny
        # found in it asks instead (the text it names may not be a command at all).
        reasons += body_reasons if doc in inline else [str(r) for r in body_reasons]
    if feeds and here_string_fed(outside):
        reasons.append(HERE_STRING)
    if not closed:
        reasons.append(UNREAD)
    for body in active_bodies:
        reasons += substitution_reasons(body, True, depth)
    return reasons


def walk(command: str, cwd: str | None, depth: int, fed: bool, linked: bool = False) -> list[str]:
    """Collect ask and deny reasons for a command text whose heredoc bodies are dropped or kept; fed: no variable is
    trusted; linked: another part of the command may create a symlink."""
    command, comment_unsure = strip_comments(command)
    # Reason: shlex splits "2>&1" on '&' into a fake operator and operand; fd duplications and /dev/null
    # redirects never name a target, so remove them before lexing.
    command = FD_REDIRECT.sub(" ", command)
    if any(c in RESERVED for c in command):
        # Reason: a stand-in already in the input cannot be told from a protected operator, so the command is not
        # split at all: a guarded name anywhere in it denies (rm, rmdir, mv) or asks (mkdir).
        reason = "command contains a reserved character (U+E000 to U+E006); remove it"
        return [Deny(reason) if re.search(r"\b(rm|rmdir|mv)\b", unquote(command) + "\n" + dequote(command))
                else reason]
    if (split := segments(command)) is None:
        # Reason: a guarded name can hide behind any prefix (`timeout 30`, `if true; then`, `{`) in text shlex
        # cannot split, so an unparseable command that names one always asks.
        reasons = ["command could not be parsed"]
    else:
        reasons = segment_reasons(*split, command, cwd, fed, linked)
    if comment_unsure:
        reasons.append(UNREAD)
    return reasons + substitution_reasons(command, False, depth)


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


def decide(reason: str) -> None:
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "deny" if isinstance(reason, Deny) else "ask",
        "permissionDecisionReason": f"rm-guard: {reason}",
    }}))


def main() -> None:
    # Reason (dotfiles#55): an exception would exit 1, which Claude Code treats as a non-blocking error unless the
    # hook entry sets "onFailure": "block". Asking here keeps the hook fail-closed without that setting.
    try:
        data = json.load(sys.stdin)
        command = data.get("tool_input", {}).get("command", "")
        if not isinstance(command, str):
            raise TypeError("tool_input.command is not a string")
        reason = first(analyze(command, usable_dir(data.get("cwd"))))
    except Exception as error:
        traceback.print_exc()
        reason = f"internal error ({type(error).__name__}); the command was not checked"
    if reason:
        decide(reason)


if __name__ == "__main__":
    main()
