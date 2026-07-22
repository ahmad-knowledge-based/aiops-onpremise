"""LangChain tools exposing VictoriaLogs to the agent.

All tools are READ-ONLY. None of them may modify state on any host.
"""

from .correlate import correlate_logs
from .error_summary import get_error_summary
from .log_timeline import get_log_timeline
from .query_logs import query_logs

__all__ = [
    "query_logs",
    "get_error_summary",
    "get_log_timeline",
    "correlate_logs",
]
