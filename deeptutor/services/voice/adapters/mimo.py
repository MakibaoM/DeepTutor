"""MiMo preset speech through chat completions, with base64 audio output.

Protocol: https://mimo.mi.com/docs/zh-CN/quick-start/usage-guide/audio/speech-synthesis-v2.5
"""

from __future__ import annotations

from collections.abc import AsyncGenerator

from deeptutor.services.voice.adapters.mimo_chat_audio import (
    MiMoChatAudioTransport,
    decode_audio_data,
)
from deeptutor.services.voice.base import BaseTTSAdapter, VoiceProviderError
from deeptutor.services.voice.config import TTSConfig

MIMO_TTS_MODEL = "mimo-v2.5-tts"
DEFAULT_MIMO_VOICE = "mimo_default"


class MiMoTTSAdapter(BaseTTSAdapter):
    """Synthesize MiMo preset voices using non-streaming chat audio output."""

    def __init__(self, transport: MiMoChatAudioTransport | None = None) -> None:
        self.transport = transport or MiMoChatAudioTransport()

    async def synthesize(self, text: str, config: TTSConfig) -> tuple[bytes, str]:
        """Return decoded WAV or 24 kHz mono PCM16 audio."""
        audio_format = self._audio_format(config)
        payload = self._payload(text, config, audio_format=audio_format, stream=False)
        response = await self.transport.post(
            config, payload, action="MiMo TTS synthesis", service="tts"
        )
        try:
            encoded = response["choices"][0]["message"]["audio"]["data"]
        except (KeyError, IndexError, TypeError) as exc:
            raise VoiceProviderError("MiMo TTS returned malformed audio data.") from exc
        audio = decode_audio_data(encoded)
        content_type = "audio/wav" if audio_format == "wav" else "audio/pcm;rate=24000;channels=1"
        return audio, content_type

    def stream_pcm(self, text: str, config: TTSConfig) -> AsyncGenerator[bytes, None] | None:
        if config.model != MIMO_TTS_MODEL or self._audio_format(config) != "pcm16":
            return None
        return self._stream_pcm(text, config)

    async def _stream_pcm(self, text: str, config: TTSConfig) -> AsyncGenerator[bytes, None]:
        payload = self._payload(text, config, audio_format="pcm16", stream=True)
        async for chunk in self.transport.stream(
            config, payload, action="MiMo TTS streaming synthesis", service="tts"
        ):
            choices = chunk.get("choices")
            if not isinstance(choices, list) or not choices:
                continue
            delta = (choices[0] or {}).get("delta") or {}
            audio = delta.get("audio") if isinstance(delta, dict) else None
            if not isinstance(audio, dict):
                continue
            yield decode_audio_data(audio.get("data"))

    @staticmethod
    def _audio_format(config: TTSConfig) -> str:
        if config.model != MIMO_TTS_MODEL:
            raise VoiceProviderError("The MiMo preset speech adapter requires mimo-v2.5-tts.")
        audio_format = (config.response_format or "wav").strip().lower()
        if audio_format == "pcm":
            audio_format = "pcm16"
        if audio_format not in {"wav", "pcm16"}:
            raise VoiceProviderError("MiMo TTS supports WAV or PCM16 in this adapter.")
        if config.speed is not None:
            raise VoiceProviderError("Use MiMo voice instructions to control speech speed.")
        return audio_format

    @staticmethod
    def _payload(
        text: str,
        config: TTSConfig,
        *,
        audio_format: str,
        stream: bool,
    ) -> dict[str, object]:
        messages = []
        if config.instructions:
            messages.append({"role": "user", "content": config.instructions})
        messages.append({"role": "assistant", "content": text})
        return {
            "model": MIMO_TTS_MODEL,
            "messages": messages,
            "audio": {
                "format": audio_format,
                "voice": config.voice or DEFAULT_MIMO_VOICE,
            },
            "stream": stream,
        }
