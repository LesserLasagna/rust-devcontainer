#!/usr/bin/env python3
"""Check tracked shell scripts for pipelines into quiet grep under pipefail.

Under ``set -o pipefail``, ``producer | grep -q pattern`` (or ``--quiet`` /
``--silent``) exits early as soon as ``grep`` matches, which can send SIGPIPE
(exit 141) to ``producer`` when its output exceeds a pipe buffer or writes
after ``grep`` closes stdin. Capture output into a variable and feed ``grep``
via a here-string (``grep -q ... <<<"$out"``) or use a pure-shell check instead.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

SHEBANG_RE = re.compile(r"^#!\s*/(?:usr/bin/env\s+(?:-S\s+)?|(?:usr/)?bin/)(?:ba)?sh(?:\s|$)")
ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")

# grep options that consume the following argument (or trailing chars in a short bundle).
GREP_SHORT_ARG_OPTS = frozenset({"e", "f", "m", "A", "B", "C", "D", "d"})
GREP_LONG_ARG_OPTS = frozenset({
    "--regexp",
    "--file",
    "--max-count",
    "--after-context",
    "--before-context",
    "--context",
    "--devices",
    "--directories",
    "--label",
    "--exclude",
    "--include",
    "--exclude-from",
    "--exclude-dir",
    "--binary-files",
})


def is_shell_script(path: Path) -> bool:
    name = path.name
    if name.endswith((".sh", ".sh.jinja", ".bash", ".bash.jinja")):
        return True
    try:
        with path.open("rb") as fh:
            first_line = fh.readline(256)
    except OSError:
        return False
    if b"\x00" in first_line:
        return False
    return bool(SHEBANG_RE.match(first_line.decode("utf-8", errors="ignore")))


def discover_shell_files(root: Path) -> list[Path]:
    paths: list[Path] = []
    if (root / ".git").exists():
        proc = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z"],
            capture_output=True,
            check=True,
        )
        for raw in proc.stdout.split(b"\x00"):
            if not raw:
                continue
            rel = raw.decode("utf-8", errors="surrogateescape")
            candidate = root / rel
            if candidate.is_file() and not candidate.is_symlink() and is_shell_script(candidate):
                paths.append(candidate)
    else:
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = sorted(d for d in dirnames if d not in {".git", "__pycache__"})
            for fname in sorted(filenames):
                candidate = Path(dirpath) / fname
                if candidate.is_file() and not candidate.is_symlink() and is_shell_script(candidate):
                    paths.append(candidate)
    return sorted(paths)


def _read_heredoc_delim(text: str, pos: int) -> tuple[str, int, int]:
    """Read a heredoc delimiter word starting at pos; return (delim, new_pos, newlines)."""
    n = len(text)
    while pos < n and text[pos] in " \t":
        pos += 1
    delim_chars: list[str] = []
    newlines = 0
    while pos < n:
        ch = text[pos]
        if ch in " \t\n\r;&|()<>":
            break
        if ch == "'":
            pos += 1
            while pos < n and text[pos] != "'":
                if text[pos] == "\n":
                    newlines += 1
                delim_chars.append(text[pos])
                pos += 1
            if pos < n:
                pos += 1
        elif ch == '"':
            pos += 1
            while pos < n and text[pos] != '"':
                if text[pos] == "\\" and pos + 1 < n and text[pos + 1] in '"\\$`\n':
                    if text[pos + 1] == "\n":
                        newlines += 1
                        pos += 2
                        continue
                    pos += 1
                if text[pos] == "\n":
                    newlines += 1
                delim_chars.append(text[pos])
                pos += 1
            if pos < n:
                pos += 1
        elif ch == "\\" and pos + 1 < n:
            if text[pos + 1] == "\n":
                newlines += 1
                pos += 2
                continue
            delim_chars.append(text[pos + 1])
            pos += 2
        else:
            delim_chars.append(ch)
            pos += 1
    return "".join(delim_chars), pos, newlines


def tokenize_shell(text: str) -> list[tuple[int, str, str]]:
    """Tokenize shell source into (line_no, kind, value) tuples.

    Kinds:
      - ``WORD``: command/argument word (outer quotes stripped only where trivial;
        kept sufficient for command/flag inspection)
      - ``PIPE``: ``|`` or ``|&``
      - ``GROUP_OPEN``: ``(`` or ``{``
      - ``SEP``: command separator (``;``, ``&&``, ``||``, ``&``, ``\\n``, ``)``, ``}``)

    Comments, single/double-quoted string bodies, and heredoc bodies are skipped
    except for ``$(...)`` command substitutions inside double quotes.
    """
    tokens: list[tuple[int, str, str]] = []
    n = len(text)
    i = 0
    line = 1
    word_chars: list[str] = []
    word_line = 1
    pending_heredocs: list[tuple[str, bool]] = []
    mode_stack: list[str] = []  # "DQ", "CMD_SUB", "PAREN", "CASE"

    def flush_word() -> None:
        if word_chars:
            word = "".join(word_chars)
            prev_kind = tokens[-1][1] if tokens else "SEP"
            tokens.append((word_line, "WORD", word))
            word_chars.clear()
            if (not mode_stack or mode_stack[-1] != "DQ") and word == "case" and prev_kind in {"SEP", "PIPE", "GROUP_OPEN"}:
                mode_stack.append("CASE")
            elif mode_stack and mode_stack[-1] == "CASE" and word == "esac":
                mode_stack.pop()

    def consume_heredocs() -> None:
        nonlocal i, line
        while pending_heredocs and i < n:
            delim, strip_tabs = pending_heredocs.pop(0)
            while i < n:
                nl = text.find("\n", i)
                if nl == -1:
                    raw_line = text[i:]
                    i = n
                else:
                    raw_line = text[i:nl]
                    i = nl + 1
                    line += 1
                candidate = raw_line.rstrip("\r")
                if strip_tabs:
                    candidate = candidate.lstrip("\t")
                if candidate == delim:
                    break

    def consume_backslash() -> None:
        nonlocal i, line, word_line
        nxt = text[i + 1]
        if nxt == "\n":
            i += 2
            line += 1
            return
        if not word_chars:
            word_line = line
        word_chars.append(nxt)
        i += 2

    def consume_arith(prefix: str) -> None:
        nonlocal i, line, word_line
        if not word_chars:
            word_line = line
        word_chars.append(prefix)
        i += len(prefix)
        # Track balanced single parens inside (( ... )) / $(( ... )) so
        # nested grouping like (( (1 << 4) + 1 )) never misparses << as heredoc.
        depth = 2
        while i < n and depth > 0:
            c = text[i]
            if c == "\\" and i + 1 < n:
                if text[i + 1] == "\n":
                    line += 1
                word_chars.append(c)
                word_chars.append(text[i + 1])
                i += 2
                continue
            if c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
            elif c == "\n":
                line += 1
            word_chars.append(c)
            i += 1

    def consume_dollar_paren() -> None:
        nonlocal i
        if i + 2 < n and text[i + 2] == "(":
            consume_arith("$((")
            return
        flush_word()
        tokens.append((line, "SEP", "$("))
        mode_stack.append("CMD_SUB")
        i += 2

    while i < n:
        mode = mode_stack[-1] if mode_stack else None

        if mode == "DQ":
            ch = text[i]
            if ch == "\\" and i + 1 < n:
                consume_backslash()
                continue
            if ch == '"':
                mode_stack.pop()
                i += 1
                continue
            if ch == "$" and i + 1 < n and text[i + 1] == "(":
                consume_dollar_paren()
                continue
            if not word_chars:
                word_line = line
            if ch == "\n":
                line += 1
            word_chars.append(ch)
            i += 1
            continue

        ch = text[i]

        # Backslash line continuation or escape
        if ch == "\\" and i + 1 < n:
            consume_backslash()
            continue

        # Whitespace
        if ch in " \t\r":
            flush_word()
            i += 1
            continue

        # Newline — POSIX consumes pending heredocs at the next unquoted newline,
        # including inside $(...) command substitutions.
        if ch == "\n":
            flush_word()
            tokens.append((line, "SEP", "\n"))
            i += 1
            line += 1
            if pending_heredocs:
                consume_heredocs()
            continue

        # Comment at start of a word
        if ch == "#" and not word_chars:
            nl = text.find("\n", i)
            i = n if nl == -1 else nl
            continue

        # ANSI-C quoted string $'...' (supports \' and \\ escapes)
        if ch == "$" and i + 1 < n and text[i + 1] == "'":
            if not word_chars:
                word_line = line
            i += 2
            while i < n and text[i] != "'":
                if text[i] == "\\" and i + 1 < n:
                    if text[i + 1] == "\n":
                        line += 1
                    word_chars.append(text[i + 1])
                    i += 2
                    continue
                if text[i] == "\n":
                    line += 1
                word_chars.append(text[i])
                i += 1
            if i < n:
                i += 1
            continue

        # Single-quoted string
        if ch == "'":
            if not word_chars:
                word_line = line
            i += 1
            while i < n and text[i] != "'":
                if text[i] == "\n":
                    line += 1
                word_chars.append(text[i])
                i += 1
            if i < n:
                i += 1
            continue

        # Double-quoted string
        if ch == '"':
            if not word_chars:
                word_line = line
            mode_stack.append("DQ")
            i += 1
            continue

        # Command substitution $(...) or arithmetic $((...))
        if ch == "$" and i + 1 < n and text[i + 1] == "(":
            consume_dollar_paren()
            continue

        # Parameter expansion ${...} — keep intact so | inside ${x//a|b/c} is not a pipe
        if ch == "$" and i + 1 < n and text[i + 1] == "{":
            if not word_chars:
                word_line = line
            word_chars.append("${")
            i += 2
            depth = 1
            while i < n and depth > 0:
                c = text[i]
                if c == "\\" and i + 1 < n:
                    if text[i + 1] == "\n":
                        line += 1
                        i += 2
                        continue
                    word_chars.append(c)
                    word_chars.append(text[i + 1])
                    i += 2
                    continue
                if c == "{":
                    depth += 1
                elif c == "}":
                    depth -= 1
                elif c == "\n":
                    line += 1
                word_chars.append(c)
                i += 1
            continue

        # Heredoc << / <<- vs here-string <<<
        if ch == "<" and i + 1 < n and text[i + 1] == "<":
            flush_word()
            if i + 2 < n and text[i + 2] == "<":
                i += 3
                continue
            i += 2
            strip_tabs = False
            if i < n and text[i] == "-":
                strip_tabs = True
                i += 1
            delim, i, nl_count = _read_heredoc_delim(text, i)
            line += nl_count
            if delim:
                pending_heredocs.append((delim, strip_tabs))
            continue

        # Operators: ||, |&, |, &&, &, ;, (, ), {, }
        if ch == "|":
            flush_word()
            if i + 1 < n and text[i + 1] == "|":
                tokens.append((line, "SEP", "||"))
                i += 2
            elif i + 1 < n and text[i + 1] == "&":
                tokens.append((line, "PIPE", "|&"))
                i += 2
            else:
                tokens.append((line, "PIPE", "|"))
                i += 1
            continue

        if ch == "&":
            flush_word()
            if i + 1 < n and text[i + 1] == "&":
                tokens.append((line, "SEP", "&&"))
                i += 2
            else:
                # Could be redirection >& or &> — treat solo & as separator
                tokens.append((line, "SEP", "&"))
                i += 1
            continue

        if ch == ";":
            flush_word()
            tokens.append((line, "SEP", ";"))
            i += 1
            continue

        if ch == "(":
            if not word_chars and i + 1 < n and text[i + 1] == "(":
                consume_arith("((")
                flush_word()
                continue
            flush_word()
            tokens.append((line, "GROUP_OPEN", "("))
            if mode_stack:
                mode_stack.append("PAREN")
            i += 1
            continue

        if ch == ")":
            flush_word()
            tokens.append((line, "SEP", ")"))
            if mode_stack and mode_stack[-1] in {"PAREN", "CMD_SUB"}:
                mode_stack.pop()
            i += 1
            continue

        if ch == "{" and not word_chars and (i + 1 == n or text[i + 1] in " \t\n;"):
            tokens.append((line, "GROUP_OPEN", "{"))
            i += 1
            continue

        if ch == "}" and not word_chars and (i + 1 == n or text[i + 1] in " \t\n;&|)"):
            tokens.append((line, "SEP", "}"))
            i += 1
            continue

        # Plain word character
        if not word_chars:
            word_line = line
        word_chars.append(ch)
        i += 1

    flush_word()
    return tokens


def segment_commands(tokens: list[tuple[int, str, str]]) -> list[tuple[int, bool, list[str]]]:
    """Group tokens into commands: (start_line, after_pipe, words)."""
    commands: list[tuple[int, bool, list[str]]] = []
    cur_words: list[str] = []
    cur_line = 0
    cur_after_pipe = False
    next_after_pipe = False

    def flush_cmd() -> None:
        nonlocal cur_line, cur_after_pipe
        if cur_words:
            commands.append((cur_line, cur_after_pipe, list(cur_words)))
            cur_words.clear()
        cur_line = 0
        cur_after_pipe = False

    for line_no, kind, val in tokens:
        if kind == "WORD":
            if not cur_words:
                cur_line = line_no
                cur_after_pipe = next_after_pipe
                next_after_pipe = False
            cur_words.append(val)
        elif kind == "PIPE":
            flush_cmd()
            next_after_pipe = True
        elif kind == "GROUP_OPEN":
            flush_cmd()
            # Preserve next_after_pipe so `cmd | (grep -q x)` and `cmd | { grep -q x; }` are checked
        elif kind == "SEP":
            if val == "\n" and not cur_words and next_after_pipe:
                # Multiline pipeline: `cmd |\n  grep -q pattern`
                continue
            flush_cmd()
            next_after_pipe = False

    flush_cmd()
    return commands


def _strip_command_wrappers(words: list[str]) -> list[str]:
    """Drop leading keywords/env assignments/wrappers to reach the invoked command."""
    idx = 0
    n = len(words)
    while idx < n:
        w = words[idx]
        if w in {"!", "if", "elif", "then", "else", "do", "while", "until"}:
            idx += 1
            continue
        if ENV_ASSIGN_RE.match(w):
            idx += 1
            continue
        if w == "command":
            idx += 1
            while idx < n and words[idx] in {"-p", "-v", "-V", "--"}:
                tok = words[idx]
                idx += 1
                if tok == "--":
                    break
            continue
        if w == "time":
            idx += 1
            while idx < n and words[idx] in {"-p", "--"}:
                tok = words[idx]
                idx += 1
                if tok == "--":
                    break
            continue
        if w == "env":
            idx += 1
            while idx < n:
                tok = words[idx]
                if tok == "--":
                    idx += 1
                    break
                if tok in {"-i", "-0", "--ignore-environment", "--null"}:
                    idx += 1
                    continue
                if tok in {"-u", "--unset", "-C", "--chdir"} and idx + 1 < n:
                    idx += 2
                    continue
                if tok.startswith(("--unset=", "--chdir=")) or ENV_ASSIGN_RE.match(tok):
                    idx += 1
                    continue
                break
            continue
        break
    return words[idx:]


def enables_pipefail(commands: list[tuple[int, bool, list[str]]]) -> bool:
    for _, _, raw_words in commands:
        words = _strip_command_wrappers(raw_words)
        if not words or words[0] != "set":
            continue
        i = 1
        while i < len(words):
            arg = words[i]
            if arg == "--":
                break
            if arg == "-opipefail":
                return True
            if arg.startswith("-") and not arg.startswith("--") and "o" in arg[1:]:
                pos_o = arg.index("o", 1)
                if pos_o == len(arg) - 1:
                    if i + 1 < len(words) and words[i + 1] == "pipefail":
                        return True
                    i += 2
                    continue
                if arg[pos_o + 1 :] == "pipefail":
                    return True
            i += 1
    return False


def is_quiet_grep(raw_words: list[str]) -> bool:
    words = _strip_command_wrappers(raw_words)
    if not words:
        return False
    cmd = os.path.basename(words[0])
    if cmd not in {"grep", "egrep", "fgrep"}:
        return False

    i = 1
    while i < len(words):
        arg = words[i]
        if arg == "--":
            return False
        if arg in {"--quiet", "--silent"}:
            return True
        if arg.startswith("--"):
            opt_name = arg.split("=", 1)[0]
            if "=" not in arg and opt_name in GREP_LONG_ARG_OPTS:
                i += 2
                continue
            i += 1
            continue
        if arg.startswith("-") and len(arg) > 1:
            chars = arg[1:]
            j = 0
            while j < len(chars):
                ch = chars[j]
                if ch == "q":
                    return True
                if ch in GREP_SHORT_ARG_OPTS:
                    if j == len(chars) - 1:
                        i += 1
                    break
                j += 1
            i += 1
            continue
        # Positional argument (pattern or file); GNU grep allows flags after positional args.
        i += 1
    return False


def scan_file(path: Path, root: Path) -> list[str]:
    rel = path.relative_to(root).as_posix()
    try:
        text = path.read_text(encoding="utf-8")
    except UnicodeDecodeError as exc:
        return [f"{rel}:1: file is not valid UTF-8 and could not be scanned ({exc})"]
    tokens = tokenize_shell(text)
    commands = segment_commands(tokens)
    if not enables_pipefail(commands):
        return []

    errors: list[str] = []
    for line_no, after_pipe, words in commands:
        if after_pipe and is_quiet_grep(words):
            preview = " ".join(words[:5])
            if len(words) > 5:
                preview += " ..."
            errors.append(
                f"{rel}:{line_no}: pipeline into '{preview}' under pipefail can trigger "
                "SIGPIPE (exit 141); capture output or use a here-string (<<<) instead"
            )
    return errors


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Check shell scripts for pipe-to-grep-q patterns under set -o pipefail."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=ROOT,
        help="Repository root to inspect (default: script parent directory).",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    root = args.root.resolve()
    files = discover_shell_files(root)
    errors: list[str] = []
    for path in files:
        errors.extend(scan_file(path, root))

    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        return 1

    print(
        f"shell-patterns check OK: {len(files)} shell script(s) scanned, "
        "0 pipefail|grep-q violation(s)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
