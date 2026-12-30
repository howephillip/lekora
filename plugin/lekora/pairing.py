"""`hermes lekora pair`: create a one-time invite and show it as QR + link + token.

`hermes lekora devices`: list paired phones and revoke old ones."""

from __future__ import annotations

import re
import shutil
import socket
from dataclasses import dataclass
from datetime import datetime
from typing import Callable, Iterable, Optional, TextIO
from urllib.parse import quote

from .qr import make_qr, render_ansi
from .routes import resolve_candidate_endpoints
from .tls import load_identity, tls_dir_for
from .store import INVITE_TTL, Device, Store

SCHEME = "lekora-pair://pair"


@dataclass(frozen=True)
class Invite:
    token: str
    instance_id: str
    endpoints: list[str]
    uri: str
    expires_at: datetime


def build_invite_uri(token: str, instance_id: str, endpoints: Iterable[str], fingerprint: str) -> str:
    # The whole comma-separated list is percent-encoded as one query value;
    # the app decodes it and splits on commas.
    csv = quote(",".join(endpoints), safe="")
    # fp: the host certificate's fingerprint; the phone accepts only that certificate.
    return (f"{SCHEME}?token={quote(token, safe='')}&instance_id={quote(instance_id, safe='')}"
            f"&endpoints={csv}&fp={quote(fingerprint, safe='')}")


class NoPortYet(RuntimeError):
    """Lekora has never started on this machine, so there is no port to advertise."""


def create_invite(
    store: Store,
    extra_hosts: Iterable[str] = (),
    endpoints_fn: Callable[..., list[str]] = resolve_candidate_endpoints,
) -> Invite:
    port = store.get_persisted_port()
    if not port:
        raise NoPortYet(
            "Lekora has not started yet. Start Hermes with the Lekora platform enabled, "
            "then run this command again.")
    identity = load_identity(tls_dir_for(store.path))
    if identity is None:
        raise NoPortYet(
            "Lekora hasn't created its secure-connection certificate yet. Restart the Hermes "
            "gateway (hermes gateway restart), then run this command again.")
    endpoints = endpoints_fn(port, list(extra_hosts))
    if not endpoints:
        raise RuntimeError(
            "No reachable network address was found. Connect this machine to a network "
            "(or Tailscale), or pass --host <name-or-ip>.")
    token = store.create_invite()
    return Invite(token, store.instance_id, endpoints,
                  build_invite_uri(token, store.instance_id, endpoints, identity.fingerprint),
                  store.now() + INVITE_TTL)


def is_tailscale(endpoint: str) -> bool:
    """A Tailscale address: in 100.64.0.0/10, or a MagicDNS name (….ts.net)."""
    import ipaddress
    from urllib.parse import urlparse
    host = urlparse(endpoint).hostname or ""
    if host.endswith(".ts.net"):
        return True
    try:
        return ipaddress.ip_address(host) in ipaddress.ip_network("100.64.0.0/10")
    except ValueError:
        return False


def format_pairing_output(invite: Invite, show_qr: bool = True, window_lines: Optional[int] = None) -> str:
    parts = []
    if show_qr:
        square = render_ansi(make_qr(invite.uri))
        parts += ["Scan this with the Lekora app:", "", square, ""]
        if window_lines is not None and square.count("\n") + 4 > window_lines:
            parts += ["Can't see the whole square? Make this window taller, or use the link.", ""]
    parts += [
        "Or, on your phone, tap this link (or copy it into Lekora > Paste Code):",
        "",
        invite.uri,
        "",
        "Routes your phone will try: " + ", ".join(invite.endpoints),
        f"This code works once and expires at {invite.expires_at:%H:%M} UTC (30 minutes).",
    ]
    if not any(is_tailscale(e) for e in invite.endpoints):
        parts += ["",
                  "Away from home: this machine isn't on Tailscale, so your phone can reach it only on this "
                  "network. To use Lekora anywhere, install Tailscale here and on your phone (same account): "
                  "https://tailscale.com/download. Lekora picks up the new address by itself; no need to pair again."]
    return "\n".join(parts)


def bad_host(host: str) -> Optional[str]:
    """What's wrong with a ``--host``, or None. A name or address only: the port is Lekora's own."""
    if re.fullmatch(r"[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|[0-9A-Fa-f:]*:[0-9A-Fa-f:.]*", host):
        return None
    return (f"{host!r} isn't a name or address Lekora can use. Give only the name or IP, without https:// or a "
            "port, for example: --host my-server.example.com")


def _gateway_listening(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1):
            return True
    except OSError:
        return False


def run_pair(
    store: Store,
    out: TextIO,
    extra_hosts: Iterable[str] = (),
    show_qr: bool = True,
    listening: Callable[[int], bool] = _gateway_listening,
    get_ready: Optional[Callable[[Callable[[], bool]], None]] = None,
    window_lines: Optional[int] = None,
) -> int:
    """Returns a process exit code. ``get_ready``: switches Lekora on and starts it when it isn't answering."""
    for problem in filter(None, map(bad_host, extra_hosts)):
        print(problem, file=out)
        return 2
    if get_ready is not None:
        def answering() -> bool:
            port = store.get_persisted_port()
            return bool(port) and listening(port) and load_identity(tls_dir_for(store.path)) is not None
        try:
            get_ready(answering)
        except RuntimeError as exc:
            print(str(exc), file=out)
            return 1
    # Never hand out a code for a port nothing listens on: the phone could not connect.
    port = store.get_persisted_port()
    if port and not listening(port):
        print(f"Lekora isn't answering on port {port} on this machine, so a pairing code "
              "would not work.\nStart or restart the Hermes gateway (hermes gateway restart), "
              "then run this command again.", file=out)
        return 1
    try:
        invite = create_invite(store, extra_hosts)
    except (NoPortYet, RuntimeError) as exc:
        print(str(exc), file=out)
        return 1
    print(format_pairing_output(invite, show_qr, window_lines), file=out)
    return 0


# ---- `hermes lekora devices` -----------------------------------------------

def _when(iso: Optional[str]) -> str:
    """'2026-11-07T19:44:05Z' -> '2026-11-07 19:44 UTC'."""
    if not iso:
        return "never"
    return iso.replace("T", " ")[:16] + " UTC"


def format_device_table(devices: list[Device]) -> str:
    if not devices:
        return "No devices are paired yet. Run `hermes lekora pair` to pair the Lekora app."
    header = ("ID", "Name", "Status", "Paired", "Last seen")
    rows = [(d.device_id, d.device_name or "(unnamed)", "active" if d.active else "revoked",
             _when(d.paired_at), _when(d.last_seen_at)) for d in devices]
    widths = [max(len(r[i]) for r in [header, *rows]) for i in range(len(header))]

    def line(cells) -> str:
        return "  ".join(c.ljust(w) for c, w in zip(cells, widths)).rstrip()

    active = sum(d.active for d in devices)
    return "\n".join([line(header), line("-" * w for w in widths), *map(line, rows), "",
                      f"{active} active, {len(devices) - active} revoked. "
                      "Revoke one with: hermes lekora devices --revoke <ID>"])


def run_devices(store: Store, out: TextIO, revoke: Iterable[str] = ()) -> int:
    """Lists devices, or revokes the given IDs. Returns a process exit code."""
    to_revoke = list(revoke)
    if not to_revoke:
        print(format_device_table(store.list_devices()), file=out)
        return 0

    known = {d.device_id: d for d in store.list_devices()}
    code = 0
    for device_id in to_revoke:
        device = known.get(device_id)
        if device is None:
            print(f"No device with ID {device_id}. Run `hermes lekora devices` to see the IDs.",
                  file=out)
            code = 1
        elif store.revoke_device(device_id):
            print(f"Revoked {device_id} ({device.device_name or 'unnamed'}). It is disconnected "
                  "at its next message and must pair again to reconnect.", file=out)
        else:
            print(f"{device_id} was already revoked.", file=out)
    return code


# ---- Hermes CLI wiring (`hermes lekora pair|devices`) ------------------------

def setup_cli(parser) -> None:
    sub = parser.add_subparsers(dest="lekora_command")
    pair = sub.add_parser("pair", help="Pair an iPhone: starts Lekora if it isn't running, then shows a one-time code")
    pair.add_argument("--no-qr", action="store_true", help="Show only the link and code")
    pair.add_argument("--host", action="append", default=[],
                      help="Extra host name or IP to advertise (repeatable)")
    devices = sub.add_parser("devices", help="List paired phones, or revoke one")
    devices.add_argument("--revoke", action="append", default=[], metavar="DEVICE_ID",
                         help="Revoke this device so it can no longer connect (repeatable)")
    sub.add_parser("aimlapi-key", help="Save an AIML API key for every agent (typed hidden)")
    parser.set_defaults(lekora_parser=parser)


def handle_cli(args) -> int:
    import sys
    command = getattr(args, "lekora_command", None)
    if command == "aimlapi-key":
        from .aimlapi_key import run_aimlapi_key
        return run_aimlapi_key(sys.stdout)
    if command not in ("pair", "devices"):
        args.lekora_parser.print_help()
        return 0
    store = Store()
    try:
        if command == "devices":
            return run_devices(store, sys.stdout, args.revoke)
        from . import first_start
        from .profiles import hermes_root
        hermes = first_start.Hermes(hermes_root())
        return run_pair(store, sys.stdout, args.host, show_qr=not args.no_qr,
                        get_ready=lambda answering: first_start.get_ready(hermes, answering, sys.stdout),
                        window_lines=shutil.get_terminal_size().lines if sys.stdout.isatty() else None)
    finally:
        store.close()
