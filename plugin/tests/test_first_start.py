"""``hermes lekora pair`` where Lekora isn't answering yet (docs/install.md)."""

import io
from pathlib import Path

import pytest

from lekora.first_start import NOTICE_LIMIT, START_LIMIT, NotStarted, get_ready
from lekora.pairing import bad_host


class Computer:
    """Hermes and Lekora on a pretend computer with a pretend clock."""

    def __init__(self, on=False, running=False, service=False, loads_by_itself=False, starts=True):
        self.on, self.up, self.service = on, running, service
        self.loads_by_itself, self.starts = loads_by_itself, starts
        self.now, self.did, self.lekora_at = 0.0, [], None

    def is_on(self):
        return self.on

    def switch_on(self):
        self.did.append("switch on")
        self.on = True
        if self.up and self.loads_by_itself:
            self.lekora_at = self.now + 3
        return Path("/h/lekora-backups/config/default/config.yaml.1")

    def running(self):
        return self.up

    def is_service(self):
        return self.service

    def start(self):
        self.did.append("start")
        if self.starts:
            self.up, self.lekora_at = True, self.now + 4
        return self.starts

    def restart(self):
        self.did.append("restart")
        self.lekora_at = self.now + 4
        return True

    def answering(self):
        return self.lekora_at is not None and self.now >= self.lekora_at

    def sleep(self, seconds):
        self.now += seconds

    def get_ready(self, answer=True):
        out, self.asked = io.StringIO(), []

        def ask(question, _):
            self.asked.append(question)
            return answer
        try:
            get_ready(self, self.answering, out, ask=ask, sleep=self.sleep, clock=lambda: self.now)
        finally:
            self.said = out.getvalue()


def test_a_brand_new_hermes_is_switched_on_and_started_without_a_question():
    new = Computer()
    new.get_ready()
    assert new.did == ["switch on", "start"] and not new.asked and new.answering()
    assert "lekora-backups" in new.said and "hermes gateway install" in new.said  # it won't be back after a reboot


def test_a_running_hermes_that_loads_it_by_itself_is_left_alone():
    new = Computer(running=True, service=True, loads_by_itself=True)
    new.get_ready()
    assert new.did == ["switch on"] and not new.asked and "gateway install" not in new.said


def test_a_running_hermes_that_needs_it_is_restarted_only_after_a_yes():
    old = Computer(running=True, service=True)
    old.get_ready()
    assert old.did == ["switch on", "restart"] and len(old.asked) == 1
    no = Computer(running=True, service=True)
    with pytest.raises(NotStarted, match="Restart Hermes"):
        no.get_ready(answer=False)
    assert no.did == ["switch on"]


def test_nothing_is_touched_when_lekora_answers():
    fine = Computer(on=True, running=True)
    fine.lekora_at = 0
    fine.get_ready()
    assert fine.did == [] and fine.said == ""


def test_already_on_but_stopped_is_only_started():
    off = Computer(on=True, service=True)
    off.get_ready()
    assert off.did == ["start"] and "gateway install" not in off.said


def test_it_gives_up_and_says_where_to_look():
    broken = Computer(starts=False)
    with pytest.raises(NotStarted, match="hermes logs"):
        broken.get_ready()
    assert broken.now < NOTICE_LIMIT < START_LIMIT


@pytest.mark.parametrize("host, fine", [
    ("my-server.example.com", True), ("10.8.0.2", True), ("fd7a:115c::1", True), ("nas", True),
    ("https://x.example.com", False), ("x.example.com:443", False), ("a b", False), ("", False), ("-x", False),
])
def test_which_extra_addresses_are_accepted(host, fine):
    assert (bad_host(host) is None) is fine
