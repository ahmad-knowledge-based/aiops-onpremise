"""Tool: get_log_timeline — bucketed log counts for spike detection."""

from __future__ import annotations

import json
from collections import Counter
from datetime import datetime

from langchain_core.tools import tool

from ._client import VictoriaLogsError, fetch_logs
from ._time import parse_bucket, parse_time_range


@tool
def get_log_timeline(target: str, time_range: str = "1h", bucket: str = "5m") -> str:
    """Compute log volume per time bucket for ONE app or domain.

    Use this when the user asks "did errors spike?", "when did it start?",
    "what's the trend?", etc.

    Args:
        target:     app_name or domain (searched in both fields).
        time_range: Lookback window. One of: 5m, 15m, 30m, 1h, 6h, 12h, 24h, 7d.
        bucket:     Bucket width. One of: 1m, 5m, 15m, 1h.

    Returns:
        JSON with a sorted timeline:
          [{"bucket": iso_ts, "total": int, "errors": int}, ...]
        where `errors` counts ERROR + WARN levels.
    """
    try:
        start, end = parse_time_range(time_range)
        delta = parse_bucket(bucket)
    except ValueError as e:
        return json.dumps({"error": str(e)})

    escaped = target.replace('"', '\\"')
    query = f'(app_name:"{escaped}" OR domain:"{escaped}")'

    try:
        logs = fetch_logs(query=query, start_iso=start, end_iso=end, limit=5000)
    except VictoriaLogsError as e:
        return json.dumps({"error": str(e)})

    bucket_secs = int(delta.total_seconds())
    total = Counter()
    errors = Counter()

    for log in logs:
        ts = log.get("_time")
        if not ts:
            continue
        try:
            dt = datetime.fromisoformat(str(ts).replace("Z", "+00:00"))
        except ValueError:
            continue
        floored = int(dt.timestamp()) // bucket_secs * bucket_secs
        key = datetime.fromtimestamp(floored, tz=dt.tzinfo).isoformat().replace(
            "+00:00", "Z"
        )
        total[key] += 1
        if str(log.get("log_level")) in {"ERROR", "WARN"}:
            errors[key] += 1

    timeline = [
        {"bucket": k, "total": total[k], "errors": errors[k]}
        for k in sorted(total)
    ]
    return json.dumps(
        {"target": target, "time_range": time_range, "bucket": bucket, "timeline": timeline},
        default=str,
    )
