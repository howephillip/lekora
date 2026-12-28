"""AIML API: its model list, companies, routing, key command and requests (docs/model-picker.md).

No Hermes, no network, no real key. ``aimlapi_fixture.json`` holds a few entries of AIML's public
list; test_aiml_hermes.py checks the Hermes side."""

import io
import json
import sys
import types
from pathlib import Path
from types import SimpleNamespace

import pytest

from lekora import aimlapi_provider
from lekora.aimlapi_catalog import AimlapiCatalog, company_name, parse_models, public, routes_of
from lekora.aimlapi_key import run_aimlapi_key
from lekora.call_model import CallModel, CallModelError
from lekora.models_service import ModelsService
from lekora.openrouter_catalog import OpenRouterCatalog
from lekora.routing_config import (RoutingConfig, RoutingError, aimlapi_describe, aimlapi_fields,
                                   aimlapi_setting)
from tests.test_gateway import env, gw, recv  # noqa: F401  (gw fixture)
from tests.test_history import drain, hello_rev

FIXTURE = json.loads((Path(__file__).parent / "aimlapi_fixture.json").read_text(encoding="utf-8"))
OPUS = "anthropic/claude-opus-5-6"
GLM = "z-ai/glm-5.3-flash"
LUNA = "openai/gpt-5.6-luna"
DEEPSEEK = "deepseek/deepseek-v4.1-flash-1214"
KIMI = "moonshotai/kimi-k3.2-flash"  # only OpenTree runs it
AUTOMATIC = {"mode": "balanced", "hosts": [], "no_training": False}


class FakeAiml:
    def __init__(self):
        self.calls, self.fail = [], False

    def __call__(self, url):
        self.calls.append(url)
        if self.fail:
            raise OSError("offline")
        return FIXTURE


class ConfigFile:
    def __init__(self, path: Path, data: dict):
        self.path, self.data, self.writes = path, data, 0
        path.write_text("model: x\n# the user's comments\n")

    def read(self, path):
        assert path == self.path
        return dict(self.data)

    def write(self, path, data):
        assert path == self.path
        self.data, self.writes = data, self.writes + 1


@pytest.fixture
def catalog(tmp_path):
    return AimlapiCatalog(tmp_path / "cache", FakeAiml(), clock=lambda: 1000.0)


@pytest.fixture
def models(tmp_path, catalog):
    home = tmp_path / "agent"
    home.mkdir()
    cfg = ConfigFile(home / "config.yaml", {"model": {"default": "x"}})
    service = ModelsService(OpenRouterCatalog(None, lambda url: {"data": []}),
                            RoutingConfig(tmp_path / "backups", cfg.read, cfg.write),
                            profile_home=lambda profile_id: home, model_info=lambda p, m: None, aimlapi=catalog)
    service.cfg = cfg
    return service


# ---- the list -------------------------------------------------------------------------

def test_only_tool_capable_chat_models_once_each_popular_first(catalog):
    found = catalog.models()
    assert [m["id"] for m in found] == [GLM, OPUS, LUNA, DEEPSEEK, KIMI]
    assert [m.get("popular") for m in found] == [3, 7, 19, 20, None], "hottest without a rank: after the ranked"
    assert not any(k.startswith("_") for m in found for k in m), "routes stay on this machine"


def test_a_model_as_the_phone_gets_it(catalog):
    opus = catalog.find(OPUS)
    assert (opus["name"], opus["maker"], opus["maker_name"]) == ("Claude Opus 5.6", "anthropic", "Anthropic")
    assert (opus["input"], opus["output"], opus["cache_read"]) == (4.0, 20.0, 0.2) and opus["free"] is False
    assert opus["reasoning"] and opus["vision"] and opus["web_search"] and opus["zdr"]
    assert not opus["files"] and not opus["audio"] and opus["context"] == 1_000_000
    assert opus["created"] > 1_700_000_000 and opus["description"] and "discount" not in opus
    assert catalog.find(DEEPSEEK)["discount"] == 0.55


def row(model_id, developer="Maker", context=200_000):
    return {"id": model_id, "type": "openai/chat-completions", "capabilities": ["tools"],
            "info": {"developer": developer, "contextLength": context}}


def test_models_an_agent_cant_start_on_are_left_out():
    found = parse_models({"data": [row("a/big", context=64_000), row("a/small", context=63_999),
                                   row("a/unsaid", context=None)]})
    assert sorted(m["id"] for m in found) == ["a/big", "a/unsaid"]


def test_makers_are_spelled_their_own_way():
    found = parse_models({"data": [row("openai/a", "Open AI"), row("x-ai/b", "X AI"), row("aimlapi/c", "Zhipu AI")]})
    assert {m["id"]: m["maker_name"] for m in found} == {"openai/a": "OpenAI", "x-ai/b": "xAI", "aimlapi/c": "Zhipu AI"}


def test_a_slow_or_down_aiml_never_holds_up_an_old_list(tmp_path):
    fetch, now = FakeAiml(), [1000.0]
    catalog = AimlapiCatalog(tmp_path, fetch, clock=lambda: now[0])
    catalog.models()
    now[0], fetch.fail = now[0] + 3601, True
    catalog.models()  # finds AIML down
    calls = len(fetch.calls)
    assert catalog.models() and catalog.ids() and catalog.hosts(GLM)["hosts"] and len(fetch.calls) == calls
    now[0] += 61
    with catalog._lock:  # another thread is in the middle of fetching
        assert catalog.models() and catalog.can_use(GLM) is True and len(fetch.calls) == calls
    assert catalog.models() and len(fetch.calls) == calls + 1, "tried again a minute later"


def test_a_person_can_try_again_at_once_when_there_is_no_list():
    fetch = FakeAiml()
    fetch.fail = True
    catalog = AimlapiCatalog(None, fetch)
    assert catalog.models() == [] and catalog.offered() == {} and len(fetch.calls) == 1
    fetch.fail = False
    assert len(catalog.models()) == 5


def test_companies_primary_first_then_fallbacks_cheapest(catalog):
    hosts = catalog.hosts(GLM)["hosts"]
    assert [h["tag"] for h in hosts] == ["zhipu", "relace", "wafer", "fiftyx", "opentree"]
    assert hosts[0]["default"] is True and not any("default" in h for h in hosts[1:])
    assert (hosts[0]["name"], hosts[0]["input"], hosts[0]["discount"]) == ("Zhipu", 0.15, 0)
    assert hosts[0]["context"] == catalog.find(GLM)["context"] and hosts[0]["quantization"] is None
    assert [h["tag"] for h in catalog.hosts(KIMI)["hosts"]] == ["opentree"]
    assert company_name("togetherai") == "Together AI" and company_name("some-new-one") == "Some New One"
    assert company_name("aimlapi-inference-deepseek-1214") == "AIML API (Deepseek 1214)"


def test_a_company_listed_twice_appears_once():
    entry = {"input": 1, "output": 1, "cache_read": None, "_primary": "openai",
             "_fallbacks": [{"provider": "openai", "input": 2, "output": 2}, {"provider": "b", "input": 2, "output": 2},
                            {"provider": "b", "input": 3, "output": 3}]}
    assert [r["provider"] for r in routes_of(entry)] == ["openai", "b"]


def test_the_list_is_cached_an_hour_and_an_old_copy_serves_when_aiml_is_down(tmp_path):
    fetch, now = FakeAiml(), [1000.0]
    catalog = AimlapiCatalog(tmp_path, fetch, clock=lambda: now[0])
    assert len(catalog.models()) == 5 and len(fetch.calls) == 1
    again = AimlapiCatalog(tmp_path, fetch, clock=lambda: now[0] + 60)   # e.g. after a restart
    assert len(again.models()) == 5 and again.hosts(GLM)["hosts"] and len(fetch.calls) == 1
    now[0], fetch.fail = now[0] + 3601, True
    assert len(catalog.models()) == 5 and len(fetch.calls) == 2, "stale copy"


def test_nothing_known_when_aiml_was_never_reached():
    fetch = FakeAiml()
    fetch.fail = True
    catalog = AimlapiCatalog(None, fetch)
    assert catalog.models() == [] and catalog.hosts(OPUS) is None and catalog.can_use(OPUS) is None
    calls = len(fetch.calls)
    assert catalog.entry(OPUS) is None and len(fetch.calls) == calls, "hot paths don't keep retrying"


# ---- choosing a company ------------------------------------------------------------------

def test_choices_and_what_they_add_to_a_request():
    assert aimlapi_setting("balanced", ["relace"], True, "price") is None
    assert aimlapi_setting("one", ["relace", "wafer"], True, "price") == {"provider": "relace"}, "OpenTree only"
    assert aimlapi_setting("one", ["opentree"], True, "throughput") == {
        "provider": "opentree", "sort": "throughput", "data_collection": "deny"}
    for bad in (("cheapest",), ("one", []), ("one", ["opentree"], False, "fastest")):
        with pytest.raises(RoutingError):
            aimlapi_setting(*bad)
    assert aimlapi_fields(None) == {} and aimlapi_fields({"provider": "auto"}) == {}
    assert aimlapi_fields({"provider": "relace", "sort": "price"}) == {"provider": "relace"}
    assert aimlapi_fields({"provider": "opentree", "sort": "latency", "data_collection": "deny"}) == {
        "provider": "opentree", "provider_options": {"sort": "latency", "data_collection": "deny"}}


def test_how_a_saved_choice_reads():
    assert aimlapi_describe(None) == aimlapi_describe({}) == aimlapi_describe({"provider": "auto"}) == AUTOMATIC
    assert aimlapi_describe({"provider": "relace"}) == {"mode": "one", "hosts": ["relace"], "no_training": False}
    assert aimlapi_describe({"provider": "opentree", "sort": "price", "data_collection": "deny"}) == {
        "mode": "one", "hosts": ["opentree"], "no_training": True, "sort": "price"}
    for by_hand in ({"provider": "relace", "sort": "price"}, {"sort": "price"}, "relace",
                    {"provider": "opentree", "sort": "latency"}, {"provider": "opentree", "order": ["a"]}):
        assert aimlapi_describe(by_hand)["mode"] == "custom"


def test_saving_writes_only_lekoras_entry_and_backs_up(models):
    models.cfg.data = {"model": {"default": "x"}, "provider_routing": {"sort": "price"}, "lekora": {"other": 1}}
    saved = models.set_aimlapi_routing("coder", GLM, "one", ["relace"])
    assert saved["mode"] == "one" and saved["hosts"] == ["relace"] and saved["backup"]
    assert models.cfg.data == {"model": {"default": "x"}, "provider_routing": {"sort": "price"},
                               "lekora": {"other": 1, "aimlapi_routing": {GLM: {"provider": "relace"}}}}
    assert Path(saved["backup"]).read_text() == "model: x\n# the user's comments\n"
    assert models.set_aimlapi_routing("coder", GLM, "one", ["relace"])["backup"] is None and models.cfg.writes == 1
    assert models.aimlapi_hosts("coder", GLM)["routing"]["hosts"] == ["relace"]
    models.set_aimlapi_routing("coder", GLM, "balanced")
    assert models.cfg.data["lekora"] == {"other": 1}


def test_a_model_only_opentree_runs(models):
    saved = models.set_aimlapi_routing("coder", KIMI, "one", ["opentree"], no_training=True, sort="price")
    assert (saved["mode"], saved["hosts"], saved["sort"], saved["no_training"]) == ("one", ["opentree"], "price", True)
    result = models.aimlapi_hosts("coder", KIMI)
    assert result["provider"] == "aimlapi" and result["routing"]["sort"] == "price"
    assert models.set_aimlapi_routing("coder", KIMI, "balanced")["mode"] == "balanced"
    assert "lekora" not in models.cfg.data


def test_unknown_companies_and_models_are_refused_but_a_gone_saved_company_may_stay(models):
    with pytest.raises(RoutingError) as err:
        models.set_aimlapi_routing("coder", GLM, "one", ["nobody"])
    assert err.value.code == "INVALID_ROUTING"
    with pytest.raises(RoutingError) as err:
        models.set_aimlapi_routing("coder", "example/chat-without-tools", "one", ["aimlapi"])
    assert err.value.code == "UNKNOWN_MODEL"
    models.cfg.data = {"lekora": {"aimlapi_routing": {GLM: {"provider": "gone"}}}}
    assert models.set_aimlapi_routing("coder", GLM, "one", ["gone"])["hosts"] == ["gone"]
    assert models.set_aimlapi_routing("coder", GLM, "balanced")["mode"] == "balanced"


# ---- requests -----------------------------------------------------------------------------

@pytest.fixture
def saved(monkeypatch):
    config = {"lekora": {"aimlapi_routing": {OPUS: {"provider": "opentree", "sort": "price"}}}}
    monkeypatch.setattr(aimlapi_provider, "_active_config", lambda: config)
    return config


def through(request, **context):
    context.setdefault("provider", "aimlapi")
    return aimlapi_provider.llm_request_middleware(request=request, **context)


# ---- pictures from tools ------------------------------------------------------------------

PICTURE = {"type": "image_url", "image_url": {"url": "data:image/png;base64,AAAA"}}
NOTE = {"type": "text", "text": aimlapi_provider.PICTURE_NOTE}


def looked(*ids):
    calls = [{"id": i, "type": "function", "function": {"name": "look", "arguments": "{}"}} for i in ids]
    return {"role": "assistant", "content": "", "tool_calls": calls}


def result(call_id, content):
    return {"role": "tool", "tool_call_id": call_id, "content": content}


def test_a_tools_picture_follows_its_round_of_results():
    words = {"type": "text", "text": "the page"}
    messages = [looked("a", "b"), result("a", [words, PICTURE]), result("b", "done"),
                {"role": "assistant", "content": "I see it"}, looked("c"), result("c", [PICTURE])]
    before = json.loads(json.dumps(messages))
    sent = aimlapi_provider.pictures_after_tools(messages)
    assert sent == [
        looked("a", "b"), result("a", "the page"), result("b", "done"), {"role": "user", "content": [NOTE, PICTURE]},
        {"role": "assistant", "content": "I see it"}, looked("c"), result("c", "(The picture follows.)"),
        {"role": "user", "content": [NOTE, PICTURE]}]
    assert messages == before, "the chat itself is left alone"


def test_messages_without_a_tools_picture_are_unchanged():
    messages = [{"role": "system", "content": "s"}, {"role": "user", "content": [PICTURE]}, looked("a"),
                result("a", [{"type": "text", "text": "plain"}]), result("a", "text")]
    assert aimlapi_provider.pictures_after_tools(messages) == messages


def test_the_saved_choice_is_added_to_requests_going_to_aiml(saved):
    request = {"model": OPUS, "messages": [], "extra_body": {"keep": 1}}
    wanted = {"keep": 1, "provider": "opentree", "provider_options": {"sort": "price"}}
    assert through(request)["request"]["extra_body"] == wanted
    assert request["extra_body"] == {"keep": 1}, "the original is left alone"
    assert through({"model": OPUS}, provider="ai-ml-api")
    assert through({"model": OPUS}, provider="custom", base_url="https://api.aimlapi.com/v1")


def test_nothing_else_is_touched(saved):
    assert through({"model": OPUS}, provider="openrouter", base_url="https://openrouter.ai/api/v1") is None
    assert through({"model": OPUS}, provider="custom", base_url="https://evil.example/api.aimlapi.com") is None
    assert through({"model": GLM}) is None, "no saved choice for this model"
    assert through({"model": OPUS, "extra_body": {"provider": "relace"}}) is None, "never overwritten"
    assert through({"model": OPUS}, api_mode="anthropic_messages") is None


def test_a_broken_config_never_breaks_a_request(monkeypatch):
    def broken():
        raise RuntimeError("bad yaml")
    monkeypatch.setattr(aimlapi_provider, "_active_config", broken)
    assert through({"model": OPUS}) is None


def test_costs_use_the_chosen_company_and_the_higher_price_past_the_step(catalog):
    entry = catalog.entry(LUNA)
    usage = lambda i, o, c=0: SimpleNamespace(input_tokens=i, output_tokens=o, cache_read_tokens=c,  # noqa: E731
                                              cache_write_tokens=0, prompt_tokens=i + c)
    assert str(aimlapi_provider.usage_amount(entry, None, usage(1000, 500, 100))) == "0.000802"
    assert float(aimlapi_provider.usage_amount(entry, None, usage(300_000, 1000))) == pytest.approx(
        300_000 * 0.4 / 1e6 + 1000 * 1.8 / 1e6)
    tree = next(r for r in routes_of(entry) if r["provider"] == "opentree")
    assert float(aimlapi_provider.usage_amount(entry, {"provider": "opentree"}, usage(1000, 0))) == pytest.approx(
        1000 * tree["input"] / 1e6)


def test_nothing_happens_outside_hermes():
    assert aimlapi_provider.register_profile() is False
    added = []
    aimlapi_provider.register(SimpleNamespace(register_middleware=lambda kind, fn: added.append(kind)))
    assert added == ["llm_request"]


# ---- the key command ------------------------------------------------------------------------

@pytest.fixture
def hermes_env(monkeypatch, fake_hermes_root):
    """Just enough of Hermes' .env writer and home binding."""
    (fake_hermes_root / "profiles" / "coder").mkdir(parents=True)
    (fake_hermes_root / "profiles" / "coder" / "config.yaml").write_text("model: y\n")
    bound = [fake_hermes_root]

    def save_env_value(key, value):
        (bound[-1] / ".env").write_text(f"{key}={value}\n")

    constants = types.ModuleType("hermes_constants")
    constants.set_hermes_home_override = lambda home: bound.append(Path(home))
    constants.reset_hermes_home_override = lambda token: bound.pop()
    config = types.ModuleType("hermes_cli.config")
    config.save_env_value, config.require_env_writable = save_env_value, lambda key, action: None
    package = types.ModuleType("hermes_cli")
    package.config = config
    for name, module in (("hermes_constants", constants), ("hermes_cli", package), ("hermes_cli.config", config)):
        monkeypatch.setitem(sys.modules, name, module)
    return fake_hermes_root


def test_the_key_is_saved_for_every_agent_and_never_shown(hermes_env):
    out = io.StringIO()
    assert run_aimlapi_key(out, ask=lambda prompt: "  dummy-key-123 ") == 0
    for home in (hermes_env, hermes_env / "profiles" / "coder"):
        assert (home / ".env").read_text() == "AIMLAPI_API_KEY=dummy-key-123\n"
        folder = home / "plugins" / "model-providers" / "aimlapi"
        assert "kind: model-provider" in (folder / "plugin.yaml").read_text()
        code = (folder / "__init__.py").read_text()
        assert code.startswith("# Written by Lekora") and "dummy-key" not in code
        compile(code, "folder", "exec")
    assert "dummy-key-123" not in out.getvalue() and "Default" in out.getvalue() and "coder" in out.getvalue().lower()


def test_an_empty_key_changes_nothing(hermes_env):
    out = io.StringIO()
    assert run_aimlapi_key(out, ask=lambda prompt: "   ") == 0
    assert out.getvalue() == "Nothing changed.\n"
    assert not (hermes_env / ".env").exists() and not (hermes_env / "plugins").exists()
    assert run_aimlapi_key(io.StringIO(), ask=lambda prompt: "two words") == 1


def test_another_addons_provider_folder_is_left_alone(tmp_path):
    folder = tmp_path / "plugins" / "model-providers" / "aimlapi"
    folder.mkdir(parents=True)
    (folder / "__init__.py").write_text("# someone else's\n")
    assert aimlapi_provider.install_provider_folder(tmp_path) is False
    assert (folder / "__init__.py").read_text() == "# someone else's\n" and not (folder / "plugin.yaml").exists()


# ---- the call model -----------------------------------------------------------------------

def test_the_call_model_offers_aiml_only_with_a_key_and_only_tool_models(tmp_path, catalog):
    saved = {}
    keyed = {"coder"}
    calls = CallModel(lambda pid: tmp_path, lambda p: dict(saved), lambda p, d: (saved.clear(), saved.update(d)),
                      lambda pid, p: None, aimlapi_can_use=catalog.can_use, has_aimlapi_key=lambda pid: pid in keyed)
    assert calls.get("coder") == {"aimlapi": True} and calls.get("assistant") == {}
    assert calls.set("coder", KIMI, "aimlapi") == {"model": KIMI, "provider": "aimlapi", "aimlapi": True}
    assert calls.get("assistant") == {"model": KIMI, "provider": "aimlapi"}
    assert saved["auxiliary"]["voice_chat"]["api_mode"] == "chat_completions"
    with pytest.raises(CallModelError) as err:
        calls.set("coder", "example/chat-without-tools", "aimlapi")
    assert "AIML API" in err.value.reason and "OpenRouter" not in err.value.reason
    calls.set("coder", "openai/gpt-5.6-luna", "openrouter")
    assert saved["auxiliary"]["voice_chat"] == {"provider": "openrouter", "model": "openai/gpt-5.6-luna"}


# ---- over the wire -------------------------------------------------------------------------

async def test_gateway_model_requests(gw, store, models):
    gw.models = models
    device_id, tok = store.register_device("iPhone")
    ws = await hello_rev(gw, store, device_id, tok, since_rev=0)
    await recv(ws)

    async def ask(type_, data, msg_id):
        await ws.send(env(store, type_, data, profile_id="coder", msg_id=msg_id))
        return await recv(ws)

    listed = (await ask("models.catalog", {"provider": "aimlapi"}, "a1"))["data"]
    assert listed["provider"] == "aimlapi" and listed["complete"] and len(listed["models"]) == 5
    hosts = (await ask("models.hosts", {"model": GLM, "provider": "aimlapi"}, "a2"))["data"]
    assert hosts["provider"] == "aimlapi" and hosts["hosts"][0]["default"] and hosts["routing"] == AUTOMATIC
    chosen = (await ask("models.routing.set", {"model": KIMI, "provider": "aimlapi", "mode": "one",
                                               "hosts": ["opentree"], "sort": "throughput", "no_training": True}, "a3"))
    assert chosen["data"]["sort"] == "throughput" and chosen["data"]["no_training"] is True
    assert models.cfg.data["lekora"]["aimlapi_routing"][KIMI] == {
        "provider": "opentree", "sort": "throughput", "data_collection": "deny"}
    refused = await ask("models.routing.set", {"model": GLM, "provider": "aimlapi", "mode": "one",
                                               "hosts": ["nobody"]}, "a4")
    assert refused["data"]["code"] == "INVALID_ROUTING"
    models.aimlapi = AimlapiCatalog(None, lambda url: (_ for _ in ()).throw(OSError("offline")))
    down = await ask("models.hosts", {"model": GLM, "provider": "aimlapi"}, "a5")
    assert down["data"]["code"] == "UNAVAILABLE"
    assert "AIML API" in json.dumps(down) and "OpenRouter" not in json.dumps(down)
    await ws.close()


async def test_the_picker_offers_every_tool_capable_aiml_model(gw, store, models):
    from lekora.prompts import Prompts
    picked = []

    async def on_selected(chat, model, provider):
        picked.append((model, provider))
        return "switched"
    prompts = Prompts(lambda: gw)
    prompts.knows_aimlapi_model = models.knows_aimlapi_model
    prompts.aimlapi_model_ids = models.aimlapi.peek_ids
    models.aimlapi.models()
    gw.prompts = prompts
    message_id = await prompts.ask_model("coder", "s", [{"slug": "aimlapi", "name": "Someone's add-on",
                                                         "models": [OPUS, "example/chat-without-tools"],
                                                         "total_models": 2}], OPUS, "aimlapi", on_selected)
    device_id, tok = store.register_device("iPhone")
    ws = await hello_rev(gw, store, device_id, tok, since_rev=0)
    card = None
    for _ in range(5):
        frame = await recv(ws)
        card = frame["data"].get("card") or card
        if card:
            break
    assert card["providers"] == [{"slug": "aimlapi", "name": "AIML API", "models": [OPUS], "is_current": False,
                                  "total_models": 1}]
    await drain(ws)
    card_id = message_id[len("card-"):]
    await ws.send(env(store, "prompt.respond", {"card_id": card_id, "model": "example/chat-without-tools",
                                                "provider": "aimlapi"}, profile_id="coder", msg_id="p1"))
    assert (await recv(ws))["data"]["code"] == "INVALID_ANSWER"
    await ws.send(env(store, "prompt.respond", {"card_id": card_id, "model": KIMI, "provider": "aimlapi"},
                      profile_id="coder", msg_id="p2"))
    await drain(ws)
    assert picked == [(KIMI, "aimlapi")]
    await ws.close()
