"""Shared transport and codecs for MiMo chat-based audio requests."""

from __future__ import annotations

import base64
import binascii
from collections.abc import AsyncIterator
import json
import time
from typing import Any, Protocol

import httpx

from deeptutor.services.voice.base import (
    VoiceProviderError,
    VoiceProviderHTTPError,
    build_auth_headers,
)
from deeptutor.services.voice.usage import record_voice_usage

MIMO_MAX_BASE64_CHARS = 10 * 1024 * 1024


class MiMoAudioConfig(Protocol):
    model: str
    provider_name: str
    base_url: str
    api_key: str
    auth_style: str
    extra_headers: dict[str, str]
    request_timeout: int


def chat_completions_url(base_url: str) -> str:
    base = (base_url or "").strip().rstrip("/")
    if not base:
        raise VoiceProviderError("No endpoint URL configured for MiMo audio.")
    if base.endswith("/chat/completions"):
        return base
    return f"{base}/chat/completions"


def audio_data_url(*, data: bytes, mime_type: str) -> str:
    encoded = base64.b64encode(data).decode("ascii")
    if len(encoded) > MIMO_MAX_BASE64_CHARS:
        raise VoiceProviderError(
            "MiMo audio input exceeds the 10 MB Base64 limit. Use a shorter recording."
        )
    return f"data:{mime_type};base64,{encoded}"


def decode_audio_data(value: object) -> bytes:
    if not isinstance(value, str) or not value:
        raise VoiceProviderError("MiMo returned malformed audio data.")
    try:
        audio = base64.b64decode(value, validate=True)
    except (ValueError, binascii.Error) as exc:
        raise VoiceProviderError("MiMo returned invalid Base64 audio.") from exc
    if not audio:
        raise VoiceProviderError("MiMo returned empty audio.")
    return audio


def extract_chat_text(payload: dict[str, Any]) -> str:
    try:
        content = payload["choices"][0]["message"]["content"]
    except (KeyError, IndexError, TypeError) as exc:
        raise VoiceProviderError("MiMo returned no transcription text.") from exc
    if isinstance(content, str):
        text = content.strip()
    elif isinstance(content, list):
        parts = []
        for item in content:
            if isinstance(item, dict) and isinstance(item.get("text"), str):
                parts.append(item["text"])
        text = "".join(parts).strip()
    else:
        text = ""
    if not text:
        raise VoiceProviderError("MiMo returned an empty transcription.")
    return text


def _raise_for_provider(response: httpx.Response, action: str) -> None:
    if response.status_code < 400:
        return
    body = (response.text or "").strip()[:400]
    detail = f": {body}" if body else "."
    raise VoiceProviderHTTPError(
        f"{action} failed with HTTP {response.status_code}{detail}",
        status_code=response.status_code,
        body=body,
    )


def _validate_payload(payload: dict[str, Any], action: str) -> dict[str, Any]:
    error = payload.get("error")
    if isinstance(error, dict):
        message = str(error.get("message") or error.get("code") or "unknown error")
        raise VoiceProviderError(f"{action} failed: {message}")
    return payload


class MiMoChatAudioTransport:
    """POST MiMo's OpenAI-compatible chat endpoint and decode audio responses."""

    async def post(
        self,
        config: MiMoAudioConfig,
        payload: dict[str, Any],
        *,
        action: str,
        service: str,
    ) -> dict[str, Any]:
        started_at = time.time()
        started_perf = time.perf_counter()
        headers = {
            "Content-Type": "application/json",
            **build_auth_headers(config.auth_style, config.api_key),
            **(config.extra_headers or {}),
        }
        try:
            async with httpx.AsyncClient(timeout=config.request_timeout) as client:
                response = await client.post(
                    chat_completions_url(config.base_url),
                    headers=headers,
                    json=payload,
                )
        except httpx.HTTPError as exc:
            raise VoiceProviderError(f"{action} connection failed or timed out.") from exc
        _raise_for_provider(response, action)
        try:
            data = response.json()
        except ValueError as exc:
            raise VoiceProviderError(f"{action} returned malformed JSON.") from exc
        if not isinstance(data, dict):
            raise VoiceProviderError(f"{action} returned an invalid response.")
        data = _validate_payload(data, action)
        record_voice_usage(
            service=service,
            provider=getattr(config, "provider_name", "") or "xiaomi_mimo",
            model=config.model,
            payload=payload,
            response=data,
            started_at=started_at,
            duration_seconds=time.perf_counter() - started_perf,
        )
        return data

    async def stream(
        self,
        config: MiMoAudioConfig,
        payload: dict[str, Any],
        *,
        action: str,
        service: str,
    ) -> AsyncIterator[dict[str, Any]]:
        started_at = time.time()
        started_perf = time.perf_counter()
        usage_response: dict[str, Any] = {}
        status = "completed"
        headers = {
            "Content-Type": "application/json",
            **build_auth_headers(config.auth_style, config.api_key),
            **(config.extra_headers or {}),
        }
        try:
            async with httpx.AsyncClient(timeout=config.request_timeout) as client:
                async with client.stream(
                    "POST",
                    chat_completions_url(config.base_url),
                    headers=headers,
                    json=payload,
                ) as response:
                    if response.status_code >= 400:
                        await response.aread()
                    _raise_for_provider(response, action)
                    async for line in response.aiter_lines():
                        line = line.strip()
                        if not line.startswith("data:"):
                            continue
                        data = line[5:].strip()
                        if not data or data == "[DONE]":
                            continue
                        try:
                            chunk = json.loads(data)
                        except json.JSONDecodeError as exc:
                            raise VoiceProviderError(
                                f"{action} returned malformed streaming JSON."
                            ) from exc
                        if not isinstance(chunk, dict):
                            raise VoiceProviderError(
                                f"{action} returned an invalid streaming response."
                            )
                        chunk = _validate_payload(chunk, action)
                        if isinstance(chunk.get("usage"), dict):
                            usage_response = chunk
                        yield chunk
        except httpx.HTTPError as exc:
            status = "failed"
            raise VoiceProviderError(f"{action} connection failed or timed out.") from exc
        except VoiceProviderError:
            status = "failed"
            raise
        except BaseException:
            status = "interrupted"
            raise
        finally:
            record_voice_usage(
                service=service,
                provider=getattr(config, "provider_name", "") or "xiaomi_mimo",
                model=config.model,
                payload=payload,
                response=usage_response,
                started_at=started_at,
                duration_seconds=time.perf_counter() - started_perf,
                status=status,
            )


__all__ = [
    "MIMO_MAX_BASE64_CHARS",
    "MiMoAudioConfig",
    "MiMoChatAudioTransport",
    "audio_data_url",
    "chat_completions_url",
    "decode_audio_data",
    "extract_chat_text",
]
