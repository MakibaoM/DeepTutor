from pathlib import Path

from deeptutor.services.session.usage_statistics import aggregate_usage
from deeptutor.services.voice.usage import record_voice_usage


def test_record_voice_usage_prefers_provider_token_counts(monkeypatch) -> None:
    captured = {}

    monkeypatch.setattr(
        "deeptutor.services.llm.usage_ledger.ledger_path",
        lambda: Path("/tmp/deeptutor-usage-test.sqlite3"),
    )

    def fake_record(path, call, **kwargs):
        captured["path"] = path
        captured["call"] = call
        captured["kwargs"] = kwargs

    monkeypatch.setattr("deeptutor.services.llm.usage_ledger.record_call", fake_record)

    record = record_voice_usage(
        service="stt",
        provider="xiaomi_mimo",
        model="mimo-v2.5-asr",
        payload={},
        response={"usage": {"prompt_tokens": 12, "completion_tokens": 3, "total_tokens": 15}},
        started_at=100.0,
        duration_seconds=1.25,
    )

    assert record["provider"] == "xiaomi_mimo"
    assert record["model"] == "mimo-v2.5-asr"
    assert record["prompt_tokens"] == 12
    assert record["completion_tokens"] == 3
    assert record["total_tokens"] == 15
    assert record["estimated"] is False
    assert captured["kwargs"] == {
        "started_at": 100.0,
        "source": "voice:stt",
    }


def test_record_voice_usage_estimates_without_provider_usage(monkeypatch) -> None:
    captured = {}
    monkeypatch.setattr(
        "deeptutor.services.llm.usage_ledger.ledger_path",
        lambda: Path("/tmp/deeptutor-usage-test.sqlite3"),
    )
    monkeypatch.setattr(
        "deeptutor.services.llm.usage_ledger.record_call",
        lambda path, call, **kwargs: captured.update(call=call),
    )

    record_voice_usage(
        service="tts",
        provider="xiaomi_mimo",
        model="mimo-v2.5-tts",
        payload={
            "messages": [
                {"role": "user", "content": "speak warmly"},
                {"role": "assistant", "content": "hello world"},
            ]
        },
        response={"choices": [{"message": {"audio": {"data": "AA=="}}}]},
    )

    call = captured["call"]
    assert call["estimated"] is True
    assert call["prompt_tokens"] == 7
    assert call["completion_tokens"] == 0
    assert call["total_tokens"] == 7


def test_voice_calls_do_not_count_as_conversation_turns() -> None:
    result = aggregate_usage(
        [
            {
                "created_at": 1767312000,
                "source": "voice:stt",
                "activity_id": "voice-call",
                "summaries": [
                    {
                        "provider": "xiaomi_mimo",
                        "model": "mimo-v2.5-asr",
                        "prompt_tokens": 10,
                        "completion_tokens": 2,
                        "total_tokens": 12,
                        "total_calls": 1,
                    }
                ],
            }
        ],
        year=2026,
        timezone="UTC",
    )

    assert result.turns == 0
    assert result.tracked_turns == 0
    assert result.models[0].total_calls == 1
