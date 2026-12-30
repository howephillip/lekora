"""Restart against Hermes' own runner and its own restart code (docs/restart.md). Runs only where Hermes is
installed, alone, in a throwaway Hermes home. Nothing is stopped or started: the runner's ``stop`` and its
helper launch are recorders, and starting any process fails the test."""

import asyncio
import os
import subprocess
from types import SimpleNamespace

import pytest

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("boots a Hermes gateway: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)
pytest.importorskip("gateway.run")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

import gateway.run as hermes_run  # noqa: E402
from gateway.config import GatewayConfig, Platform, PlatformConfig  # noqa: E402
from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402
from gateway.run import GatewayRunner  # noqa: E402
from gateway.run_shutdown import GatewayShutdownMixin  # noqa: E402
from gateway.session import SessionSource  # noqa: E402

from lekora import restart as module  # noqa: E402
from lekora.hermes_adapter import PLATFORM_NAME, LekoraAdapter  # noqa: E402

MARKERS = ("INVOCATION_ID", "XPC_SERVICE_NAME", "HERMES_LAUNCHD_LABEL", "HERMES_S6_SUPERVISED_CHILD",
           "HERMES_GATEWAY_EXTERNAL_SUPERVISOR")


@pytest.fixture
def hermes(tmp_path, monkeypatch):
    home = tmp_path / "hermes"
    home.mkdir()
    monkeypatch.setenv("HERMES_HOME", str(home))
    for name in MARKERS:
        monkeypatch.delenv(name, raising=False)

    def no_process(*args, **kwargs):
        raise AssertionError("a test tried to start a process")
    monkeypatch.setattr(subprocess, "Popen", no_process)
    monkeypatch.setattr(module, "_on_a_terminal", lambda: False)
    platform_registry.register(PlatformEntry(
        name=PLATFORM_NAME, label="Lekora", adapter_factory=LekoraAdapter, check_fn=lambda: True))
    yield home
    platform_registry.unregister(PLATFORM_NAME)


def booted():
    """A real runner, the adapter it makes for Lekora, and records in place of stopping and launching."""
    runner = GatewayRunner(GatewayConfig())
    adapter = runner._create_adapter(Platform(PLATFORM_NAME), PlatformConfig(enabled=True, extra={}))
    stopped, launched = [], []

    async def stop(**how):
        stopped.append(how)

    async def launch():
        launched.append(True)
    runner.stop, runner._launch_detached_restart_command = stop, launch
    return runner, adapter, stopped, launched


async def until(said, seconds=5.0):
    deadline = asyncio.get_running_loop().time() + seconds
    while not said():
        assert asyncio.get_running_loop().time() < deadline, "it never happened"
        await asyncio.sleep(0.02)


def test_the_adapter_reaches_the_runner_and_hermes_has_what_is_asked_of_it(hermes):
    async def go():
        runner, adapter, _, _ = booted()
        assert adapter.gateway_runner is runner
        made = module.Restart.from_hermes(lambda: adapter.gateway_runner)
        assert made is not None and made.hello()["restart"] is True
        assert made.answer("hermes.restart.status", {}, "phone") == {"busy": 0, "background": 0, "restarting": False}
        for name in ("_restart_requested", "_draining", "_stop_task", "_active_work_count", "stop",
                     "_restart_task_started", "_restart_detached", "_restart_via_service",
                     "_launch_detached_restart_command"):
            assert hasattr(runner, name), f"Hermes no longer has {name}"
    asyncio.run(go())


@pytest.mark.parametrize("marker", ["INVOCATION_ID", None])
def test_it_waits_for_the_working_agent_then_restarts_hermes_own_way(hermes, monkeypatch, marker):
    if marker:
        monkeypatch.setenv(marker, "set-by-a-service")

    async def go():
        runner, adapter, stopped, launched = booted()
        agent = SimpleNamespace(get_activity_summary=lambda: {"seconds_since_activity": 0.0})
        turn = runner._session_state("agent:main:lekora:dm:default").turn
        turn.agent = agent
        made = module.Restart.from_hermes(lambda: adapter.gateway_runner)

        for _ in range(2):
            assert made.answer("hermes.restart", {"boot": module.BOOT}, "phone") == {"restarting": True, "busy": 1}
        await asyncio.sleep(0.5)
        assert stopped == [] and launched == [], "it must not cut a working agent off"
        assert made.hello()["restarting"] is True

        turn.agent = None
        await until(lambda: stopped)
        detached = marker is None
        assert stopped == [{"restart": True, "detached_restart": detached, "service_restart": not detached}]
        assert launched == ([True] if detached else [])
    asyncio.run(go())


def busy_runner():
    runner, adapter, stopped, launched = booted()
    agent = SimpleNamespace(get_activity_summary=lambda: {"seconds_since_activity": 0.0})
    turn = runner._session_state("agent:main:lekora:dm:default").turn
    turn.agent = agent
    made = module.Restart.from_hermes(lambda: adapter.gateway_runner)
    return runner, made, turn, stopped, launched


@pytest.mark.parametrize("waiting_first", [False, True])
@pytest.mark.parametrize("marker", ["INVOCATION_ID", None])
def test_now_stops_without_waiting_even_when_a_restart_is_waiting(hermes, monkeypatch, marker, waiting_first):
    if marker:
        monkeypatch.setenv(marker, "set-by-a-service")

    async def go():
        runner, made, turn, stopped, launched = busy_runner()
        detached = marker is None
        how = {"restart": True, "detached_restart": detached, "service_restart": not detached}
        if waiting_first:
            made.answer("hermes.restart", {"boot": module.BOOT}, "phone")
            await asyncio.sleep(0.3)
            assert stopped == []
        assert made.answer("hermes.restart", {"boot": module.BOOT, "now": True}, "phone")["restarting"] is True
        await until(lambda: stopped)
        assert stopped == [how] and turn.agent is not None  # the agent was still working
        assert launched == ([True] if detached else [])
        assert runner.request_restart(detached=detached, via_service=not detached) is False  # no second one
        turn.agent = None
        await asyncio.sleep(0.4)  # the wait that was already going ends on its own, the same way
        assert all(call == how for call in stopped)
    asyncio.run(go())


@pytest.mark.parametrize("marker", ["INVOCATION_ID", None])
def test_hermes_own_stop_marks_the_cut_off_chat_to_be_picked_up_again(hermes, monkeypatch, marker, tmp_path):
    """``now`` through Hermes' own ``stop``, all of it: only the helper's process and the sweep that kills
    tool processes are records."""
    if marker:
        monkeypatch.setenv(marker, "set-by-a-service")
    swept = []
    monkeypatch.setattr(GatewayShutdownMixin, "_stop_kill_tool_subprocesses",
                        staticmethod(lambda phase: swept.append(phase) or []))
    launched = []
    real_popen = subprocess.Popen

    def popen(argv, **kwargs):
        if argv[:1] == ["/usr/bin/xcode-select"]:  # Hermes 1.x looks for git
            return real_popen(argv, **kwargs)
        launched.append(argv)
    monkeypatch.setattr(subprocess, "Popen", popen)
    program = tmp_path / "hermes-in-a-test"  # Hermes 1.x won't start a helper for a program that isn't there
    program.write_text("")
    monkeypatch.setattr(hermes_run, "_resolve_hermes_bin", lambda: [str(program)])

    async def go():
        runner = GatewayRunner(GatewayConfig())
        source = SessionSource(platform=Platform(PLATFORM_NAME), chat_id="default", chat_type="dm",
                               user_id="lekora-owner")
        entry = runner.session_store.get_or_create_session(source)
        interrupted = []
        runner._session_state(entry.session_key).turn.agent = SimpleNamespace(
            interrupt=lambda message=None: interrupted.append(message),
            get_activity_summary=lambda: {"seconds_since_activity": 0.0})
        made = module.Restart.from_hermes(lambda: runner)

        assert made.answer("hermes.restart", {"boot": module.BOOT, "now": True}, "phone")["busy"] == 1
        await asyncio.wait_for(runner._shutdown_event.wait(), 20)
        await until(lambda: runner._stop_task is not None and runner._stop_task.done(), 20)
        after = runner.session_store.lookup_by_session_key(entry.session_key)
        assert after.resume_pending and after.resume_reason == "restart_timeout"
        assert after.resume_reason in GatewayRunner._AUTO_RESUME_REASONS  # Hermes continues it on its next start
        assert interrupted and swept
        if marker is None:  # one helper, however many times Hermes' path comes by
            assert len(launched) == 1 and "hermes-in-a-test gateway restart" in launched[0][-1]
            assert runner.exit_code is None
        else:  # the service manager is told to start it again
            assert launched == [] and runner.exit_code is not None
    asyncio.run(go())
