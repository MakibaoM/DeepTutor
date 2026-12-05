"""Regression checks for MiMo's chat-based speech protocol."""

import base64
import json
from pathlib import Path
import tempfile
from typing import Any
import unittest
from unittest.mock import patch

import httpx

from deeptutor.services.config.model_catalog import ModelCatalogService
from deeptutor.services.config.provider_runtime import (
    resolve_stt_runtime_config,
    resolve_tts_runtime_config,
)
from deeptutor.services.voice.adapters import get_stt_adapter, get_tts_adapter
from deeptutor.services.voice.adapters.mimo import MiMoTTSAdapter
from deeptutor.services.voice.adapters.mimo_asr import MiMoSTTAdapter
from deeptutor.services.voice.base import VoiceProviderError, VoiceProviderHTTPError
from deeptutor.services.voice.config import STTConfig, TTSConfig
from deeptutor.services.voice.discovery import discover_voices
from deeptutor.services.voice.options import MIMO_TTS_VOICES, voice_model_options


class MiMoTTSTests(unittest.IsolatedAsyncioTestCase):
    """Exercise the MiMo wire protocol without making external requests."""

    def setUp(self) -> None:
        patcher = patch("deeptutor.services.voice.adapters.mimo_chat_audio.record_voice_usage")
        self.usage_recorder = patcher.start()
        self.addCleanup(patcher.stop)

    async def invoke(
        self, config: TTSConfig, response: dict[str, Any], status: int = 200
    ) -> tuple[tuple[bytes, str], list[httpx.Request]]:
        requests: list[httpx.Request] = []

        def handler(request: httpx.Request) -> httpx.Response:
            requests.append(request)
            return httpx.Response(status, json=response)

        client_class = httpx.AsyncClient
        with patch(
            "deeptutor.services.voice.adapters.mimo_chat_audio.httpx.AsyncClient",
            side_effect=lambda **kwargs: client_class(
                transport=httpx.MockTransport(handler), **kwargs
            ),
        ):
            result = await MiMoTTSAdapter().synthesize("你好", config)
        return result, requests

    def config(self, **kwargs: Any) -> TTSConfig:
        return TTSConfig(
            model="mimo-v2.5-tts",
            base_url="https://api.xiaomimimo.com/v1",
            api_key="test-key",
            response_format="wav",
            **kwargs,
        )

    async def test_request_roles_voice_and_base64_decode(self) -> None:
        audio = b"RIFF-test-audio"
        result, requests = await self.invoke(
            self.config(voice="苏打", instructions="用平静的语气朗读"),
            {"choices": [{"message": {"audio": {"data": base64.b64encode(audio).decode()}}}]},
        )
        self.assertEqual(result, (audio, "audio/wav"))
        self.assertEqual(len(requests), 1)
        request = requests[0]
        self.assertEqual(str(request.url), "https://api.xiaomimimo.com/v1/chat/completions")
        self.assertEqual(request.headers["Authorization"], "Bearer test-key")
        self.assertEqual(
            json.loads(request.content),
            {
                "model": "mimo-v2.5-tts",
                "messages": [
                    {"role": "user", "content": "用平静的语气朗读"},
                    {"role": "assistant", "content": "你好"},
                ],
                "audio": {"format": "wav", "voice": "苏打"},
                "stream": False,
            },
        )
        self.usage_recorder.assert_called_once()
        self.assertEqual(self.usage_recorder.call_args.kwargs["service"], "tts")

    async def test_pcm_alias_preserves_explicit_voice(self) -> None:
        config = self.config()
        config.base_url += "/chat/completions"
        config.response_format = "pcm"
        config.voice = "account-voice"
        result, requests = await self.invoke(
            config, {"choices": [{"message": {"audio": {"data": "AAABAA=="}}}]}
        )
        self.assertEqual(result, (b"\x00\x00\x01\x00", "audio/pcm;rate=24000;channels=1"))
        self.assertEqual(
            json.loads(requests[0].content)["audio"], {"format": "pcm16", "voice": "account-voice"}
        )
        self.assertEqual(str(requests[0].url), config.base_url)

    async def test_stream_pcm_collects_delta_audio_chunks(self) -> None:
        requests: list[httpx.Request] = []
        payload = [
            {"choices": [{"delta": {"audio": {"data": "AAAB"}}}]},
            {"choices": [{"delta": {"audio": {"data": "AAA="}}}]},
            {"choices": [{"delta": {}}]},
        ]

        def handler(request: httpx.Request) -> httpx.Response:
            requests.append(request)
            body = "".join(f"data: {json.dumps(chunk)}\n\n" for chunk in payload)
            return httpx.Response(
                200,
                content=body.encode("utf-8"),
                headers={"content-type": "text/event-stream"},
            )

        config = self.config()
        config.response_format = "pcm16"
        client_class = httpx.AsyncClient
        with patch(
            "deeptutor.services.voice.adapters.mimo_chat_audio.httpx.AsyncClient",
            side_effect=lambda **kwargs: client_class(
                transport=httpx.MockTransport(handler), **kwargs
            ),
        ):
            stream = MiMoTTSAdapter().stream_pcm("你好", config)
            chunks = [chunk async for chunk in stream or ()]

        self.assertEqual(chunks, [b"\x00\x00\x01", b"\x00\x00"])
        body = json.loads(requests[0].content)
        self.assertEqual(body["audio"], {"format": "pcm16", "voice": "mimo_default"})
        self.assertEqual(body["stream"], True)
        self.usage_recorder.assert_called_once()
        self.assertEqual(self.usage_recorder.call_args.kwargs["service"], "tts")

    async def test_bad_audio_and_http_failure(self) -> None:
        for response in [
            {},
            {"choices": []},
            {"choices": [{"message": {"audio": {"data": "not-base64!"}}}]},
            {"choices": [{"message": {"audio": {"data": ""}}}]},
            {"choices": [{"message": {"audio": {"data": None}}}]},
        ]:
            with self.subTest(response=response), self.assertRaises(VoiceProviderError):
                await self.invoke(self.config(), response)
        with self.assertRaises(VoiceProviderHTTPError) as raised:
            await self.invoke(self.config(), {"error": {"message": "unauthorized"}}, 401)
        self.assertEqual(raised.exception.status_code, 401)

    async def test_discovery_lists_documented_public_voices(self) -> None:
        catalog = {
            "services": {
                "tts": {
                    "profiles": [
                        {"id": "profile", "models": [{"id": "model", "model": "mimo-v2.5-tts"}]}
                    ]
                }
            }
        }
        with patch(
            "deeptutor.services.voice.discovery.resolve_tts_runtime_config",
            return_value=self.config(provider_name="xiaomi_mimo"),
        ):
            result = await discover_voices(catalog, "profile", "model")

        self.assertEqual(result["status"], "ready")
        self.assertEqual(result["scope"], "public")
        self.assertEqual(result["voices"], MIMO_TTS_VOICES)

    async def test_unsupported_parameters_fail_before_request(self) -> None:
        for field, value in (
            ("model", "mimo-v2.5-tts-voiceclone"),
            ("response_format", "mp3"),
            ("speed", 1.2),
        ):
            config = self.config()
            setattr(config, field, value)
            with self.subTest(field=field):
                with patch(
                    "deeptutor.services.voice.adapters.mimo_chat_audio.httpx.AsyncClient"
                ) as client:
                    with self.assertRaises(VoiceProviderError):
                        await MiMoTTSAdapter().synthesize("你好", config)
                client.assert_not_called()

    def test_linked_catalog_selects_native_adapter_and_defaults(self) -> None:
        ref = {"connection_id": "mimo", "binding": "xiaomi_mimo"}
        legacy_stt_ref = {
            "connection_id": "mimo",
            "binding": "custom",
            "default_base_url": "",
        }
        catalog = {
            "connections": [
                {
                    "id": "mimo",
                    "provider": "xiaomi_mimo",
                    "source_service": "llm",
                    "base_url": "https://api.xiaomimimo.com/v1",
                    "api_key": "test-key",
                    "service_overrides": {
                        "stt": {"enabled": True, "binding": "custom"},
                    },
                }
            ],
            "services": {
                "tts": {
                    "active_profile_id": "profile",
                    "active_model_id": "model",
                    "profiles": [
                        {
                            "id": "profile",
                            "provider_ref": ref,
                            "models": [
                                {
                                    "id": "model",
                                    "model": "mimo-v2.5-tts",
                                    "provider_ref": ref,
                                }
                            ],
                        }
                    ],
                },
                "stt": {
                    "active_profile_id": "profile",
                    "active_model_id": "model",
                    "profiles": [
                        {
                            "id": "profile",
                            "binding": "custom",
                            "provider_ref": legacy_stt_ref,
                            "models": [
                                {
                                    "id": "model",
                                    "model": "mimo-v2.5-asr",
                                    "provider_ref": legacy_stt_ref,
                                }
                            ],
                        }
                    ],
                },
            },
        }
        with tempfile.TemporaryDirectory() as directory:
            service = ModelCatalogService(Path(directory) / "catalog.json")
            config = resolve_tts_runtime_config(catalog, service=service)
            stt_config = resolve_stt_runtime_config(catalog, service=service)
        self.assertEqual(config.provider_name, "xiaomi_mimo")
        self.assertEqual(config.adapter, "mimo_tts")
        self.assertEqual(config.voice, "")
        self.assertEqual(config.response_format, "wav")
        self.assertEqual(config.api_key, "test-key")
        self.assertIsInstance(get_tts_adapter(config.adapter), MiMoTTSAdapter)
        self.assertEqual(stt_config.provider_name, "xiaomi_mimo")
        self.assertEqual(stt_config.adapter, "mimo_asr")
        self.assertEqual(stt_config.request_style, "chat_audio")
        self.assertEqual(stt_config.model, "mimo-v2.5-asr")
        self.assertEqual(stt_config.base_url, "https://api.xiaomimimo.com/v1")
        self.assertIsInstance(get_stt_adapter(stt_config.adapter), MiMoSTTAdapter)
        options = voice_model_options("xiaomi_mimo", "tts", config.model)
        self.assertEqual(options["voices"], [])
        self.assertIn("mimo_default", [voice["id"] for voice in MIMO_TTS_VOICES])
        self.assertTrue(options["instructions"])


class MiMoASRTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        patcher = patch("deeptutor.services.voice.adapters.mimo_chat_audio.record_voice_usage")
        self.usage_recorder = patcher.start()
        self.addCleanup(patcher.stop)

    async def invoke(
        self,
        config: STTConfig,
        audio: bytes,
        response: dict[str, Any],
        *,
        filename: str = "clip.wav",
        content_type: str = "application/octet-stream",
    ) -> tuple[str, list[httpx.Request]]:
        requests: list[httpx.Request] = []

        def handler(request: httpx.Request) -> httpx.Response:
            requests.append(request)
            return httpx.Response(200, json=response)

        client_class = httpx.AsyncClient
        with patch(
            "deeptutor.services.voice.adapters.mimo_chat_audio.httpx.AsyncClient",
            side_effect=lambda **kwargs: client_class(
                transport=httpx.MockTransport(handler), **kwargs
            ),
        ):
            result = await MiMoSTTAdapter().transcribe(
                audio,
                config,
                filename=filename,
                content_type=content_type,
            )
        return result, requests

    def config(self, **kwargs: Any) -> STTConfig:
        return STTConfig(
            model="mimo-v2.5-asr",
            base_url="https://api.xiaomimimo.com/v1",
            api_key="test-key",
            **kwargs,
        )

    async def test_chat_audio_request_and_text_response(self) -> None:
        audio = b"RIFF-test-audio"
        result, requests = await self.invoke(
            self.config(language="en"),
            audio,
            {"choices": [{"message": {"content": "Hello world"}}]},
        )

        self.assertEqual(result, "Hello world")
        request = requests[0]
        self.assertEqual(str(request.url), "https://api.xiaomimimo.com/v1/chat/completions")
        self.assertEqual(request.headers["Authorization"], "Bearer test-key")
        body = json.loads(request.content)
        self.assertEqual(body["model"], "mimo-v2.5-asr")
        self.assertEqual(body["asr_options"], {"language": "en"})
        self.assertEqual(body["stream"], False)
        self.assertEqual(
            body["messages"],
            [
                {
                    "role": "user",
                    "content": [
                        {
                            "type": "input_audio",
                            "input_audio": {
                                "data": "data:audio/wav;base64,"
                                + base64.b64encode(audio).decode("ascii")
                            },
                        }
                    ],
                }
            ],
        )
        self.usage_recorder.assert_called_once()
        self.assertEqual(self.usage_recorder.call_args.kwargs["service"], "stt")

    async def test_defaults_to_auto_and_accepts_content_parts(self) -> None:
        result, requests = await self.invoke(
            self.config(),
            b"ID3-test-mp3",
            {
                "choices": [
                    {
                        "message": {
                            "content": [
                                {"type": "text", "text": "你好"},
                                {"type": "text", "text": "，世界"},
                            ]
                        }
                    }
                ]
            },
            filename="clip.mp3",
        )

        self.assertEqual(result, "你好，世界")
        body = json.loads(requests[0].content)
        self.assertEqual(body["asr_options"], {"language": "auto"})
        self.assertTrue(
            body["messages"][0]["content"][0]["input_audio"]["data"].startswith(
                "data:audio/mpeg;base64,"
            )
        )

    async def test_rejects_invalid_language_and_oversized_base64(self) -> None:
        with self.assertRaises(VoiceProviderError):
            await MiMoSTTAdapter().transcribe(
                b"RIFF-audio", self.config(language="fr"), filename="clip.wav"
            )

        oversized = b"RIFF" + b"\0" * (8 * 1024 * 1024)
        with patch("deeptutor.services.voice.adapters.mimo_chat_audio.httpx.AsyncClient") as client:
            with self.assertRaisesRegex(VoiceProviderError, "10 MB"):
                await MiMoSTTAdapter().transcribe(oversized, self.config(), filename="clip.wav")
        client.assert_not_called()


def test_xiaomi_mimo_asr_options() -> None:
    options = voice_model_options("xiaomi_mimo", "stt", "mimo-v2.5-asr")
    assert options["id"] == "mimo-v2.5-asr"
    assert [item["id"] for item in options["languages"]] == ["auto", "zh", "en"]


if __name__ == "__main__":
    unittest.main()
