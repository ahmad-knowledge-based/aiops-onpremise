"""Tool: query_logs — raw LogsQL passthrough."""

from __future__ import annotations

import json
from typing import Union

from langchain_core.tools import tool

from ._client import VictoriaLogsError, fetch_logs


def _coerce_int(value: Union[int, str, None], default: int) -> int:
    """Accept ints OR numeric strings — some LLM providers (Groq's Llama
    models) emit integer tool args as quoted strings, which a strict
    `int`-only schema rejects at the API boundary."""
    if value is None:
        return default
    if isinstance(value, int):
        return value
    try:
        return int(str(value).strip())
    except (ValueError, TypeError):
        return default


@tool
def query_logs(
    query: str,
    start_iso: str,
    end_iso: str,
    limit: Union[int, str] = 100,
) -> str:
    """Run a raw LogsQL query against VictoriaLogs and return matching log entries.

    Use this when the user asks something specific that the higher-level tools
    (get_error_summary, get_log_timeline, correlate_logs) can't express.

    Args:
        query: A LogsQL expression. Examples:
               - host:"app01" AND log_level:"ERROR"
               - source_type:"nginx" AND domain:"api.example.com"
               - _msg:"timeout"
               Do NOT include _time filters here — pass time via start_iso/end_iso.
        start_iso: Inclusive UTC ISO-8601 timestamp, e.g. "2026-05-15T10:00:00Z".
        end_iso:   Exclusive UTC ISO-8601 timestamp.
        limit:     Max log lines to return (1-1000). Send as a number, e.g. 100.

    Returns:
        JSON string: {"count": int, "logs": [...]}.
        Each log entry has _time, _msg, host, source_type, app_name, domain,
        log_level, log_stream.
    """
    limit_int = _coerce_int(limit, default=100)
    capped = min(max(limit_int, 1), 1000)
    try:
        logs = fetch_logs(query=query, start_iso=start_iso, end_iso=end_iso, limit=capped)
    except VictoriaLogsError as e:
        return json.dumps({"error": str(e)})
    return json.dumps({"count": len(logs), "logs": logs}, default=str)
