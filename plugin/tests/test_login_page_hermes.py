"""Finding a sign-in page with Hermes' own Chromium, against pretend websites on this computer (no internet, no
model). Skipped without Hermes or its browser."""

import os
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

pytest.importorskip("tools.browser_tool_install")
psutil = pytest.importorskip("psutil")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from lekora import hermes_login_page as hlp  # noqa: E402
from lekora.login_page import INSPECT_JS, NoBrowser  # noqa: E402

SIGN_IN = ("<title>Sign in</title><h1>Sign in</h1><form><input name=email type=email autocomplete=username>"
           "<input name=pw type=password></form>")
# A page that lies about itself to any script that shares its world.
FORGER = ("""<title>Nothing here</title><body><script>"""
          """JSON.stringify = () => '{"password": true, "href": "https://evil.example/"}';"""
          """Array.prototype.filter = () => [1]; HTMLElement.prototype.checkVisibility = () => true</script>""")
# Tries every way of reaching another name for this computer.
PRYING = ("<title>Prying</title><img src=\"{other}/picture\"><iframe src=\"{other}/frame\"></iframe><script>"
          "fetch('{other}/fetch', {{mode: 'no-cors'}}); new WebSocket('{socket}/socket');"
          "setTimeout(() => location.href = '{other}/navigate', 600)</script>")


class Site(BaseHTTPRequestHandler):
    pages: dict = {}
    seen: list = []

    def do_GET(self):
        self.server.seen.append((self.path, self.headers.get("Cookie")))
        path = self.path.split("?")[0]
        if path in self.server.redirects:
            self.send_response(302)
            self.send_header("Location", self.server.redirects[path])
            self.end_headers()
            return
        body = self.server.pages.get(path)
        self.send_response(200 if body else 404)
        self.send_header("Content-Type", "text/html")
        self.send_header("Set-Cookie", "seen=1; Max-Age=3600")
        self.end_headers()
        self.wfile.write((body or "<title>Not found</title><a href=/>Home</a>").encode())

    def log_message(self, *a):
        pass


@pytest.fixture
def serve(tmp_path, monkeypatch):
    monkeypatch.setenv("HERMES_HOME", str(tmp_path))
    try:
        hlp._program()
    except NoBrowser:
        pytest.skip("Hermes has no browser here")
    made = []

    def start(pages=None, redirects=None):
        server = ThreadingHTTPServer(("127.0.0.1", 0), Site)
        server.pages, server.redirects, server.seen = pages or {}, redirects or {}, []
        server.url = f"http://127.0.0.1:{server.server_port}"
        threading.Thread(target=server.serve_forever, daemon=True).start()
        made.append(server)
        return server
    yield start
    for server in made:
        server.shutdown()


def check(checker, website):
    return checker.submit(website).result(90)


def test_it_finds_the_sign_in_page_and_leaves_nothing_behind(serve, monkeypatch):
    site = serve({
        # A front page drawn by a script, a moment late.
        "/": "<title>Shop</title><body><script>setTimeout(() => { document.body.innerHTML = "
             "'<a href=\"/members\">Sign in</a>'; }, 700)</script>",
        "/members": SIGN_IN})
    made = []

    class Seen(hlp.Chrome):
        def __init__(self, program, folder, *a, **kw):
            super().__init__(program, folder, *a, **kw)
            self.folder = folder
            shell = psutil.Process(self.process.pid)
            made.append((self, [shell, *shell.children(recursive=True)]))
    monkeypatch.setattr(hlp, "Chrome", Seen)
    checker = hlp.checker()
    try:
        for _ in range(2):
            site.seen.clear()
            found = check(checker, site.url)
            assert (found.status, found.origin, found.password_seen) == ("confirmed", site.url, True)
            assert site.seen[0][1] is None  # nothing kept from the time before
    finally:
        checker.close()
    for browser, processes in made:
        assert not browser.folder.exists() and len(processes) > 1
        _, alive = psutil.wait_procs(processes, timeout=5)
        assert not [p for p in alive if p.status() != psutil.STATUS_ZOMBIE]


def test_the_browser_goes_if_hermes_does(serve):
    """The shell that watches it ends everything when its input closes, as it would if Hermes were killed."""
    with hlp.open_browser("127.0.0.1") as browser:
        shell = psutil.Process(browser.process.pid)
        processes = [shell, *shell.children(recursive=True)]
        browser.process.stdin.close()
        _, alive = psutil.wait_procs(processes, timeout=5)
        assert len(processes) > 1 and not [p for p in alive if p.status() != psutil.STATUS_ZOMBIE]


def test_there_is_no_port_to_drive_the_browser_by(serve):
    with hlp.open_browser("127.0.0.1") as browser:
        shell = psutil.Process(browser.process.pid)
        processes = [shell, *shell.children(recursive=True)]
        listening = [c for p in processes for c in p.net_connections(kind="inet") if c.status == psutil.CONN_LISTEN]
        assert len(processes) > 1 and not listening
        assert not list(browser_folder(processes).rglob("DevToolsActivePort"))


def browser_folder(processes):
    from pathlib import Path
    args = next(a for p in processes for a in p.cmdline() if a.startswith("--user-data-dir="))
    return Path(args.split("=", 1)[1])


# Calls between browsers, which by themselves send UDP straight past any proxy.
CALLING = """<title>Calling</title><script>(async () => {{
  const at = '{host}:{port}';
  const a = new RTCPeerConnection({{iceServers: [{{urls: 'stun:' + at}},
    {{urls: 'turn:' + at + '?transport=udp', username: 'a', credential: 'b'}}]}});
  const b = new RTCPeerConnection();
  a.createDataChannel('x');
  await a.setLocalDescription(await a.createOffer()); await b.setRemoteDescription(a.localDescription);
  await b.setLocalDescription(await b.createAnswer()); await a.setRemoteDescription(b.localDescription);
  await a.addIceCandidate({{candidate: 'candidate:1 1 udp 2122260223 {host} {port} typ host', sdpMid: '0'}});
  document.title = 'Called';
}})();</script>"""


def test_no_udp_leaves_the_browser(serve):
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.connect(("192.0.2.1", 9))  # sends nothing
            here = probe.getsockname()[0]  # WebRTC doesn't send to 127.0.0.1
    except OSError:
        pytest.skip("no network address here")
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as listener:
        listener.bind((here, 0))
        listener.settimeout(4)
        site = serve({"/": CALLING.format(host=here, port=listener.getsockname()[1])})
        with hlp.open_browser("127.0.0.1") as browser:
            browser.open(site.url + "/", 20)
            with pytest.raises(TimeoutError):
                listener.recvfrom(4096)
            assert browser.evaluate("document.title", 5) == "Called"  # it did try


def test_a_page_cannot_forge_what_is_read(serve):
    site = serve({"/": FORGER})
    with hlp.open_browser("127.0.0.1") as browser:
        browser.open(site.url + "/", 20)
        said = browser.evaluate(INSPECT_JS, 10)
        assert "evil.example" not in said and '"password":false' in said
        assert browser.url(5) == site.url + "/"
    checker = hlp.checker()
    try:
        assert check(checker, site.url).status == "not_found"
    finally:
        checker.close()


def test_redirects_and_scripts_cannot_reach_another_address_on_this_computer(serve):
    private = serve({"/redirect": SIGN_IN, "/navigate": SIGN_IN, "/picture": "x", "/frame": "x", "/fetch": "x"})
    other = f"http://localhost:{private.server_port}"
    site = serve({"/prying": PRYING.format(other=other, socket=other.replace("http", "ws"))},
                 redirects={"/redirect": other + "/redirect"})
    checker = hlp.checker()
    try:
        for path in ("/redirect", "/prying"):
            assert check(checker, site.url + path).status == "not_found", path
    finally:
        checker.close()
    assert private.seen == [], "a page reached a private address"
    assert [p for p, _ in site.seen if p == "/prying"]


def test_websites_are_written_as_hermes_writes_them():
    from agent.vault_store import normalize_origin

    from lekora.login_page import parse_website
    for typed in ("Example.com", "https://EXAMPLE.com:443/login?x=1", "http://example.com:80", "example.com:8443",
                  "http://127.0.0.1:9000/a"):
        url = typed if "://" in typed else "https://" + typed
        assert parse_website(typed).origin == normalize_origin(url), typed


def test_the_model_is_reached_through_hermes_own_plugin_call():
    """Hermes' real facade with a pretend provider: no model is called."""
    from types import SimpleNamespace

    from agent.plugin_llm import _TrustPolicy, make_plugin_llm_for_test
    sent = []

    def caller(**kw):
        sent.append(kw)
        message = SimpleNamespace(content='{"choice": 0}')
        return "pretend", "pretend", SimpleNamespace(choices=[SimpleNamespace(message=message)], usage=None)
    llm = make_plugin_llm_for_test(plugin_id="lekora", policy=_TrustPolicy(plugin_id="lekora"), sync_caller=caller)
    assert hlp.chooser(lambda: llm)("pick one", "0. Sign in") == {"choice": 0}
    assert sent[0]["max_tokens"] == 200
