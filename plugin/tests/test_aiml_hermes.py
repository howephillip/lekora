"""AIML API inside the real Hermes (docs/model-picker.md): Hermes' own plugin loader, provider
registry, model picker, /model switch, agent loop and `hermes chat`, in a throwaway Hermes home.

The key is a dummy, AIML is a small server on 127.0.0.1 and every other connection is refused. Run
this file on its own with Hermes' Python: what a plugin registers lasts as long as the process."""

import io
import json
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace

import pytest

pytest.importorskip("providers")
pytest.importorskip("hermes_cli.plugins")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from lekora.aimlapi_catalog import parse_models  # noqa: E402

PLUGIN = Path(__file__).resolve().parents[1] / "lekora"
FIXTURE = Path(__file__).parent / "aimlapi_fixture.json"
OPUS = "anthropic/claude-opus-5-6"
KIMI = "moonshotai/kimi-k3.2-flash"
NO_TOOLS = "example/chat-without-tools"
KEY = "test-not-a-real-key"
LOOPBACK_ONLY = """
import runpy, socket, sys
real = socket.socket.connect
def only_loopback(self, address):
    if isinstance(address, tuple) and address[0] not in ("127.0.0.1", "::1"):
        raise OSError("no network in tests")
    return real(self, address)
socket.socket.connect = only_loopback
sys.argv = ["hermes", *sys.argv[1:]]
runpy.run_module("hermes_cli.main", run_name="__main__", alter_sys=True)
"""


class FakeAiml(BaseHTTPRequestHandler):
    requests: list = []

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        if "messages" not in body:
            return self.do_GET()
        self.requests.append(body)
        usage = {"prompt_tokens": 10, "completion_tokens": 2, "total_tokens": 12}
        head = {"id": "x", "created": 0, "model": body["model"]}
        if body.get("stream"):
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.end_headers()
            piece = {**head, "object": "chat.completion.chunk", "choices": [
                {"index": 0, "delta": {"role": "assistant", "content": "hello"}, "finish_reason": None}]}
            end = {**piece, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}], "usage": usage}
            for chunk in (piece, end):
                self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
            self.wfile.write(b"data: [DONE]\n\n")
            return
        data = json.dumps({**head, "object": "chat.completion", "usage": usage, "choices": [
            {"index": 0, "message": {"role": "assistant", "content": "hello"}, "finish_reason": "stop"}]}).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


@pytest.fixture(scope="module")
def hermes(tmp_path_factory):
    """A Hermes home with Lekora on for Default, and a second agent without it."""
    base = tmp_path_factory.mktemp("aiml")
    home = base / "hermes"
    server = ThreadingHTTPServer(("127.0.0.1", 0), FakeAiml)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{server.server_port}/v1"
    (home / "plugins").mkdir(parents=True)
    shutil.copytree(PLUGIN, home / "plugins" / "lekora", ignore=shutil.ignore_patterns("__pycache__"))
    config = ("# keep me\n"
              f"model:\n  provider: aimlapi\n  default: {OPUS}\n  base_url: {url}\n"
              "agent:\n  reasoning_effort: xhigh\n")
    (home / "config.yaml").write_text(config + "plugins:\n  enabled: [lekora-platform]\n")
    helper = home / "profiles" / "helper"
    helper.mkdir(parents=True)
    (helper / "config.yaml").write_text(config)
    (helper / "SOUL.md").write_text("helper\n")
    # For the picker and /model: an agent set to AIML's real address (an agent pointed elsewhere is a
    # relay to Hermes, which then trusts the relay's own list). Nothing is sent there.
    plain = home / "profiles" / "plain"
    plain.mkdir()
    (plain / "config.yaml").write_text(config.replace(url, "https://api.aimlapi.com/v1"))
    (plain / "SOUL.md").write_text("plain\n")
    models = parse_models(json.loads(FIXTURE.read_text(encoding="utf-8")))
    (base / "lekora-cache").mkdir()
    (base / "lekora-cache" / "aimlapi_models.json").write_text(
        json.dumps({"fetched_at": time.time(), "models": models}))

    real_connect = socket.socket.connect

    def only_loopback(self, address):
        if isinstance(address, tuple) and address[0] not in ("127.0.0.1", "::1"):
            raise OSError("no network in tests")
        return real_connect(self, address)

    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(socket.socket, "connect", only_loopback)
        for name, value in (("HOME", str(base)), ("HERMES_HOME", str(home)),
                            ("LEKORA_DB_PATH", str(base / "lekora.db")), ("AIMLAPI_API_KEY", KEY)):
            patch.setenv(name, value)
        from hermes_cli.plugins import discover_plugins
        discover_plugins()
        yield SimpleNamespace(base=base, home=home, helper=helper, plain=plain, url=url)
    server.shutdown()


@pytest.fixture
def as_plain(hermes):
    from hermes_constants import reset_hermes_home_override, set_hermes_home_override
    token = set_hermes_home_override(str(hermes.plain))
    yield
    reset_hermes_home_override(token)


@pytest.fixture(autouse=True)
def quiet_requests():
    FakeAiml.requests.clear()


def choose(hermes, home, model, *args, **kwargs):
    """Save a choice the way Lekora does: Hermes' own config writer, after a backup."""
    from lekora.routing_config import RoutingConfig, aimlapi_setting, hermes_read, hermes_write
    routing = RoutingConfig(hermes.base / "backups", hermes_read, hermes_write)
    routing.save_aimlapi(home.name, home / "config.yaml", model, aimlapi_setting(*args, **kwargs))


def one_turn(hermes, home, model=OPUS):
    """A real agent turn for that agent; returns what reached AIML."""
    from hermes_constants import reset_hermes_home_override, set_hermes_home_override
    from run_agent import AIAgent
    FakeAiml.requests.clear()
    token = set_hermes_home_override(str(home))
    try:
        agent = AIAgent(model=model, provider="aimlapi", base_url=hermes.url, api_key=KEY,
                        api_mode="chat_completions", quiet_mode=True, skip_context_files=True, skip_memory=True,
                        reasoning_config={"enabled": True, "effort": "xhigh"}, enabled_toolsets=[],
                        max_iterations=2)
        assert agent.run_conversation("hi")["final_response"] == "hello"
    finally:
        reset_hermes_home_override(token)
    return next(r for r in FakeAiml.requests if r.get("stream"))


def test_the_provider_resolves_and_is_offered_with_only_tool_models(as_plain):
    from hermes_cli.model_switch_providers import list_picker_providers
    from hermes_cli.runtime_provider import resolve_runtime_provider
    runtime = resolve_runtime_provider(requested="aiml-api")
    assert runtime["provider"] == "aimlapi" and runtime["api_mode"] == "chat_completions"
    rows = list_picker_providers(current_provider="openrouter", current_base_url="", current_model="",
                                 user_providers=None, custom_providers=None, max_models=50)
    row = next(r for r in rows if r["slug"] == "aimlapi")
    assert row["name"] == "AIML API" and row["models"][:2] == ["z-ai/glm-5.3-flash", OPUS], "popular first"
    assert NO_TOOLS not in row["models"] and len(row["models"]) == 5


def test_switching_takes_any_tool_model_and_nothing_else(as_plain):
    from hermes_cli.model_switch import switch_model

    def switch(model):
        return switch_model(raw_input=model, current_provider="openrouter", current_model="x/y",
                            current_base_url="", current_api_key="", explicit_provider="aimlapi")
    for model in (OPUS, KIMI):
        result = switch(model)
        assert result.success and result.target_provider == "aimlapi" and result.new_model == model
    for model in (NO_TOOLS, "nope/nothing"):
        assert not switch(model).success


def test_context_length_abilities_and_costs(hermes):
    from agent.model_metadata import get_model_context_length
    from agent.models_dev import get_model_capabilities
    from agent.usage_pricing import CanonicalUsage, estimate_usage_cost
    assert get_model_context_length(OPUS, provider="aimlapi", base_url=hermes.url, api_key=KEY) == 1_000_000
    abilities = get_model_capabilities("aimlapi", OPUS)
    assert abilities.supports_tools and abilities.supports_vision and abilities.context_window == 1_000_000
    cost = estimate_usage_cost("openai/gpt-5.6-luna", CanonicalUsage(input_tokens=1000, output_tokens=500),
                               provider="aimlapi", base_url=hermes.url)
    assert str(cost.amount_usd) == "0.0008" and cost.status == "estimated"


def test_a_saved_choice_reaches_aiml_for_every_agent(hermes):
    choose(hermes, hermes.home, OPUS, "one", ["opentree"], True, "price")
    choose(hermes, hermes.helper, OPUS, "one", ["anthropic"])
    assert (hermes.home / "config.yaml").read_text().startswith("# keep me\n"), "comments survive"
    sent = one_turn(hermes, hermes.home)
    assert sent["provider"] == "opentree"
    assert sent["provider_options"] == {"sort": "price", "data_collection": "deny"}
    assert sent["reasoning_effort"] == "high", "xhigh is sent as AIML's highest"
    sent = one_turn(hermes, hermes.helper)  # Lekora isn't on for this agent
    assert sent["provider"] == "anthropic" and "provider_options" not in sent
    sent = one_turn(hermes, hermes.home, KIMI)
    assert "provider" not in sent and "provider_options" not in sent


def test_hermes_own_middleware_step_adds_it_too(hermes):
    """What covers a provider profile from someone else's add-on."""
    from hermes_cli.middleware import apply_llm_request_middleware
    choose(hermes, hermes.home, OPUS, "one", ["opentree"])
    request = {"model": OPUS, "messages": []}
    changed = apply_llm_request_middleware(request, provider="aimlapi", model=OPUS, api_mode="chat_completions")
    assert changed.payload["extra_body"] == {"provider": "opentree"}
    other = apply_llm_request_middleware(request, provider="openrouter", model=OPUS, api_mode="chat_completions",
                                         base_url="https://openrouter.ai/api/v1")
    assert other.payload == request


def test_a_call_on_a_gpt5_model_stays_on_chat_completions(hermes, as_plain):
    """Hermes goes by the name and would send these to the Responses API; the saved call model says
    otherwise, through Hermes' own voice-turn route."""
    from agent.route_binding import bind_route_entry
    from lekora.call_model import CallModel
    from lekora.routing_config import hermes_read, hermes_write
    from run_agent import AIAgent
    luna = "openai/gpt-5.6-luna"
    calls = CallModel(lambda pid: hermes.plain, hermes_read, hermes_write, lambda pid, path: None,
                      aimlapi_can_use=lambda model: True)
    before = (hermes.plain / "config.yaml").read_text()
    calls.set("plain", luna, "aimlapi")
    slot = hermes_read(hermes.plain / "config.yaml")["auxiliary"]["voice_chat"]
    agent = AIAgent(model=OPUS, provider="aimlapi", base_url="https://api.aimlapi.com/v1", api_key=KEY,
                    api_mode="chat_completions", quiet_mode=True, skip_context_files=True, skip_memory=True,
                    enabled_toolsets=[])
    assert bind_route_entry(agent, slot, "aimlapi", luna) is not None
    assert agent.api_mode == "chat_completions" and agent.model == luna
    (hermes.plain / "config.yaml").write_text(before)


def test_automatic_takes_the_saved_choice_out_again(hermes):
    """With Hermes' own config writer: the entry goes, everything else stays."""
    from lekora.routing_config import hermes_read
    before = hermes_read(hermes.plain / "config.yaml")
    choose(hermes, hermes.plain, OPUS, "one", ["anthropic"])
    choose(hermes, hermes.plain, OPUS, "balanced")
    assert hermes_read(hermes.plain / "config.yaml") == before


def test_hermes_chat_and_board_tasks_after_the_key_command(hermes):
    """`hermes chat` looks for the provider before plugins load: the key command's folders cover it."""
    import importlib
    installed = importlib.import_module("hermes_plugins.lekora_platform.aimlapi_key")
    out = io.StringIO()
    assert installed.run_aimlapi_key(out, ask=lambda prompt: KEY) == 0, out.getvalue()
    assert KEY not in out.getvalue()
    for home in (hermes.home, hermes.helper):
        assert f"AIMLAPI_API_KEY={KEY}" in (home / ".env").read_text()
    choose(hermes, hermes.home, OPUS, "one", ["opentree"], False, "throughput")
    choose(hermes, hermes.helper, OPUS, "one", ["anthropic"])
    env = {"PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "HOME": str(hermes.base),
           "HERMES_HOME": str(hermes.home), "LEKORA_DB_PATH": str(hermes.base / "lekora.db"),
           "HERMES_DISABLE_LAZY_INSTALLS": "1", "PYTHONDONTWRITEBYTECODE": "1",
           "PYTHONPATH": os.pathsep.join(p for p in sys.path if p)}
    for agent, company in (([], "opentree"), (["-p", "helper"], "anthropic")):
        FakeAiml.requests.clear()
        run = subprocess.run([sys.executable, "-c", LOOPBACK_ONLY, *agent, "chat", "-q", "hi", "-Q"],
                             env=env, capture_output=True, text=True, timeout=180)
        assert run.returncode == 0 and "hello" in run.stdout, run.stdout + run.stderr
        sent = [r for r in FakeAiml.requests if r.get("stream")]
        assert sent and all(r["provider"] == company for r in sent)


def test_an_agent_added_later_has_the_provider_in_the_running_hermes(hermes):
    import providers
    from hermes_constants import reset_hermes_home_override, set_hermes_home_override
    later = hermes.home / "profiles" / "later"
    later.mkdir()
    token = set_hermes_home_override(str(later))
    try:
        assert providers.get_provider_profile("aimlapi").display_name == "AIML API"
    finally:
        reset_hermes_home_override(token)


def test_a_tools_picture_reaches_aiml_after_the_result(hermes):
    """Hermes' own request builder: AIML refuses a picture inside a tool's result."""
    from agent.transports.chat_completions import ChatCompletionsTransport
    from providers import get_provider_profile
    picture = {"type": "image_url", "image_url": {"url": "data:image/png;base64,AAAA"}}
    messages = [{"role": "user", "content": "look"},
                {"role": "assistant", "content": "", "tool_calls": [
                    {"id": "a", "type": "function", "function": {"name": "look", "arguments": "{}"}}]},
                {"role": "tool", "tool_call_id": "a", "content": [{"type": "text", "text": "page"}, picture]}]
    sent = ChatCompletionsTransport().build_kwargs(
        model=OPUS, messages=messages, provider_profile=get_provider_profile("aimlapi"))["messages"]
    assert [m["role"] for m in sent] == ["user", "assistant", "tool", "user"]
    assert sent[2]["content"] == "page" and sent[3]["content"][1] == picture
    assert isinstance(messages[2]["content"], list), "the chat itself is left alone"


def test_naming_a_chat_leaves_out_the_form_aiml_refuses(hermes):
    from agent.auxiliary_client import _build_call_kwargs
    schema = {"type": "json_schema", "json_schema": {"name": "t", "schema": {"type": "object"}}}
    sent = _build_call_kwargs("aimlapi", OPUS, [{"role": "user", "content": "hi"}],
                              extra_body={"response_format": schema}, task="title_generation")
    assert "response_format" not in (sent.get("extra_body") or {}) and "response_format" not in sent
