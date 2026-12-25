"""The copy of a photo an agent gets (spec: docs/files.md, "Photos for agents").

Hermes sends a chat's newest pictures to the model again with every reply, at the size it was given.
A camera photo (8 MB) made each reply wait for that upload: 31-51 s on the owner's calls (2026-12-25).
So the agent gets a small copy, as with a photo sent through Telegram. The chat keeps the original.

Pillow comes with Hermes. Without it, or with a picture it can't read, the original goes as before.
"""

from __future__ import annotations

import io
import logging
import math
import os

log = logging.getLogger(__name__)

SMALL_ENOUGH = 200 * 1024        # sent as it is, and what a copy aims for
PIXELS = 1280 * 960              # a camera photo's copy
SHORT_SIDE = 640                 # a long screenshot stays readable: its short side never goes below this
QUALITIES = (80, 70, 60, 50)
KINDS = {"image/jpeg", "image/jpg", "image/png", "image/webp", "image/heic", "image/heif"}


def scale_for(width: int, height: int) -> float:
    """How much smaller the copy is (1 = the same size)."""
    return min(1.0, max(math.sqrt(PIXELS / (width * height)), SHORT_SIDE / min(width, height)))


def agent_copy(data: bytes, name: str, mime: str) -> tuple[bytes, str, str]:
    """``(bytes, name, mime)`` for the agent: a small JPEG of a big photo, anything else unchanged.
    The copy is turned the right way up and carries no camera details (such as where it was taken)."""
    if (mime or "").lower() not in KINDS or len(data) <= SMALL_ENOUGH:
        return data, name, mime
    try:
        from PIL import Image, ImageOps

        with Image.open(io.BytesIO(data)) as image:
            # An iPhone's HDR photo is a two-picture file (MPO) too: only its first is the photo.
            if image.format != "MPO" and getattr(image, "is_animated", False):
                return data, name, mime
            scale = scale_for(*image.size)
            size = tuple(max(1, round(side * scale)) for side in image.size)
            image.draft("RGB", size)     # a JPEG is read near the size wanted: quick, little memory
            colours = image.info.get("icc_profile")
            image.thumbnail(size, Image.LANCZOS)
            upright = ImageOps.exif_transpose(image)
            if upright.mode not in ("RGB", "RGBA"):
                colours = None
            if upright.has_transparency_data:
                clear = upright.convert("RGBA")
                upright = Image.new("RGB", clear.size, "white")
                upright.paste(clear, mask=clear.getchannel("A"))
            else:
                upright = upright.convert("RGB")
        for quality in QUALITIES:
            out = io.BytesIO()
            upright.save(out, "JPEG", quality=quality, optimize=True, icc_profile=colours)
            if out.tell() <= SMALL_ENOUGH:
                break
    except ImportError:
        log.warning("Lekora: this Hermes has no Pillow, so photos go to agents at full size (slower replies)")
        return data, name, mime
    except Exception as exc:  # a picture Pillow can't read: the agent still gets the original
        log.warning("Lekora: couldn't make a small copy of a photo (%s); the agent gets the original",
                    type(exc).__name__)
        return data, name, mime
    small = out.getvalue()
    if len(small) >= len(data):
        return data, name, mime
    log.info("Lekora: a photo of %d KB goes to the agent as %d KB (%dx%d)",
             len(data) // 1024, len(small) // 1024, *upright.size)
    return small, os.path.splitext(name)[0] + ".jpg", "image/jpeg"
