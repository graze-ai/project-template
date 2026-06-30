#!/usr/bin/env python3
"""PreToolUse hook: deny bare ``python``/``pip``/``pytest`` invocations.

This project standardises on ``uv`` (see CLAUDE.md). The hook intercepts
Bash tool calls and replaces them with a deny + a hint at the right uv
equivalent. The command is split into top-level segments so a bare binary
anywhere in a chain (``ls && pytest``) is still caught; each segment is then
classified by its *leading* command word, so ``uv run python`` passes.

Splitting is quote-aware: separators (``;``, ``&``, ``|``, newlines) inside
single- or double-quoted strings do not start a new segment. This matters
for remote commands — ``ssh host 'a; python b'`` is a single ``ssh`` segment,
not a local ``python`` call — and segments whose leading command is ``ssh``
are exempt entirely, since their payload runs on the remote host where this
project's uv convention does not apply.
"""

import json
import sys
from typing import Any

# Leading commands that run their arguments on a remote host, outside this
# project's environment — uv enforcement does not apply to their payload.
REMOTE_COMMANDS = frozenset({"ssh"})

# Quote characters that suppress segment splitting until they are closed.
_QUOTES = ("'", '"')

# Characters that separate top-level command segments (single ``&``/``|``
# cover ``&&``/``||`` too — the empty piece between them classifies to None).
_SEPARATORS = ";&|\n"

# Leading command word → uv hint, for binaries with no sub-command nuance.
# ``pip`` is handled separately because its first argument selects the hint.
_SIMPLE_HINTS = {"python": "uv run python", "python3": "uv run python", "pytest": "uv run pytest"}

# ``pip``/``pip3`` first argument → the more actionable uv hint; anything else
# (``list``, ``show``, ``freeze``, …) falls back to the generic ``uv pip``.
_PIP_SUBCOMMAND_HINTS = {"install": "uv add", "uninstall": "uv remove"}


def split_segments(command: str) -> list[str]:
    """Split a command into top-level segments, respecting shell quoting.

    Separators (``;``, ``&``, ``|``, newline) split the command, but only when
    they appear outside single- or double-quoted strings. Quote tracking is
    deliberately simple — it does not model backslash escapes or ``$()`` —
    which is enough to classify the leading command of each segment.
    """
    segments: list[str] = []
    current: list[str] = []
    quote: str | None = None
    for ch in command:
        if quote is not None:
            current.append(ch)
            if ch == quote:
                quote = None
        elif ch in _QUOTES:
            quote = ch
            current.append(ch)
        elif ch in _SEPARATORS:
            segments.append("".join(current))
            current = []
        else:
            current.append(ch)
    segments.append("".join(current))
    return segments


def classify_segment(segment: str) -> str | None:
    """Return the uv hint for a single segment, or None if it is allowed.

    Only the leading command word is classified, so ``uv run python`` passes
    (leading word ``uv``) and an ``ssh`` segment is exempt because its
    arguments execute remotely. ``pip install``/``pip uninstall`` get the
    more actionable ``uv add``/``uv remove`` hint before the generic
    ``uv pip``.
    """
    tokens = segment.split()
    if not tokens:
        return None
    head = tokens[0]
    if head in REMOTE_COMMANDS:
        return None
    if head in ("pip", "pip3"):
        sub = tokens[1] if len(tokens) > 1 else ""
        return _PIP_SUBCOMMAND_HINTS.get(sub, "uv pip")
    return _SIMPLE_HINTS.get(head)


def evaluate(command: str) -> str | None:
    """Return the uv replacement hint if the command should be denied, else None."""
    for segment in split_segments(command):
        hint = classify_segment(segment)
        if hint is not None:
            return hint
    return None


def build_deny_decision(hint: str, command: str) -> dict[str, Any]:
    """Build the PreToolUse JSON payload that denies the tool call."""
    return {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": f"Use `{hint}` instead. Blocked: {command}",
        }
    }


def main() -> int:
    """Read the Bash tool_use payload from stdin and emit a decision on stdout."""
    raw = sys.stdin.read()
    if not raw.strip():
        return 0
    try:
        payload = json.loads(raw)
    except json.JSONDecodeError:
        return 0

    command = (payload.get("tool_input") or {}).get("command") or ""
    hint = evaluate(command)
    if hint is not None:
        json.dump(build_deny_decision(hint, command), sys.stdout)
        sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
