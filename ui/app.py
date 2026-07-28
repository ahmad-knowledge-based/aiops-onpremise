"""Streamlit ChatOps UI for the AIOps agent.

Run with:
    streamlit run ui/app.py
"""

from __future__ import annotations

import os
from datetime import UTC, datetime, timedelta

import httpx
import streamlit as st
from dotenv import load_dotenv
from langchain_core.messages import AIMessage, BaseMessage, HumanMessage

from agent.agent import build_agent
from agent.memory import memory_window
from agent.ui_context import build_ui_context
from agent.vision import build_input_messages, process_image, supports_vision

load_dotenv()

VICTORIALOGS_URL = os.getenv("VICTORIALOGS_URL", "http://victorialogs:9428")
HEALTH_TIMEOUT_SEC = float(os.getenv("VICTORIALOGS_HEALTH_TIMEOUT_SEC", "2"))

st.set_page_config(
    page_title="AIOps ChatOps",
    page_icon="🔍",
    layout="wide",
)


# ── Cached resources ──────────────────────────────────────────────────────


@st.cache_resource(show_spinner="Loading agent…")
def get_agent():
    """Build the LangChain AgentExecutor once per session.

    Streamlit caches the result; if construction fails (missing API key,
    bad provider name, stack.yaml not found), the exception bubbles up and
    is shown in the UI — fix the env and refresh.
    """
    return build_agent()


@st.cache_data(ttl=10, show_spinner=False)
def check_victorialogs_health() -> tuple[str, str]:
    """Return (status, detail) for the VictoriaLogs endpoint."""
    try:
        resp = httpx.get(f"{VICTORIALOGS_URL}/health", timeout=HEALTH_TIMEOUT_SEC)
        if resp.status_code == 200:
            return ("ok", VICTORIALOGS_URL)
        return ("degraded", f"HTTP {resp.status_code} from {VICTORIALOGS_URL}")
    except httpx.ConnectError as e:
        return ("down", f"Cannot connect to {VICTORIALOGS_URL} — {e}")
    except httpx.TimeoutException:
        return ("down", f"Timeout ({HEALTH_TIMEOUT_SEC}s) on {VICTORIALOGS_URL}")
    except Exception as e:  # noqa: BLE001 — surface anything weird in the UI
        return ("down", f"{type(e).__name__}: {e}")


# ── Helpers ───────────────────────────────────────────────────────────────


def session_messages_to_langchain(messages: list[dict]) -> list[BaseMessage]:
    """Convert st.session_state.messages into LangChain message objects.

    Trims to the configured sliding window (memory_window() turns).
    """
    window_turns = memory_window()
    sliced = messages[-(window_turns * 2):]
    out: list[BaseMessage] = []
    for m in sliced:
        cls = HumanMessage if m["role"] == "user" else AIMessage
        out.append(cls(content=m["content"]))
    return out


# ── Sidebar ───────────────────────────────────────────────────────────────


with st.sidebar:
    st.title("🔍 AIOps")
    st.caption("Read-only log investigation")

    st.subheader("Time Range")
    now_utc = datetime.now(UTC)
    start_dt = st.date_input("Start", value=(now_utc - timedelta(hours=1)).date())
    end_dt = st.date_input("End", value=now_utc.date())

    st.subheader("Filters")
    source_type = st.selectbox(
        "Source",
        ["all", "pm2", "nginx", "php-fpm", "systemd", "python"],
    )
    target = st.text_input("App / Domain (optional)", "")

    st.divider()

    st.subheader("Backend Status")
    status, detail = check_victorialogs_health()
    if status == "ok":
        st.success(f"VictoriaLogs reachable\n\n`{detail}`")
    elif status == "degraded":
        st.warning(f"VictoriaLogs degraded\n\n{detail}")
    else:
        st.error(f"VictoriaLogs unreachable\n\n{detail}")
    st.caption("Cached 10s — refresh page to re-check.")

    if st.button("Clear chat history"):
        st.session_state.messages = []
        st.rerun()


# ── Main: chat ────────────────────────────────────────────────────────────


st.title("AIOps Investigator")

if "messages" not in st.session_state:
    st.session_state.messages = []

# Load the agent up-front so any construction error surfaces immediately
# (missing API key, etc.) rather than after the user types their first message.
agent_load_error: str | None = None
try:
    agent = get_agent()
except Exception as e:  # noqa: BLE001
    agent = None
    agent_load_error = f"{type(e).__name__}: {e}"

if agent_load_error:
    hint = "Restart this container after fixing the cause below."
    err_lower = agent_load_error.lower()
    if "stack.yaml" in err_lower or "filenotfounderror" in err_lower:
        hint = (
            "`stack.yaml` was not found at `STACK_INVENTORY_PATH` "
            f"(currently `{os.getenv('STACK_INVENTORY_PATH', '/app/stack.yaml')}`).\n\n"
            "**Dokploy users:** Advanced → Mounts → File Mount should have "
            "**Mount Path** = `/app/stack.yaml` (container destination) and "
            "**File Path** = `stack.yaml` (host-side filename)."
        )
    elif "groq_api_key" in err_lower or "gemini_api_key" in err_lower or "api key" in err_lower:
        hint = (
            "Set `GROQ_API_KEY` or `GEMINI_API_KEY` in the environment "
            "(Dokploy: Environment tab) and redeploy."
        )
    st.error(
        "⚠️ **Agent failed to initialize**\n\n"
        f"```\n{agent_load_error}\n```\n\n"
        f"{hint}"
    )

# Replay existing conversation
for msg in st.session_state.messages:
    with st.chat_message(msg["role"]):
        st.markdown(msg["content"])
        # Attached images are kept in-session only (never persisted) so the
        # transcript re-renders what the user attached.
        for img in msg.get("images", []):
            st.image(img, width=280)

user_input = st.chat_input(
    "Ask about your infrastructure logs…",
    accept_file="multiple",
    file_type=["png", "jpg", "jpeg", "webp"],
    disabled=agent is None,
)
if user_input:
    prompt_text = (user_input.text or "").strip()
    uploaded = user_input.files or []

    # Sanitize each upload in memory: Pillow re-encode strips EXIF and caps
    # size. display_bytes render in the transcript; data_urls go to the LLM.
    # NOTHING is written to disk or object storage — ephemeral by design.
    display_images: list[bytes] = []
    data_urls: list[str] = []
    upload_errors: list[str] = []
    for f in uploaded:
        try:
            disp, url = process_image(f.read())
            display_images.append(disp)
            data_urls.append(url)
        except ValueError as e:  # ImageTooLargeError / NotAnImageError
            upload_errors.append(f"`{f.name}`: {e}")

    # Gate: a text-only model must not be handed image blocks. Keep the
    # images in the transcript for the human, but don't send them.
    vision_note: str | None = None
    if data_urls and not supports_vision():
        vision_note = (
            "⚠️ The current model can't read images — answering from text "
            "only. Set `LLM_PROVIDER=gemini` (or `LLM_SUPPORTS_VISION=true` "
            "for a vision-capable model) to analyze attachments."
        )
        data_urls = []

    st.session_state.messages.append(
        {
            "role": "user",
            "content": prompt_text or "_(image attached)_",
            "images": display_images,
        }
    )
    with st.chat_message("user"):
        st.markdown(prompt_text or "_(image attached)_")
        for img in display_images:
            st.image(img, width=280)

    with st.chat_message("assistant"):
        for err in upload_errors:
            st.warning(f"Skipped attachment — {err}")
        if vision_note:
            st.info(vision_note)
        with st.spinner("Investigating…"):
            try:
                # Exclude the just-added current turn from the history we pass.
                # History is text-only (session_messages_to_langchain ignores
                # `images`), so prior screenshots aren't resent — the current
                # turn is the only one carrying image data.
                history = session_messages_to_langchain(
                    st.session_state.messages[:-1]
                )
                # Prepend sidebar state + real current time. Only the bare
                # question is stored/displayed, so stale UI contexts never
                # accumulate in the memory window — each turn carries the
                # sidebar's state as of that turn.
                ui_context = build_ui_context(
                    start_dt, end_dt, source_type, target
                )
                question = prompt_text or (
                    "The user attached an image with no text. Describe what it "
                    "shows and investigate any errors or anomalies in it."
                )
                input_messages = build_input_messages(
                    f"{ui_context}\n\n{question}", data_urls
                )
                result = agent.invoke(
                    {"input": input_messages, "chat_history": history}
                )
                response = result.get("output", "_(no output from agent)_")
            except Exception as e:  # noqa: BLE001
                response = (
                    f"⚠️ **Agent error**\n\n"
                    f"```\n{type(e).__name__}: {e}\n```\n\n"
                    "Check the container logs for details."
                )
        st.markdown(response)
        st.session_state.messages.append({"role": "assistant", "content": response})
