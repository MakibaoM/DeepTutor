"""MiMo speech recognition through chat completions with audio input."""

from __future__ import annotations

from pathlib import Path

from deeptutor.services.voice.adapters.mimo_chat_audio import (
    MiMoChatAudioTransport,
    audio_data_url,
    extract_chat_text,
)
from deeptutor.services.voice.audio import normalize_wav
from deeptutor.services.voice.base import BaseSTTAdapter, VoiceProviderError
from deeptutor.services.voice.config import STTConfig

MIMO_ASR_MODEL = "mimo-v2.5-asr"
MIMO_ASR_LANGUAGES = {"auto", "zh", "en"}


class MiMoSTTAdapter(BaseSTTAdapter):
    """Convert WAV or MP3 audio to text using ``mimo-v2.5-asr``."""

    def __init__(self, transport: MiMoChatAudioTransport | None = None) -> None:
        self.transport = transport or MiMoChatAudioTransport()

    async def transcribe(
        self,
        audio: bytes,
        config: STTConfig,
        *,
        filename: str = "audio.webm",
        content_type: str = "application/octet-stream",
    ) -> str:
        if config.model != MIMO_ASR_MODEL:
            raise VoiceProviderError("The MiMo ASR adapter requires mimo-v2.5-asr.")
        if not audio:
            raise VoiceProviderError("No audio data to transcribe.")
        language = (config.language or "auto").strip().lower()
        if language not in MIMO_ASR_LANGUAGES:
            raise VoiceProviderError("MiMo ASR language must be auto, zh, or en.")

        normalized, mime_type = await self._normalize_audio(
            audio, filename=filename, content_type=content_type
        )
        payload = {
            "model": MIMO_ASR_MODEL,
            "messages": [
                {
                    "role": "user",
                    "content": [
                        {
                            "type": "input_audio",
                            "input_audio": {
                                "data": audio_data_url(data=normalized, mime_type=mime_type)
                            },
                        }
                    ],
                }
            ],
            "asr_options": {"language": language},
            "stream": False,
        }
        response = await self.transport.post(
            config, payload, action="MiMo ASR transcription", service="stt"
        )
        return extract_chat_text(response)

    @staticmethod
    async def _normalize_audio(
        audio: bytes, *, filename: str, content_type: str
    ) -> tuple[bytes, str]:
        media_type = (content_type or "").split(";", 1)[0].strip().lower()
        suffix = Path(filename or "").suffix.lower()
        if media_type in {"audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave"}:
            return audio, "audio/wav"
        if media_type in {"audio/mpeg", "audio/mp3"}:
            return audio, "audio/mpeg"
        if suffix == ".wav" or audio.startswith(b"RIFF"):
            return audio, "audio/wav"
        if suffix == ".mp3" or media_type == "audio/mp3" or audio.startswith(b"ID3"):
            return audio, "audio/mpeg"
        # Browser MediaRecorder commonly emits WebM/Opus. MiMo accepts only
        # WAV and MP3, so route unknown containers through the shared ffmpeg
        # normalization path before applying MiMo's Base64 size limit.
        return await normalize_wav(audio), "audio/wav"


__all__ = ["MIMO_ASR_MODEL", "MIMO_ASR_LANGUAGES", "MiMoSTTAdapter"]
