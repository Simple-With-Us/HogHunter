#!/usr/bin/env python3
"""Fail if AGENTS.md is large enough for Muse to truncate it for subagents.

Measured on Muse 1.4.25 (2026-12-11, OPS-1180) with
`muse exec --provider echo --trust-workspace` probes: the warning's
"produced N bytes" is this file's rendered bytes plus a fixed 15,691-byte
subagent preamble that shares the 65,536-byte startup budget, so the file's
rendered size must stay at or under 49,845 bytes.  Rendering HTML-escapes
&, <, >, " and ' (for example `<` counts as four bytes, `&lt;`), which the
estimate below reproduces with Python's html.escape.  The estimate runs
slightly over the measured count, which is the safe direction; if the
warning ever reappears while this check passes, re-measure the fixed
overhead with the echo probe and update FIXED_OVERHEAD_BYTES.

Usage: python3 scripts/check-agents-size.py [path/to/AGENTS.md]
"""

import html
import sys
from pathlib import Path

STARTUP_LIMIT_BYTES = 65_536
FIXED_OVERHEAD_BYTES = 15_691
RENDERED_BUDGET_BYTES = STARTUP_LIMIT_BYTES - FIXED_OVERHEAD_BYTES  # 49,845


def rendered_size(path: Path) -> tuple[int, int]:
    text = path.read_text(encoding="utf-8")
    return len(text.encode("utf-8")), len(html.escape(text, quote=True).encode("utf-8"))


def main(argv: list[str]) -> int:
    if len(argv) > 2:
        print(__doc__)
        return 2
    path = Path(argv[1]) if len(argv) == 2 else Path(__file__).resolve().parent.parent / "AGENTS.md"
    raw, rendered = rendered_size(path)
    produced = rendered + FIXED_OVERHEAD_BYTES
    print(
        f"{path}: {raw} raw bytes, about {rendered} rendered bytes, "
        f"about {produced} produced bytes (limit {STARTUP_LIMIT_BYTES})"
    )
    if produced > STARTUP_LIMIT_BYTES:
        print(
            f"error: over the limit by about {produced - STARTUP_LIMIT_BYTES} bytes; "
            "Muse will truncate this file for subagents.  Move mechanism, history "
            "and rationale to docs/agent-notes-detail.md and keep only the rule and a "
            "pointer in AGENTS.md."
        )
        return 1
    print(f"ok: about {STARTUP_LIMIT_BYTES - produced} bytes of headroom")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
