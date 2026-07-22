"""Render the agent's system prompt from a Jinja template + stack.yaml.

Flow:
    stack.yaml ──► load_inventory() ──► Jinja render ──► prompt string

Operators edit stack.yaml; this module produces the rendered prompt at
agent startup. No code change needed when the deployment inventory changes.
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import Any

import yaml
from jinja2 import Environment, FileSystemLoader

PROMPTS_DIR = Path(__file__).parent
DEFAULT_STACK_PATH = Path(os.getenv("STACK_INVENTORY_PATH", "/app/stack.yaml"))
DEFAULT_TEMPLATE = "system_prompt.j2"


def load_inventory(path: Path = DEFAULT_STACK_PATH) -> dict[str, Any]:
    with path.open(encoding="utf-8") as f:
        return yaml.safe_load(f) or {}


def render_system_prompt(
    template_name: str = DEFAULT_TEMPLATE,
    inventory_path: Path = DEFAULT_STACK_PATH,
) -> str:
    inventory = load_inventory(inventory_path)
    source_types = sorted({
        svc.get("type", "unknown")
        for host in inventory.get("hosts", [])
        for svc in host.get("services", [])
    })
    env = Environment(
        loader=FileSystemLoader(PROMPTS_DIR),
        trim_blocks=True,
        lstrip_blocks=True,
        keep_trailing_newline=True,
    )
    template = env.get_template(template_name)
    return template.render(
        deployment_name=inventory.get("deployment_name", "unnamed"),
        hosts=inventory.get("hosts", []),
        source_types=source_types,
    )


if __name__ == "__main__":
    # Quick check: `python -m agent.prompts.render` prints the rendered prompt.
    print(render_system_prompt())
