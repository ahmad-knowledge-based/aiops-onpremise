"""Time-range parsing for tool arguments.

LLMs pass human ranges like "1h" or "24h" — convert to ISO timestamps
suitable for VictoriaLogs query params.
"""

from __future__ import annotations

from datetime import UTC, datetime, timedelta

RANGE_MAP: dict[str, timedelta] = {
    "5m": timedelta(minutes=5),
    "15m": timedelta(minutes=15),
    "30m": timedelta(minutes=30),
    "1h": timedelta(hours=1),
    "6h": timedelta(hours=6),
    "12h": timedelta(hours=12),
    "24h": timedelta(hours=24),
    "7d": timedelta(days=7),
}

BUCKET_DELTAS: dict[str, timedelta] = {
    "1m": timedelta(minutes=1),
    "5m": timedelta(minutes=5),
    "15m": timedelta(minutes=15),
    "1h": timedelta(hours=1),
}


def _iso(dt: datetime) -> str:
    return dt.isoformat().replace("+00:00", "Z")


def parse_time_range(time_range: str) -> tuple[str, str]:
    """Return (start_iso, end_iso) for a window ending NOW."""
    delta = RANGE_MAP.get(time_range)
    if delta is None:
        raise ValueError(
            f"Unknown time_range {time_range!r}. Use one of: "
            f"{', '.join(RANGE_MAP)}"
        )
    end = datetime.now(UTC)
    return _iso(end - delta), _iso(end)


def parse_bucket(bucket: str) -> timedelta:
    delta = BUCKET_DELTAS.get(bucket)
    if delta is None:
        raise ValueError(
            f"Unknown bucket {bucket!r}. Use one of: {', '.join(BUCKET_DELTAS)}"
        )
    return delta
