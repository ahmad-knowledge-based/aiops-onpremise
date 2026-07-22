"""Tool: correlate_logs — cross-source search by identifier."""

from __future__ import annotations

import json

from langchain_core.tools import tool

from ._client import VictoriaLogsError, fetch_logs
from ._time import parse_time_range


@tool
def correlate_logs(identifier: str, time_window: str = "10m") -> str:
    """Find logs from ANY source that contain the given identifier.

    Useful for tracing a single request/IP/error across multiple services —
    e.g., linking an Nginx access entry to the backend stack trace it triggered.

    Args:
        identifier: A request_id, IP address, user ID, error message fragment,
                    URL path, or any other free-text token to search for.
        time_window: Lookback window. One of: 5m, 15m, 30m, 1h, 6h, 12h, 24h.

    Returns:
        JSON with up to 200 matching log entries from all sources, sorted by time.
    """
    try:
        start, end = parse_time_range(time_window)
    except ValueError as e:
        return json.dumps({"error": str(e)})

    escaped = identifier.replace('"', '\\"')
    query = f'_msg:"{escaped}"'

    try:
        logs = fetch_logs(query=query, start_iso=start, end_iso=end, limit=200)
    except VictoriaLogsError as e:
        return json.dumps({"error": str(e)})

    logs.sort(key=lambda log: str(log.get("_time", "")))
    return json.dumps(
        {
            "identifier": identifier,
            "time_window": time_window,
            "count": len(logs),
            "logs": logs,
        },
        default=str,
    )
