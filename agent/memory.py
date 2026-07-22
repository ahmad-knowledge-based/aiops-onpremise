"""Conversation memory configuration.

We do NOT use LangChain's `ConversationBufferWindowMemory` class:
- It's deprecated in LangChain 0.3+ (LangGraph is the new pattern).
- Streamlit already owns the conversation state via `st.session_state`.
- Passing `chat_history` directly to `agent.invoke(...)` is the modern idiom.

The UI builds a list of `HumanMessage`/`AIMessage` from session state and
passes it to the agent. This module just exposes the configured window size
so all consumers agree on how many turns to keep.
"""

from __future__ import annotations

import os


def memory_window() -> int:
    """Return the sliding-window size, in conversation turns."""
    return int(os.getenv("AGENT_MEMORY_WINDOW", "10"))
