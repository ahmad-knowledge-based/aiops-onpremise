# ──────────────────────────────────────────────────────────────────────────
# Streamlit ChatOps UI + LangChain Agent
# Single-stage slim build — kept under 512 MB to meet container memory cap.
# ──────────────────────────────────────────────────────────────────────────
FROM python:3.13-slim
# NOTE: Pinned to 3.13 because LangChain 0.3.x + Pydantic do not yet
# tolerate Python 3.14's PEP 749 deferred-annotation changes
# (fails with "'function' object is not subscriptable" in pydantic).
# Revisit when langchain + pydantic ship 3.14 support.

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PYTHONPATH=/app

WORKDIR /app

# curl is needed for the Streamlit healthcheck used by docker-compose
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl \
 && rm -rf /var/lib/apt/lists/*

# Install Python deps first so they cache across code-only rebuilds
COPY requirements.txt .
RUN pip install -r requirements.txt

# Application code (read-only)
COPY agent/ ./agent/
COPY ui/ ./ui/

# Bake the stack inventory into the image as /app/stack.yaml.
# We commit stack.example.yaml in the repo and rename-on-copy here so that
# the agent always finds STACK_INVENTORY_PATH (default /app/stack.yaml)
# without needing a runtime mount — required for Dokploy versions whose
# File Mount UI doesn't expose a Mount Path field (e.g. 0.27.0).
COPY stack.example.yaml /app/stack.yaml

EXPOSE 8501

# Container-internal healthcheck (host mapping enforces loopback binding)
HEALTHCHECK --interval=30s --timeout=5s --retries=3 \
  CMD curl -fsS http://localhost:8501/_stcore/health || exit 1

CMD ["streamlit", "run", "ui/app.py", \
     "--server.port=8501", \
     "--server.address=0.0.0.0", \
     "--server.headless=true", \
     "--browser.gatherUsageStats=false"]
