"""LangChain AgentExecutor wiring for the AIOps assistant.

Pipeline:
    stack.yaml ─► system prompt (Jinja)
                          │
                          ▼
    user input ──► LLM ◄── 4 tools (read-only VictoriaLogs queries)
                    │
                    ▼
              tool calls + reasoning ──► RCA response
"""

from __future__ import annotations

import os

from dotenv import load_dotenv
from langchain.agents import AgentExecutor, create_tool_calling_agent
from langchain_core.prompts import ChatPromptTemplate, MessagesPlaceholder

from agent.prompts.render import render_system_prompt
from agent.tools import (
    correlate_logs,
    get_error_summary,
    get_log_timeline,
    query_logs,
)

load_dotenv()

TOOLS = [query_logs, get_error_summary, get_log_timeline, correlate_logs]


def _build_llm():
    """Construct the chat model from env vars. Imports the provider lazily
    so installing only one of (groq, gemini) is enough."""
    provider = os.getenv("LLM_PROVIDER", "groq").lower()
    temperature = float(os.getenv("LLM_TEMPERATURE", "0.1"))

    if provider == "groq":
        from langchain_groq import ChatGroq

        api_key = os.getenv("GROQ_API_KEY")
        if not api_key:
            raise RuntimeError(
                "GROQ_API_KEY is not set. Get a free key at "
                "https://console.groq.com/keys and put it in .env."
            )
        return ChatGroq(
            model=os.getenv("GROQ_MODEL", "llama-3.3-70b-versatile"),
            api_key=api_key,
            temperature=temperature,
        )

    if provider == "gemini":
        from langchain_google_genai import ChatGoogleGenerativeAI

        api_key = os.getenv("GEMINI_API_KEY")
        if not api_key:
            raise RuntimeError(
                "GEMINI_API_KEY is not set. Get a free key at "
                "https://aistudio.google.com/app/apikey and put it in .env."
            )
        return ChatGoogleGenerativeAI(
            # gemini-1.5-* models were deprecated; v1beta now returns 404.
            # Default to a stable GA model. Override via GEMINI_MODEL.
            model=os.getenv("GEMINI_MODEL", "gemini-2.5-flash"),
            google_api_key=api_key,
            temperature=temperature,
        )

    if provider in ("9router", "openai-compatible"):
        # Any OpenAI-compatible gateway. Primary use case: a self-hosted
        # 9router instance (https://github.com/decolua/9router) that
        # cascades across providers (subscription → cheap → free) so the
        # agent survives free-tier rate limits without code changes.
        from langchain_openai import ChatOpenAI

        base_url = os.getenv("OPENAI_COMPAT_BASE_URL")
        api_key = os.getenv("OPENAI_COMPAT_API_KEY")
        model = os.getenv("OPENAI_COMPAT_MODEL")
        if not (base_url and api_key and model):
            raise RuntimeError(
                "LLM_PROVIDER=9router requires OPENAI_COMPAT_BASE_URL "
                "(e.g. http://host.docker.internal:20128/v1), "
                "OPENAI_COMPAT_API_KEY and OPENAI_COMPAT_MODEL (a model/"
                "combo name from the 9router dashboard). No defaults on "
                "purpose: the model choice encodes which third-party "
                "providers may see log data — fail loudly instead of "
                "silently routing to a provider nobody approved."
            )
        return ChatOpenAI(
            model=model,
            base_url=base_url,
            api_key=api_key,
            temperature=temperature,
        )

    raise ValueError(
        f"Unsupported LLM_PROVIDER={provider!r}. "
        "Use 'groq', 'gemini', or '9router' (openai-compatible gateway)."
    )


def load_system_prompt() -> str:
    """Render the system prompt from stack.yaml + system_prompt.j2."""
    return render_system_prompt()


def build_agent() -> AgentExecutor:
    """Construct and return the LangChain AgentExecutor."""
    llm = _build_llm()
    prompt = ChatPromptTemplate.from_messages(
        [
            ("system", load_system_prompt()),
            MessagesPlaceholder("chat_history", optional=True),
            # `input` is a MessagesPlaceholder (not ("human", "{input}")) so a
            # turn can carry multimodal content — a HumanMessage whose content
            # is a [text, image_url, ...] block list. The UI builds this via
            # agent.vision.build_input_messages(); text-only turns pass a
            # single plain-string HumanMessage, identical to the old behavior.
            MessagesPlaceholder("input"),
            MessagesPlaceholder("agent_scratchpad"),
        ]
    )

    agent = create_tool_calling_agent(llm, TOOLS, prompt)

    return AgentExecutor(
        agent=agent,
        tools=TOOLS,
        verbose=os.getenv("AGENT_VERBOSE", "false").lower() == "true",
        handle_parsing_errors=True,
        max_iterations=int(os.getenv("AGENT_MAX_ITERATIONS", "8")),
        return_intermediate_steps=False,
    )


if __name__ == "__main__":
    print(load_system_prompt())
