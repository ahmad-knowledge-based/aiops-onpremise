"""Shared HTTP client for VictoriaLogs.

All tools route through `fetch_logs()` so retry, timeout, and JSONL parsing
live in one place.
"""

from __future__ import annotations

import json
import os
from typing import Any

import httpx

VICTORIALOGS_URL = os.getenv("VICTORIALOGS_URL", "http://victorialogs:9428")
QUERY_PATH = os.getenv("VICTORIALOGS_QUERY_PATH", "/select/logsql/query")
DEFAULT_TIMEOUT = float(os.getenv("AGENT_REQUEST_TIMEOUT_SEC", "30"))
DEFAULT_LIMIT = int(os.getenv("AGENT_MAX_LOG_RESULTS", "500"))


class VictoriaLogsError(RuntimeError):
    """Raised when VictoriaLogs returns a non-200 response or a network error."""


def fetch_logs(
    query: str,
    start_iso: str,
    end_iso: str,
    limit: int | None = None,
) -> list[dict[str, Any]]:
    """Execute a LogsQL query and return parsed JSONL results.

    VictoriaLogs returns one JSON object per line. Malformed lines are skipped.
    """
    limit = min(limit or DEFAULT_LIMIT, 5000)
    params = {
        "query": query,
        "start": start_iso,
        "end": end_iso,
        "limit": str(limit),
    }
    try:
        resp = httpx.get(
            f"{VICTORIALOGS_URL}{QUERY_PATH}",
            params=params,
            timeout=DEFAULT_TIMEOUT,
        )
    except httpx.HTTPError as e:
        raise VictoriaLogsError(f"network error: {type(e).__name__}: {e}") from e

    if resp.status_code != 200:
        raise VictoriaLogsError(
            f"HTTP {resp.status_code} from VictoriaLogs: {resp.text[:300]}"
        )

    logs: list[dict[str, Any]] = []
    for line in resp.text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            logs.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    return logs
