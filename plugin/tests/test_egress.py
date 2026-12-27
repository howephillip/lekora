"""The sign-in browser's only way out (docs/vault.md): public addresses, and the one host the user typed. Real
sockets on this computer; no internet."""

import contextlib
import ipaddress
import socket
import threading

import pytest

from lekora.egress import Guard, ours


def resolver(table):
    def resolve(host, port, type=None):
        if host not in table:
            raise socket.gaierror("no such host")
        return [(None, None, None, "", (address, port)) for address in table[host]]
    return resolve


def guard(table, typed="typed.example", **kw):
    kw.setdefault("upstream", {})
    return Guard(typed, resolve=resolver(table), **kw)


@pytest.mark.parametrize("address", [
    "127.0.0.1", "10.0.0.5", "192.168.1.1", "172.16.0.1", "100.64.0.1", "0.0.0.0", "::1", "fd00::1", "fe80::1",
    "::ffff:127.0.0.1", "::ffff:10.0.0.1", "64:ff9b::a00:1", "2002:7f00:1::",
])
def test_a_page_cannot_reach_this_computer_or_its_network(address):
    assert guard({"evil.example": [address]}).addresses("evil.example", 80) == []
    assert guard({"evil.example": ["93.184.216.34", address]}).addresses("evil.example", 80) == []


def test_public_addresses_and_the_typed_host_are_let_through():
    table = {"example.com": ["93.184.216.34"], "typed.example": ["192.168.1.1"], "xn--fa-hia.de": ["10.0.0.1"],
             "fass.de": ["10.0.0.2"]}
    assert guard(table).addresses("example.com", 443) == ["93.184.216.34"]
    assert guard(table).addresses("TYPED.example", 443) == ["192.168.1.1"]
    assert guard(table, typed="faß.de").addresses("xn--fa-hia.de", 80) == ["10.0.0.1"]
    assert guard(table, typed="faß.de").addresses("fass.de", 80) == []


def test_this_computers_own_public_address_is_refused_unless_typed():
    table = {"evil.example": ["93.184.216.34"], "typed.example": ["93.184.216.34"],
             "six.example": ["2600:1f00:1::99"]}
    mine = lambda ip: str(ip) in ("93.184.216.34", "2600:1f00:1::99")
    g = guard(table, own=mine)
    assert g.addresses("evil.example", 80) == [] and g.addresses("six.example", 80) == []
    assert g.addresses("typed.example", 80) == ["93.184.216.34"]


def test_what_counts_as_this_computers_own():
    address = ipaddress.ip_address
    assert ours(address("127.0.0.1")) and not ours(address("93.184.216.34"))
    own = lambda ip: ["2600:1f00:1:2::1", "fe80::1%en0", "::1"]
    assert ours(address("2600:1f00:1:2:aaaa:bbbb:cccc:dddd"), own)  # a neighbour in its /64
    assert not ours(address("2600:1f00:1:3::1"), own)


def test_this_computers_real_addresses_are_refused():
    """Whatever they are here: found the way another program would find them."""
    psutil = pytest.importorskip("psutil")
    own = [a.address.split("%")[0] for found in psutil.net_if_addrs().values() for a in found
           if a.family in (socket.AF_INET, socket.AF_INET6)]
    assert own and all(ours(ipaddress.ip_address(a)) for a in own)
    assert all(Guard("typed.example", upstream={}).addresses(a, 80) == [] for a in own)


def test_a_public_name_that_turns_private_is_refused():
    table = {"typed.example": ["93.184.216.34"]}
    g = guard(table)
    assert g.addresses("typed.example", 443)
    table["typed.example"] = ["127.0.0.1"]
    assert g.addresses("typed.example", 443) == []


def test_where_cloud_machines_keep_secrets_is_never_reached():
    for address in ("169.254.169.254", "::ffff:169.254.169.254"):
        assert guard({"typed.example": [address]}).addresses("typed.example", 80) == []
    blocked = guard({"typed.example": ["93.184.216.34"]}, blocked=lambda url: "typed" in url)
    assert blocked.addresses("typed.example", 80) == []
    assert guard({}).addresses("nowhere.example", 80) == []


# ---- the proxy itself -------------------------------------------------------------------

class Server:
    """Answers every connection the same way and keeps what it was sent."""

    def __init__(self, answer=b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi"):
        self.heard, self.answer = [], answer
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        while True:
            try:
                client, _ = self.listener.accept()
            except OSError:
                return
            with client:
                client.settimeout(5)
                self.heard.append(client.recv(65536))
                with contextlib.suppress(OSError):
                    client.sendall(self.answer)

    def close(self):
        self.listener.close()


def through(port, request):
    with socket.create_connection(("127.0.0.1", port), 5) as sock:
        sock.sendall(request)
        got = b""
        while True:
            more = sock.recv(65536)
            if not more:
                return got
            got += more


@pytest.fixture
def running():
    made = []

    def start(typed="127.0.0.1", **kw):
        kw.setdefault("upstream", {})
        made.append(Guard(typed, **kw))
        return made[-1].start()
    yield start
    for g in made:
        g.close()


@pytest.fixture
def server():
    s = Server()
    yield s
    s.close()


def get(host, port, extra=""):
    return f"GET http://{host}:{port}/a?b=1 HTTP/1.1\r\nHost: {host}:{port}\r\n{extra}\r\n".encode()


def test_the_typed_host_is_reached_and_another_name_for_this_computer_is_not(running, server):
    port = running()
    got = through(port, get("127.0.0.1", server.port, "Proxy-Connection: keep-alive\r\n"))
    assert got.endswith(b"hi")
    assert server.heard[0].startswith(b"GET /a?b=1 HTTP/1.1\r\n") and b"Proxy-" not in server.heard[0]
    assert through(port, get("localhost", server.port)).startswith(b"HTTP/1.1 403")
    assert through(port, f"CONNECT localhost:{server.port} HTTP/1.1\r\n\r\n".encode()).startswith(b"HTTP/1.1 403")
    assert through(port, b"GET /not-a-proxy-request HTTP/1.1\r\n\r\n") == b""
    assert through(port, get("127.0.0.1", server.port, "Transfer-Encoding: chunked\r\n")) == b""
    assert len(server.heard) == 1


def test_a_second_request_on_the_same_connection_goes_nowhere(running, server):
    port = running()
    got = through(port, get("127.0.0.1", server.port) + get("localhost", server.port))
    assert got.endswith(b"hi") and len(server.heard) == 1 and b"localhost" not in server.heard[0]


def test_a_tunnel_carries_bytes_to_an_allowed_host(running):
    echo = Server(answer=b"from the far side")
    port = running()
    with socket.create_connection(("127.0.0.1", port), 5) as sock:
        sock.sendall(f"CONNECT 127.0.0.1:{echo.port} HTTP/1.1\r\n\r\n".encode())
        assert sock.recv(4096).startswith(b"HTTP/1.1 200")
        sock.sendall(b"hello")
        assert sock.recv(4096) == b"from the far side"
    assert echo.heard == [b"hello"]
    echo.close()


def test_the_computers_own_proxy_is_used_after_the_same_check(running):
    upstream = Server(answer=b"HTTP/1.1 200 OK\r\n\r\n")
    port = running(upstream={"https": f"http://someone:not-a-real-password@127.0.0.1:{upstream.port}"},
                   typed="typed.example", resolve=resolver({"example.com": ["93.184.216.34"],
                                                           "inside.example": ["10.0.0.1"]}))
    assert through(port, b"CONNECT inside.example:443 HTTP/1.1\r\n\r\n").startswith(b"HTTP/1.1 403")
    assert upstream.heard == []
    assert through(port, b"CONNECT example.com:443 HTTP/1.1\r\n\r\n").startswith(b"HTTP/1.1 200")
    assert upstream.heard[0].startswith(b"CONNECT example.com:443 HTTP/1.1\r\n")
    assert b"Proxy-Authorization: Basic " in upstream.heard[0]
    upstream.close()


def test_closing_ends_it(running, server):
    g = Guard("127.0.0.1", upstream={})
    port = g.start()
    g.close()
    with pytest.raises(OSError):
        through(port, get("127.0.0.1", server.port))
