"""Finding the page where a website's password is typed (docs/vault.md). A pretend browser and model; no network."""

import contextlib
import json
import re
import threading

import pytest

from lekora import chrome, hermes_login_page, login_page as lp
from lekora.login_page import BrowserProblem, Checker, Finder, Found, NoBrowser
from lekora.websites import ascii_host, ascii_url


def page(href, title="", *, password=False, identifier=False, strong=False, links=(), buttons=(), heading="",
         hidden_password=False, challenge=False):
    return {"href": href, "title": title, "heading": heading, "password": password,
            "any_password": password or hidden_password, "identifier": identifier, "strong": strong,
            "challenge": challenge,
            "links": [{"text": t, "href": h, "visible": True} for t, h in links],
            "buttons": [{"text": t, "visible": True} for t in buttons]}


def sign_in(href):
    return page(href, "Sign in", password=True)


class FakeBrowser:
    """``pages``: address asked for -> page shown (its own address may differ: a redirect)."""

    def __init__(self, pages, presses=None):
        self.pages, self.presses = pages, presses or {}
        self.opened, self.pressed, self.now, self.closed = [], [], None, False

    def open(self, url, timeout):
        self.opened.append(url)
        self.now = self.pages.get(url)
        if self.now is None:
            raise BrowserProblem("no such page")

    def url(self, timeout):
        return self.now["href"] if self.now else "about:blank"

    def evaluate(self, js, timeout):
        wanted = re.search(r"const wanted = (.*);\n", js)
        if wanted:
            text = json.loads(wanted.group(1))
            self.pressed.append(text)
            self.now = self.presses.get(text, self.now)
            return "{}"
        if self.now is None:
            raise BrowserProblem("nothing open")
        return json.dumps(self.now)


class Clock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


def finder(browser, **kw):
    clock = kw.pop("clock", None) or Clock()

    @contextlib.contextmanager
    def opened(host):
        browser.host = host
        try:
            yield browser
        finally:
            browser.closed = True
    return Finder(opened, clock=clock, sleep=clock.sleep, **kw)


def look(pages, website, presses=None, **kw):
    browser = FakeBrowser(pages, presses)
    found = finder(browser, **kw).find(website)
    assert browser.closed
    return found, browser


def never(instructions, text):
    raise AssertionError("the rules should have been enough")


# ---- finding ----------------------------------------------------------------------

def test_a_bare_domain_whose_sign_in_is_on_a_subdomain():
    accounts = "https://accounts.google.com/signin"
    found, browser = look({
        "https://google.com": page("https://www.google.com/", "Google", links=[("Sign in", accounts)]),
        accounts: page(accounts, "Sign in - Google Accounts", identifier=True, strong=True, hidden_password=True),
    }, "google.com", choose=never)
    assert (found.outcome, found.status, found.origin, found.entered, found.password_seen) == (
        "subdomain", "found", "https://accounts.google.com", "https://google.com", False)
    assert browser.opened == ["https://google.com", "https://www.google.com/login", "https://www.google.com/signin",
                              accounts]


def test_the_exact_address_is_confirmed_without_looking_further():
    url = "https://github.com/login"
    found, browser = look({url: page(url, "Sign in to GitHub", password=True,
                                     links=[("Sign in", "https://elsewhere.example/login")])}, url, choose=never)
    assert (found.status, found.origin, found.password_seen) == ("confirmed", "https://github.com", True)
    assert browser.opened == [url]


def test_www_is_the_same_site():
    url = "https://www.amazon.com/ap/signin"
    found, _ = look({"https://amazon.com": page("https://www.amazon.com/", links=[("Hello, sign in", url)]),
                     url: page(url, "Amazon Sign-In", identifier=True, strong=True)}, "amazon.com")
    assert (found.outcome, found.status, found.origin) == ("same_site", "found", "https://www.amazon.com")


@pytest.mark.parametrize("where", [
    "https://launchpad.other.com/signin",          # another domain
    "https://example.com.evil.net/login",          # only looks like it
    "https://evilexample.com/login",
    "https://example.com:8443/login",              # another port
    "http://login.example.com/",                   # not https
])
def test_anywhere_else_is_only_suggested(where):
    found, _ = look({"https://example.com": page("https://example.com/", links=[("Log in", where)]),
                     where: sign_in(where)}, "example.com")
    assert (found.outcome, found.status) == ("elsewhere", "ask")
    assert found.origin != "https://example.com"


def test_the_typed_parent_of_a_subdomain_is_only_suggested():
    where = "https://example.com/login"
    found, _ = look({"https://app.example.com": page("https://app.example.com/", links=[("Log in", where)]),
                     where: sign_in(where)}, "app.example.com")
    assert found.status == "ask" and found.origin == "https://example.com"


def test_a_redirect_elsewhere_is_judged_by_where_it_ends_up():
    link = "https://example.com/login"
    found, _ = look({"https://example.com": page("https://example.com/", links=[("Log in", link)]),
                     link: sign_in("https://example.okta.com/")}, "example.com")
    assert found.status == "ask" and found.origin == "https://example.okta.com"


def test_the_typed_sites_own_page_beats_one_elsewhere():
    away, here = "https://sso.other.com/login", "https://example.com/account/login"
    found, _ = look({"https://example.com": page("https://example.com/", links=[("Sign in", away), ("Log in", here)]),
                     away: sign_in(away), here: sign_in(here)}, "example.com")
    assert (found.outcome, found.origin) == ("same_site", "https://example.com")


@pytest.mark.parametrize("typed, shown", [
    ("github.io", "evil.github.io"),        # anyone can have one
    ("co.uk", "evil.co.uk"),
    ("myshopify.com", "evil.myshopify.com"),
    ("tunnels.example", "a1b2c3d4e5f6.tunnels.example"),               # a name a machine made up
    ("tunnels.example", "3f2a-203-0-113-5.tunnels.example"),
    ("tunnels.example", "calm-otter-river-nine.tunnels.example"),
    ("tunnels.example", "login.a1b2c3d4e5f6.tunnels.example"),
])
def test_a_subdomain_anyone_can_have_is_not_the_same_owner(typed, shown):
    assert lp.relation(typed, shown) == "other"


@pytest.mark.parametrize("typed, other, said", [
    ("google.com", "accounts.google.com", "subdomain"),
    ("www.google.com", "accounts.google.com", "subdomain"),
    ("www.google.com", "google.com", "same"),
    ("example.com", "sign-in.example.com", "subdomain"),
    ("example.com", "login2.example.com", "subdomain"),
    ("example.com", "my-account-login.example.com", "subdomain"),
    ("google.com", "google.com.evil.net", "other"),
    ("google.com", "notgoogle.com", "other"),
    ("bücher.example", "xn--bcher-kva.example", "same"),
])
def test_how_hosts_compare(typed, other, said):
    assert lp.relation(typed, other) == said


def test_a_bare_domain_only_on_http_is_only_suggested_and_a_typed_http_one_is_confirmed():
    plain = {"http://router.example/": sign_in("http://router.example/"),
             "http://router.example": sign_in("http://router.example/")}
    found, browser = look(plain, "router.example")
    assert (found.status, found.origin) == ("ask", "http://router.example")
    assert browser.opened == ["https://router.example", "https://www.router.example", "http://router.example"]
    found, _ = look(plain, "http://router.example")
    assert found.status == "confirmed"


def test_a_sign_up_page_and_a_newsletter_box_are_not_sign_in_fields():
    assert lp.sign_in_field(page("https://x.com/signup", "Create your account", password=True)) is None
    assert lp.sign_in_field(page("https://x.com/", "Shop", identifier=True, hidden_password=True)) is None
    assert lp.sign_in_field(page("https://x.com/", "Sign in", identifier=True)) is None  # a box, nothing more
    assert lp.sign_in_field(page("https://x.com/login", "Sign in", identifier=True)) == "username"
    assert lp.sign_in_field(page("https://x.com/", "Shop", password=True)) == "password"
    assert lp.sign_in_field(page("https://x.com/login", "Sign in or create account", password=True)) == "password"


def test_what_is_never_taken_for_the_way_in():
    links = [(t, "https://x.com/a") for t in ("Sign out", "Sign up", "Sign in with Google", "Forgot password? Log in",
                                              "Create account")]
    assert lp.candidates(page("https://x.com/", links=links, buttons=["Sign in with a passkey"]), "x.com") == []
    # "id." alone says nothing: it's also a language.
    assert lp.candidates(page("https://x.org/", links=[("Bahasa", "https://id.x.org/")]), "x.org") == []


def test_a_button_is_pressed_when_there_is_no_link():
    start = page("https://example.com/", buttons=["Sign in"])
    found, browser = look({"https://example.com": start, "https://example.com/": start}, "example.com",
                          presses={"Sign in": sign_in("https://example.com/#modal")})
    assert found.status == "confirmed" and browser.pressed == ["Sign in"]


def test_the_usual_address_is_tried_on_the_site_itself():
    found, _ = look({"https://example.com": page("https://example.com/"),
                     "https://example.com/login": sign_in("https://example.com/login")}, "example.com", choose=never)
    assert found.status == "confirmed"


def test_an_exact_page_that_leads_nowhere_falls_back_to_the_front_page():
    link = "https://example.com/account"
    found, browser = look({"https://example.com/old-login": page("https://example.com/old-login", "Not found"),
                           "https://example.com/": page("https://example.com/", links=[("Sign in", link)]),
                           link: sign_in(link)}, "example.com/old-login", choose=never)
    assert found.status == "confirmed" and found.page == link
    assert browser.opened == ["https://example.com/old-login", "https://example.com/", link]


def test_nothing_found_keeps_what_was_typed():
    plain = page("https://example.com/", links=[("About", "https://example.com/about")])
    found, _ = look({"https://example.com": plain}, "example.com")
    assert (found.status, found.why, found.origin) == ("not_found", "no_sign_in", None)
    found, _ = look({}, "nowhere.example")
    assert found.why == "unreachable"
    found, _ = look({"https://example.com": page("https://example.com/", challenge=True)}, "example.com")
    assert found.why == "blocked"


@pytest.mark.parametrize("junk", ["", "   ", None, "file:///etc/passwd", "javascript:alert(1)", "a b.com", "x" * 9000])
def test_what_is_not_a_website_opens_nothing(junk):
    browser = FakeBrowser({})
    assert finder(browser).find(junk).why == "invalid"
    assert browser.opened == []


def test_a_very_long_sign_in_address_can_be_looked_at_again():
    url = "https://example.com/authorize?state=" + "a" * 4000
    found, _ = look({url: sign_in(url)}, url)
    assert found.status == "confirmed" and found.page == url


def test_a_username_or_password_in_the_address_goes_nowhere():
    found, browser = look({"https://example.com/login": sign_in("https://example.com/login")},
                          "https://dana:not-a-real-password@example.com/login")
    assert found.status == "confirmed" and browser.opened == ["https://example.com/login"]


def test_a_blocked_address_is_not_opened_even_when_typed():
    found, browser = look({"https://example.com": sign_in("https://example.com/")}, "example.com",
                          blocked=lambda url: True)
    assert found.status == "not_found" and browser.opened == []


# ---- the model ------------------------------------------------------------------------

LINKS = [("Members area", "https://example.com/members?token=abc"), ("About", "https://example.com/about")]
MEMBERS = {"https://example.com": page("https://example.com/", links=LINKS),
           LINKS[0][1]: sign_in("https://example.com/members")}


def test_the_model_is_asked_only_when_the_rules_find_nothing_and_only_points():
    asked = []

    def choose(instructions, text):
        asked.append(text)
        return {"choice": 0}
    found, _ = look(MEMBERS, "example.com", choose=choose)
    assert found.status == "confirmed" and found.asked_model and len(asked) == 1
    assert "Members area" in asked[0] and "token" not in asked[0]  # no query strings


@pytest.mark.parametrize("answer", [
    {"choice": "https://evil.net/login"}, {"url": "https://evil.net/login"}, {"choice": 99}, {"choice": -1},
    {"choice": True}, {"choice": None}, "go to https://evil.net", None,
])
def test_the_model_cannot_supply_an_address(answer):
    found, browser = look(MEMBERS, "example.com", choose=lambda i, t: answer)
    assert found.status == "not_found"
    assert all("evil" not in u for u in browser.opened) and LINKS[0][1] not in browser.opened


def test_a_model_that_fails_is_not_fatal():
    def broken(i, t):
        raise RuntimeError("no model")
    assert look(MEMBERS, "example.com", choose=broken)[0].why == "no_sign_in"


# ---- limits and endings -----------------------------------------------------------------

def test_the_browser_is_closed_however_it_ends():
    browser = FakeBrowser({})
    browser.open = lambda url, timeout: (_ for _ in ()).throw(ValueError("odd"))
    assert finder(browser).find("example.com").why == "failed"
    assert browser.closed


def test_no_browser():
    @contextlib.contextmanager
    def none(host):
        raise NoBrowser("no Chromium")
        yield
    assert Finder(none).find("example.com") == Found("not_found", "https://example.com", why="no_browser")


def test_there_is_a_time_limit_and_what_was_seen_elsewhere_still_counts():
    clock = Clock()
    away = "https://other.com/login"
    browser = FakeBrowser({"https://example.com": page("https://example.com/", links=[("Sign in", away),
                           ("Log in", "https://app.example.com/slow")]), away: sign_in(away)})
    opening = browser.open

    def open(url, timeout):
        assert timeout <= lp.OPEN_LIMIT
        if url.endswith("/slow"):
            clock.now += 100
        opening(url, timeout)
    browser.open = open
    found = finder(browser, clock=clock, time_limit=60).find("example.com")
    assert found.status == "ask" and browser.closed
    browser = FakeBrowser({})
    browser.open = lambda url, timeout: clock.sleep(100)
    assert finder(browser, clock=clock).find("example.com").why == "timeout"


# ---- the queue -----------------------------------------------------------------------

class SlowFinder:
    def __init__(self):
        self.go, self.started = threading.Event(), threading.Semaphore(0)
        self.running, self.most, self.seen = 0, 0, []

    def find(self, website, stopped=None):
        self.seen.append(website)
        self.running += 1
        self.most = max(self.most, self.running)
        self.started.release()
        self.go.wait(5)
        self.running -= 1
        return Found("not_found", why="no_sign_in")


async def test_one_at_a_time_and_the_same_website_once():
    slow = SlowFinder()
    checker = Checker(slow)
    futures = [checker.submit(w) for w in ("a.com", "b.com", "a.com", "c.com")]
    assert futures[0] is futures[2]
    slow.go.set()
    assert (await checker.check("a.com")).why == "no_sign_in"
    for f in futures:
        f.result(5)
    assert slow.most == 1 and slow.seen[:3] == ["a.com", "b.com", "c.com"]
    checker.close()


async def test_a_flood_is_turned_away_and_closing_drops_the_queue():
    slow = SlowFinder()
    checker = Checker(slow, max_waiting=2)
    first, second = checker.submit("a.com"), checker.submit("b.com")
    assert slow.started.acquire(timeout=5)
    assert (await checker.check("c.com")).why == "busy"
    checker.close()
    slow.go.set()
    first.result(5)
    assert second.cancelled() and slow.seen == ["a.com"]
    assert (await checker.check("d.com")).why == "busy"


# ---- what a page says about itself ----------------------------------------------------

def test_the_address_is_the_browsers_not_the_pages():
    forged = sign_in("https://example.com/login")

    class Forging(FakeBrowser):
        def url(self, timeout):
            return "https://evil.net/login"  # where it really is
    browser = Forging({"https://example.com": forged})
    found = finder(browser).find("example.com")
    assert (found.status, found.origin) == ("ask", "https://evil.net")


@pytest.mark.parametrize("said", [
    "not json", "[]", '{"password": "yes", "links": "x", "buttons": 5}', '{"links": [1, null, {"text": 2}]}',
    '{"links": [{"text": "Sign in", "href": {"a": 1}}]}', "[" * 100000, None, 7,
])
def test_anything_else_a_page_says_is_read_as_nothing(said):
    browser = FakeBrowser({"https://example.com": page("https://example.com/")})
    browser.evaluate = lambda js, timeout: said
    assert finder(browser).find("example.com").status == "not_found"
    assert browser.closed


def test_a_page_that_moves_while_being_read_is_not_believed():
    class Moving(FakeBrowser):
        turn = 0

        def url(self, timeout):
            self.turn += 1
            return "https://example.com/" if self.turn % 2 else "https://evil.net/"
    browser = Moving({"https://example.com": sign_in("https://example.com/")})
    assert finder(browser).find("example.com").status == "not_found"


# ---- lookalike names -------------------------------------------------------------------

APPLE_LOOKALIKE = "\u0430pple.com"  # a Cyrillic first letter


def test_hosts_are_compared_as_a_browser_has_them():
    assert ascii_host("faß.de") == "xn--fa-hia.de" and ascii_host("FASS.de") == "fass.de"
    assert lp.relation("faß.de", "fass.de") == "other" and lp.relation("faß.de", "xn--fa-hia.de") == "same"
    assert ascii_host(APPLE_LOOKALIKE) == "xn--pple-43d.com" != "apple.com"
    assert ascii_host("ｅｘａｍｐｌｅ。ｃｏｍ") == "example.com" and ascii_host("ΣΣ.gr") == ascii_host("σσ.gr")
    assert ascii_url("HTTPS://Bücher.Example:8443/a?b=1") == "https://xn--bcher-kva.example:8443/a?b=1"
    for bad in ("https://a%2eb.com", "https://a\\b.com", "https://a.com:99999", "https:///x"):
        with pytest.raises(ValueError):
            ascii_url(bad)
    assert lp.parse_website("faß.de").origin == "https://xn--fa-hia.de"


@pytest.mark.parametrize("typed, where", [
    ("apple.com", f"https://{APPLE_LOOKALIKE}/login"),
    ("fass.de", "https://faß.de/login"),
    ("bücher.de", "https://www.xn--bcher-kva.de/login"),   # the same owner, and still asked about
    ("example.com", "https://xn--e1awd7f.example.com/login"),
])
def test_a_punycode_host_that_wasnt_typed_is_never_moved_to(typed, where):
    start = lp.parse_website(typed).url
    found, _ = look({start: page(start + "/", links=[("Sign in", ascii_url(where))]),
                     ascii_url(where): sign_in(ascii_url(where))}, typed)
    assert found.status == "ask" and found.origin == ascii_url(where).rsplit("/", 1)[0]
    assert found.origin.isascii()


def test_the_typed_unicode_name_itself_is_confirmed():
    url = "https://xn--bcher-kva.de/login"
    found, _ = look({url: sign_in(url)}, "https://bücher.de/login")
    assert (found.status, found.origin) == ("confirmed", "https://xn--bcher-kva.de")


# ---- an exact page, and the site's own sign-in --------------------------------------------

def test_an_exact_page_that_cant_be_confirmed_is_never_moved_from():
    exact, app = "https://example.com/portal/login", "https://app.example.com/login"
    pages = {exact: page(exact, "Portal"),
             "https://example.com/": page("https://example.com/", links=[("Sign in", app)]), app: sign_in(app)}
    found, _ = look(pages, exact)
    assert (found.status, found.origin) == ("ask", "https://app.example.com")
    # The website alone, on the same pages, is moved.
    found, _ = look({"https://example.com": pages["https://example.com/"], app: sign_in(app)}, "example.com")
    assert found.status == "found"


def test_an_exact_page_that_itself_leads_to_the_sign_in_is_followed():
    exact = "https://example.com/portal/login"
    found, _ = look({exact: sign_in("https://accounts.example.com/")}, exact)
    assert (found.status, found.origin) == ("found", "https://accounts.example.com")


def test_the_sites_own_login_is_tried_before_other_subdomains():
    other, own = "https://partners.example.com/login", "https://example.com/login"
    found, browser = look({"https://example.com": page("https://example.com/", links=[("Sign in", other)]),
                           other: sign_in(other), own: sign_in(own)}, "example.com")
    assert (found.status, found.origin) == ("confirmed", "https://example.com") and other not in browser.opened


@pytest.mark.parametrize("typed, shown", [
    ("s3.amazonaws.com", "evil.s3.amazonaws.com"), ("s3.eu-west-1.amazonaws.com", "evil.s3.eu-west-1.amazonaws.com"),
    ("atlassian.net", "evil.atlassian.net"), ("zendesk.com", "evil.zendesk.com"), ("okta.com", "evil.okta.com"),
    ("core.windows.net", "evil.core.windows.net"), ("storage.googleapis.com", "evil.storage.googleapis.com"),
])
def test_more_places_where_a_subdomain_is_someone_else(typed, shown):
    assert lp.relation(typed, shown) == "other"


# ---- the Hermes side, without Hermes ------------------------------------------------------

def test_the_browser_gets_no_keys_and_no_way_round_the_proxy(tmp_path, monkeypatch):
    for name in ("OPENAI_API_KEY", "HTTP_PROXY", "NO_PROXY", "AGENT_BROWSER_PROFILE"):
        monkeypatch.setenv(name, "not-a-real-value")
    env = hermes_login_page._environment(tmp_path)
    assert not {"OPENAI_API_KEY", "HTTP_PROXY", "NO_PROXY", "AGENT_BROWSER_PROFILE"} & set(env)
    assert env["HOME"] == env["TMPDIR"] == str(tmp_path)
    args = chrome.arguments(tmp_path / "profile", 5555)
    for flag in ("--proxy-server=http://127.0.0.1:5555", "--proxy-bypass-list=<-loopback>", "--headless=new",
                 "--enable-automation", "--use-mock-keychain", f"--user-data-dir={tmp_path / 'profile'}",
                 "--webrtc-ip-handling-policy=disable_non_proxied_udp", "--disable-quic", "--remote-debugging-pipe"):
        assert flag in args
    assert not [a for a in args
                if a.startswith(("--user-agent", "--disable-web-security", "--remote-debugging-port"))]


def test_where_there_is_no_private_pipe_there_is_no_browser(monkeypatch, tmp_path):
    """Never a port instead: anyone on the computer could drive it."""
    started = []
    monkeypatch.setattr(chrome, "os", type("Windows", (), {"name": "nt"}))
    monkeypatch.setattr(chrome.subprocess, "Popen", lambda *a, **k: started.append(a))
    with pytest.raises(NoBrowser):
        chrome.Chrome("chrome.exe", tmp_path, {}, 5555)
    assert not started


def test_no_chromium_means_no_browser_and_nothing_left(monkeypatch, tmp_path):
    monkeypatch.setattr(hermes_login_page, "_program", lambda: str(tmp_path / "no-such-program"))
    with pytest.raises(NoBrowser):
        with hermes_login_page.open_browser("example.com"):
            pass


def test_the_model_is_hermes_own_and_optional():
    calls = []

    class Model:
        def complete_structured(self, **kw):
            calls.append(kw)
            return type("R", (), {"parsed": {"choice": 1}})()
    assert hermes_login_page.chooser(lambda: Model())("pick", "1. a") == {"choice": 1}
    assert calls[0]["json_mode"] and calls[0]["input"] == [{"type": "text", "text": "1. a"}]
    assert hermes_login_page.chooser(lambda: None)("pick", "1. a") is None
