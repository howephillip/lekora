"""Websites' names in one form: ASCII (punycode), as a browser has them (docs/vault.md).

Two names that look alike must never compare as one, and one name typed two ways (Unicode or ``xn--``) must. So
every host is converted before it is stored, compared or sent. Python's own ``idna`` codec is the older standard,
which makes faß.de into fass.de, a different website; browsers don't. Standard library only.
"""

from __future__ import annotations

import ipaddress
import re
import unicodedata
from urllib.parse import urlsplit

_LABEL = re.compile(r"[a-z0-9_-]*")
_DOTS = str.maketrans({"。": ".", "｡": "."})
# Characters browsers drop from a name (soft hyphen, zero-width space, word joiner, byte-order mark).
_DROPPED = str.maketrans("", "", "\u00ad\u200b\u2060\ufeff")


def ascii_host(host: str) -> str:
    """The host a browser would connect to. ``ValueError`` if it isn't a host name."""
    if ":" in host:  # IPv6, already without its brackets
        return str(ipaddress.IPv6Address(host))
    host = unicodedata.normalize("NFKC", host.translate(_DROPPED)).translate(_DOTS)
    labels = []
    for label in host.rstrip(".").split("."):
        # One character at a time: lower() keeps ß, and never gives a word-final sigma its own form.
        label = "".join(c.lower() for c in label)
        if not label.isascii():
            label = "xn--" + unicodedata.normalize("NFC", label).encode("punycode").decode("ascii")
        if not _LABEL.fullmatch(label):
            raise ValueError("not a host name")
        labels.append(label)
    if not any(labels):
        raise ValueError("not a host name")
    return ".".join(labels)


def ascii_url(url: str) -> str:
    """``url`` with its host in ASCII and nothing before an "@". ``ValueError`` if it has no usable host or port."""
    parts = urlsplit(url)
    netloc = parts.netloc.rsplit("@", 1)[-1]
    if netloc.startswith("["):
        host, _, rest = netloc[1:].partition("]")
        host, port = f"[{ascii_host(host)}]", rest[1:] if rest.startswith(":") else rest
    else:
        host, _, port = netloc.partition(":")
        host = ascii_host(host)
    if port and not (port.isascii() and port.isdigit() and int(port) < 65536):
        raise ValueError("not a port")
    return parts._replace(netloc=f"{host}:{port}" if port else host).geturl()


def ascii_origin(origin: str) -> str:
    """A saved website in the same form; unchanged if it can't be read."""
    try:
        return ascii_url(origin)
    except ValueError:
        return origin
