"""Tool: get_error_summary — health-check aggregation for one app or domain."""

from __future__ import annotations

import json
from collections import Counter

from langchain_core.tools import tool

from ._client import VictoriaLogsError, fetch_logs
from ._time import parse_time_range


@tool
def get_error_summary(target: str, time_range: str = "1h") -> str:
    """Aggregate log counts by level for ONE app or domain over a recent window.

    Use this for a quick "is this service healthy?" check.

    Args:
        target:     An app_name (e.g. "payment-service") or domain (e.g.
                    "api.example.com"). The tool searches both fields.
        time_range: Lookback window. One of: 5m, 15m, 30m, 1h, 6h, 12h, 24h, 7d.

    Returns:
        JSON string with:
          - total:         total log count in the window
          - by_level:      {ERROR: int, WARN: int, INFO: int, DEBUG: int, ...}
          - top_messages:  up to 5 most-frequent ERROR/WARN messages with counts
    """
    try:
        start, end = parse_time_range(time_range)
    except ValueError as e:
        return json.dumps({"error": str(e)})

    # OR query — match on either app_name or domain
    escaped = target.replace('"', '\\"')
    query = f'(app_name:"{escaped}" OR domain:"{escaped}")'

    try:
        logs = fetch_logs(query=query, start_iso=start, end_iso=end, limit=2000)
    except VictoriaLogsError as e:
        return json.dumps({"error": str(e)})

    by_level = Counter(str(log.get("log_level", "-")) for log in logs)
    top_msgs = Counter(
        str(log.get("_msg") or "")[:200]
        for log in logs
        if str(log.get("log_level")) in {"ERROR", "WARN"}
    )

    return json.dumps(
        {
            "target": target,
            "time_range": time_range,
            "total": len(logs),
            "by_level": dict(by_level),
            "top_messages": [
                {"msg": msg, "count": count} for msg, count in top_msgs.most_common(5)
            ],
        },
        default=str,
    )
