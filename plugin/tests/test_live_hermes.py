"""What a GPT-Live call needs from Hermes' own voice code (docs/live-calls.md), in a throwaway Hermes home. The key is
made up and nothing is called. Runs only where Hermes can be imported."""

import os

import pytest

pytest.importorskip("gateway.run")
pytest.importorskip("tools.voice_live")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from lekora.hermes_live import HermesLive  # noqa: E402
from lekora.live_calls import LiveError  # noqa: E402


@pytest.fixture
def live(tmp_path, monkeypatch):
    for name in ("OPENAI_API_KEY", "VOICE_TOOLS_OPENAI_KEY"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    (tmp_path / "config.yaml").write_text("{}\n")
    return HermesLive(lambda profile: tmp_path, lambda profile: "Bruce")


def test_a_call_is_set_up_with_the_agents_openai_key(live, tmp_path):
    (tmp_path / ".env").write_text("OPENAI_API_KEY=sk-test-not-real\n")
    setup = live.gpt_setup("default", [])
    assert setup["key"] == "sk-test-not-real" and setup["url"] == "wss://api.openai.com/v1/live/sessions"
    assert setup["session"]["model"] and "You are the voice of Bruce" in setup["session"]["instructions"]


def test_without_a_key_the_reason_is_said(live, tmp_path):
    (tmp_path / ".env").write_text("")
    with pytest.raises(LiveError) as problem:
        live.gpt_setup("default", [])
    assert problem.value.code == "NO_KEY"


@pytest.mark.parametrize("name", ["FISH_API_KEY", "FISH_AUDIO_API_KEY", "FISH_AUDIO"])
def test_a_fish_key_works_under_any_of_its_names(live, tmp_path, monkeypatch, name):
    for other in ("FISH_API_KEY", "FISH_AUDIO_API_KEY", "FISH_AUDIO"):
        monkeypatch.delenv(other, raising=False)
    (tmp_path / ".env").write_text("")
    assert live.fish_key("default") is None
    (tmp_path / ".env").write_text(f"{name}=fish-test-not-real\n")
    assert live.fish_key("default") == "fish-test-not-real"
