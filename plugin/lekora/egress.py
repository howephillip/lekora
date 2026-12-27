"""The only way out for the browser that looks for sign-in pages: a small proxy on this computer (docs/vault.md).

A page can send a browser anywhere: a redirect, a script, a picture. All of it comes here first, and only public
addresses are let through, and never one of this computer's own, so a web page can't reach this computer or the
network it is on. The one exception is the host the user typed, which may be at home. The name is looked up here and that very address is connected to,
so it can't change in between. Standard library only.
"""

from __future__ import annotations

import base64
import contextlib
import ipaddress
import selectors
import socket
import threading
import urllib.request
from typing import Any, Callable, Optional
from urllib.parse import unquote, urlsplit

from .websites import ascii_host

HEAD_LIMIT = 64 * 1024
CONNECT_LIMIT = 10.0
IDLE_LIMIT = 30.0
_NAT64 = ipaddress.ip_network("64:ff9b::/96")


def _own_ipv6(ip: Any) -> list[str]:
    """This computer's IPv6 addresses (psutil comes with Hermes), and the one it would reach ``ip`` from."""
    found = []
    with contextlib.suppress(ImportError, OSError):
        import psutil
        found = [a.address for addresses in psutil.net_if_addrs().values() for a in addresses
                 if a.family == socket.AF_INET6]
    with contextlib.suppress(OSError), socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as sock:
        sock.connect((str(ip), 80))  # picks a route and an address; sends nothing
        found.append(sock.getsockname()[0])
    return found


def ours(ip: Any, own_ipv6: Callable[[Any], list] = _own_ipv6) -> bool:
    """This computer's own address, though it may look like anyone's: a public one of its own, or (IPv6) a
    neighbour in the same /64, which is its own network."""
    family = socket.AF_INET6 if ip.version == 6 else socket.AF_INET
    with contextlib.suppress(OSError), socket.socket(family, socket.SOCK_DGRAM) as sock:
        sock.bind((str(ip), 0))  # only this computer's own addresses can be bound
        return True
    if ip.version != 6:
        return False
    network = ipaddress.ip_network((int(ip) >> 64 << 64, 64))
    return any(_address(text) in network for text in own_ipv6(ip))


def _address(text: str) -> Any:
    """The address really reached: an IPv6 one can carry an IPv4 one inside it."""
    ip = ipaddress.ip_address(text.split("%")[0])
    if ip.version == 6:
        inside = ip.ipv4_mapped or ip.sixtofour
        if inside is None and ip in _NAT64:
            inside = ipaddress.ip_address(int(ip) & 0xFFFFFFFF)
        ip = inside or ip
    return ip


class Guard:
    def __init__(self, typed_host: str, blocked: Callable[[str], bool] = lambda url: False,
                 resolve: Callable[..., list] = socket.getaddrinfo, upstream: Optional[dict] = None,
                 own: Callable[[Any], bool] = ours) -> None:
        self.typed, self.blocked, self.resolve, self.own = ascii_host(typed_host), blocked, resolve, own
        self.upstream = urllib.request.getproxies() if upstream is None else upstream  # the computer's own proxy
        self._typed_is_public = False
        self._open: set = set()
        self._lock = threading.Lock()
        self._listener: Optional[socket.socket] = None

    def addresses(self, host: str, port: int) -> list[str]:
        """Where ``host`` may be reached: empty if it may not."""
        try:
            host = ascii_host(host)
            if self.blocked(f"http://{f'[{host}]' if ':' in host else host}:{port}/"):
                return []
            found = [info[4][0] for info in self.resolve(host, port, type=socket.SOCK_STREAM)]
            ips = [_address(text) for text in found]
            # Link-local is where cloud machines keep their secrets: never, whoever asked.
            if any(ip.is_link_local or ip.is_multicast or ip.is_unspecified for ip in ips):
                return []
            public = bool(ips) and all(ip.is_global and not self.own(ip) for ip in ips)
            if host != self.typed:
                return found if public else []
            # A typed name that was public and now points here has been switched under us ("DNS rebinding").
            if self._typed_is_public and not public:
                return []
            self._typed_is_public = self._typed_is_public or public
            return found
        except (ValueError, OSError):
            return []

    # ---- the proxy ------------------------------------------------------------------

    def start(self) -> int:
        self._listener = socket.create_server(("127.0.0.1", 0))
        threading.Thread(target=self._accept, args=(self._listener,), daemon=True, name="lekora-egress").start()
        return self._listener.getsockname()[1]

    def close(self) -> None:
        with self._lock:
            listener, self._listener = self._listener, None
            going = list(self._open)
        for sock in [listener, *going]:
            if sock is not None:
                with contextlib.suppress(OSError):
                    sock.shutdown(socket.SHUT_RDWR)
                sock.close()

    def _accept(self, listener: socket.socket) -> None:
        while True:
            try:
                client, _ = listener.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(client,), daemon=True, name="lekora-egress").start()

    def _keep(self, sock: socket.socket) -> socket.socket:
        with self._lock:
            self._open.add(sock)
        return sock

    def _serve(self, client: socket.socket) -> None:
        used = [self._keep(client)]
        try:
            client.settimeout(IDLE_LIMIT)
            head, rest = self._head(client)
            lines = head.decode("latin-1").split("\r\n")
            method, target, version = lines[0].split(" ", 2)
            tunnel = method == "CONNECT"
            url = urlsplit(("//" if tunnel else "") + target)
            if not tunnel and url.scheme != "http":
                raise ValueError("not a proxy request")
            host, port = url.hostname or "", url.port or (443 if tunnel else 80)
            if not tunnel and any(line.partition(":")[0].strip().lower() == "transfer-encoding" for line in lines[1:]):
                raise ValueError("not forwarded")  # before connecting: a refused request reaches nothing
            where = self.addresses(host, port)
            if not where:
                client.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                return
            server, via = self._connect(tunnel, host, port, where)
            used.append(self._keep(server))
            if tunnel:
                client.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
                if rest:
                    server.sendall(rest)
                self._relay(client, server, both=True)
            else:
                self._forward(client, server, method, target if via is not None else
                              (url.path or "/") + (f"?{url.query}" if url.query else ""), version, lines[1:], rest, via)
        except (OSError, ValueError):
            pass
        finally:
            for sock in used:
                with self._lock:
                    self._open.discard(sock)
                sock.close()

    @staticmethod
    def _head(sock: socket.socket) -> tuple[bytes, bytes]:
        data = b""
        while b"\r\n\r\n" not in data:
            more = sock.recv(4096)
            if not more or len(data) > HEAD_LIMIT:
                raise ValueError("no request")
            data += more
        head, _, rest = data.partition(b"\r\n\r\n")
        return head, rest

    def _connect(self, tunnel: bool, host: str, port: int, where: list[str]) -> tuple[socket.socket, Optional[str]]:
        """(the connection, None), or, through the computer's own proxy, (it, that proxy's authorization or "")."""
        proxy = self.upstream.get("https" if tunnel else "http")
        if proxy and not urllib.request.proxy_bypass(host):
            via = urlsplit(proxy if "://" in proxy else "http://" + proxy)
            server = socket.create_connection((via.hostname, via.port or 80), CONNECT_LIMIT)
            auth = ""
            if via.username:
                pair = f"{unquote(via.username)}:{unquote(via.password or '')}".encode()
                auth = "Proxy-Authorization: Basic " + base64.b64encode(pair).decode("ascii") + "\r\n"
            server.settimeout(IDLE_LIMIT)
            if tunnel:
                name = f"[{host}]:{port}" if ":" in host else f"{host}:{port}"
                server.sendall(f"CONNECT {name} HTTP/1.1\r\nHost: {name}\r\n{auth}\r\n".encode("ascii"))
                answer, _ = self._head(server)
                if answer.split(b" ", 2)[1:2] != [b"200"]:
                    server.close()
                    raise OSError("the proxy refused")
            return server, auth
        problem: OSError = OSError("nowhere to connect")
        for address in where:  # the addresses just checked, not the name again
            try:
                server = socket.create_connection((address, port), CONNECT_LIMIT)
                server.settimeout(IDLE_LIMIT)
                return server, None
            except OSError as exc:
                problem = exc
        raise problem

    def _forward(self, client: socket.socket, server: socket.socket, method: str, target: str, version: str,
                 headers: list[str], body: bytes, via: Optional[str]) -> None:
        """One plain request and its answer. Never a second on the same connection: it could name anywhere."""
        kept, length = [], 0
        for line in headers:
            name, _, value = line.partition(":")
            name = name.strip().lower()
            if name == "content-length":
                length = int(value.strip())
            if name != "connection" and not name.startswith("proxy-"):
                kept.append(line)
        head = "\r\n".join([f"{method} {target} {version}", *kept, "Connection: close"])
        server.sendall((head + "\r\n" + (via or "") + "\r\n").encode("latin-1"))
        body = body[:length]
        server.sendall(body)
        left = length - len(body)
        while left > 0:
            more = client.recv(min(left, 65536))
            if not more:
                return
            server.sendall(more)
            left -= len(more)
        self._relay(client, server, both=False)

    @staticmethod
    def _relay(client: socket.socket, server: socket.socket, both: bool) -> None:
        with selectors.DefaultSelector() as waiting:
            waiting.register(server, selectors.EVENT_READ, client)
            waiting.register(client, selectors.EVENT_READ, server if both else None)
            while True:
                ready = waiting.select(IDLE_LIMIT)
                if not ready:
                    return
                for key, _ in ready:
                    data = key.fileobj.recv(65536)
                    if not data or key.data is None:
                        return
                    key.data.sendall(data)
