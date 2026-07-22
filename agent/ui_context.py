"""Render the Streamlit sidebar state into the context preamble that is
prepended to each user message before the agent sees it.

Extracted from ui/app.py on purpose: both the live UI and the test suite
(scripts/test-llm-tools.py) MUST build this block identically — a test that
asserted against a divergent copy of the format would be worthless. This
module deliberately imports nothing from streamlit so it stays importable
from a plain Python process (the UI can't be imported standalone — it runs
sidebar `st.*` calls at module load).

Injecting the real current time here is what stops the LLM from guessing
"now" from its training data; the sidebar filters become soft defaults that
the system prompt tells the model how to apply (explicit question wins).
"""

from __future__ import annotations

from datetime import UTC, date, datetime


def build_ui_context(
    start_d: date,
    end_d: date,
    source: str,
    target_filter: str,
    now: datetime | None = None,
) -> str:
    """Build the ``[UI context]`` preamble.

    Args:
        start_d, end_d: sidebar date-range selection (dates, no time).
        source:         sidebar source filter ("all" means no filter).
        target_filter:  sidebar app/domain text box (may be empty).
        now:            override for the current time — production leaves
                        this None (real ``datetime.now(UTC)``); the test
                        suite passes a fixed instant so time-reasoning
                        assertions are deterministic.
    """
    now_dt = now or datetime.now(UTC)
    now_iso = now_dt.strftime("%Y-%m-%dT%H:%M:%SZ")
    # date_input gives dates only — expand to full-day ISO bounds so a
    # same-day selection isn't a zero-length window.
    start_iso = f"{start_d.isoformat()}T00:00:00Z"
    end_iso = f"{end_d.isoformat()}T23:59:59Z"
    source_line = source if source != "all" else "(none — all sources)"
    target_line = (target_filter or "").strip() or "(none)"
    return (
        "[UI context — sidebar defaults; ignore when the question "
        "specifies its own scope]\n"
        f"Current UTC time: {now_iso}\n"
        f"Selected time range: {start_iso} -> {end_iso}\n"
        f"Source filter: {source_line}\n"
        f"App/Domain filter: {target_line}"
    )
