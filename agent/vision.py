"""Ephemeral image support for the ChatOps agent.

Images attached in the Streamlit UI are re-encoded IN MEMORY, sent to the
LLM as inline base64 for that single turn, and then discarded. Nothing here
writes to disk or object storage — this keeps the platform's read-only
doctrine intact (the agent and UI never persist anything). Prior turns'
images are not resent (see ui/app.py history handling), which also keeps the
token cost bounded.

Two concerns live here:
  1. Sanitizing an upload into a safe, small inline payload (process_image).
  2. Whether the configured LLM can even read images (supports_vision) — a
     text-only model must not be handed image blocks it will choke on.
"""

from __future__ import annotations

import base64
import io
import os

from langchain_core.messages import BaseMessage, HumanMessage

# Long-edge cap in px. Vision models downscale internally anyway; capping
# here keeps the base64 payload — and the token bill — sane.
_MAX_EDGE = 1568
_JPEG_QUALITY = 85

# Hard cap on the RAW upload we'll even attempt to decode.
MAX_UPLOAD_BYTES = 8 * 1024 * 1024  # 8 MB


class ImageTooLargeError(ValueError):
    """Raised when the raw upload exceeds MAX_UPLOAD_BYTES."""


class NotAnImageError(ValueError):
    """Raised when the bytes can't be decoded as an image."""


def process_image(raw: bytes) -> tuple[bytes, str]:
    """Validate + re-encode an uploaded image entirely in memory.

    Returns ``(display_bytes, data_url)``:
      - ``display_bytes``: sanitized JPEG bytes for ``st.image()``.
      - ``data_url``: ``data:image/jpeg;base64,...`` for the LLM content block.

    Re-encoding through Pillow (build a fresh RGB image, re-save) strips EXIF
    and any other metadata and neutralizes malformed-file payloads — we never
    hand the raw upload to anything. Raises ImageTooLargeError / NotAnImageError.
    """
    if len(raw) > MAX_UPLOAD_BYTES:
        raise ImageTooLargeError(
            f"Image is {len(raw) // 1024} KiB; limit is "
            f"{MAX_UPLOAD_BYTES // 1024} KiB."
        )

    from PIL import Image, UnidentifiedImageError  # lazy import

    try:
        img = Image.open(io.BytesIO(raw))
        img.load()
    except (UnidentifiedImageError, OSError) as e:
        raise NotAnImageError("File is not a decodable image.") from e

    # Flatten any alpha onto white and drop to RGB (JPEG has no alpha). Doing
    # this via a fresh canvas means no source metadata survives.
    if img.mode in ("RGBA", "LA", "P"):
        rgba = img.convert("RGBA")
        bg = Image.new("RGBA", rgba.size, (255, 255, 255, 255))
        img = Image.alpha_composite(bg, rgba).convert("RGB")
    else:
        img = img.convert("RGB")

    img.thumbnail((_MAX_EDGE, _MAX_EDGE))  # in-place, preserves aspect ratio

    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=_JPEG_QUALITY)
    clean = buf.getvalue()
    b64 = base64.b64encode(clean).decode("ascii")
    return clean, f"data:image/jpeg;base64,{b64}"


def supports_vision() -> bool:
    """Best-effort: can the configured LLM accept image input?

    Auto-detection can't cover everything — 9router routes to whatever combo
    is set, and Groq has both text-only and vision Llama models. Set
    ``LLM_SUPPORTS_VISION=true|false`` to force the answer when you know better.
    """
    override = os.getenv("LLM_SUPPORTS_VISION")
    if override is not None:
        return override.strip().lower() in ("1", "true", "yes", "on")

    provider = os.getenv("LLM_PROVIDER", "groq").lower()
    if provider == "gemini":
        return True  # gemini-2.5-* are multimodal
    if provider in ("9router", "openai-compatible"):
        return True  # depends on the combo; QA (test-llm-tools.py) verifies
    if provider == "groq":
        model = os.getenv("GROQ_MODEL", "").lower()
        # Llama-4 (scout/maverick) and explicit *vision* models read images;
        # the default llama-3.3-70b does not.
        return any(k in model for k in ("vision", "llama-4", "scout", "maverick"))
    return False


def build_input_messages(text: str, image_data_urls: list[str]) -> list[BaseMessage]:
    """Build the human turn for the agent.

    With no images this returns a plain-string-content HumanMessage — byte-for
    -byte the same turn the text-only path always produced. With images it
    returns a multimodal content-block list (text first, then each image).
    """
    if not image_data_urls:
        return [HumanMessage(content=text)]
    blocks: list[dict] = [{"type": "text", "text": text}]
    for url in image_data_urls:
        blocks.append({"type": "image_url", "image_url": {"url": url}})
    return [HumanMessage(content=blocks)]
