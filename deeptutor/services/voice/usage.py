"""Privacy-safe usage accounting for provider-backed speech calls."""

from __future__ import annotations

from collections.abc import Mapping
import logging
import math
import time
from typing import Any
import uuid

from deeptutor.services.llm.usage_frame import usage_breakdown

logger = logging.getLogger(__name__)


def payload_text_chars(payload: Mapping[str, Any]) -> int:
    """Count message text for estimates without retaining the text itself."""
    total = 0
    for message in payload.get("messages", []) or []:
        content = message.get("content") if isinstance(message, Mapping) else None
        if isinstance(content, str):
            total += len(content)
        elif isinstance(content, list):
            for part in content:
                if isinstance(part, Mapping) and isinstance(part.get("text"), str):
                    total += len(part["text"])
    return total


def response_text_chars(payload: Mapping[str, Any]) -> int:
    """Count response text for estimates without retaining the text itself."""
    total = 0
    choices = payload.get("choices")
    if not isinstance(choices, list):
        return total
    for choice in choices:
        if not isinstance(choice, Mapping):
            continue
        message = choice.get("message") or choice.get("delta") or {}
        if not isinstance(message, Mapping):
            continue
        content = message.get("content")
        if isinstance(content, str):
            total += len(content)
        elif isinstance(content, list):
            for part in content:
                if isinstance(part, Mapping) and isinstance(part.get("text"), str):
                    total += len(part["text"])
    return total


def _estimated_tokens(chars: int) -> int:
    return int(math.ceil(max(0, chars) / 3.5)) if chars else 0


def record_voice_usage(
    *,
    service: str,
    provider: str,
    model: str,
    payload: Mapping[str, Any],
    response: Mapping[str, Any] | None = None,
    started_at: float | None = None,
    duration_seconds: float | None = None,
    status: str = "completed",
) -> dict[str, Any]:
    """Record one successful speech call without retaining audio or text.

    Provider-reported usage wins. If the endpoint omits usage, the call is
    still counted and token totals use a coarse text estimate so the usage
    page remains useful for audio models.
    """
    usage = usage_breakdown((response or {}).get("usage"))
    estimated = not bool(usage)
    if estimated:
        prompt_tokens = _estimated_tokens(payload_text_chars(payload))
        completion_tokens = _estimated_tokens(response_text_chars(response or {}))
        usage = {
            "prompt_tokens": prompt_tokens,
            "completion_tokens": completion_tokens,
            "total_tokens": prompt_tokens + completion_tokens,
        }
    now = time.time()
    started = started_at if started_at is not None else now
    duration = duration_seconds if duration_seconds is not None else max(0.0, now - started)
    record = {
        "call_id": uuid.uuid4().hex,
        "model": model,
        "provider": provider,
        "status": status,
        "estimated": estimated,
        **usage,
        "duration_seconds": duration,
    }
    try:
        from deeptutor.services.llm.usage_ledger import ledger_path, record_call

        record_call(
            ledger_path(),
            record,
            started_at=started,
            source=f"voice:{service}",
        )
    except Exception:
        logger.exception("Unable to persist voice usage")
    return record


__all__ = ["record_voice_usage"]
